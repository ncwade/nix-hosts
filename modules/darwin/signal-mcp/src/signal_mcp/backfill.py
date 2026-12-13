"""Re-runnable Signal Desktop encrypted database backfill importer for macOS.

Decrypts Signal Desktop's SQLCipher database (`~/Library/Application Support/Signal/sql/db.sqlite`)
using the Keychain secret ("Signal Safe Storage" / "Signal Key") + Chromium safeStorage v10
key unwrapping, reads from an isolated 0700 temporary snapshot so Signal Desktop is never
locked or modified, and imports conversations, contacts, groups, and messages into the
durable SignalStore with cross-source deduplication against live signal-cli messages.

Privacy invariant: never print or log the Keychain secret, SQLCipher key, message bodies,
phone numbers, or contact names.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.pbkdf2 import PBKDF2HMAC

from .store import (
    SignalStore,
    normalize_group_id,
    normalize_phone,
    normalize_uuid,
    now_ms,
    parse_time_filter,
)

KEYCHAIN_SERVICE = "Signal Safe Storage"
KEYCHAIN_ACCOUNT = "Signal Key"
SAFE_STORAGE_SALT = b"saltysalt"
SAFE_STORAGE_ITERATIONS = 1003
SAFE_STORAGE_KEY_LEN = 16
SAFE_STORAGE_IV = b" " * 16
_HEX64_RE = re.compile(r"^[0-9a-fA-F]{64}$")

_IMPORTABLE_MESSAGE_TYPES = {"incoming", "outgoing"}


class BackfillError(RuntimeError):
    """Raised when Signal Desktop decryption or import fails."""


def read_macos_keychain_secret(
    *,
    service: str = KEYCHAIN_SERVICE,
    account: str = KEYCHAIN_ACCOUNT,
) -> str:
    """Retrieve Signal Desktop's safeStorage password from the macOS Keychain.

    Triggers a standard macOS Keychain Access prompt unless previously granted.
    """
    attempts = [
        ["/usr/bin/security", "find-generic-password", "-w", "-s", service, "-a", account],
        ["/usr/bin/security", "find-generic-password", "-w", "-s", service],
    ]
    last_err = ""
    for cmd in attempts:
        proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
        last_err = (proc.stderr or "").strip()
    raise BackfillError(
        f"Failed to read '{service}' from macOS Keychain. "
        "Confirm Signal Desktop has been launched and linked on this Mac, and approve the "
        f"macOS Keychain Access prompt if shown. (security stderr: {last_err or 'no output'})"
    )


def unwrap_safestorage_encrypted_key(encrypted_key_hex: str, keychain_secret: str) -> str:
    """Unwrap Electron/Chromium macOS safeStorage v10 encryptedKey -> 64-char SQLCipher hex key."""
    try:
        raw = bytes.fromhex(encrypted_key_hex.strip())
    except ValueError as exc:
        raise BackfillError("Signal Desktop config.json 'encryptedKey' is not valid hex.") from exc

    if len(raw) < 19 or raw[:3] not in (b"v10", b"v11"):
        raise BackfillError(
            "Unsupported Signal Desktop 'encryptedKey' format (expected Chromium safeStorage v10/v11)."
        )

    ciphertext = raw[3:]
    if len(ciphertext) == 0 or len(ciphertext) % 16 != 0:
        raise BackfillError("Signal Desktop 'encryptedKey' ciphertext length is not a multiple of 16 bytes.")

    kdf = PBKDF2HMAC(
        algorithm=hashes.SHA1(),
        length=SAFE_STORAGE_KEY_LEN,
        salt=SAFE_STORAGE_SALT,
        iterations=SAFE_STORAGE_ITERATIONS,
    )
    aes_key = kdf.derive(keychain_secret.encode("utf-8"))

    cipher = Cipher(algorithms.AES(aes_key), modes.CBC(SAFE_STORAGE_IV))
    decryptor = cipher.decryptor()
    padded = decryptor.update(ciphertext) + decryptor.finalize()

    pad_len = padded[-1]
    if pad_len < 1 or pad_len > 16 or padded[-pad_len:] != bytes([pad_len]) * pad_len:
        raise BackfillError(
            "Failed to decrypt Signal Desktop 'encryptedKey' (invalid PKCS7 padding — wrong Keychain secret?)."
        )
    plaintext = padded[:-pad_len]

    if len(plaintext) == 32:
        return plaintext.hex()
    try:
        decoded = plaintext.decode("ascii").strip()
    except UnicodeDecodeError as exc:
        raise BackfillError("Decrypted Signal Desktop key is neither 32 raw bytes nor 64-char ASCII hex.") from exc
    if _HEX64_RE.match(decoded):
        return decoded.lower()
    raise BackfillError("Decrypted Signal Desktop key did not match expected 64-character hex format.")


def resolve_signal_desktop_sqlcipher_key(
    config_path: Path,
    *,
    keychain_secret: str | None = None,
) -> str:
    """Resolve the 64-char hex SQLCipher key from Signal Desktop's config.json."""
    if not config_path.is_file():
        raise BackfillError(
            f"Signal Desktop config not found at {config_path}. "
            "Launch Signal Desktop and link it to your phone before running backfill."
        )
    try:
        cfg = json.loads(config_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise BackfillError(f"Could not parse {config_path}: {exc}") from exc

    if isinstance(cfg.get("key"), str) and _HEX64_RE.match(cfg["key"].strip()):
        return cfg["key"].strip().lower()

    enc_key = cfg.get("encryptedKey")
    if isinstance(enc_key, str) and enc_key.strip():
        secret = keychain_secret if keychain_secret is not None else read_macos_keychain_secret()
        return unwrap_safestorage_encrypted_key(enc_key, secret)

    raise BackfillError(
        f"Neither 'encryptedKey' nor 'key' found in {config_path}. "
        "Confirm Signal Desktop finished initial setup."
    )


def _open_sqlcipher_readonly(db_path: Path, hex_key: str) -> Any:
    try:
        from sqlcipher3 import dbapi2 as sqlcipher
    except ImportError as exc:
        raise BackfillError("python sqlcipher3 module is not available.") from exc

    if not _HEX64_RE.match(hex_key):
        raise BackfillError("Invalid SQLCipher hex key format.")

    last_exc: Exception | None = None
    for compat in (4, None, 3):
        conn = sqlcipher.connect(str(db_path))
        conn.row_factory = sqlcipher.Row
        try:
            conn.execute(f"PRAGMA key = \"x'{hex_key}'\"")
            if compat is not None:
                conn.execute(f"PRAGMA cipher_compatibility = {compat}")
            conn.execute("SELECT count(*) FROM sqlite_master").fetchone()
            return conn
        except Exception as exc:
            last_exc = exc
            conn.close()
    raise BackfillError(
        f"Could not decrypt Signal Desktop database with derived key ({type(last_exc).__name__})."
    )


def _table_columns(conn: Any, table: str) -> set[str]:
    rows = conn.execute(f"PRAGMA table_info({table})").fetchall()
    return {str(r["name"]) for r in rows}


def _safe_json_loads(raw: Any) -> dict[str, Any]:
    if not isinstance(raw, str) or not raw.strip():
        return {}
    try:
        parsed = json.loads(raw)
        return parsed if isinstance(parsed, dict) else {}
    except json.JSONDecodeError:
        return {}


def _extract_desktop_self_identity(conn: Any) -> tuple[str | None, str | None]:
    tables = {
        str(r[0])
        for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
    }
    if "items" not in tables:
        return None, None
    self_uuid: str | None = None
    self_number: str | None = None
    for item_id in ("uuid_id", "number_id"):
        row = conn.execute("SELECT json FROM items WHERE id = ?", (item_id,)).fetchone()
        if not row:
            continue
        blob = _safe_json_loads(row["json"])
        val = blob.get("value")
        if not isinstance(val, str):
            continue
        # Desktop sometimes stores "+15551234567.2" or "<uuid>.2" with device suffix
        base = val.split(".", 1)[0]
        if item_id == "uuid_id":
            self_uuid = normalize_uuid(base) or self_uuid
        elif item_id == "number_id":
            self_number = normalize_phone(base) or self_number
    return self_uuid, self_number


def _extract_desktop_attachments(blob: dict[str, Any]) -> list[dict[str, Any]] | None:
    raw_list = blob.get("attachments")
    if not isinstance(raw_list, list) or not raw_list:
        return None
    out: list[dict[str, Any]] = []
    for att in raw_list:
        if not isinstance(att, dict):
            continue
        meta: dict[str, Any] = {}
        for src_key, dst_key in (
            ("contentType", "content_type"),
            ("fileName", "filename"),
            ("filename", "filename"),
            ("size", "size"),
            ("caption", "caption"),
            ("voiceNote", "voice_note"),
            ("width", "width"),
            ("height", "height"),
        ):
            val = att.get(src_key)
            if val is not None and dst_key not in meta:
                meta[dst_key] = val
        if meta:
            out.append(meta)
    return out or None


def _extract_desktop_quote(blob: dict[str, Any]) -> tuple[int | None, str | None, str | None]:
    raw_quote = blob.get("quote")
    if not isinstance(raw_quote, dict):
        return None, None, None
    ts = raw_quote.get("id") or raw_quote.get("timestamp")
    ts_int = int(ts) if isinstance(ts, (int, float)) else None
    author = (
        normalize_uuid(raw_quote.get("authorAci"))
        or normalize_uuid(raw_quote.get("authorUuid"))
        or normalize_uuid(raw_quote.get("author"))
        or normalize_phone(raw_quote.get("author"))
    )
    text = raw_quote.get("text")
    return ts_int, author, text if isinstance(text, str) else None


def _extract_desktop_reactions(blob: dict[str, Any]) -> list[dict[str, Any]] | None:
    raw = blob.get("reactions")
    if not isinstance(raw, list) or not raw:
        return None
    out: list[dict[str, Any]] = []
    for r in raw:
        if not isinstance(r, dict):
            continue
        emoji = r.get("emoji")
        if not isinstance(emoji, str) or not emoji:
            continue
        from_id = (
            normalize_uuid(r.get("fromId"))
            or normalize_uuid(r.get("fromUuid"))
            or normalize_phone(r.get("fromId"))
            or (str(r.get("fromId")) if r.get("fromId") else "unknown")
        )
        entry: dict[str, Any] = {"emoji": emoji, "from": from_id}
        if isinstance(r.get("timestamp"), (int, float)):
            entry["timestamp_ms"] = int(r["timestamp"])
        out.append(entry)
    return out or None


def import_from_decrypted_conn(
    src_conn: Any,
    store: SignalStore,
    *,
    since_ms: int | None = None,
    dry_run: bool = False,
) -> dict[str, Any]:
    """Import conversations, contacts, groups, and messages from an open Signal Desktop DB."""
    stats = {
        "dry_run": dry_run,
        "contacts_imported": 0,
        "conversations_imported": 0,
        "groups_imported": 0,
        "messages_scanned": 0,
        "messages_inserted": 0,
        "messages_deduplicated": 0,
        "messages_skipped": 0,
    }

    self_uuid, self_number = _extract_desktop_self_identity(src_conn)
    if not dry_run and (self_uuid or self_number):
        store.set_self_identity(uuid=self_uuid, number=self_number)

    conv_cols = _table_columns(src_conn, "conversations")
    msg_cols = _table_columns(src_conn, "messages")

    select_conv_cols = [
        c
        for c in (
            "id",
            "json",
            "active_at",
            "type",
            "members",
            "name",
            "profileName",
            "profileFamilyName",
            "profileFullName",
            "e164",
            "serviceId",
            "uuid",
            "groupId",
        )
        if c in conv_cols
    ]
    conv_rows = src_conn.execute(
        f"SELECT {', '.join(select_conv_cols)} FROM conversations"
    ).fetchall()

    # Pass 1: build desktop-id -> identity map and import contacts + DM conversations
    desktop_id_to_identity: dict[str, tuple[str | None, str | None]] = {}
    desktop_conv_map: dict[str, dict[str, Any]] = {}
    group_rows_deferred: list[tuple[Any, dict[str, Any]]] = []

    if not dry_run:
        store.conn.execute("BEGIN IMMEDIATE")
    try:
        for row in conv_rows:
            row_dict = dict(row)
            blob = _safe_json_loads(row_dict.get("json"))
            desktop_id = str(row_dict.get("id") or "")
            ctype = str(row_dict.get("type") or blob.get("type") or "").lower()
            raw_gid = row_dict.get("groupId") or blob.get("groupId") or blob.get("id")

            if ctype == "group" or (row_dict.get("groupId") is not None and ctype != "private"):
                group_rows_deferred.append((row_dict, blob))
                continue

            peer_uuid = (
                normalize_uuid(row_dict.get("serviceId"))
                or normalize_uuid(row_dict.get("uuid"))
                or normalize_uuid(blob.get("serviceId"))
                or normalize_uuid(blob.get("uuid"))
                or normalize_uuid(blob.get("aci"))
            )
            peer_e164 = (
                normalize_phone(row_dict.get("e164"))
                or normalize_phone(blob.get("e164"))
            )
            if desktop_id:
                desktop_id_to_identity[desktop_id] = (peer_uuid, peer_e164)

            if not peer_uuid and not peer_e164:
                continue

            name = row_dict.get("name") or blob.get("name")
            profile_full = row_dict.get("profileFullName") or blob.get("profileFullName")
            given = row_dict.get("profileName") or blob.get("profileName")
            family = row_dict.get("profileFamilyName") or blob.get("profileFamilyName")
            username = blob.get("username")
            is_archived = bool(blob.get("isArchived", False))
            active_at = row_dict.get("active_at")
            active_ms = int(active_at) if isinstance(active_at, (int, float)) and active_at > 0 else None

            if not dry_run:
                store.upsert_contact(
                    uuid=peer_uuid,
                    number=peer_e164,
                    username=username,
                    name=name,
                    profile_name=profile_full,
                    given_name=given,
                    family_name=family,
                    source="backfill",
                )
                canonical_conv_id = store.upsert_dm_conversation(
                    peer_uuid=peer_uuid,
                    peer_number=peer_e164,
                    title=name or profile_full or given,
                    is_archived=is_archived,
                    last_message_at_ms=active_ms,
                    source="backfill",
                )
            else:
                canonical_conv_id = f"dm:{peer_uuid or peer_e164}"

            stats["contacts_imported"] += 1
            if canonical_conv_id:
                stats["conversations_imported"] += 1
                desktop_conv_map[desktop_id] = {
                    "canonical_id": canonical_conv_id,
                    "kind": "dm",
                    "peer_uuid": peer_uuid,
                    "peer_e164": peer_e164,
                }

        # Pass 2: import groups (resolving member desktop IDs -> UUIDs/numbers)
        for row_dict, blob in group_rows_deferred:
            desktop_id = str(row_dict.get("id") or "")
            gid = normalize_group_id(
                row_dict.get("groupId") or blob.get("groupId") or blob.get("derivedGroupId")
            )
            if not gid:
                continue

            raw_members = blob.get("membersV2") or blob.get("members") or row_dict.get("members")
            parsed_members: list[dict[str, Any]] = []
            member_tokens: list[Any] = []
            if isinstance(raw_members, list):
                member_tokens = raw_members
            elif isinstance(raw_members, str) and raw_members.strip():
                try:
                    maybe_list = json.loads(raw_members)
                    member_tokens = maybe_list if isinstance(maybe_list, list) else raw_members.split()
                except json.JSONDecodeError:
                    member_tokens = raw_members.split()

            for token in member_tokens:
                if isinstance(token, dict):
                    mu = normalize_uuid(token.get("aci") or token.get("uuid") or token.get("serviceId"))
                    mn = normalize_phone(token.get("e164") or token.get("number"))
                    if mu or mn:
                        parsed_members.append({"uuid": mu, "number": mn})
                elif isinstance(token, str):
                    if token in desktop_id_to_identity:
                        mu, mn = desktop_id_to_identity[token]
                        if mu or mn:
                            parsed_members.append({"uuid": mu, "number": mn})
                    else:
                        mu = normalize_uuid(token)
                        mn = normalize_phone(token)
                        if mu or mn:
                            parsed_members.append({"uuid": mu, "number": mn})

            name = row_dict.get("name") or blob.get("name")
            description = blob.get("description")
            is_archived = bool(blob.get("isArchived", False))
            left_group = blob.get("left")
            is_member = (not bool(left_group)) if isinstance(left_group, bool) else None
            active_at = row_dict.get("active_at")
            active_ms = int(active_at) if isinstance(active_at, (int, float)) and active_at > 0 else None

            if not dry_run:
                canonical_conv_id = store.upsert_group_conversation(
                    group_id=gid,
                    name=name,
                    description=description,
                    is_member=is_member,
                    is_archived=is_archived,
                    members=parsed_members or None,
                    last_message_at_ms=active_ms,
                    source="backfill",
                )
            else:
                canonical_conv_id = f"group:{gid}"

            if canonical_conv_id:
                stats["groups_imported"] += 1
                stats["conversations_imported"] += 1
                desktop_conv_map[desktop_id] = {
                    "canonical_id": canonical_conv_id,
                    "kind": "group",
                    "peer_uuid": None,
                    "peer_e164": None,
                }

        # Pass 3: import messages
        select_msg_cols = [
            c
            for c in (
                "id",
                "json",
                "conversationId",
                "sent_at",
                "received_at",
                "type",
                "source",
                "sourceServiceId",
                "sourceUuid",
                "body",
                "hasAttachments",
            )
            if c in msg_cols
        ]
        query = f"SELECT {', '.join(select_msg_cols)} FROM messages"
        q_params: list[Any] = []
        if since_ms is not None and "sent_at" in msg_cols:
            query += " WHERE sent_at >= ?"
            q_params.append(since_ms)
        if "sent_at" in msg_cols:
            query += " ORDER BY sent_at ASC"

        cursor = src_conn.execute(query, q_params)
        for row in cursor:
            stats["messages_scanned"] += 1
            row_dict = dict(row)
            desktop_conv_id = str(row_dict.get("conversationId") or "")
            conv_info = desktop_conv_map.get(desktop_conv_id)
            if not conv_info:
                stats["messages_skipped"] += 1
                continue

            mtype = str(row_dict.get("type") or "").lower()
            blob = _safe_json_loads(row_dict.get("json"))
            if not mtype:
                mtype = str(blob.get("type") or "").lower()
            if mtype not in _IMPORTABLE_MESSAGE_TYPES:
                stats["messages_skipped"] += 1
                continue

            sent_at = row_dict.get("sent_at") or blob.get("sent_at") or row_dict.get("received_at")
            if not isinstance(sent_at, (int, float)) or sent_at <= 0:
                stats["messages_skipped"] += 1
                continue
            ts_ms = int(sent_at)
            if since_ms is not None and ts_ms < since_ms:
                stats["messages_skipped"] += 1
                continue

            received_at = row_dict.get("received_at") or blob.get("received_at")
            received_ms = int(received_at) if isinstance(received_at, (int, float)) else None

            body = row_dict.get("body")
            if body is None:
                body = blob.get("body")
            attachments = _extract_desktop_attachments(blob)
            quote_ts, quote_author, quote_text = _extract_desktop_quote(blob)
            reactions = _extract_desktop_reactions(blob)
            is_deleted = bool(blob.get("deletedForEveryone", False))
            is_view_once = bool(blob.get("isViewOnce", False))

            edit_history = blob.get("editHistory")
            edited_at_ms: int | None = None
            if isinstance(edit_history, list) and edit_history:
                last_edit = edit_history[-1]
                if isinstance(last_edit, dict) and isinstance(last_edit.get("sentAt"), (int, float)):
                    edited_at_ms = int(last_edit["sentAt"])
                else:
                    edited_at_ms = ts_ms

            if body is None and not attachments and quote_ts is None and not is_deleted and not is_view_once:
                stats["messages_skipped"] += 1
                continue

            direction = mtype
            if direction == "outgoing":
                sender_uuid = self_uuid
                sender_num = self_number
                sender_name = "Me"
            else:
                sender_uuid = (
                    normalize_uuid(row_dict.get("sourceServiceId"))
                    or normalize_uuid(row_dict.get("sourceUuid"))
                    or normalize_uuid(blob.get("sourceServiceId"))
                    or normalize_uuid(blob.get("sourceUuid"))
                    or normalize_uuid(row_dict.get("source"))
                )
                sender_num = (
                    normalize_phone(row_dict.get("source"))
                    or normalize_phone(blob.get("source"))
                )
                if not sender_uuid and not sender_num and conv_info["kind"] == "dm":
                    sender_uuid = conv_info["peer_uuid"]
                    sender_num = conv_info["peer_e164"]
                sender_name = None

            if dry_run:
                stats["messages_inserted"] += 1
            else:
                outcome = store.upsert_message(
                    conversation_id=conv_info["canonical_id"],
                    timestamp_ms=ts_ms,
                    received_at_ms=received_ms,
                    direction=direction,
                    sender_uuid=sender_uuid,
                    sender_number=sender_num,
                    sender_name=sender_name,
                    body=body if isinstance(body, str) else "",
                    quote_timestamp_ms=quote_ts,
                    quote_author_uuid=quote_author,
                    quote_text=quote_text,
                    attachments=attachments,
                    reactions=reactions,
                    edited_at_ms=edited_at_ms,
                    is_deleted=is_deleted,
                    is_view_once=is_view_once,
                    source="backfill",
                )
                if outcome == "inserted":
                    stats["messages_inserted"] += 1
                else:
                    stats["messages_deduplicated"] += 1

        if not dry_run:
            store.set_metadata("last_backfill_at_ms", str(now_ms()))
            store.set_metadata("last_backfill_stats_json", json.dumps(stats, separators=(",", ":")))
            store.conn.execute("COMMIT")
    except Exception:
        if not dry_run and store.conn.in_transaction:
            store.conn.execute("ROLLBACK")
        raise

    return stats


def run_backfill(
    *,
    signal_dir: str | Path,
    db_path: str | Path,
    since_ms: int | None = None,
    dry_run: bool = False,
    keychain_secret: str | None = None,
) -> dict[str, Any]:
    """Copy Signal Desktop's encrypted DB into a private temp snapshot, decrypt, and import."""
    sig_path = Path(signal_dir).expanduser()
    config_path = sig_path / "config.json"
    src_db_path = sig_path / "sql" / "db.sqlite"

    if not src_db_path.is_file():
        raise BackfillError(
            f"Signal Desktop database not found at {src_db_path}. "
            "Launch Signal Desktop, link it to your phone, and complete history transfer first."
        )

    hex_key = resolve_signal_desktop_sqlcipher_key(
        config_path, keychain_secret=keychain_secret
    )

    old_umask = os.umask(0o077)
    try:
        with tempfile.TemporaryDirectory(prefix="signal-mcp-backfill-") as tmp:
            tmp_dir = Path(tmp)
            os.chmod(tmp_dir, 0o700)
            snap_db = tmp_dir / "db.sqlite"
            shutil.copy2(src_db_path, snap_db)
            for suffix in ("-wal", "-shm"):
                sidecar = Path(str(src_db_path) + suffix)
                if sidecar.is_file():
                    shutil.copy2(sidecar, Path(str(snap_db) + suffix))

            src_conn = _open_sqlcipher_readonly(snap_db, hex_key)
            try:
                with SignalStore(db_path) as store:
                    return import_from_decrypted_conn(
                        src_conn,
                        store,
                        since_ms=since_ms,
                        dry_run=dry_run,
                    )
            finally:
                src_conn.close()
    finally:
        os.umask(old_umask)


def main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(
        prog="signal-mcp-backfill",
        description=(
            "Decrypt Signal Desktop's local macOS SQLCipher database using the macOS Keychain "
            "('Signal Safe Storage' / 'Signal Key') and import history into the Signal MCP SQLite store, "
            "de-duplicated against live messages. Safe to re-run."
        ),
    )
    parser.add_argument(
        "--signal-dir",
        default=os.environ.get(
            "SIGNAL_DESKTOP_DIR",
            str(Path.home() / "Library/Application Support/Signal"),
        ),
        help="Path to Signal Desktop data directory (default: ~/Library/Application Support/Signal).",
    )
    parser.add_argument(
        "--db-path",
        default=os.environ.get(
            "SIGNAL_MCP_DB_PATH",
            str(Path.home() / ".local/state/signal-mcp/messages.db"),
        ),
        help="Path to target Signal MCP SQLite store.",
    )
    parser.add_argument(
        "--since",
        default=None,
        help="Optional ISO-8601 timestamp/date or epoch ms; import only messages at or after this time.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Decrypt and scan Signal Desktop history without modifying the target SQLite store.",
    )
    args = parser.parse_args(argv)

    try:
        since_ms = parse_time_filter(args.since) if args.since else None
        stats = run_backfill(
            signal_dir=args.signal_dir,
            db_path=args.db_path,
            since_ms=since_ms,
            dry_run=args.dry_run,
        )
    except (BackfillError, ValueError) as exc:
        sys.stderr.write(f"signal-mcp-backfill: {exc}\n")
        sys.exit(1)

    # Print aggregate counts only; never output keys or message contents.
    sys.stdout.write(json.dumps(stats, indent=2) + "\n")


if __name__ == "__main__":
    main()
