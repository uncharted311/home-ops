#!/usr/bin/env python3
"""Archiviert abgeschlossene VictoriaLogs-Partitionen (>48h) von Warm (SSD) auf Cold (NAS-NFS)."""

from __future__ import annotations

import json
import os
import re
import shutil
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timedelta, timezone
from pathlib import Path

WARM_URL = os.environ.get("VL_WARM_URL", "http://victorialogs-warm:9428").rstrip("/")
COLD_URL = os.environ.get("VL_COLD_URL", "http://victorialogs-cold:9428").rstrip("/")
WARM_DIR = Path(os.environ.get("VL_WARM_DIR", "/victoria-logs-warm"))
COLD_DIR = Path(os.environ.get("VL_COLD_DIR", "/victoria-logs-cold"))
WARM_CONTAINER_DATA_DIR = os.environ.get("VL_WARM_CONTAINER_DATA_DIR", "/victoria-logs-data").rstrip("/")
MIN_AGE_DAYS = int(os.environ.get("VL_ARCHIVE_MIN_AGE_DAYS", "3"))
INTERVAL_SECONDS = int(os.environ.get("VL_ARCHIVE_INTERVAL_SECONDS", "3600"))
HEALTH_FILE = Path("/tmp/.archiver-ok")
PARTITION_RE = re.compile(r"^\d{8}$")


def log(msg: str) -> None:
    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(f"{ts} [vl-archiver] {msg}", flush=True)


def api_post_json(base_url: str, path: str, params: dict[str, str] | None = None, timeout: int = 120) -> object:
    url = f"{base_url}{path}"
    if params:
        url = f"{url}?{urllib.parse.urlencode(params)}"
    req = urllib.request.Request(url, data=b"", method="POST")
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8").strip()
        if not raw:
            return None
        return json.loads(raw)


def is_cold_nfs_mounted() -> bool:
    try:
        root_dev = os.stat("/").st_dev
        cold_dev = os.stat(COLD_DIR).st_dev
        if cold_dev == root_dev:
            return False
    except OSError:
        return False

    cold_resolved = str(COLD_DIR.resolve())
    try:
        with open("/proc/mounts", "r", encoding="utf-8") as fh:
            for line in fh:
                parts = line.split()
                if len(parts) >= 3 and parts[1] == cold_resolved and parts[2].startswith("nfs"):
                    return True
    except OSError:
        return False
    return False


def list_partitions(base_url: str) -> list[str]:
    data = api_post_json(base_url, "/internal/partition/list", timeout=30)
    if not isinstance(data, list):
        raise ValueError(f"Unerwartete Antwort von {base_url}/internal/partition/list: {data!r}")
    return sorted(p for p in data if isinstance(p, str) and PARTITION_RE.match(p))


def migrate_partition(part: str, cold_parts: set[str]) -> bool:
    if part not in cold_parts:
        snapshots = api_post_json(
            WARM_URL,
            "/internal/partition/snapshot/create",
            {"partition_prefix": part},
            timeout=120,
        )
        if not isinstance(snapshots, list) or not snapshots:
            raise RuntimeError(f"Snapshot fuer Partition {part} fehlgeschlagen: {snapshots!r}")

        matching_snap = next(
            (s for s in snapshots if isinstance(s, str) and f"/partitions/{part}/snapshots/" in s),
            snapshots[0],
        )
        prefix = f"{WARM_CONTAINER_DATA_DIR}/"
        if not matching_snap.startswith(prefix):
            raise RuntimeError(f"Unerwarteter Snapshot-Pfad '{matching_snap}' (erwartet Prefix '{prefix}')")

        rel_snap = matching_snap[len(prefix):]
        src_snap = WARM_DIR / rel_snap
        cold_partitions_dir = COLD_DIR / "partitions"
        cold_partitions_dir.mkdir(parents=True, exist_ok=True)
        cold_tmp = cold_partitions_dir / f".{part}.tmp"
        cold_dest = cold_partitions_dir / part

        try:
            if not src_snap.is_dir():
                raise RuntimeError(f"Snapshot-Verzeichnis nicht gefunden: {src_snap}")
            shutil.rmtree(cold_tmp, ignore_errors=True)
            shutil.copytree(src_snap, cold_tmp, symlinks=False)
        finally:
            try:
                api_post_json(WARM_URL, "/internal/partition/snapshot/delete", {"path": matching_snap}, timeout=60)
            except Exception as exc:
                log(f"WARN: Snapshot-Cleanup fehlgeschlagen ({matching_snap}): {exc}")

        if cold_dest.exists():
            shutil.rmtree(cold_dest)
        cold_tmp.rename(cold_dest)

        api_post_json(COLD_URL, "/internal/partition/attach", {"name": part}, timeout=120)
        refreshed_cold = set(list_partitions(COLD_URL))
        if part not in refreshed_cold:
            raise RuntimeError(f"Partition {part} wurde auf Cold nach attach nicht gefunden")
        log(f"Archiviert nach Cold: {part}")

    # Partition sicher auf Warm aushaengen und lokalen SSD-Speicher freigeben
    api_post_json(WARM_URL, "/internal/partition/detach", {"name": part}, timeout=120)
    warm_part_dir = WARM_DIR / "partitions" / part
    if warm_part_dir.exists():
        shutil.rmtree(warm_part_dir)
    log(f"Warm-Partition bereinigt: {part}")
    return True


def run_once() -> None:
    if not is_cold_nfs_mounted():
        log(f"WARN: Cold-NFS-Mount unter {COLD_DIR} nicht aktiv - ueberspringe Archivierung (Fail-Closed).")
        HEALTH_FILE.write_text("waiting-nfs\n", encoding="utf-8")
        return

    warm_parts = list_partitions(WARM_URL)
    cold_parts = set(list_partitions(COLD_URL))
    cutoff_str = (datetime.now(timezone.utc).date() - timedelta(days=MIN_AGE_DAYS)).strftime("%Y%m%d")

    candidates = [p for p in warm_parts if p <= cutoff_str]
    if not candidates:
        log(f"Keine abgeschlossenen Warm-Partitionen <= {cutoff_str} (aktiv auf Warm: {len(warm_parts)})")
    else:
        log(f"Zu archivierende Partitionen <= {cutoff_str}: {', '.join(candidates)}")
        for part in candidates:
            migrate_partition(part, cold_parts)
            cold_parts.add(part)

    HEALTH_FILE.write_text(f"{datetime.now(timezone.utc).isoformat()}\n", encoding="utf-8")


def main() -> int:
    log(f"Gestartet (Warm={WARM_URL}, Cold={COLD_URL}, MinAgeDays={MIN_AGE_DAYS}, Interval={INTERVAL_SECONDS}s)")
    time.sleep(15)
    while True:
        try:
            run_once()
        except (urllib.error.URLError, TimeoutError, OSError, RuntimeError, ValueError) as exc:
            log(f"ERROR: Archivierungs-Lauf fehlgeschlagen: {exc}")
            try:
                HEALTH_FILE.unlink(missing_ok=True)
            except OSError:
                pass
        time.sleep(INTERVAL_SECONDS)


if __name__ == "__main__":
    sys.exit(main())
