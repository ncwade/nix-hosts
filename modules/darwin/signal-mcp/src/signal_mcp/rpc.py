"""JSON-RPC 2.0 client for signal-cli's local UNIX domain socket.

Privacy invariant: never log JSON-RPC payloads, message contents, or phone numbers.
"""

from __future__ import annotations

import json
import socket
import threading
from pathlib import Path
from typing import Any, Callable


class SignalRpcError(RuntimeError):
    """Error returned by signal-cli JSON-RPC or socket transport."""

    def __init__(self, message: str, code: int | None = None) -> None:
        super().__init__(message)
        self.code = code


def extract_account_ids(accounts_result: Any) -> list[dict[str, str | None]]:
    """Normalize signal-cli `listAccounts` results across versions."""
    out: list[dict[str, str | None]] = []
    if not isinstance(accounts_result, list):
        return out
    for item in accounts_result:
        if isinstance(item, str) and item.strip():
            out.append({"number": item.strip(), "uuid": None})
        elif isinstance(item, dict):
            num = item.get("number") or item.get("account") or item.get("username")
            uuid = item.get("uuid") or item.get("aci")
            if num or uuid:
                out.append(
                    {
                        "number": str(num).strip() if num else None,
                        "uuid": str(uuid).strip() if uuid else None,
                    }
                )
    return out


class SignalRpcClient:
    """Short-lived or persistent JSON-RPC 2.0 client over signal-cli UNIX socket."""

    def __init__(self, socket_path: str | Path, *, timeout: float = 30.0) -> None:
        self.socket_path = str(Path(socket_path).expanduser())
        self.timeout = timeout
        self._sock: socket.socket | None = None
        self._rfile: Any = None
        self._wlock = threading.Lock()
        self._next_id = 1

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self.socket_path)
        self._sock = sock
        self._rfile = sock.makefile("rb")

    def close(self) -> None:
        try:
            if self._rfile is not None:
                self._rfile.close()
        except OSError:
            pass
        try:
            if self._sock is not None:
                self._sock.close()
        except OSError:
            pass
        self._rfile = None
        self._sock = None

    def __enter__(self) -> "SignalRpcClient":
        self.connect()
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def _send_request(self, method: str, params: dict[str, Any] | None = None) -> int:
        if self._sock is None:
            raise SignalRpcError("Not connected to signal-cli socket.")
        with self._wlock:
            req_id = self._next_id
            self._next_id += 1
            payload: dict[str, Any] = {
                "jsonrpc": "2.0",
                "method": method,
                "id": req_id,
            }
            if params is not None:
                payload["params"] = params
            line = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
            self._sock.sendall(line)
            return req_id

    def call(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        on_notification: Callable[[dict[str, Any]], None] | None = None,
    ) -> Any:
        """Send a JSON-RPC request and wait for its matching response."""
        req_id = self._send_request(method, params)
        while True:
            msg = self.read_message()
            if msg is None:
                raise SignalRpcError("signal-cli socket closed before responding.")
            if "id" not in msg or msg.get("id") is None:
                if on_notification is not None:
                    on_notification(msg)
                continue
            if msg.get("id") != req_id:
                continue
            if "error" in msg and msg["error"] is not None:
                err = msg["error"]
                raise SignalRpcError(
                    str(err.get("message", "signal-cli JSON-RPC error")),
                    code=err.get("code"),
                )
            return msg.get("result")

    def read_message(self) -> dict[str, Any] | None:
        if self._rfile is None:
            return None
        raw = self._rfile.readline()
        if not raw:
            return None
        text = raw.decode("utf-8", errors="replace").strip()
        if not text:
            return {}
        return json.loads(text)

    def set_timeout(self, timeout: float | None) -> None:
        if self._sock is not None:
            self._sock.settimeout(timeout)


def rpc_call_once(
    socket_path: str | Path,
    method: str,
    params: dict[str, Any] | None = None,
    *,
    timeout: float = 30.0,
) -> Any:
    """Open a transient UNIX socket connection, perform one JSON-RPC call, and close."""
    with SignalRpcClient(socket_path, timeout=timeout) as client:
        return client.call(method, params)
