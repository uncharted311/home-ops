#!/usr/bin/env python3
"""Synchronize the rendered TrueNAS Custom App compose YAML via TrueNAS 25.10 JSON-RPC WebSocket API."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import signal
import socket
import ssl
import struct
import sys
import threading
import time
import urllib.parse
from pathlib import Path


class TrueNASWebSocketClient:
    """Minimal RFC-6455 JSON-RPC 2.0 WebSocket client using Python stdlib over TLS."""

    def __init__(self, uri: str, timeout: float = 30.0) -> None:
        parsed = urllib.parse.urlparse(uri)
        if parsed.scheme not in ("wss", "ws"):
            raise ValueError(f"Unsupported WebSocket scheme: {parsed.scheme}")
        self.host = parsed.hostname or ""
        self.port = parsed.port or (443 if parsed.scheme == "wss" else 80)
        self.path = parsed.path or "/api/current"
        if parsed.query:
            self.path = f"{self.path}?{parsed.query}"
        self.use_tls = parsed.scheme == "wss"
        self.timeout = timeout
        self._sock: socket.socket | None = None
        self._buf = bytearray()
        self._next_id = 1

    def __enter__(self) -> TrueNASWebSocketClient:
        raw = socket.create_connection((self.host, self.port), timeout=self.timeout)
        if self.use_tls:
            ctx = ssl.create_default_context()
            self._sock = ctx.wrap_socket(raw, server_hostname=self.host)
        else:
            self._sock = raw
        self._sock.settimeout(self.timeout)
        self._handshake()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        if self._sock is not None:
            try:
                self._send_frame(0x8, b"")
            except OSError:
                pass
            try:
                self._sock.close()
            finally:
                self._sock = None

    def _handshake(self) -> None:
        assert self._sock is not None
        ws_key = base64.b64encode(os.urandom(16)).decode("ascii")
        host_header = f"{self.host}:{self.port}" if self.port not in (80, 443) else self.host
        req = (
            f"GET {self.path} HTTP/1.1\r\n"
            f"Host: {host_header}\r\n"
            f"Upgrade: websocket\r\n"
            f"Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {ws_key}\r\n"
            f"Sec-WebSocket-Version: 13\r\n"
            f"\r\n"
        ).encode("ascii")
        self._sock.sendall(req)

        while b"\r\n\r\n" not in self._buf:
            chunk = self._sock.recv(4096)
            if not chunk:
                raise ConnectionError("WebSocket handshake closed before response headers")
            self._buf.extend(chunk)

        header_end = self._buf.index(b"\r\n\r\n") + 4
        raw_headers = bytes(self._buf[:header_end]).decode("iso-8859-1")
        del self._buf[:header_end]

        lines = raw_headers.split("\r\n")
        if "101" not in lines[0]:
            raise ConnectionError(f"WebSocket handshake failed: {lines[0]}")

        expected_accept = base64.b64encode(
            hashlib.sha1(f"{ws_key}258EAFA5-E914-47DA-95CA-C5AB0DC85B11".encode("ascii")).digest()
        ).decode("ascii")
        headers = {
            k.strip().lower(): v.strip()
            for line in lines[1:]
            if ":" in line
            for k, v in [line.split(":", 1)]
        }
        if headers.get("sec-websocket-accept") != expected_accept:
            raise ConnectionError("Invalid Sec-WebSocket-Accept during WebSocket handshake")

    def _recv_exact(self, n: int) -> bytes:
        assert self._sock is not None
        while len(self._buf) < n:
            chunk = self._sock.recv(65536)
            if not chunk:
                raise ConnectionError("WebSocket connection closed unexpectedly")
            self._buf.extend(chunk)
        data = bytes(self._buf[:n])
        del self._buf[:n]
        return data

    def _send_frame(self, opcode: int, payload: bytes) -> None:
        assert self._sock is not None
        mask = os.urandom(4)
        length = len(payload)
        header = bytearray([0x80 | (opcode & 0x0F)])
        if length < 126:
            header.append(0x80 | length)
        elif length < 65536:
            header.append(0x80 | 126)
            header.extend(struct.pack("!H", length))
        else:
            header.append(0x80 | 127)
            header.extend(struct.pack("!Q", length))
        header.extend(mask)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self._sock.sendall(bytes(header) + masked)

    def _recv_message(self) -> str:
        fragments: list[bytes] = []
        while True:
            b1, b2 = self._recv_exact(2)
            fin = (b1 & 0x80) != 0
            opcode = b1 & 0x0F
            masked = (b2 & 0x80) != 0
            length = b2 & 0x7F
            if length == 126:
                length = struct.unpack("!H", self._recv_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self._recv_exact(8))[0]
            mask_key = self._recv_exact(4) if masked else b""
            payload = self._recv_exact(length)
            if masked:
                payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(payload))

            if opcode == 0x8:  # Close
                raise ConnectionError("WebSocket closed by remote peer")
            if opcode == 0x9:  # Ping -> Pong
                self._send_frame(0xA, payload)
                continue
            if opcode == 0xA:  # Pong
                continue
            if opcode in (0x1, 0x2, 0x0):
                fragments.append(payload)
                if fin:
                    return b"".join(fragments).decode("utf-8")

    def call(self, method: str, *params):
        req_id = self._next_id
        self._next_id += 1
        frame = json.dumps(
            {"jsonrpc": "2.0", "id": req_id, "method": method, "params": list(params)}
        ).encode("utf-8")
        self._send_frame(0x1, frame)

        while True:
            msg = json.loads(self._recv_message())
            if msg.get("id") != req_id:
                continue
            if "error" in msg and msg["error"] is not None:
                raise RuntimeError(f"TrueNAS RPC '{method}' failed: {msg['error']}")
            return msg.get("result")


def render_compose(
    template_path: Path,
    ingest_user: str,
    ingest_password: str,
    vl_user: str,
    vl_password: str,
) -> str:
    content = template_path.read_text(encoding="utf-8")
    vm_user_escaped = ingest_user.replace("$", "$$")
    vm_password_b64 = base64.b64encode(ingest_password.encode("utf-8")).decode("ascii")
    vm_password_escaped = ingest_password.replace("$", "$$")
    vl_user_escaped = vl_user.replace("$", "$$")
    vl_password_b64 = base64.b64encode(vl_password.encode("utf-8")).decode("ascii")
    rendered = (
        content.replace("<VM_INGEST_USER>", vm_user_escaped)
        .replace("<VM_INGEST_PASSWORD_B64>", vm_password_b64)
        .replace("<VM_INGEST_PASSWORD>", vm_password_escaped)
        .replace("<VL_INGEST_USER>", vl_user_escaped)
        .replace("<VL_INGEST_PASSWORD_B64>", vl_password_b64)
    )
    for token in (
        "<VM_INGEST_USER>",
        "<VM_INGEST_PASSWORD_B64>",
        "<VM_INGEST_PASSWORD>",
        "<VL_INGEST_USER>",
        "<VL_INGEST_PASSWORD_B64>",
    ):
        if token in rendered:
            raise ValueError(f"Unreplaced placeholder {token} left in rendered compose YAML")
    return rendered


def wait_for_job(client: TrueNASWebSocketClient, job_id: int, timeout_s: int = 300) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        jobs = client.call("core.get_jobs", [["id", "=", job_id]])
        if not jobs:
            time.sleep(2)
            continue
        job = jobs[0]
        state = job.get("state")
        if state == "SUCCESS":
            return
        if state in ("FAILED", "ABORTED"):
            raise RuntimeError(f"TrueNAS job {job_id} {state}: {job.get('error')}")
        time.sleep(2)
    raise TimeoutError(f"Timed out waiting for TrueNAS job {job_id}")


def sync_once() -> None:
    truenas_url = os.environ.get("TRUENAS_URL", "wss://nas.srv.seifert.dev/api/current").strip()
    app_name = os.environ.get("TRUENAS_APP_NAME", "monitoring").strip()
    api_key = os.environ.get("TRUENAS_API_KEY", "").strip()
    ingest_user = os.environ.get("VM_INGEST_USER", "").strip()
    ingest_password = os.environ.get("VM_INGEST_PASSWORD", "").strip()
    vl_user = os.environ.get("VL_INGEST_USER", "").strip()
    vl_password = os.environ.get("VL_INGEST_PASSWORD", "").strip()
    template_path = Path(os.environ.get("COMPOSE_TEMPLATE_PATH", "/config/docker-compose.yml"))
    state_dir = Path(os.environ.get("STATE_DIR", "/state"))
    ready_file = Path("/tmp/sync-ok")

    missing = [
        name
        for name, val in (
            ("TRUENAS_API_KEY", api_key),
            ("VM_INGEST_USER", ingest_user),
            ("VM_INGEST_PASSWORD", ingest_password),
            ("VL_INGEST_USER", vl_user),
            ("VL_INGEST_PASSWORD", vl_password),
        )
        if not val
    ]
    if missing:
        raise RuntimeError(f"Missing required environment variables: {', '.join(missing)}")

    rendered_yaml = render_compose(template_path, ingest_user, ingest_password, vl_user, vl_password)
    target_hash = hashlib.sha256(rendered_yaml.encode("utf-8")).hexdigest()
    state_file = state_dir / f"{app_name}.sha256"
    last_hash = state_file.read_text(encoding="utf-8").strip() if state_file.exists() else ""

    if last_hash == target_hash:
        print(f"[truenas-sync] '{app_name}' unveraendert (sha256={target_hash[:12]}), kein Rollout noetig.", flush=True)
        ready_file.write_text(target_hash, encoding="utf-8")
        return

    with TrueNASWebSocketClient(truenas_url) as client:
        if not client.call("auth.login_with_api_key", api_key):
            raise RuntimeError("TrueNAS authentication failed (auth.login_with_api_key returned false)")

        existing = client.call("app.query", [["name", "=", app_name]])
        if existing:
            print(f"[truenas-sync] Aktualisiere bestehende TrueNAS Custom App '{app_name}' via app.update...", flush=True)
            result = client.call("app.update", app_name, {"custom_compose_config_string": rendered_yaml})
        else:
            print(f"[truenas-sync] Erstelle TrueNAS Custom App '{app_name}' via app.create...", flush=True)
            result = client.call(
                "app.create",
                {
                    "app_name": app_name,
                    "custom_app": True,
                    "custom_compose_config_string": rendered_yaml,
                },
            )

        if isinstance(result, int):
            wait_for_job(client, result)

    state_dir.mkdir(parents=True, exist_ok=True)
    state_file.write_text(target_hash, encoding="utf-8")
    ready_file.write_text(target_hash, encoding="utf-8")
    print(f"[truenas-sync] '{app_name}' erfolgreich synchronisiert (sha256={target_hash[:12]}).", flush=True)


def main() -> int:
    stop_event = threading.Event()

    def handle_signal(_signum, _frame) -> None:
        stop_event.set()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    retry_seconds = int(os.environ.get("SYNC_RETRY_SECONDS", "60"))
    while not stop_event.is_set():
        try:
            sync_once()
            break
        except Exception as exc:  # noqa: BLE001
            Path("/tmp/sync-ok").unlink(missing_ok=True)
            print(f"[truenas-sync] ERROR: {exc} (Retry in {retry_seconds}s)", file=sys.stderr, flush=True)
            stop_event.wait(retry_seconds)

    if not stop_event.is_set():
        print("[truenas-sync] Sync abgeschlossen; warte auf Stop-Signal oder naechstes Redeploy.", flush=True)
        stop_event.wait()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
