#!/usr/bin/env python3
"""Synchronize CrowdSec LAPI ban decisions into a Cloudflare Custom IP List.

Enforces a priority-first budget for Cloudflare's Free Tier (10,000 items max):
  1. PRIORITY_ORIGINS (default: cscli,crowdsec) are always included first and
     may use up to 100% of CF_LIST_CAPACITY. Checked every SYNC_INTERVAL_SECONDS.
  2. FILL_ORIGINS (default: CAPI,lists) only fill the list up to
     CF_LIST_FILL_PERCENT (default: 90%, reserving 10% for priority bans).
     Refreshed every FILL_REFRESH_SECONDS to avoid needless bulk churn.

Uses incremental diff updates (DELETE removed IDs, then POST added IPs) instead
of full 9,000-item PUT replacements to avoid Cloudflare error 10040 (HTTP 429).
Zero external dependencies (Python stdlib only). Fails closed on errors.
"""

from __future__ import annotations

import hashlib
import ipaddress
import json
import os
import signal
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

CF_API_BASE = "https://api.cloudflare.com/client/v4"
HEALTH_FILE = Path("/tmp/.cf-sync-ok")
USER_AGENT = "crowdsec-cf-ip-list-sync/2.1"

_STOP = False


def _state_file_path() -> Path:
    state_dir = Path(os.environ.get("STATE_DIR", "/tmp").strip() or "/tmp")
    return state_dir / "cf-sync-state.json"


def _load_persistent_state(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError) as exc:
        _log(f"Ignoring unreadable persistent state file {path}: {exc}", "WARNING")
        return {}


def _save_persistent_state(path: Path, data: dict[str, Any]) -> None:
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
        tmp_path.write_text(json.dumps(data, separators=(",", ":")), encoding="utf-8")
        os.replace(tmp_path, path)
    except OSError as exc:
        _log(f"Failed to persist state to {path}: {exc}", "WARNING")


class RateLimitError(RuntimeError):
    """Raised when Cloudflare returns HTTP 429."""

    def __init__(self, message: str, retry_after: int | None = None) -> None:
        super().__init__(message)
        self.retry_after = retry_after


def _handle_stop(signum: int, _frame: Any) -> None:
    global _STOP
    _log(f"Received signal {signum}, shutting down gracefully.")
    _STOP = True


def _log(msg: str, level: str = "INFO") -> None:
    ts = time.strftime("%Y-%m-%d %H:%M:%S")
    print(f"[{ts}] [{level}] {msg}", flush=True)


def _env_int(name: str, default: int, min_val: int, max_val: int) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        val = int(raw)
    except ValueError as exc:
        raise SystemExit(f"Invalid integer for {name}: {raw!r}") from exc
    if not (min_val <= val <= max_val):
        raise SystemExit(f"{name}={val} out of range [{min_val}, {max_val}]")
    return val


def _env_bool(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name, "").strip().lower()
    if not raw:
        return default
    return raw in {"1", "true", "yes", "on"}


def _parse_csv(raw: str) -> list[str]:
    return [item.strip() for item in raw.split(",") if item.strip()]


def _parse_allowlist(
    raw: str,
) -> tuple[list[ipaddress.IPv4Network | ipaddress.IPv6Network], list[str]]:
    nets: list[ipaddress.IPv4Network | ipaddress.IPv6Network] = []
    hosts: list[str] = []
    for item in _parse_csv(raw):
        try:
            nets.append(ipaddress.ip_network(item, strict=False))
        except ValueError:
            hosts.append(item)
    return nets, hosts


def _resolve_allowlist(
    static_nets: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
    hosts: list[str],
    cache: dict[str, list[ipaddress.IPv4Network | ipaddress.IPv6Network]],
) -> list[ipaddress.IPv4Network | ipaddress.IPv6Network]:
    nets = list(static_nets)
    for host in hosts:
        resolved: list[ipaddress.IPv4Network | ipaddress.IPv6Network] = []
        try:
            infos = socket.getaddrinfo(host, None, proto=socket.IPPROTO_TCP)
            seen_ips: set[str] = set()
            for info in infos:
                addr = info[4][0]
                if addr not in seen_ips:
                    seen_ips.add(addr)
                    resolved.append(ipaddress.ip_network(addr, strict=False))
        except (OSError, ValueError) as exc:
            cached = cache.get(host, [])
            _log(
                f"Failed to resolve ALLOWLIST host {host!r} ({exc}); keeping {len(cached)} cached IP(s).",
                "WARNING",
            )
            nets.extend(cached)
            continue
        if resolved:
            cache[host] = resolved
            nets.extend(resolved)
        else:
            cached = cache.get(host, [])
            if cached:
                nets.extend(cached)
    return nets


def _is_allowlisted(
    net: ipaddress.IPv4Network | ipaddress.IPv6Network,
    allowlist: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
) -> bool:
    for allowed in allowlist:
        if net.version == allowed.version and net.overlaps(allowed):
            return True
    return False


def normalize_entry(
    raw_value: str,
    ipv6_min_prefix: int,
    allowlist: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
) -> str | None:
    """Validate and normalize a CrowdSec IP/range for Cloudflare IP Lists.

    Cloudflare Rules Lists accept:
      - IPv4 single addresses (e.g. 1.2.3.4) or CIDRs (/8../31)
      - IPv6 CIDRs with prefix length /4../64 (single IPv6 host addresses are
        rejected by Cloudflare and therefore collapsed to /64).
    """
    value = raw_value.strip()
    if not value:
        return None
    try:
        net = ipaddress.ip_network(value, strict=False)
    except ValueError:
        return None

    if (
        net.is_private
        or net.is_loopback
        or net.is_link_local
        or net.is_multicast
        or net.is_unspecified
        or net.is_reserved
    ):
        return None

    if isinstance(net, ipaddress.IPv4Network):
        if net.prefixlen < 8:
            return None
        if _is_allowlisted(net, allowlist):
            return None
        if net.prefixlen == 32:
            return str(net.network_address)
        return str(net)

    # IPv6: Cloudflare requires prefix length between /4 and /64.
    if net.prefixlen > ipv6_min_prefix:
        net = ipaddress.IPv6Network((net.network_address, ipv6_min_prefix), strict=False)
    if net.prefixlen < 16:
        return None
    if _is_allowlisted(net, allowlist):
        return None
    return str(net)


def _http_json(
    method: str,
    url: str,
    headers: dict[str, str],
    payload: Any = None,
    timeout: int = 60,
) -> Any:
    data: bytes | None = None
    req_headers = {"User-Agent": USER_AGENT, **headers}
    if payload is not None:
        data = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        req_headers["Content-Type"] = "application/json"

    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read().decode("utf-8")
            return json.loads(body) if body else None
    except urllib.error.HTTPError as exc:
        raw_err = exc.read().decode("utf-8", errors="replace")[:400]
        err_body = " ".join(raw_err.split())
        cf_ray = exc.headers.get("CF-Ray") if exc.headers else None
        ray_info = f" (CF-Ray={cf_ray.strip()})" if cf_ray and cf_ray.strip() else ""
        if exc.code == 429:
            retry_after: int | None = None
            raw_ra = exc.headers.get("Retry-After") if exc.headers else None
            if raw_ra and raw_ra.strip().isdigit():
                retry_after = int(raw_ra.strip())
            raise RateLimitError(
                f"HTTP 429{ray_info} for {method} {url}: {err_body}", retry_after=retry_after
            ) from exc
        raise RuntimeError(f"HTTP {exc.code}{ray_info} for {method} {url}: {err_body}") from exc
    except urllib.error.URLError as exc:
        raise RuntimeError(f"Network error for {method} {url}: {exc.reason}") from exc


def fetch_lapi_decisions(
    lapi_url: str,
    lapi_key: str,
    origin: str,
    decision_type: str,
    timeout: int,
) -> list[dict[str, Any]]:
    query = urllib.parse.urlencode(
        {
            "origins": origin,
            "type": decision_type,
            "scopes": "Ip,Range",
        }
    )
    url = f"{lapi_url.rstrip('/')}/v1/decisions?{query}"
    data = _http_json("GET", url, {"X-Api-Key": lapi_key}, timeout=timeout)
    if data is None:
        return []
    if not isinstance(data, list):
        raise RuntimeError(f"Unexpected LAPI response type for origin={origin!r}: {type(data).__name__}")
    return data


def _decision_sort_key(decision: dict[str, Any]) -> tuple[int, str]:
    raw_id = decision.get("id")
    try:
        dec_id = int(raw_id) if raw_id is not None else 0
    except (TypeError, ValueError):
        dec_id = 0
    raw_val = decision.get("value")
    return (dec_id, raw_val if isinstance(raw_val, str) else "")


def fetch_origin_entries(
    lapi_url: str,
    lapi_key: str,
    origins: list[str],
    decision_type: str,
    ipv6_prefix: int,
    allowlist: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
    timeout: int,
    sort_desc: bool = False,
    limit: int | None = None,
) -> tuple[list[str], dict[str, int]]:
    seen: set[str] = set()
    entries: list[str] = []
    stats: dict[str, int] = {}

    for origin in origins:
        if limit is not None and len(entries) >= limit:
            break
        decisions = fetch_lapi_decisions(lapi_url, lapi_key, origin, decision_type, timeout)
        if sort_desc:
            decisions.sort(key=_decision_sort_key, reverse=True)
        added = 0
        for d in decisions:
            if limit is not None and len(entries) >= limit:
                break
            raw_val = d.get("value")
            if not isinstance(raw_val, str):
                continue
            normalized = normalize_entry(raw_val, ipv6_prefix, allowlist)
            if normalized and normalized not in seen:
                seen.add(normalized)
                entries.append(normalized)
                added += 1
        stats[origin] = added

    return entries, stats


def combine_priority_and_fill(
    priority_entries: list[str],
    fill_entries: list[str],
    capacity: int,
    fill_percent: int,
    allowlist: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
    ipv6_prefix: int,
) -> tuple[list[str], int, int]:
    fill_cap = max(0, (capacity * fill_percent) // 100)
    seen: set[str] = set()
    result: list[str] = []

    for entry in priority_entries:
        if len(result) >= capacity:
            break
        if entry not in seen:
            seen.add(entry)
            result.append(entry)
    priority_count = len(result)

    fill_count = 0
    if priority_count < fill_cap:
        for entry in fill_entries:
            if len(result) >= fill_cap:
                break
            # Re-validate against latest allowlist (in case DynDNS IP changed).
            normalized = normalize_entry(entry, ipv6_prefix, allowlist)
            if normalized and normalized not in seen:
                seen.add(normalized)
                result.append(normalized)
                fill_count += 1

    return result, priority_count, fill_count


def _cf_headers(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


def _cf_poll_operation(account_id: str, token: str, operation_id: str, timeout: int) -> None:
    poll_url = f"{CF_API_BASE}/accounts/{account_id}/rules/lists/bulk_operations/{operation_id}"
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        op_resp = _http_json("GET", poll_url, _cf_headers(token), timeout=timeout)
        status = ((op_resp or {}).get("result") or {}).get("status")
        if status == "completed":
            return
        if status == "failed":
            err = ((op_resp or {}).get("result") or {}).get("error", "unknown error")
            raise RuntimeError(f"Cloudflare bulk operation {operation_id} failed: {err}")
        time.sleep(2)
    raise RuntimeError(f"Timed out waiting for Cloudflare bulk operation {operation_id}")


def cf_get_or_create_list(
    account_id: str,
    token: str,
    list_name: str,
    timeout: int,
) -> str:
    url = f"{CF_API_BASE}/accounts/{account_id}/rules/lists"
    resp = _http_json("GET", url, _cf_headers(token), timeout=timeout)
    if not resp or not resp.get("success"):
        raise RuntimeError(f"Failed to list Cloudflare Rules Lists: {resp}")

    for item in resp.get("result") or []:
        if item.get("name") == list_name:
            if item.get("kind") != "ip":
                raise RuntimeError(
                    f"Existing Cloudflare list {list_name!r} has kind={item.get('kind')!r}, expected 'ip'"
                )
            return str(item["id"])

    create_payload = {
        "name": list_name,
        "kind": "ip",
        "description": "CrowdSec IP blocklist (priority reserve via sync script)",
    }
    created = _http_json("POST", url, _cf_headers(token), payload=create_payload, timeout=timeout)
    if not created or not created.get("success"):
        raise RuntimeError(f"Failed to create Cloudflare IP List {list_name!r}: {created}")
    list_id = str(created["result"]["id"])
    _log(f"Created Cloudflare IP List {list_name!r} (id={list_id}).")
    return list_id


def cf_fetch_list_items(
    account_id: str,
    token: str,
    list_id: str,
    timeout: int,
) -> dict[str, str]:
    """Return mapping {ip: item_id} for all items currently in the list."""
    items: dict[str, str] = {}
    cursor: str | None = None
    while True:
        params: dict[str, str] = {"per_page": "500"}
        if cursor:
            params["cursor"] = cursor
        url = (
            f"{CF_API_BASE}/accounts/{account_id}/rules/lists/{list_id}/items?"
            + urllib.parse.urlencode(params)
        )
        resp = _http_json("GET", url, _cf_headers(token), timeout=timeout)
        if not resp or not resp.get("success"):
            raise RuntimeError(f"Failed to fetch items for Cloudflare list {list_id}: {resp}")
        for entry in resp.get("result") or []:
            ip_val = entry.get("ip")
            item_id = entry.get("id")
            if isinstance(ip_val, str) and isinstance(item_id, str):
                items[ip_val] = item_id
        after = ((resp.get("result_info") or {}).get("cursors") or {}).get("after")
        if not after or after == cursor:
            break
        cursor = str(after)
    return items


def cf_replace_list_items(
    account_id: str,
    token: str,
    list_id: str,
    entries: list[str],
    timeout: int,
) -> None:
    url = f"{CF_API_BASE}/accounts/{account_id}/rules/lists/{list_id}/items"
    payload = [{"ip": entry} for entry in entries]
    resp = _http_json("PUT", url, _cf_headers(token), payload=payload, timeout=timeout)
    if not resp or not resp.get("success"):
        raise RuntimeError(f"Failed to replace items in Cloudflare list {list_id}: {resp}")
    operation_id = (resp.get("result") or {}).get("operation_id")
    if operation_id:
        _cf_poll_operation(account_id, token, str(operation_id), timeout)


def cf_delete_list_items(
    account_id: str,
    token: str,
    list_id: str,
    item_ids: list[str],
    timeout: int,
) -> None:
    url = f"{CF_API_BASE}/accounts/{account_id}/rules/lists/{list_id}/items"
    payload = {"items": [{"id": item_id} for item_id in item_ids]}
    resp = _http_json("DELETE", url, _cf_headers(token), payload=payload, timeout=timeout)
    if not resp or not resp.get("success"):
        raise RuntimeError(f"Failed to delete {len(item_ids)} items from Cloudflare list {list_id}: {resp}")
    operation_id = (resp.get("result") or {}).get("operation_id")
    if operation_id:
        _cf_poll_operation(account_id, token, str(operation_id), timeout)


def cf_add_list_items(
    account_id: str,
    token: str,
    list_id: str,
    ips: list[str],
    timeout: int,
) -> None:
    url = f"{CF_API_BASE}/accounts/{account_id}/rules/lists/{list_id}/items"
    payload = [{"ip": ip} for ip in ips]
    resp = _http_json("POST", url, _cf_headers(token), payload=payload, timeout=timeout)
    if not resp or not resp.get("success"):
        raise RuntimeError(f"Failed to add {len(ips)} items to Cloudflare list {list_id}: {resp}")
    operation_id = (resp.get("result") or {}).get("operation_id")
    if operation_id:
        _cf_poll_operation(account_id, token, str(operation_id), timeout)


def sync_once(cfg: dict[str, Any], state: dict[str, Any]) -> None:
    allowlist = _resolve_allowlist(
        cfg["allowlist_nets"], cfg["allowlist_hosts"], state["allowlist_host_cache"]
    )
    priority_entries, prio_stats = fetch_origin_entries(
        lapi_url=cfg["lapi_url"],
        lapi_key=cfg["lapi_key"],
        origins=cfg["priority_origins"],
        decision_type=cfg["decision_type"],
        ipv6_prefix=cfg["ipv6_prefix"],
        allowlist=allowlist,
        timeout=cfg["timeout"],
        sort_desc=False,
        limit=cfg["capacity"],
    )

    now = time.monotonic()
    need_fill_refresh = (
        state["fill_entries"] is None
        or (now - state["fill_refreshed_at"]) >= cfg["fill_refresh_seconds"]
    )
    if need_fill_refresh and cfg["fill_origins"]:
        fill_cap = max(0, (cfg["capacity"] * cfg["fill_percent"]) // 100)
        fill_entries, fill_stats = fetch_origin_entries(
            lapi_url=cfg["lapi_url"],
            lapi_key=cfg["lapi_key"],
            origins=cfg["fill_origins"],
            decision_type=cfg["decision_type"],
            ipv6_prefix=cfg["ipv6_prefix"],
            allowlist=allowlist,
            timeout=cfg["timeout"],
            sort_desc=True,
            limit=fill_cap,
        )
        state["fill_entries"] = fill_entries
        state["fill_stats"] = fill_stats
        state["fill_refreshed_at"] = now

    entries, prio_count, fill_count = combine_priority_and_fill(
        priority_entries=priority_entries,
        fill_entries=state["fill_entries"] or [],
        capacity=cfg["capacity"],
        fill_percent=cfg["fill_percent"],
        allowlist=allowlist,
        ipv6_prefix=cfg["ipv6_prefix"],
    )

    sorted_entries = sorted(entries)
    digest = hashlib.sha256("\n".join(sorted_entries).encode("utf-8")).hexdigest()
    priority_digest = hashlib.sha256("\n".join(sorted(priority_entries)).encode("utf-8")).hexdigest()
    fill_entries_active = sorted(set(entries) - set(priority_entries))
    fill_cap = (cfg["capacity"] * cfg["fill_percent"]) // 100
    prio_str = ", ".join(f"{k}={v}" for k, v in prio_stats.items()) or "none"
    summary = (
        f"{len(entries)}/{cfg['capacity']} entries (fill_cap={fill_cap}; "
        f"priority={prio_count} [{prio_str}], fill={fill_count})"
    )

    pstate: dict[str, Any] = state["persistent"]
    prev_digest = str(pstate.get("digest") or "")
    if digest == prev_digest:
        _log(f"No changes ({summary}); skipping Cloudflare update.")
        HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
        return

    prev_prio_digest = str(pstate.get("priority_digest") or "")
    prev_fill_list = pstate.get("last_fill_entries")
    if (
        cfg["fill_min_diff"] > 0
        and prev_prio_digest == priority_digest
        and isinstance(prev_fill_list, list)
    ):
        fill_delta = len(set(prev_fill_list) ^ set(fill_entries_active))
        if fill_delta < cfg["fill_min_diff"]:
            _log(
                f"Fill delta below threshold ({fill_delta} < {cfg['fill_min_diff']}, priority unchanged; {summary}); skipping Cloudflare update."
            )
            HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
            return

    if cfg["dry_run"]:
        _log(f"DRY_RUN: would sync {summary}, sha256={digest[:12]}.")
        pstate.update(
            {
                "digest": digest,
                "priority_digest": priority_digest,
                "last_fill_entries": fill_entries_active,
                "backoff_seconds": 0,
                "backoff_until": 0,
            }
        )
        _save_persistent_state(cfg["state_file"], pstate)
        HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
        return

    list_id = state["list_id"]
    if not list_id:
        list_id = cf_get_or_create_list(
            cfg["account_id"], cfg["cf_token"], cfg["list_name"], cfg["timeout"]
        )
        state["list_id"] = list_id

    remote_items: dict[str, str] | None = state["remote_items"]
    if remote_items is None:
        remote_items = cf_fetch_list_items(
            cfg["account_id"], cfg["cf_token"], list_id, cfg["timeout"]
        )
        state["remote_items"] = remote_items

    desired_set = set(entries)
    if not remote_items and desired_set:
        cf_replace_list_items(cfg["account_id"], cfg["cf_token"], list_id, entries, cfg["timeout"])
        state["remote_items"] = cf_fetch_list_items(
            cfg["account_id"], cfg["cf_token"], list_id, cfg["timeout"]
        )
        _log(f"Initialized empty list {cfg['list_name']!r} with {summary} (sha256={digest[:12]}).")
    else:
        to_delete_ids = [item_id for ip, item_id in remote_items.items() if ip not in desired_set]
        to_add = sorted(ip for ip in desired_set if ip not in remote_items)

        if not to_delete_ids and not to_add:
            _log(f"Remote already matches desired ({summary}); skipping Cloudflare write.")
        else:
            # Always delete first so total count never exceeds capacity during swaps.
            if to_delete_ids:
                cf_delete_list_items(
                    cfg["account_id"], cfg["cf_token"], list_id, to_delete_ids, cfg["timeout"]
                )
                deleted_set = set(to_delete_ids)
                state["remote_items"] = {
                    ip: item_id for ip, item_id in remote_items.items() if item_id not in deleted_set
                }
                if to_add and cfg["write_step_pause"] > 0 and not _STOP:
                    time.sleep(cfg["write_step_pause"])
            if to_add and not _STOP:
                cf_add_list_items(
                    cfg["account_id"], cfg["cf_token"], list_id, to_add, cfg["timeout"]
                )
                state["remote_items"] = cf_fetch_list_items(
                    cfg["account_id"], cfg["cf_token"], list_id, cfg["timeout"]
                )
            _log(
                f"Diff-synced {cfg['list_name']!r}: -{len(to_delete_ids)} +{len(to_add)} "
                f"({summary}, sha256={digest[:12]})."
            )

    pstate.update(
        {
            "digest": digest,
            "priority_digest": priority_digest,
            "last_fill_entries": fill_entries_active,
            "backoff_seconds": 0,
            "backoff_until": 0,
        }
    )
    _save_persistent_state(cfg["state_file"], pstate)
    HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")


def main() -> int:
    signal.signal(signal.SIGTERM, _handle_stop)
    signal.signal(signal.SIGINT, _handle_stop)

    lapi_url = os.environ.get("CROWDSEC_LAPI_URL", "http://crowdsec:8080").strip()
    lapi_key = os.environ.get("CROWDSEC_LAPI_KEY", "").strip()
    cf_token = os.environ.get("CLOUDFLARE_API_TOKEN", "").strip()
    account_id = os.environ.get("CLOUDFLARE_ACCOUNT_ID", "").strip()
    list_name = os.environ.get("CLOUDFLARE_LIST_NAME", "crowdsec_managed_challenge").strip()
    dry_run = _env_bool("DRY_RUN", False)

    if not lapi_key:
        _log("Missing required CROWDSEC_LAPI_KEY.", "ERROR")
        return 1
    if not dry_run and (not cf_token or not account_id):
        _log("Missing required CLOUDFLARE_API_TOKEN or CLOUDFLARE_ACCOUNT_ID.", "ERROR")
        return 1

    allowlist_nets, allowlist_hosts = _parse_allowlist(os.environ.get("ALLOWLIST", ""))
    state_file = _state_file_path()
    persistent_state = _load_persistent_state(state_file)
    cfg: dict[str, Any] = {
        "lapi_url": lapi_url,
        "lapi_key": lapi_key,
        "cf_token": cf_token,
        "account_id": account_id,
        "list_name": list_name,
        "decision_type": os.environ.get("CROWDSEC_DECISION_TYPE", "ban").strip(),
        "priority_origins": _parse_csv(os.environ.get("PRIORITY_ORIGINS", "cscli,crowdsec")),
        "fill_origins": _parse_csv(os.environ.get("FILL_ORIGINS", "CAPI,lists")),
        "capacity": _env_int("CF_LIST_CAPACITY", 10000, 100, 1000000),
        "fill_percent": _env_int("CF_LIST_FILL_PERCENT", 90, 0, 100),
        "ipv6_prefix": _env_int("NORMALIZE_IPV6_PREFIX", 64, 16, 64),
        "allowlist_nets": allowlist_nets,
        "allowlist_hosts": allowlist_hosts,
        "interval": _env_int("SYNC_INTERVAL_SECONDS", 300, 60, 86400),
        "fill_refresh_seconds": _env_int("FILL_REFRESH_SECONDS", 43200, 300, 86400),
        "fill_min_diff": _env_int("FILL_MIN_DIFF", 50, 0, 10000),
        "write_step_pause": _env_int("WRITE_STEP_PAUSE_SECONDS", 5, 0, 120),
        "timeout": _env_int("HTTP_TIMEOUT_SECONDS", 60, 10, 300),
        "dry_run": dry_run,
        "state_file": state_file,
    }

    run_once = _env_bool("RUN_ONCE", False)
    _log(
        f"Starting Cloudflare IP List sync (list={list_name!r}, capacity={cfg['capacity']}, "
        f"fill_percent={cfg['fill_percent']}%, interval={cfg['interval']}s, "
        f"fill_refresh={cfg['fill_refresh_seconds']}s, fill_min_diff={cfg['fill_min_diff']}, "
        f"priority={cfg['priority_origins']}, fill={cfg['fill_origins']}, "
        f"allowlist_hosts={allowlist_hosts}, state_file={state_file}, dry_run={dry_run})."
    )

    state: dict[str, Any] = {
        "list_id": None,
        "remote_items": None,
        "fill_entries": None,
        "fill_stats": {},
        "fill_refreshed_at": 0.0,
        "allowlist_host_cache": {},
        "persistent": persistent_state,
    }
    rl_backoff_seconds = int(persistent_state.get("backoff_seconds") or 0)
    while not _STOP:
        sleep_seconds = cfg["interval"]
        healthy_sleep = False
        now_epoch = int(time.time())
        backoff_until = int(persistent_state.get("backoff_until") or 0)
        if not cfg["dry_run"] and backoff_until > now_epoch:
            sleep_seconds = backoff_until - now_epoch
            healthy_sleep = True
            HEALTH_FILE.write_text(str(now_epoch), encoding="utf-8")
            _log(
                f"Honoring persisted Cloudflare rate-limit cooldown ({sleep_seconds}s remaining).",
                "INFO",
            )
            if run_once:
                return 0
        else:
            try:
                sync_once(cfg, state)
                rl_backoff_seconds = 0
                healthy_sleep = True
            except RateLimitError as exc:
                # Invalidate remote cache so the next attempt re-diffs cleanly.
                state["remote_items"] = None
                rl_backoff_seconds = min(21600, max(900, rl_backoff_seconds * 2))
                wait_for = max(rl_backoff_seconds, exc.retry_after or 0)
                sleep_seconds = wait_for
                persistent_state["backoff_seconds"] = rl_backoff_seconds
                persistent_state["backoff_until"] = int(time.time()) + wait_for
                _save_persistent_state(state_file, persistent_state)
                # Intentional Cloudflare 429 cooldown with existing list intact is healthy.
                healthy_sleep = True
                HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
                _log(
                    f"Cloudflare rate limit hit (fail-closed, backing off {wait_for}s): {exc}",
                    "WARNING",
                )
                if run_once:
                    return 1
            except Exception as exc:
                state["list_id"] = None
                state["remote_items"] = None
                _log(f"Sync failed (fail-closed, existing list unchanged): {exc}", "ERROR")
                if run_once:
                    return 1
        if run_once or _STOP:
            break
        sleep_until = time.monotonic() + sleep_seconds
        last_heartbeat = time.monotonic()
        while not _STOP and time.monotonic() < sleep_until:
            time.sleep(min(1.0, sleep_until - time.monotonic()))
            if healthy_sleep and (time.monotonic() - last_heartbeat) >= 30:
                HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
                last_heartbeat = time.monotonic()
    return 0


if __name__ == "__main__":
    sys.exit(main())
