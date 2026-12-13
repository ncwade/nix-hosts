#!/usr/bin/env python3
"""Unit and end-to-end tests for sungrave's signal-mcp store, ingestor, backfill, and MCP server.

Run with the Nix-built signal-mcp python environment (and optional MCP_PROXY_BIN for HTTP tests):
  PYTHONPATH=modules/darwin/signal-mcp/src pytest tests/signal-mcp.py
"""

from __future__ import annotations

import base64
import json
import logging
import os
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from pathlib import Path
from typing import Any

import pytest
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC
from sqlcipher3 import dbapi2 as sqlcipher

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "modules/darwin/signal-mcp/src"))

from signal_mcp.backfill import (  # noqa: E402
    SAFE_STORAGE_ITERATIONS,
    SAFE_STORAGE_IV,
    SAFE_STORAGE_KEY_LEN,
    SAFE_STORAGE_SALT,
    BackfillError,
    run_backfill,
    unwrap_safestorage_encrypted_key,
)
from signal_mcp.ingest import ingest_envelope, sync_contacts_and_groups  # noqa: E402
from signal_mcp.rpc import SignalRpcClient  # noqa: E402
from signal_mcp.server import SignalMcpServer  # noqa: E402
from signal_mcp.store import SignalStore, normalize_group_id  # noqa: E402

ALICE_UUID = "11111111-1111-4111-8111-111111111111"
ALICE_PHONE = "+15551112222"
BOB_UUID = "22222222-2222-4222-8222-222222222222"
BOB_PHONE = "+15553334444"
SELF_UUID = "99999999-9999-4999-8999-999999999999"
SELF_PHONE = "+15559990000"
GROUP_RAW_BYTES = bytes(range(32))
GROUP_B64 = base64.b64encode(GROUP_RAW_BYTES).decode("ascii")
GROUP_HEX = GROUP_RAW_BYTES.hex()


def _wrap_safestorage_v10(plaintext: bytes, keychain_secret: str) -> str:
    """Create a realistic Chromium macOS safeStorage v10 hex blob for tests."""
    kdf = PBKDF2HMAC(
        algorithm=hashes.SHA1(),
        length=SAFE_STORAGE_KEY_LEN,
        salt=SAFE_STORAGE_SALT,
        iterations=SAFE_STORAGE_ITERATIONS,
    )
    aes_key = kdf.derive(keychain_secret.encode("utf-8"))
    pad_len = 16 - (len(plaintext) % 16)
    padded = plaintext + bytes([pad_len]) * pad_len
    cipher = Cipher(algorithms.AES(aes_key), modes.CBC(SAFE_STORAGE_IV))
    enc = cipher.encryptor()
    ct = enc.update(padded) + enc.finalize()
    return (b"v10" + ct).hex()


class MockSignalCliDaemon:
    """Minimal UNIX-socket JSON-RPC 2.0 server mimicking signal-cli daemon."""

    def __init__(self, sock_path: Path) -> None:
        self.sock_path = sock_path
        self.calls: list[dict[str, Any]] = []
        self.server_sock: socket.socket | None = None
        self._stop = threading.Event()
        self._thread: threading.Thread | None = None
        self._clients: list[socket.socket] = []

    def start(self) -> None:
        if self.sock_path.exists():
            self.sock_path.unlink()
        self.server_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.server_sock.bind(str(self.sock_path))
        self.server_sock.listen(5)
        self.server_sock.settimeout(0.2)
        self._thread = threading.Thread(target=self._serve, daemon=True)
        self._thread.start()

    def _serve(self) -> None:
        assert self.server_sock is not None
        while not self._stop.is_set():
            try:
                conn, _ = self.server_sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            self._clients.append(conn)
            threading.Thread(target=self._handle_client, args=(conn,), daemon=True).start()

    def _handle_client(self, conn: socket.socket) -> None:
        rfile = conn.makefile("rb")
        try:
            for raw in rfile:
                line = raw.decode("utf-8").strip()
                if not line:
                    continue
                req = json.loads(line)
                self.calls.append(req)
                method = req.get("method")
                req_id = req.get("id")
                result: Any
                if method == "version":
                    result = {"version": "0.14.10-mock"}
                elif method == "listAccounts":
                    result = [{"number": SELF_PHONE, "uuid": SELF_UUID}]
                elif method == "subscribeReceive":
                    result = 1
                elif method == "listContacts":
                    result = [
                        {
                            "uuid": ALICE_UUID,
                            "number": ALICE_PHONE,
                            "name": "Alice Example",
                            "profile": {"givenName": "Alice", "familyName": "Example"},
                            "isBlocked": False,
                        },
                        {
                            "uuid": BOB_UUID,
                            "number": BOB_PHONE,
                            "profileName": "Bob Builder",
                            "isBlocked": False,
                        },
                    ]
                elif method == "listGroups":
                    result = [
                        {
                            "id": GROUP_B64,
                            "name": "Weekend Plans",
                            "description": "Trip coordination",
                            "isMember": True,
                            "isBlocked": False,
                            "members": [
                                {"uuid": ALICE_UUID, "number": ALICE_PHONE},
                                {"uuid": BOB_UUID, "number": BOB_PHONE},
                            ],
                        }
                    ]
                elif method == "send":
                    result = {"timestamp": 1765000099000}
                else:
                    resp = {
                        "jsonrpc": "2.0",
                        "id": req_id,
                        "error": {"code": -32601, "message": f"Unknown method {method}"},
                    }
                    conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
                    continue
                resp = {"jsonrpc": "2.0", "id": req_id, "result": result}
                conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        except OSError:
            pass
        finally:
            try:
                rfile.close()
                conn.close()
            except OSError:
                pass

    def stop(self) -> None:
        self._stop.set()
        if self.server_sock:
            try:
                self.server_sock.close()
            except OSError:
                pass
        for c in self._clients:
            try:
                c.close()
            except OSError:
                pass
        if self._thread:
            self._thread.join(timeout=2.0)


def _create_mock_signal_desktop_dir(
    base_dir: Path,
    *,
    keychain_secret: str,
    sqlcipher_hex_key: str,
) -> None:
    base_dir.mkdir(parents=True, exist_ok=True)
    sql_dir = base_dir / "sql"
    sql_dir.mkdir(parents=True, exist_ok=True)

    enc_hex = _wrap_safestorage_v10(sqlcipher_hex_key.encode("ascii"), keychain_secret)
    (base_dir / "config.json").write_text(
        json.dumps({"encryptedKey": enc_hex}),
        encoding="utf-8",
    )

    db_path = sql_dir / "db.sqlite"
    conn = sqlcipher.connect(str(db_path))
    conn.execute(f"PRAGMA key = \"x'{sqlcipher_hex_key}'\"")
    conn.execute("PRAGMA cipher_compatibility = 4")
    conn.executescript(
        """
        CREATE TABLE items (id TEXT PRIMARY KEY, json TEXT);
        CREATE TABLE conversations (
            id TEXT PRIMARY KEY,
            json TEXT,
            active_at INTEGER,
            type TEXT,
            members TEXT,
            name TEXT,
            profileName TEXT,
            profileFamilyName TEXT,
            profileFullName TEXT,
            e164 TEXT,
            serviceId TEXT,
            groupId TEXT
        );
        CREATE TABLE messages (
            id TEXT PRIMARY KEY,
            json TEXT,
            conversationId TEXT,
            sent_at INTEGER,
            received_at INTEGER,
            type TEXT,
            source TEXT,
            sourceServiceId TEXT,
            body TEXT,
            hasAttachments INTEGER
        );
        """
    )

    conn.execute(
        "INSERT INTO items VALUES (?, ?)",
        ("uuid_id", json.dumps({"id": "uuid_id", "value": f"{SELF_UUID}.2"})),
    )
    conn.execute(
        "INSERT INTO items VALUES (?, ?)",
        ("number_id", json.dumps({"id": "number_id", "value": f"{SELF_PHONE}.2"})),
    )

    # Desktop conversations (groupId intentionally stored as 64-char hex to test normalization!)
    conn.execute(
        """
        INSERT INTO conversations VALUES (
            'desk-alice', ?, 1765000002000, 'private', NULL,
            'Alice Example', 'Alice', 'Example', 'Alice Example', ?, ?, NULL
        )
        """,
        (json.dumps({"id": "desk-alice", "type": "private", "e164": ALICE_PHONE, "serviceId": ALICE_UUID}), ALICE_PHONE, ALICE_UUID),
    )
    conn.execute(
        """
        INSERT INTO conversations VALUES (
            'desk-bob', ?, 1765000001500, 'private', NULL,
            NULL, 'Bob', 'Builder', 'Bob Builder', ?, ?, NULL
        )
        """,
        (json.dumps({"id": "desk-bob", "type": "private"}), BOB_PHONE, BOB_UUID),
    )
    conn.execute(
        """
        INSERT INTO conversations VALUES (
            'desk-group', ?, 1765000003000, 'group', ?,
            'Weekend Plans', NULL, NULL, NULL, NULL, NULL, ?
        )
        """,
        (
            json.dumps({"id": "desk-group", "type": "group", "description": "Trip coordination", "left": False}),
            json.dumps(["desk-alice", "desk-bob"]),
            GROUP_HEX,
        ),
    )

    # Historical messages + one exact duplicate of a live message + one system message to skip
    rows = [
        (
            "m-old-1",
            json.dumps({"attachments": [{"contentType": "image/jpeg", "fileName": "menu.jpg", "size": 42000}]}),
            "desk-alice",
            1764000000000,
            1764000000100,
            "incoming",
            ALICE_PHONE,
            ALICE_UUID,
            "Hey, want to grab coffee next Tuesday?",
            1,
        ),
        (
            "m-old-2",
            json.dumps({"quote": {"id": 1764000000000, "authorAci": ALICE_UUID, "text": "Hey, want to grab coffee next Tuesday?"}}),
            "desk-alice",
            1764000060000,
            1764000060050,
            "outgoing",
            None,
            None,
            "Tuesday at 10am works great!",
            0,
        ),
        # Overlapping message that will ALSO be ingested live -> MUST deduplicate to 1 row!
        (
            "m-overlap-in",
            json.dumps({}),
            "desk-alice",
            1765000001000,
            1765000001200,
            "incoming",
            ALICE_PHONE,
            ALICE_UUID,
            "Confirming dinner at 7pm tonight.",
            0,
        ),
        # Overlapping outgoing message -> MUST deduplicate to 1 row!
        (
            "m-overlap-out",
            json.dumps({}),
            "desk-alice",
            1765000002000,
            1765000002100,
            "outgoing",
            None,
            None,
            "See you at 7pm!",
            0,
        ),
        # Group history message
        (
            "m-group-1",
            json.dumps({"reactions": [{"emoji": "👍", "fromId": ALICE_UUID, "timestamp": 1765000003500}]}),
            "desk-group",
            1765000003000,
            1765000003100,
            "incoming",
            BOB_PHONE,
            BOB_UUID,
            "Bringing the camping stove for Saturday.",
            0,
        ),
        # Non-chat system event (should be skipped)
        (
            "m-sys-1",
            json.dumps({"type": "keychange"}),
            "desk-alice",
            1764000005000,
            1764000005000,
            "keychange",
            ALICE_PHONE,
            ALICE_UUID,
            None,
            0,
        ),
    ]
    conn.executemany(
        "INSERT INTO messages VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        rows,
    )
    conn.commit()
    conn.close()


def test_group_id_normalization() -> None:
    assert normalize_group_id(GROUP_RAW_BYTES) == GROUP_B64
    assert normalize_group_id(GROUP_HEX) == GROUP_B64
    assert normalize_group_id(GROUP_B64) == GROUP_B64
    assert normalize_group_id(GROUP_RAW_BYTES.decode("latin1")) == GROUP_B64


def test_safestorage_v10_unwrap() -> None:
    key_hex = "a1b2c3d4" * 8
    secret = "bW9jay1rZXljaGFpbi1zZWNyZXQ="

    # 64-char ASCII hex plaintext (Signal Desktop standard)
    blob_ascii = _wrap_safestorage_v10(key_hex.encode("ascii"), secret)
    assert unwrap_safestorage_encrypted_key(blob_ascii, secret) == key_hex

    # 32-byte raw plaintext fallback
    blob_raw = _wrap_safestorage_v10(bytes.fromhex(key_hex), secret)
    assert unwrap_safestorage_encrypted_key(blob_raw, secret) == key_hex

    # Wrong secret must fail loudly
    with pytest.raises(BackfillError):
        unwrap_safestorage_encrypted_key(blob_ascii, "wrong-secret")


@pytest.fixture
def short_sock_path() -> Path:
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="sig-") as sock_dir:
        yield Path(sock_dir) / "s.sock"


def test_store_ingest_backfill_dedup_and_search(
    tmp_path: Path, short_sock_path: Path, caplog: pytest.LogCaptureFixture
) -> None:
    db_path = tmp_path / "state" / "messages.db"
    sock_path = short_sock_path
    desktop_dir = tmp_path / "SignalDesktop"
    secret = "dGVzdC1rZXljaGFpbi1wYXNzd29yZA=="
    sqlcipher_key = "0123456789abcdef" * 4

    _create_mock_signal_desktop_dir(
        desktop_dir,
        keychain_secret=secret,
        sqlcipher_hex_key=sqlcipher_key,
    )

    daemon = MockSignalCliDaemon(sock_path)
    daemon.start()
    try:
        caplog.set_level(logging.DEBUG)
        with SignalStore(db_path) as store:
            # Verify strict file permissions
            assert stat.S_IMODE(db_path.parent.stat().st_mode) == 0o700
            assert stat.S_IMODE(db_path.stat().st_mode) == 0o600

            # First simulate a phone-only DM message arriving BEFORE contacts sync
            store.upsert_dm_conversation(peer_number=ALICE_PHONE, source="live")
            store.upsert_message(
                conversation_id=f"dm:{ALICE_PHONE}",
                timestamp_ms=1765000000500,
                direction="incoming",
                sender_number=ALICE_PHONE,
                body="Early phone-only message",
                source="live",
            )

            # Sync contacts & groups from mock signal-cli -> should merge dm:+15551112222 into dm:<ALICE_UUID>
            with SignalRpcClient(sock_path) as client:
                c_cnt, g_cnt = sync_contacts_and_groups(client, store, SELF_PHONE)
            assert c_cnt == 2
            assert g_cnt == 1

            # Ingest live incoming + synced outgoing + edit + reaction + remote delete
            assert ingest_envelope(
                store,
                {
                    "account": SELF_PHONE,
                    "envelope": {
                        "sourceUuid": ALICE_UUID,
                        "sourceNumber": ALICE_PHONE,
                        "sourceName": "Alice Example",
                        "timestamp": 1765000001000,
                        "dataMessage": {
                            "timestamp": 1765000001000,
                            "message": "Confirming dinner at 7pm tonight.",
                        },
                    },
                },
            )
            assert ingest_envelope(
                store,
                {
                    "account": SELF_PHONE,
                    "envelope": {
                        "sourceUuid": SELF_UUID,
                        "sourceNumber": SELF_PHONE,
                        "timestamp": 1765000002000,
                        "syncMessage": {
                            "sentMessage": {
                                "destinationUuid": ALICE_UUID,
                                "destinationNumber": ALICE_PHONE,
                                "timestamp": 1765000002000,
                                "message": "See you at 7pm!",
                            }
                        },
                    },
                },
            )
            # Ingest a live message that gets edited and another that gets remotely deleted
            assert ingest_envelope(
                store,
                {
                    "account": SELF_PHONE,
                    "envelope": {
                        "sourceUuid": BOB_UUID,
                        "sourceNumber": BOB_PHONE,
                        "timestamp": 1765000004000,
                        "dataMessage": {
                            "timestamp": 1765000004000,
                            "message": "Original typo text",
                            "groupInfo": {"groupId": GROUP_B64, "groupName": "Weekend Plans"},
                        },
                    },
                },
            )
            assert ingest_envelope(
                store,
                {
                    "account": SELF_PHONE,
                    "envelope": {
                        "sourceUuid": BOB_UUID,
                        "timestamp": 1765000004500,
                        "editMessage": {
                            "targetSentTimestamp": 1765000004000,
                            "dataMessage": {
                                "timestamp": 1765000004500,
                                "message": "Edited final text about campfire",
                                "groupInfo": {"groupId": GROUP_B64},
                            },
                        },
                    },
                },
            )
            assert ingest_envelope(
                store,
                {
                    "account": SELF_PHONE,
                    "envelope": {
                        "sourceUuid": ALICE_UUID,
                        "timestamp": 1765000005000,
                        "dataMessage": {
                            "timestamp": 1765000005000,
                            "message": "secret-deleted-phrase",
                        },
                    },
                },
            )
            assert ingest_envelope(
                store,
                {
                    "account": SELF_PHONE,
                    "envelope": {
                        "sourceUuid": ALICE_UUID,
                        "timestamp": 1765000005500,
                        "dataMessage": {
                            "timestamp": 1765000005500,
                            "remoteDelete": {"timestamp": 1765000005000},
                        },
                    },
                },
            )

        # Dry run must not alter counts
        dry_stats = run_backfill(
            signal_dir=desktop_dir,
            db_path=db_path,
            dry_run=True,
            keychain_secret=secret,
        )
        assert dry_stats["dry_run"] is True
        assert dry_stats["messages_skipped"] == 1

        # First real backfill: 3 new messages (m-old-1, m-old-2, m-group-1), 2 deduplicated overlaps, 1 skipped
        bf1 = run_backfill(
            signal_dir=desktop_dir,
            db_path=db_path,
            keychain_secret=secret,
        )
        assert bf1["messages_inserted"] == 3
        assert bf1["messages_deduplicated"] == 2
        assert bf1["messages_skipped"] == 1

        # Second backfill run MUST be 100% idempotent (0 inserted, 5 deduplicated)
        bf2 = run_backfill(
            signal_dir=desktop_dir,
            db_path=db_path,
            keychain_secret=secret,
        )
        assert bf2["messages_inserted"] == 0
        assert bf2["messages_deduplicated"] == 5
        assert bf2["messages_skipped"] == 1

        # Verify query behavior on merged store
        with SignalStore(db_path) as store:
            convs = store.list_conversations()
            conv_ids = [c["conversation_id"] for c in convs]
            assert f"dm:{ALICE_UUID}" in conv_ids
            assert f"dm:{ALICE_PHONE}" not in conv_ids  # merged cleanly!
            assert f"group:{GROUP_B64}" in conv_ids

            # Read Alice's conversation (should contain merged phone-only + backfill + live, no duplicates)
            alice_msgs = store.read_messages(conversation_id=ALICE_PHONE, order="asc")
            bodies = [m["body"] for m in alice_msgs["messages"]]
            assert bodies == [
                "Hey, want to grab coffee next Tuesday?",
                "Tuesday at 10am works great!",
                "Early phone-only message",
                "Confirming dinner at 7pm tonight.",
                "See you at 7pm!",
            ]
            # Overlap messages should record source == 'both'
            assert alice_msgs["messages"][3]["source"] == "both"
            assert alice_msgs["messages"][4]["source"] == "both"

            # Time filter check
            recent = store.read_messages(
                conversation_id=f"dm:{ALICE_UUID}",
                since_ms=1765000001000,
                until_ms=1765000002000,
            )
            assert len(recent["messages"]) == 2

            # FTS5 search: edited message found by new text, NOT old text; deleted message NOT found
            assert len(store.search_messages(query="campfire")) == 1
            assert len(store.search_messages(query="Original typo")) == 0
            assert len(store.search_messages(query="secret-deleted-phrase")) == 0
            assert len(store.search_messages(query="coffee Tuesday")) == 1

            # Contacts & groups
            contacts = store.list_contacts(query="Alice")
            assert len(contacts) == 1
            assert contacts[0]["uuid"] == ALICE_UUID
            groups = store.list_groups(query="Weekend")
            assert len(groups) == 1
            assert groups[0]["group_id"] == GROUP_B64
            member_names = {m["display_name"] for m in groups[0]["members"]}
            assert "Alice Example" in member_names

        # Privacy check: zero message text ever hit Python logs
        log_dump = "\n".join(rec.getMessage() for rec in caplog.records)
        for sensitive in (
            "Confirming dinner",
            "campfire",
            "secret-deleted-phrase",
            "coffee next Tuesday",
            ALICE_PHONE,
        ):
            assert sensitive not in log_dump
    finally:
        daemon.stop()


def _http_mcp_rpc(
    endpoint: str,
    method: str,
    params: dict[str, Any] | None = None,
    req_id: int | None = None,
    session_id: str | None = None,
) -> tuple[dict[str, Any] | None, str | None]:
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
    }
    if session_id:
        headers["mcp-session-id"] = session_id
    body: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
    if params is not None:
        body["params"] = params
    if req_id is not None:
        body["id"] = req_id

    req = urllib.request.Request(
        endpoint,
        data=json.dumps(body).encode("utf-8"),
        headers=headers,
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        new_sid = resp.headers.get("mcp-session-id") or session_id
        raw = resp.read().decode("utf-8").strip()
        return (json.loads(raw) if raw else None), new_sid


def _wait_for_http_ready(port: int, proc: subprocess.Popen[bytes]) -> None:
    for _ in range(80):
        if proc.poll() is not None:
            raise RuntimeError(f"mcp-proxy exited early with {proc.returncode}")
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{port}/status", timeout=1) as resp:
                if resp.status == 200:
                    return
        except Exception:
            time.sleep(0.15)
    raise RuntimeError(f"mcp-proxy did not become ready on port {port}")


def _free_loopback_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def test_mcp_server_send_disabled_and_enabled_over_mcp_proxy(
    tmp_path: Path, short_sock_path: Path
) -> None:
    mcp_proxy = os.environ.get("MCP_PROXY_BIN")
    if not mcp_proxy or not Path(mcp_proxy).exists():
        pytest.skip("Set MCP_PROXY_BIN to run end-to-end mcp-proxy Streamable HTTP tests.")

    db_path = tmp_path / "messages.db"
    sock_path = short_sock_path

    with SignalStore(db_path) as store:
        store.set_self_identity(uuid=SELF_UUID, number=SELF_PHONE)
        store.upsert_contact(uuid=ALICE_UUID, number=ALICE_PHONE, name="Alice Example")
        store.upsert_dm_conversation(peer_uuid=ALICE_UUID, peer_number=ALICE_PHONE, title="Alice Example")
        store.upsert_message(
            conversation_id=f"dm:{ALICE_UUID}",
            timestamp_ms=1765000010000,
            direction="incoming",
            sender_uuid=ALICE_UUID,
            body="Follow up on the architecture doc!",
            source="live",
        )

    daemon = MockSignalCliDaemon(sock_path)
    daemon.start()
    try:
        # 1. Default mode: SIGNAL_MCP_ENABLE_SEND=0 -> send_message hidden AND blocked
        port_ro = _free_loopback_port()
        env_ro = {
            **os.environ,
            "PYTHONPATH": str(REPO_ROOT / "modules/darwin/signal-mcp/src"),
            "SIGNAL_MCP_DB_PATH": str(db_path),
            "SIGNAL_MCP_SOCKET_PATH": str(sock_path),
            "SIGNAL_MCP_ENABLE_SEND": "0",
        }
        proc_ro = subprocess.Popen(
            [
                mcp_proxy,
                "--host",
                "127.0.0.1",
                "--port",
                str(port_ro),
                "--log-level",
                "WARNING",
                "--pass-environment",
                "--",
                sys.executable,
                "-m",
                "signal_mcp.server",
            ],
            env=env_ro,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            _wait_for_http_ready(port_ro, proc_ro)
            endpoint = f"http://127.0.0.1:{port_ro}/mcp"
            init_res, sid = _http_mcp_rpc(
                endpoint,
                "initialize",
                {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {},
                    "clientInfo": {"name": "signal-test", "version": "1.0"},
                },
                req_id=1,
            )
            assert init_res is not None
            assert init_res["result"]["serverInfo"]["name"] == "signal-mcp"
            assert sid is not None
            _http_mcp_rpc(endpoint, "notifications/initialized", {}, session_id=sid)

            list_res, sid = _http_mcp_rpc(endpoint, "tools/list", {}, req_id=2, session_id=sid)
            assert list_res is not None
            tool_names = [t["name"] for t in list_res["result"]["tools"]]
            assert tool_names == [
                "list_conversations",
                "read_messages",
                "search_messages",
                "list_contacts",
                "list_groups",
                "get_status",
            ]
            assert "send_message" not in tool_names

            # Direct send_message call MUST be blocked without touching signal-cli
            send_calls_before = [c for c in daemon.calls if c.get("method") == "send"]
            blocked, sid = _http_mcp_rpc(
                endpoint,
                "tools/call",
                {
                    "name": "send_message",
                    "arguments": {"recipient": ALICE_PHONE, "message": "should never send"},
                },
                req_id=3,
                session_id=sid,
            )
            assert blocked is not None
            assert blocked["result"]["isError"] is True
            err_payload = json.loads(blocked["result"]["content"][0]["text"])
            assert err_payload["error"].startswith("Blocked by policy:")
            assert [c for c in daemon.calls if c.get("method") == "send"] == send_calls_before

            # Read/search/status calls succeed
            search_res, sid = _http_mcp_rpc(
                endpoint,
                "tools/call",
                {"name": "search_messages", "arguments": {"query": "architecture"}},
                req_id=4,
                session_id=sid,
            )
            assert search_res is not None
            payload = json.loads(search_res["result"]["content"][0]["text"])
            assert payload["count"] == 1
            assert "architecture doc" in payload["messages"][0]["body"]

            status_res, sid = _http_mcp_rpc(
                endpoint,
                "tools/call",
                {"name": "get_status", "arguments": {}},
                req_id=5,
                session_id=sid,
            )
            assert status_res is not None
            status_payload = json.loads(status_res["result"]["content"][0]["text"])
            assert status_payload["send_enabled"] is False
            assert status_payload["signal_cli_connected"] is True
            assert status_payload["linked"] is True
        finally:
            proc_ro.terminate()
            out, err = proc_ro.communicate(timeout=5)
            # Ensure message content never leaked into mcp-proxy logs
            combined_logs = (out + err).decode("utf-8", errors="replace")
            assert "Follow up on the architecture doc" not in combined_logs

        # 2. Explicitly enabled mode: SIGNAL_MCP_ENABLE_SEND=1 -> send_message listed & works
        port_rw = _free_loopback_port()
        env_rw = {**env_ro, "SIGNAL_MCP_ENABLE_SEND": "1"}
        proc_rw = subprocess.Popen(
            [
                mcp_proxy,
                "--host",
                "127.0.0.1",
                "--port",
                str(port_rw),
                "--log-level",
                "WARNING",
                "--pass-environment",
                "--",
                sys.executable,
                "-m",
                "signal_mcp.server",
            ],
            env=env_rw,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            _wait_for_http_ready(port_rw, proc_rw)
            endpoint_rw = f"http://127.0.0.1:{port_rw}/mcp"
            _, sid_rw = _http_mcp_rpc(
                endpoint_rw,
                "initialize",
                {
                    "protocolVersion": "2025-03-26",
                    "capabilities": {},
                    "clientInfo": {"name": "signal-test-rw", "version": "1.0"},
                },
                req_id=1,
            )
            _http_mcp_rpc(endpoint_rw, "notifications/initialized", {}, session_id=sid_rw)
            list_rw, sid_rw = _http_mcp_rpc(
                endpoint_rw, "tools/list", {}, req_id=2, session_id=sid_rw
            )
            assert list_rw is not None
            assert "send_message" in [t["name"] for t in list_rw["result"]["tools"]]

            sent_res, sid_rw = _http_mcp_rpc(
                endpoint_rw,
                "tools/call",
                {
                    "name": "send_message",
                    "arguments": {
                        "conversation_id": f"dm:{ALICE_UUID}",
                        "message": "Approved send test",
                    },
                },
                req_id=3,
                session_id=sid_rw,
            )
            assert sent_res is not None
            assert sent_res["result"].get("isError") is not True
            sent_payload = json.loads(sent_res["result"]["content"][0]["text"])
            assert sent_payload["sent"] is True
            assert any(c.get("method") == "send" for c in daemon.calls)
        finally:
            proc_rw.terminate()
            proc_rw.communicate(timeout=5)
    finally:
        daemon.stop()


def test_direct_server_policy_guard_without_proxy(tmp_path: Path) -> None:
    db_path = tmp_path / "messages.db"
    srv = SignalMcpServer(
        db_path=db_path,
        socket_path=tmp_path / "nonexistent.sock",
        enable_send=False,
    )
    try:
        assert "send_message" not in [t["name"] for t in srv.list_tools()]
        resp = srv.handle_jsonrpc(
            {
                "jsonrpc": "2.0",
                "id": 99,
                "method": "tools/call",
                "params": {
                    "name": "send_message",
                    "arguments": {"recipient": ALICE_PHONE, "message": "nope"},
                },
            }
        )
        assert resp is not None
        assert resp["result"]["isError"] is True
        assert "Blocked by policy:" in resp["result"]["content"][0]["text"]
    finally:
        srv.close()
