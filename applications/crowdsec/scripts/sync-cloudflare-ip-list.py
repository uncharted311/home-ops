#!/usr/bin/env python3
"""Synchronize CrowdSec LAPI ban decisions into a Cloudflare Custom IP List.

Enforces a priority-first budget for Cloudflare's Free Tier (10,000 items max):
  1. PRIORITY_ORIGINS (default: cscli,crowdsec) are always included first and
     may use up to 100% of CF_LIST_CAPACITY.
  2. FILL_ORIGINS (default: CAPI,lists,blocklist-import) only fill the list up
     to CF_LIST_FILL_PERCENT (default: 90%, reserving 10% for priority bans).

Zero external dependencies (Python stdlib only). Fails closed: on LAPI or API
errors, the existing Cloudflare IP List is never cleared or overwritten.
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
STATE_FILE = Path("/tmp/.cf-sync-sha256")
USER_AGENT = "crowdsec-cf-ip-list-sync/1.0"

_STOP = False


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
        err_body = exc.read().decode("utf-8", errors="replace")[:400]
        raise RuntimeError(f"HTTP {exc.code} for {method} {url}: {err_body}") from exc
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


def build_ip_list(
    lapi_url: str,
    lapi_key: str,
    priority_origins: list[str],
    fill_origins: list[str],
    decision_type: str,
    capacity: int,
    fill_percent: int,
    ipv6_prefix: int,
    allowlist: list[ipaddress.IPv4Network | ipaddress.IPv6Network],
    timeout: int,
) -> tuple[list[str], dict[str, int]]:
    fill_cap = max(0, (capacity * fill_percent) // 100)
    seen: set[str] = set()
    entries: list[str] = []
    stats: dict[str, int] = {}

    # 1. Priority origins (always included first, up to 100% of capacity).
    for origin in priority_origins:
        decisions = fetch_lapi_decisions(lapi_url, lapi_key, origin, decision_type, timeout)
        added = 0
        for d in decisions:
            if len(entries) >= capacity:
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
        if len(entries) >= capacity:
            _log(
                f"Priority origins reached full capacity ({capacity}); no room for fill origins.",
                "WARNING",
            )
            return entries, stats

    priority_total = len(entries)
    if priority_total >= fill_cap:
        _log(
            f"Priority entries ({priority_total}) >= fill cap ({fill_cap}); skipping fill origins.",
            "INFO",
        )
        return entries, stats

    # 2. Fill origins (strictly capped at fill_cap to preserve 10% headroom).
    for origin in fill_origins:
        if len(entries) >= fill_cap:
            break
        decisions = fetch_lapi_decisions(lapi_url, lapi_key, origin, decision_type, timeout)
        decisions.sort(key=_decision_sort_key, reverse=True)
        added = 0
        for d in decisions:
            if len(entries) >= fill_cap:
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


def _decision_sort_key(decision: dict[str, Any]) -> tuple[int, str]:
    raw_id = decision.get("id")
    try:
        dec_id = int(raw_id) if raw_id is not None else 0
    except (TypeError, ValueError):
        dec_id = 0
    raw_val = decision.get("value")
    return (dec_id, raw_val if isinstance(raw_val, str) else "")
def _cf_headers(token: str) -> dict[str, str]:
    return {"Authorization": f"Bearer {token}"}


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
    if not operation_id:
        return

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


def sync_once(
    cfg: dict[str, Any],
    list_id_cache: list[str | None],
    allowlist_host_cache: dict[str, list[ipaddress.IPv4Network | ipaddress.IPv6Network]],
) -> None:
    allowlist = _resolve_allowlist(
        cfg["allowlist_nets"], cfg["allowlist_hosts"], allowlist_host_cache
    )
    entries, stats = build_ip_list(
        lapi_url=cfg["lapi_url"],
        lapi_key=cfg["lapi_key"],
        priority_origins=cfg["priority_origins"],
        fill_origins=cfg["fill_origins"],
        decision_type=cfg["decision_type"],
        capacity=cfg["capacity"],
        fill_percent=cfg["fill_percent"],
        ipv6_prefix=cfg["ipv6_prefix"],
        allowlist=allowlist,
        timeout=cfg["timeout"],
    )

    digest = hashlib.sha256("\n".join(sorted(entries)).encode("utf-8")).hexdigest()
    stats_str = ", ".join(f"{k}={v}" for k, v in stats.items()) or "none"
    fill_cap = (cfg["capacity"] * cfg["fill_percent"]) // 100

    prev_digest = STATE_FILE.read_text(encoding="utf-8").strip() if STATE_FILE.exists() else ""
    if digest == prev_digest:
        _log(
            f"No changes ({len(entries)}/{cfg['capacity']} entries, fill_cap={fill_cap}; {stats_str}); skipping Cloudflare update."
        )
        HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
        return

    if cfg["dry_run"]:
        _log(
            f"DRY_RUN: would sync {len(entries)}/{cfg['capacity']} entries (fill_cap={fill_cap}; {stats_str}, sha256={digest[:12]})."
        )
        STATE_FILE.write_text(digest, encoding="utf-8")
        HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
        return

    list_id = list_id_cache[0]
    if not list_id:
        list_id = cf_get_or_create_list(
            cfg["account_id"], cfg["cf_token"], cfg["list_name"], cfg["timeout"]
        )
        list_id_cache[0] = list_id

    cf_replace_list_items(cfg["account_id"], cfg["cf_token"], list_id, entries, cfg["timeout"])
    STATE_FILE.write_text(digest, encoding="utf-8")
    HEALTH_FILE.write_text(str(int(time.time())), encoding="utf-8")
    _log(
        f"Synced {len(entries)}/{cfg['capacity']} entries to Cloudflare list {cfg['list_name']!r} (fill_cap={fill_cap}; {stats_str}, sha256={digest[:12]})."
    )


def main() -> int:
    signal.signal(signal.SIGTERM, _handle_stop)
    signal.signal(signal.SIGINT, _handle_stop)

    lapi_url = os.environ.get("CROWDSEC_LAPI_URL", "http://crowdsec:8080").strip()
    lapi_key = os.environ.get("CROWDSEC_LAPI_KEY", "").strip()
    cf_token = os.environ.get("CLOUDFLARE_API_TOKEN", "").strip()
    account_id = os.environ.get("CLOUDFLARE_ACCOUNT_ID", "").strip()
    list_name = os.environ.get("CLOUDFLARE_LIST_NAME", "crowdsec_blocklist").strip()
    dry_run = _env_bool("DRY_RUN", False)

    if not lapi_key:
        _log("Missing required CROWDSEC_LAPI_KEY.", "ERROR")
        return 1
    if not dry_run and (not cf_token or not account_id):
        _log("Missing required CLOUDFLARE_API_TOKEN or CLOUDFLARE_ACCOUNT_ID.", "ERROR")
        return 1

    allowlist_nets, allowlist_hosts = _parse_allowlist(os.environ.get("ALLOWLIST", ""))
    cfg: dict[str, Any] = {
        "lapi_url": lapi_url,
        "lapi_key": lapi_key,
        "cf_token": cf_token,
        "account_id": account_id,
        "list_name": list_name,
        "decision_type": os.environ.get("CROWDSEC_DECISION_TYPE", "ban").strip(),
        "priority_origins": _parse_csv(os.environ.get("PRIORITY_ORIGINS", "cscli,crowdsec")),
        "fill_origins": _parse_csv(os.environ.get("FILL_ORIGINS", "CAPI,lists,blocklist-import")),
        "capacity": _env_int("CF_LIST_CAPACITY", 10000, 100, 1000000),
        "fill_percent": _env_int("CF_LIST_FILL_PERCENT", 90, 0, 100),
        "ipv6_prefix": _env_int("NORMALIZE_IPV6_PREFIX", 64, 16, 64),
        "allowlist_nets": allowlist_nets,
        "allowlist_hosts": allowlist_hosts,
        "interval": _env_int("SYNC_INTERVAL_SECONDS", 300, 60, 86400),
        "timeout": _env_int("HTTP_TIMEOUT_SECONDS", 60, 10, 300),
        "dry_run": dry_run,
    }

    run_once = _env_bool("RUN_ONCE", False)
    _log(
        f"Starting Cloudflare IP List sync (list={list_name!r}, capacity={cfg['capacity']}, "
        f"fill_percent={cfg['fill_percent']}%, interval={cfg['interval']}s, "
        f"priority={cfg['priority_origins']}, fill={cfg['fill_origins']}, "
        f"allowlist_hosts={allowlist_hosts}, dry_run={dry_run})."
    )

    list_id_cache: list[str | None] = [None]
    allowlist_host_cache: dict[str, list[ipaddress.IPv4Network | ipaddress.IPv6Network]] = {}
    while not _STOP:
        try:
            sync_once(cfg, list_id_cache, allowlist_host_cache)
        except Exception as exc:
            # Invalidate list ID cache in case the list was recreated externally.
            list_id_cache[0] = None
            _log(f"Sync failed (fail-closed, existing list unchanged): {exc}", "ERROR")
            if run_once:
                return 1
        if run_once or _STOP:
            break
        sleep_until = time.monotonic() + cfg["interval"]
        while not _STOP and time.monotonic() < sleep_until:
            time.sleep(min(1.0, sleep_until - time.monotonic()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
