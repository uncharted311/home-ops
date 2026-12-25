#!/usr/bin/env python3
"""Selective GitOps stack dispatcher using local Git diffs and Komodo HTTP API."""

from __future__ import annotations

import hashlib
import json
import os
import re
import signal
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any

HEALTH_FILE = Path("/tmp/dispatcher-ok")
SCRIPT_PATH = Path(__file__).resolve()
NGINX_IMAGE_RE = re.compile(r"^\s*image:\s*.*nginx", re.IGNORECASE | re.MULTILINE)
CERTBOT_IMAGE_RE = re.compile(r"^\s*image:\s*.*certbot", re.IGNORECASE | re.MULTILINE)


@dataclass(frozen=True)
class StackTarget:
    """Metadata needed to map Git paths to a Komodo stack."""

    name: str
    run_directory: str
    rel_app_dir: str
    compose_file: str
    tags: frozenset[str]


class KomodoApiError(RuntimeError):
    """Raised when Komodo returns an HTTP or API-level failure."""


class KomodoClient:
    """Minimal Komodo Core v2 HTTP RPC client using Python stdlib over TLS."""

    def __init__(self, base_url: str, api_key: str, api_secret: str, timeout: float = 30.0) -> None:
        parsed = urllib.parse.urlparse(base_url)
        if parsed.scheme != "https" or not parsed.netloc:
            raise ValueError(f"KOMODO_URL must be a valid https:// URL, got: {base_url!r}")
        if not api_key or not api_secret:
            raise ValueError("KOMODO_API_KEY and KOMODO_API_SECRET are required")

        self.base_url = base_url.rstrip("/")
        self.api_key = api_key
        self.api_secret = api_secret
        self.timeout = timeout
        self.ssl_ctx = ssl.create_default_context()

    def _post(self, endpoint: str, payload: dict[str, Any]) -> Any:
        url = f"{self.base_url}{endpoint}"
        data = json.dumps(payload).encode("utf-8")
        req = urllib.request.Request(
            url,
            data=data,
            method="POST",
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json",
                "X-Api-Key": self.api_key,
                "X-Api-Secret": self.api_secret,
            },
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout, context=self.ssl_ctx) as resp:
                raw = resp.read().decode("utf-8")
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace").strip()
            raise KomodoApiError(f"POST {endpoint} failed with HTTP {exc.code}: {body[:300]}") from exc
        except (urllib.error.URLError, OSError, json.JSONDecodeError) as exc:
            raise KomodoApiError(f"POST {endpoint} failed: {exc}") from exc

    @staticmethod
    def extract_id(obj: Any) -> str:
        """Extract string ID from Komodo BSON ObjectId dicts or plain strings."""
        if isinstance(obj, str):
            return obj
        if isinstance(obj, dict):
            if "$oid" in obj and isinstance(obj["$oid"], str):
                return obj["$oid"]
            for key in ("_id", "id"):
                if key in obj:
                    extracted = KomodoClient.extract_id(obj[key])
                    if extracted:
                        return extracted
        return ""

    def list_tag_names_by_id(self) -> dict[str, str]:
        """Return mapping from tag ID (and name fallback) to human-readable tag name."""
        tags = self._post("/read/ListTags", {}) or []
        mapping: dict[str, str] = {}
        for tag in tags:
            if not isinstance(tag, dict):
                continue
            name = str(tag.get("name") or "").strip()
            tag_id = self.extract_id(tag)
            if tag_id and name:
                mapping[tag_id] = name
            if name:
                mapping[name] = name
        return mapping

    def list_full_stacks(self) -> list[dict[str, Any]]:
        """Fetch full stack configs via ListFullStacks, with ListStacks+GetStack fallback."""
        try:
            stacks = self._post("/read/ListFullStacks", {})
            if isinstance(stacks, list):
                return stacks
        except KomodoApiError:
            pass

        items = self._post("/read/ListStacks", {}) or []
        full: list[dict[str, Any]] = []
        for item in items:
            if not isinstance(item, dict) or item.get("template"):
                continue
            name = str(item.get("name") or "").strip()
            if not name:
                continue
            stack = self._post("/read/GetStack", {"stack": name})
            if isinstance(stack, dict):
                full.append(stack)
        return full

    def deploy_stack(self, stack_name: str, timeout_seconds: int) -> tuple[bool, str]:
        """Trigger DeployStack and wait until Komodo reports Complete."""
        update = self._post("/execute/DeployStack", {"stack": stack_name})
        if not isinstance(update, dict):
            return False, f"unexpected DeployStack response: {update!r}"

        update_id = self.extract_id(update)
        deadline = time.monotonic() + timeout_seconds
        while update.get("status") != "Complete":
            if time.monotonic() >= deadline:
                return False, f"timed out waiting for Update {update_id or '?'} to complete"
            if not update_id:
                return False, f"missing update ID in response: {update!r}"
            time.sleep(2.0)
            update = self._post("/read/GetUpdate", {"id": update_id})
            if not isinstance(update, dict):
                return False, f"unexpected GetUpdate response: {update!r}"

        if bool(update.get("success")):
            return True, f"update {update_id} succeeded"

        logs = update.get("logs") or []
        tail_msgs: list[str] = []
        for entry in logs[-3:]:
            if isinstance(entry, dict):
                msg = entry.get("stderr") or entry.get("stdout") or entry.get("stage") or ""
                if msg:
                    tail_msgs.append(str(msg).strip().splitlines()[-1])
        detail = "; ".join(tail_msgs) if tail_msgs else "unknown deploy failure"
        return False, f"update {update_id} failed: {detail[:300]}"


def normalize_rel_path(path_value: str) -> str:
    """Normalize a relative repository path into clean forward-slash form."""
    cleaned = path_value.strip().replace("\\", "/").lstrip("./")
    while "//" in cleaned:
        cleaned = cleaned.replace("//", "/")
    return cleaned.rstrip("/")


def build_stack_targets(
    raw_stacks: list[dict[str, Any]],
    tag_names_by_id: dict[str, str],
    first_stage_tag: str,
    main_stage_tag: str,
    self_stack: str,
) -> list[StackTarget]:
    """Filter Komodo stacks down to active GitOps stacks rooted under applications/."""
    allowed_tags = {first_stage_tag, main_stage_tag}
    targets: list[StackTarget] = []
    for stack in raw_stacks:
        if not isinstance(stack, dict) or stack.get("template"):
            continue
        name = str(stack.get("name") or "").strip()
        if not name or name == self_stack:
            continue

        resolved_tags = frozenset(
            tag_names_by_id.get(str(raw_tag), str(raw_tag))
            for raw_tag in (stack.get("tags") or [])
        )
        if not (resolved_tags & allowed_tags):
            continue

        config = stack.get("config") or {}
        run_dir = normalize_rel_path(str(config.get("run_directory") or ""))
        if not run_dir.startswith("applications/"):
            continue
        rel_app_dir = run_dir[len("applications/"):]
        if not rel_app_dir or ".." in Path(rel_app_dir).parts:
            continue

        file_paths = config.get("file_paths") or []
        compose_file = str(file_paths[0]).strip() if file_paths else "docker-compose.yml"
        targets.append(
            StackTarget(
                name=name,
                run_directory=run_dir,
                rel_app_dir=rel_app_dir,
                compose_file=compose_file or "docker-compose.yml",
                tags=resolved_tags,
            )
        )
    return targets


def _read_stack_compose(repo_apps_dir: Path, target: StackTarget) -> tuple[Path | None, str]:
    """Safely read a stack's compose file inside REPO_APPS_DIR."""
    base = repo_apps_dir.resolve()
    stack_dir = (base / target.rel_app_dir).resolve()
    if not stack_dir.is_relative_to(base):
        return None, ""
    compose_path = (stack_dir / target.compose_file).resolve()
    if not compose_path.is_relative_to(stack_dir) or not compose_path.is_file():
        return stack_dir, ""
    try:
        return stack_dir, compose_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return stack_dir, ""


def resolve_impacted_stages(
    changed_paths: list[str],
    targets: list[StackTarget],
    repo_apps_dir: Path,
    first_stage_tag: str,
    main_stage_tag: str,
) -> tuple[list[str], list[str]]:
    """Determine impacted Stage-1 and Stage-2 stack names from changed repository paths."""
    normalized = [normalize_rel_path(p) for p in changed_paths if normalize_rel_path(p)]
    default_nginx_conf_changed = any(
        p == "applications/_default/nginx/nginx.conf" for p in normalized
    )
    default_nginx_other_changed = any(
        p.startswith("applications/_default/nginx/") and p != "applications/_default/nginx/nginx.conf"
        for p in normalized
    )
    default_certbot_changed = any(
        p == "applications/_default/certbot" or p.startswith("applications/_default/certbot/")
        for p in normalized
    )

    impacted: list[StackTarget] = []
    for target in targets:
        prefix = f"{target.run_directory}/"
        direct_hit = any(p == target.run_directory or p.startswith(prefix) for p in normalized)

        default_hit = False
        if not direct_hit and (default_nginx_conf_changed or default_nginx_other_changed or default_certbot_changed):
            stack_dir, compose_text = _read_stack_compose(repo_apps_dir, target)
            if stack_dir is not None and compose_text:
                uses_nginx = bool(NGINX_IMAGE_RE.search(compose_text))
                uses_certbot = bool(CERTBOT_IMAGE_RE.search(compose_text))
                if uses_nginx and default_nginx_other_changed:
                    default_hit = True
                elif uses_nginx and default_nginx_conf_changed and not (stack_dir / "nginx" / "nginx.conf").is_file():
                    default_hit = True
                if uses_certbot and default_certbot_changed and not (stack_dir / "certbot" / "certbot-entrypoint.sh").is_file():
                    default_hit = True

        if direct_hit or default_hit:
            impacted.append(target)

    stage1 = sorted({t.name for t in impacted if first_stage_tag in t.tags})
    stage1_set = set(stage1)
    stage2 = sorted({t.name for t in impacted if main_stage_tag in t.tags and t.name not in stage1_set})
    return stage1, stage2


def atomic_write_text(path: Path, content: str, mode: int = 0o600) -> None:
    """Write text atomically via temp file + os.replace."""
    tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp_path.write_text(content, encoding="utf-8")
    os.chmod(tmp_path, mode)
    os.replace(tmp_path, path)


def parse_job_file(job_path: Path) -> tuple[str, str, list[str]]:
    """Parse BASE SHA, HEAD SHA, and changed paths from a queued job file."""
    base_sha = ""
    head_sha = ""
    changed: list[str] = []
    for raw_line in job_path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if line.startswith("# BASE="):
            base_sha = line[len("# BASE="):].strip()
        elif line.startswith("# HEAD="):
            head_sha = line[len("# HEAD="):].strip()
        elif not line.startswith("#"):
            changed.append(line)
    if not head_sha:
        raise ValueError(f"Job file {job_path.name} missing '# HEAD=' header")
    return base_sha, head_sha, changed


def load_done_stacks(done_path: Path) -> set[str]:
    """Read set of stack names already completed for a queued job."""
    if not done_path.is_file():
        return set()
    return {line.strip() for line in done_path.read_text(encoding="utf-8").splitlines() if line.strip()}


def save_done_stacks(done_path: Path, completed: set[str]) -> None:
    """Persist completed stack names atomically for partial-failure recovery."""
    payload = "".join(f"{name}\n" for name in sorted(completed))
    atomic_write_text(done_path, payload)


def file_sha256(path: Path) -> str:
    """Compute SHA256 digest of a local file."""
    return hashlib.sha256(path.read_bytes()).hexdigest()


def set_health(healthy: bool) -> None:
    """Toggle healthcheck marker file inside tmpfs."""
    if healthy:
        HEALTH_FILE.write_text("ok\n", encoding="utf-8")
    else:
        HEALTH_FILE.unlink(missing_ok=True)


def process_job(
    job_path: Path,
    client: KomodoClient,
    state_dir: Path,
    repo_apps_dir: Path,
    first_stage_tag: str,
    main_stage_tag: str,
    self_stack: str,
    timeout_seconds: int,
) -> bool:
    """Process one queued job cleanly. Returns True iff all impacted stacks succeeded."""
    base_sha, head_sha, changed_paths = parse_job_file(job_path)
    done_path = job_path.with_suffix(".done")
    completed = load_done_stacks(done_path)

    tag_names = client.list_tag_names_by_id()
    raw_stacks = client.list_full_stacks()
    targets = build_stack_targets(raw_stacks, tag_names, first_stage_tag, main_stage_tag, self_stack)
    stage1, stage2 = resolve_impacted_stages(
        changed_paths, targets, repo_apps_dir, first_stage_tag, main_stage_tag
    )

    if not stage1 and not stage2:
        print(f"[gitops] {job_path.name} ({base_sha[:8]}..{head_sha[:8]}): no GitOps stacks affected", flush=True)
        atomic_write_text(state_dir / "last_deployed_sha", f"{head_sha}\n")
        done_path.unlink(missing_ok=True)
        job_path.unlink(missing_ok=True)
        return True

    print(
        f"[gitops] {job_path.name} ({base_sha[:8]}..{head_sha[:8]}): stage1={stage1}, stage2={stage2}",
        flush=True,
    )

    for stage_label, stack_list in (("stage1", stage1), ("stage2", stage2)):
        for stack_name in stack_list:
            if stack_name in completed:
                print(f"[gitops] {stage_label}: skipping already completed stack '{stack_name}'", flush=True)
                continue
            print(f"[gitops] {stage_label}: deploying stack '{stack_name}'...", flush=True)
            ok, detail = client.deploy_stack(stack_name, timeout_seconds)
            if not ok:
                print(f"[gitops] ERROR {stage_label} stack '{stack_name}': {detail}", file=sys.stderr, flush=True)
                return False
            completed.add(stack_name)
            save_done_stacks(done_path, completed)
            print(f"[gitops] {stage_label}: deployed '{stack_name}' ({detail})", flush=True)

    atomic_write_text(state_dir / "last_deployed_sha", f"{head_sha}\n")
    done_path.unlink(missing_ok=True)
    job_path.unlink(missing_ok=True)
    print(f"[gitops] Completed {job_path.name}; last_deployed_sha={head_sha}", flush=True)
    return True


def main() -> int:
    """Run main polling loop over queued Git-diff jobs."""
    stop_event = threading.Event()

    def handle_signal(signum: int, _frame: Any) -> None:
        print(f"[gitops] Received signal {signum}, shutting down...", flush=True)
        stop_event.set()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    komodo_url = os.environ.get("KOMODO_URL", "https://komodo.srv.seifert.dev").strip()
    api_key = os.environ.get("KOMODO_API_KEY", "").strip()
    api_secret = os.environ.get("KOMODO_API_SECRET", "").strip()
    first_stage_tag = os.environ.get("DISPATCHER_FIRST_STAGE_TAG", "gitopsFirstStage").strip()
    main_stage_tag = os.environ.get("DISPATCHER_MAIN_STAGE_TAG", "gitops").strip()
    self_stack = os.environ.get("DISPATCHER_SELF_STACK", "gitops-dispatcher").strip()
    poll_seconds = max(1, int(os.environ.get("DISPATCHER_POLL_SECONDS", "2")))
    timeout_seconds = max(30, int(os.environ.get("DISPATCHER_UPDATE_TIMEOUT_SECONDS", "600")))
    retry_seconds = max(5, int(os.environ.get("DISPATCHER_RETRY_SECONDS", "30")))
    state_dir = Path(os.environ.get("STATE_DIR", "/state"))
    repo_apps_dir = Path(os.environ.get("REPO_APPS_DIR", "/repo/applications"))
    queue_dir = state_dir / "queue"
    queue_dir.mkdir(parents=True, exist_ok=True)

    try:
        client = KomodoClient(komodo_url, api_key, api_secret)
    except ValueError as exc:
        print(f"[gitops] Configuration error: {exc}", file=sys.stderr, flush=True)
        set_health(False)
        return 1

    try:
        tags = client.list_tag_names_by_id()
        print(f"[gitops] Connected to {komodo_url} (tags visible: {len(tags) // 2})", flush=True)
        set_health(True)
    except KomodoApiError as exc:
        print(f"[gitops] Startup API check failed: {exc}", file=sys.stderr, flush=True)
        set_health(False)

    startup_sha = file_sha256(SCRIPT_PATH)

    while not stop_event.is_set():
        jobs = sorted(queue_dir.glob("*.job"))
        if not jobs:
            set_health(True)
            if file_sha256(SCRIPT_PATH) != startup_sha:
                print("[gitops] Detected updated dispatch.py, reloading process...", flush=True)
                os.execv(sys.executable, [sys.executable, "-B", str(SCRIPT_PATH)])
            stop_event.wait(poll_seconds)
            continue

        job_path = jobs[0]
        try:
            ok = process_job(
                job_path=job_path,
                client=client,
                state_dir=state_dir,
                repo_apps_dir=repo_apps_dir,
                first_stage_tag=first_stage_tag,
                main_stage_tag=main_stage_tag,
                self_stack=self_stack,
                timeout_seconds=timeout_seconds,
            )
            set_health(ok)
            if not ok:
                stop_event.wait(retry_seconds)
        except (KomodoApiError, OSError, ValueError) as exc:
            print(f"[gitops] Job {job_path.name} failed: {exc}", file=sys.stderr, flush=True)
            set_health(False)
            stop_event.wait(retry_seconds)

        if file_sha256(SCRIPT_PATH) != startup_sha and not stop_event.is_set():
            print("[gitops] Detected updated dispatch.py, reloading process...", flush=True)
            os.execv(sys.executable, [sys.executable, "-B", str(SCRIPT_PATH)])

    return 0


if __name__ == "__main__":
    sys.exit(main())
