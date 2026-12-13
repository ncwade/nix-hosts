"""Durable SQLite message store with FTS5 search and cross-source deduplication.

Privacy invariant: never log message bodies, queries, contact names, or phone numbers.
"""

from __future__ import annotations

import base64
import datetime as dt
import json
import os
import re
import sqlite3
import time
from pathlib import Path
from typing import Any

SCHEMA_VERSION = 1

_UUID_RE = re.compile(
    r"^(?:aci:)?([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$"
)
_PNI_RE = re.compile(
    r"^pni:([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})$",
    re.IGNORECASE,
)
_HEX_RE = re.compile(r"^[0-9a-fA-F]+$")


def now_ms() -> int:
    return int(time.time() * 1000)


def ms_to_iso(ts_ms: int | None) -> str | None:
    if ts_ms is None:
        return None
    return (
        dt.datetime.fromtimestamp(ts_ms / 1000.0, tz=dt.timezone.utc)
        .isoformat(timespec="milliseconds")
        .replace("+00:00", "Z")
    )


def parse_time_filter(value: Any, *, end_of_day_if_date_only: bool = False) -> int | None:
    """Parse an ISO-8601 timestamp/date or epoch seconds/milliseconds into epoch ms."""
    if value is None:
        return None
    if isinstance(value, bool):
        raise ValueError("Time filter must be an ISO-8601 string or epoch timestamp, not bool.")
    if isinstance(value, (int, float)):
        num = float(value)
        if num < 0:
            raise ValueError("Time filter timestamp cannot be negative.")
        return int(num * 1000) if num < 10**11 else int(num)
    if isinstance(value, str):
        raw = value.strip()
        if not raw:
            return None
        if raw.isdigit():
            num = int(raw)
            return num * 1000 if num < 10**11 else num
        # Handle trailing Z for broad ISO-8601 compatibility
        iso_str = raw[:-1] + "+00:00" if raw.endswith(("Z", "z")) else raw
        date_only = len(raw) == 10 and raw[4] == "-" and raw[7] == "-"
        try:
            parsed = dt.datetime.fromisoformat(iso_str)
        except ValueError as exc:
            raise ValueError(f"Invalid timestamp format: expected ISO-8601 or epoch ms.") from exc
        if parsed.tzinfo is None:
            if date_only and end_of_day_if_date_only:
                parsed = parsed.replace(hour=23, minute=59, second=59, microsecond=999000)
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return int(parsed.timestamp() * 1000)
    raise ValueError("Time filter must be an ISO-8601 string or epoch timestamp.")


def normalize_uuid(value: Any) -> str | None:
    if not isinstance(value, str):
        return None
    raw = value.strip()
    if not raw:
        return None
    m = _UUID_RE.match(raw)
    if m:
        return m.group(1).lower()
    m_pni = _PNI_RE.match(raw)
    if m_pni:
        return f"pni:{m_pni.group(1).lower()}"
    return None


def normalize_phone(value: Any) -> str | None:
    if not isinstance(value, str):
        return None
    raw = value.strip()
    if not raw:
        return None
    if raw.startswith("+") and len(raw) >= 4:
        return raw
    return None


def normalize_group_id(value: str | bytes | None) -> str | None:
    """Normalize a Signal group ID (bytes, hex, base64, or latin1) to canonical Base64."""
    if value is None:
        return None
    if isinstance(value, (bytes, bytearray)):
        return base64.b64encode(bytes(value)).decode("ascii") if value else None
    if not isinstance(value, str) or not value:
        return None
    # Check raw binary stored as latin1 text BEFORE stripping whitespace, since
    # bytes like 0x09..0x0d and 0x1c..0x20 are treated as whitespace by str.strip().
    if len(value) in (16, 32) and all(ord(ch) <= 0xFF for ch in value):
        if not (len(value) == 32 and _HEX_RE.match(value)):
            if any(ord(ch) < 0x20 or ord(ch) > 0x7E for ch in value):
                return base64.b64encode(value.encode("latin1")).decode("ascii")
    s = value.strip()
    if not s:
        return None
    if len(s) in (32, 64) and _HEX_RE.match(s):
        return base64.b64encode(bytes.fromhex(s)).decode("ascii")
    try:
        decoded = base64.b64decode(s, validate=True)
        if len(decoded) in (16, 32):
            return base64.b64encode(decoded).decode("ascii")
    except Exception:
        pass
    if len(value) in (16, 32) and all(ord(ch) <= 0xFF for ch in value):
        return base64.b64encode(value.encode("latin1")).decode("ascii")
    return s


def _nonempty(value: Any) -> str | None:
    if not isinstance(value, str):
        return None
    cleaned = value.strip()
    return cleaned if cleaned else None


def _combine_source(existing: str | None, incoming: str) -> str:
    if not existing or existing == incoming:
        return incoming
    return "both"


def _build_fts_query(query: str) -> str:
    """Safely convert user search text into an FTS5 query without syntax injection."""
    tokens = re.findall(r"[^\s]+", query.strip())
    if not tokens:
        return ""
    quoted = []
    for tok in tokens:
        cleaned = tok.replace('"', '""')
        quoted.append(f'"{cleaned}"')
    return " ".join(quoted)


def _best_display_name(
    *,
    name: str | None = None,
    profile_name: str | None = None,
    given_name: str | None = None,
    family_name: str | None = None,
    username: str | None = None,
    number: str | None = None,
    uuid: str | None = None,
) -> str | None:
    if _nonempty(name):
        return _nonempty(name)
    if _nonempty(profile_name):
        return _nonempty(profile_name)
    parts = [p for p in (_nonempty(given_name), _nonempty(family_name)) if p]
    if parts:
        return " ".join(parts)
    if _nonempty(username):
        return _nonempty(username)
    if _nonempty(number):
        return _nonempty(number)
    if _nonempty(uuid):
        return _nonempty(uuid)
    return None


SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS conversations (
    id TEXT PRIMARY KEY,
    kind TEXT NOT NULL CHECK (kind IN ('dm', 'group')),
    peer_uuid TEXT,
    peer_number TEXT,
    group_id TEXT,
    title TEXT,
    description TEXT,
    is_member INTEGER,
    is_blocked INTEGER NOT NULL DEFAULT 0,
    is_archived INTEGER NOT NULL DEFAULT 0,
    members_json TEXT,
    last_message_at_ms INTEGER,
    updated_at_ms INTEGER NOT NULL,
    source TEXT NOT NULL DEFAULT 'live'
);
CREATE INDEX IF NOT EXISTS idx_conversations_peer_uuid ON conversations(peer_uuid);
CREATE INDEX IF NOT EXISTS idx_conversations_peer_number ON conversations(peer_number);
CREATE INDEX IF NOT EXISTS idx_conversations_group_id ON conversations(group_id);
CREATE INDEX IF NOT EXISTS idx_conversations_last_msg ON conversations(last_message_at_ms DESC);

CREATE TABLE IF NOT EXISTS contacts (
    id TEXT PRIMARY KEY,
    uuid TEXT UNIQUE,
    number TEXT,
    username TEXT,
    name TEXT,
    profile_name TEXT,
    given_name TEXT,
    family_name TEXT,
    is_blocked INTEGER NOT NULL DEFAULT 0,
    updated_at_ms INTEGER NOT NULL,
    source TEXT NOT NULL DEFAULT 'live'
);
CREATE INDEX IF NOT EXISTS idx_contacts_number ON contacts(number);
CREATE INDEX IF NOT EXISTS idx_contacts_uuid ON contacts(uuid);

CREATE TABLE IF NOT EXISTS messages (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    timestamp_ms INTEGER NOT NULL,
    received_at_ms INTEGER,
    direction TEXT NOT NULL CHECK (direction IN ('incoming', 'outgoing')),
    dedup_sender TEXT NOT NULL,
    sender_uuid TEXT,
    sender_number TEXT,
    sender_name TEXT,
    body TEXT,
    quote_timestamp_ms INTEGER,
    quote_author_uuid TEXT,
    quote_text TEXT,
    attachments_json TEXT,
    reactions_json TEXT,
    edited_at_ms INTEGER,
    is_deleted INTEGER NOT NULL DEFAULT 0,
    is_view_once INTEGER NOT NULL DEFAULT 0,
    source TEXT NOT NULL DEFAULT 'live',
    ingested_at_ms INTEGER NOT NULL,
    UNIQUE(conversation_id, timestamp_ms, direction, dedup_sender)
);
CREATE INDEX IF NOT EXISTS idx_messages_conv_ts ON messages(conversation_id, timestamp_ms DESC);
CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(timestamp_ms DESC);

CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(
    body,
    content='messages',
    content_rowid='id',
    tokenize='unicode61'
);

CREATE TRIGGER IF NOT EXISTS messages_ai AFTER INSERT ON messages BEGIN
    INSERT INTO messages_fts(rowid, body)
    VALUES (new.id, CASE WHEN new.is_deleted = 1 THEN '' ELSE COALESCE(new.body, '') END);
END;

CREATE TRIGGER IF NOT EXISTS messages_ad AFTER DELETE ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, body)
    VALUES ('delete', old.id, CASE WHEN old.is_deleted = 1 THEN '' ELSE COALESCE(old.body, '') END);
END;

CREATE TRIGGER IF NOT EXISTS messages_au AFTER UPDATE OF body, is_deleted ON messages BEGIN
    INSERT INTO messages_fts(messages_fts, rowid, body)
    VALUES ('delete', old.id, CASE WHEN old.is_deleted = 1 THEN '' ELSE COALESCE(old.body, '') END);
    INSERT INTO messages_fts(rowid, body)
    VALUES (new.id, CASE WHEN new.is_deleted = 1 THEN '' ELSE COALESCE(new.body, '') END);
END;

CREATE TABLE IF NOT EXISTS metadata (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
"""


class SignalStore:
    """Thread-safe/multi-process SQLite WAL store for Signal conversations and messages."""

    def __init__(self, db_path: str | Path) -> None:
        self.db_path = Path(db_path).expanduser()
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(self.db_path.parent, 0o700)
        except OSError:
            pass

        old_umask = os.umask(0o077)
        try:
            self.conn = sqlite3.connect(
                str(self.db_path),
                timeout=30.0,
                isolation_level=None,  # explicit transaction control
                check_same_thread=False,
            )
            self.conn.row_factory = sqlite3.Row
            self.conn.execute("PRAGMA journal_mode = WAL")
            self.conn.execute("PRAGMA synchronous = NORMAL")
            self.conn.execute("PRAGMA busy_timeout = 10000")
            self.conn.execute("PRAGMA foreign_keys = ON")
            self.conn.executescript(SCHEMA_SQL)
            self.set_metadata("schema_version", str(SCHEMA_VERSION))
        finally:
            os.umask(old_umask)

        try:
            os.chmod(self.db_path, 0o600)
        except OSError:
            pass

    def close(self) -> None:
        self.conn.close()

    def __enter__(self) -> "SignalStore":
        return self

    def __exit__(self, *_: Any) -> None:
        self.close()

    def _in_tx(self) -> bool:
        return self.conn.in_transaction

    def set_metadata(self, key: str, value: str) -> None:
        self.conn.execute(
            "INSERT INTO metadata(key, value) VALUES(?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (key, value),
        )

    def get_metadata(self, key: str) -> str | None:
        row = self.conn.execute("SELECT value FROM metadata WHERE key = ?", (key,)).fetchone()
        return row["value"] if row else None

    def set_self_identity(self, *, uuid: str | None = None, number: str | None = None) -> None:
        norm_uuid = normalize_uuid(uuid)
        norm_num = normalize_phone(number)
        if norm_uuid:
            self.set_metadata("self_uuid", norm_uuid)
        if norm_num:
            self.set_metadata("self_number", norm_num)

    def get_self_identity(self) -> tuple[str | None, str | None]:
        return (self.get_metadata("self_uuid"), self.get_metadata("self_number"))

    def lookup_contact(
        self, *, uuid: str | None = None, number: str | None = None
    ) -> sqlite3.Row | None:
        norm_uuid = normalize_uuid(uuid)
        norm_num = normalize_phone(number)
        if norm_uuid:
            row = self.conn.execute(
                "SELECT * FROM contacts WHERE uuid = ? OR id = ?",
                (norm_uuid, norm_uuid),
            ).fetchone()
            if row:
                return row
        if norm_num:
            row = self.conn.execute(
                "SELECT * FROM contacts WHERE number = ? OR id = ?",
                (norm_num, norm_num),
            ).fetchone()
            if row:
                return row
        return None

    def resolve_identity(
        self, *, uuid: str | None = None, number: str | None = None
    ) -> tuple[str | None, str | None, str | None]:
        """Return (uuid, number, display_name) enriched from the contacts table."""
        norm_uuid = normalize_uuid(uuid)
        norm_num = normalize_phone(number)
        contact = self.lookup_contact(uuid=norm_uuid, number=norm_num)
        if contact:
            norm_uuid = norm_uuid or contact["uuid"]
            norm_num = norm_num or contact["number"]
            display = _best_display_name(
                name=contact["name"],
                profile_name=contact["profile_name"],
                given_name=contact["given_name"],
                family_name=contact["family_name"],
                username=contact["username"],
                number=norm_num,
                uuid=norm_uuid,
            )
            return norm_uuid, norm_num, display
        return norm_uuid, norm_num, None

    def upsert_contact(
        self,
        *,
        uuid: str | None = None,
        number: str | None = None,
        username: str | None = None,
        name: str | None = None,
        profile_name: str | None = None,
        given_name: str | None = None,
        family_name: str | None = None,
        is_blocked: bool | None = None,
        source: str = "live",
    ) -> str | None:
        norm_uuid = normalize_uuid(uuid)
        norm_num = normalize_phone(number)
        if not norm_uuid and not norm_num:
            return None

        norm_username = _nonempty(username)
        norm_name = _nonempty(name)
        norm_profile = _nonempty(profile_name)
        norm_given = _nonempty(given_name)
        norm_family = _nonempty(family_name)
        ts = now_ms()

        started_tx = not self._in_tx()
        if started_tx:
            self.conn.execute("BEGIN IMMEDIATE")
        try:
            existing_by_uuid = (
                self.conn.execute("SELECT * FROM contacts WHERE uuid = ?", (norm_uuid,)).fetchone()
                if norm_uuid
                else None
            )
            existing_by_num = (
                self.conn.execute("SELECT * FROM contacts WHERE number = ?", (norm_num,)).fetchone()
                if norm_num
                else None
            )

            canonical_id = norm_uuid or (existing_by_num["uuid"] if existing_by_num and existing_by_num["uuid"] else None) or norm_num
            assert canonical_id is not None

            # If we had a phone-keyed contact and now learned its UUID, merge into UUID contact.
            if (
                norm_uuid
                and existing_by_num
                and existing_by_num["id"] != canonical_id
            ):
                if not existing_by_uuid:
                    # Migrate phone-keyed row in place to canonical UUID row
                    merged_source = _combine_source(existing_by_num["source"], source)
                    self.conn.execute("DELETE FROM contacts WHERE id = ?", (existing_by_num["id"],))
                    self.conn.execute(
                        """
                        INSERT INTO contacts (
                            id, uuid, number, username, name, profile_name,
                            given_name, family_name, is_blocked, updated_at_ms, source
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            canonical_id,
                            norm_uuid,
                            norm_num or existing_by_num["number"],
                            norm_username or existing_by_num["username"],
                            norm_name or existing_by_num["name"],
                            norm_profile or existing_by_num["profile_name"],
                            norm_given or existing_by_num["given_name"],
                            norm_family or existing_by_num["family_name"],
                            int(is_blocked) if is_blocked is not None else existing_by_num["is_blocked"],
                            ts,
                            merged_source,
                        ),
                    )
                    existing_by_uuid = self.conn.execute(
                        "SELECT * FROM contacts WHERE id = ?", (canonical_id,)
                    ).fetchone()
                else:
                    # Merge fields from phone-only row into existing uuid row, then remove duplicate
                    self.conn.execute(
                        """
                        UPDATE contacts SET
                            number = COALESCE(?, number, ?),
                            username = COALESCE(?, username, ?),
                            name = COALESCE(?, name, ?),
                            profile_name = COALESCE(?, profile_name, ?),
                            given_name = COALESCE(?, given_name, ?),
                            family_name = COALESCE(?, family_name, ?),
                            is_blocked = COALESCE(?, is_blocked),
                            updated_at_ms = ?,
                            source = ?
                        WHERE id = ?
                        """,
                        (
                            norm_num,
                            existing_by_num["number"],
                            norm_username,
                            existing_by_num["username"],
                            norm_name,
                            existing_by_num["name"],
                            norm_profile,
                            existing_by_num["profile_name"],
                            norm_given,
                            existing_by_num["given_name"],
                            norm_family,
                            existing_by_num["family_name"],
                            int(is_blocked) if is_blocked is not None else None,
                            ts,
                            _combine_source(
                                _combine_source(existing_by_uuid["source"], existing_by_num["source"]),
                                source,
                            ),
                            canonical_id,
                        ),
                    )
                    self.conn.execute("DELETE FROM contacts WHERE id = ?", (existing_by_num["id"],))
            else:
                existing = existing_by_uuid or existing_by_num
                if existing:
                    target_id = existing["id"]
                    merged_source = _combine_source(existing["source"], source)
                    self.conn.execute(
                        """
                        UPDATE contacts SET
                            uuid = COALESCE(?, uuid),
                            number = COALESCE(?, number),
                            username = COALESCE(?, username),
                            name = COALESCE(?, name),
                            profile_name = COALESCE(?, profile_name),
                            given_name = COALESCE(?, given_name),
                            family_name = COALESCE(?, family_name),
                            is_blocked = COALESCE(?, is_blocked),
                            updated_at_ms = ?,
                            source = ?
                        WHERE id = ?
                        """,
                        (
                            norm_uuid,
                            norm_num,
                            norm_username,
                            norm_name,
                            norm_profile,
                            norm_given,
                            norm_family,
                            int(is_blocked) if is_blocked is not None else None,
                            ts,
                            merged_source,
                            target_id,
                        ),
                    )
                    canonical_id = target_id
                else:
                    self.conn.execute(
                        """
                        INSERT INTO contacts (
                            id, uuid, number, username, name, profile_name,
                            given_name, family_name, is_blocked, updated_at_ms, source
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        """,
                        (
                            canonical_id,
                            norm_uuid,
                            norm_num,
                            norm_username,
                            norm_name,
                            norm_profile,
                            norm_given,
                            norm_family,
                            int(is_blocked) if is_blocked is not None else 0,
                            ts,
                            source,
                        ),
                    )

            # Also merge any phone-keyed DM conversation into the UUID DM conversation if both are now known.
            if norm_uuid and norm_num:
                self._maybe_merge_dm_conversations(norm_uuid, norm_num)

            # Keep matching DM conversation title fresh if we learned a better name.
            display = _best_display_name(
                name=norm_name,
                profile_name=norm_profile,
                given_name=norm_given,
                family_name=norm_family,
                username=norm_username,
            )
            if display:
                dm_id = f"dm:{canonical_id}"
                self.conn.execute(
                    """
                    UPDATE conversations
                    SET title = CASE
                            WHEN title IS NULL OR title = '' OR title = peer_number OR title = peer_uuid
                            THEN ?
                            ELSE title
                        END,
                        peer_uuid = COALESCE(peer_uuid, ?),
                        peer_number = COALESCE(peer_number, ?),
                        updated_at_ms = ?
                    WHERE id = ?
                    """,
                    (display, norm_uuid, norm_num, ts, dm_id),
                )

            if started_tx:
                self.conn.execute("COMMIT")
            return canonical_id
        except Exception:
            if started_tx:
                self.conn.execute("ROLLBACK")
            raise

    def _maybe_merge_dm_conversations(self, peer_uuid: str, peer_number: str) -> None:
        old_id = f"dm:{peer_number}"
        new_id = f"dm:{peer_uuid}"
        old_conv = self.conn.execute("SELECT * FROM conversations WHERE id = ?", (old_id,)).fetchone()
        if not old_conv:
            return
        new_conv = self.conn.execute("SELECT * FROM conversations WHERE id = ?", (new_id,)).fetchone()
        ts = now_ms()
        if not new_conv:
            self.conn.execute(
                """
                INSERT INTO conversations (
                    id, kind, peer_uuid, peer_number, group_id, title, description,
                    is_member, is_blocked, is_archived, members_json,
                    last_message_at_ms, updated_at_ms, source
                ) VALUES (?, 'dm', ?, ?, NULL, ?, ?, NULL, ?, ?, NULL, ?, ?, ?)
                """,
                (
                    new_id,
                    peer_uuid,
                    peer_number,
                    old_conv["title"],
                    old_conv["description"],
                    old_conv["is_blocked"],
                    old_conv["is_archived"],
                    old_conv["last_message_at_ms"],
                    ts,
                    old_conv["source"],
                ),
            )
        else:
            last_msg = max(
                old_conv["last_message_at_ms"] or 0,
                new_conv["last_message_at_ms"] or 0,
            ) or None
            self.conn.execute(
                """
                UPDATE conversations SET
                    peer_number = COALESCE(peer_number, ?),
                    title = COALESCE(NULLIF(title, ''), ?),
                    last_message_at_ms = ?,
                    updated_at_ms = ?,
                    source = ?
                WHERE id = ?
                """,
                (
                    peer_number,
                    old_conv["title"],
                    last_msg,
                    ts,
                    _combine_source(new_conv["source"], old_conv["source"]),
                    new_id,
                ),
            )

        # Reassign messages from old_id -> new_id safely (deduplicating conflicts).
        old_msgs = self.conn.execute(
            "SELECT * FROM messages WHERE conversation_id = ?", (old_id,)
        ).fetchall()
        for msg in old_msgs:
            new_dedup_sender = msg["dedup_sender"]
            if msg["direction"] == "incoming" and new_dedup_sender == peer_number:
                new_dedup_sender = peer_uuid
            conflict = self.conn.execute(
                """
                SELECT id FROM messages
                WHERE conversation_id = ? AND timestamp_ms = ? AND direction = ? AND dedup_sender = ?
                """,
                (new_id, msg["timestamp_ms"], msg["direction"], new_dedup_sender),
            ).fetchone()
            if conflict:
                self.conn.execute("DELETE FROM messages WHERE id = ?", (msg["id"],))
            else:
                self.conn.execute(
                    """
                    UPDATE messages
                    SET conversation_id = ?,
                        dedup_sender = ?,
                        sender_uuid = COALESCE(sender_uuid, CASE WHEN direction = 'incoming' THEN ? ELSE NULL END)
                    WHERE id = ?
                    """,
                    (new_id, new_dedup_sender, peer_uuid, msg["id"]),
                )
        self.conn.execute("DELETE FROM conversations WHERE id = ?", (old_id,))

    def upsert_dm_conversation(
        self,
        *,
        peer_uuid: str | None = None,
        peer_number: str | None = None,
        title: str | None = None,
        is_blocked: bool | None = None,
        is_archived: bool | None = None,
        last_message_at_ms: int | None = None,
        source: str = "live",
    ) -> str | None:
        resolved_uuid, resolved_num, contact_display = self.resolve_identity(
            uuid=peer_uuid, number=peer_number
        )
        if not resolved_uuid and not resolved_num:
            return None

        self_uuid, self_num = self.get_self_identity()
        is_note_to_self = (
            (resolved_uuid and self_uuid and resolved_uuid == self_uuid)
            or (resolved_num and self_num and resolved_num == self_num)
        )

        best_title = _nonempty(title) or contact_display
        if is_note_to_self and not best_title:
            best_title = "Note to Self"
        if not best_title:
            best_title = resolved_num or resolved_uuid

        conv_id = f"dm:{resolved_uuid or resolved_num}"
        ts = now_ms()

        started_tx = not self._in_tx()
        if started_tx:
            self.conn.execute("BEGIN IMMEDIATE")
        try:
            if resolved_uuid and resolved_num:
                self._maybe_merge_dm_conversations(resolved_uuid, resolved_num)

            existing = self.conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            if existing:
                new_last = existing["last_message_at_ms"]
                if last_message_at_ms is not None and (new_last is None or last_message_at_ms > new_last):
                    new_last = last_message_at_ms
                new_title = existing["title"]
                if _nonempty(title) and (
                    not new_title
                    or new_title in (existing["peer_number"], existing["peer_uuid"])
                ):
                    new_title = _nonempty(title)
                elif not new_title:
                    new_title = best_title
                self.conn.execute(
                    """
                    UPDATE conversations SET
                        peer_uuid = COALESCE(peer_uuid, ?),
                        peer_number = COALESCE(peer_number, ?),
                        title = ?,
                        is_blocked = COALESCE(?, is_blocked),
                        is_archived = COALESCE(?, is_archived),
                        last_message_at_ms = ?,
                        updated_at_ms = ?,
                        source = ?
                    WHERE id = ?
                    """,
                    (
                        resolved_uuid,
                        resolved_num,
                        new_title,
                        int(is_blocked) if is_blocked is not None else None,
                        int(is_archived) if is_archived is not None else None,
                        new_last,
                        ts,
                        _combine_source(existing["source"], source),
                        conv_id,
                    ),
                )
            else:
                self.conn.execute(
                    """
                    INSERT INTO conversations (
                        id, kind, peer_uuid, peer_number, group_id, title, description,
                        is_member, is_blocked, is_archived, members_json,
                        last_message_at_ms, updated_at_ms, source
                    ) VALUES (?, 'dm', ?, ?, NULL, ?, NULL, NULL, ?, ?, NULL, ?, ?, ?)
                    """,
                    (
                        conv_id,
                        resolved_uuid,
                        resolved_num,
                        best_title,
                        int(is_blocked) if is_blocked is not None else 0,
                        int(is_archived) if is_archived is not None else 0,
                        last_message_at_ms,
                        ts,
                        source,
                    ),
                )
            if started_tx:
                self.conn.execute("COMMIT")
            return conv_id
        except Exception:
            if started_tx:
                self.conn.execute("ROLLBACK")
            raise

    def upsert_group_conversation(
        self,
        *,
        group_id: str | bytes,
        name: str | None = None,
        description: str | None = None,
        is_member: bool | None = None,
        is_blocked: bool | None = None,
        is_archived: bool | None = None,
        members: list[dict[str, Any] | str] | None = None,
        last_message_at_ms: int | None = None,
        source: str = "live",
    ) -> str | None:
        norm_gid = normalize_group_id(group_id)
        if not norm_gid:
            return None
        conv_id = f"group:{norm_gid}"
        norm_name = _nonempty(name)
        norm_desc = _nonempty(description)
        members_json = json.dumps(members, separators=(",", ":")) if members is not None else None
        ts = now_ms()

        started_tx = not self._in_tx()
        if started_tx:
            self.conn.execute("BEGIN IMMEDIATE")
        try:
            existing = self.conn.execute(
                "SELECT * FROM conversations WHERE id = ?", (conv_id,)
            ).fetchone()
            if existing:
                new_last = existing["last_message_at_ms"]
                if last_message_at_ms is not None and (new_last is None or last_message_at_ms > new_last):
                    new_last = last_message_at_ms
                self.conn.execute(
                    """
                    UPDATE conversations SET
                        title = COALESCE(?, title),
                        description = COALESCE(?, description),
                        is_member = COALESCE(?, is_member),
                        is_blocked = COALESCE(?, is_blocked),
                        is_archived = COALESCE(?, is_archived),
                        members_json = COALESCE(?, members_json),
                        last_message_at_ms = ?,
                        updated_at_ms = ?,
                        source = ?
                    WHERE id = ?
                    """,
                    (
                        norm_name,
                        norm_desc,
                        int(is_member) if is_member is not None else None,
                        int(is_blocked) if is_blocked is not None else None,
                        int(is_archived) if is_archived is not None else None,
                        members_json,
                        new_last,
                        ts,
                        _combine_source(existing["source"], source),
                        conv_id,
                    ),
                )
            else:
                self.conn.execute(
                    """
                    INSERT INTO conversations (
                        id, kind, peer_uuid, peer_number, group_id, title, description,
                        is_member, is_blocked, is_archived, members_json,
                        last_message_at_ms, updated_at_ms, source
                    ) VALUES (?, 'group', NULL, NULL, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        conv_id,
                        norm_gid,
                        norm_name or norm_gid,
                        norm_desc,
                        int(is_member) if is_member is not None else None,
                        int(is_blocked) if is_blocked is not None else 0,
                        int(is_archived) if is_archived is not None else 0,
                        members_json,
                        last_message_at_ms,
                        ts,
                        source,
                    ),
                )
            if started_tx:
                self.conn.execute("COMMIT")
            return conv_id
        except Exception:
            if started_tx:
                self.conn.execute("ROLLBACK")
            raise

    def upsert_message(
        self,
        *,
        conversation_id: str,
        timestamp_ms: int,
        direction: str,
        received_at_ms: int | None = None,
        sender_uuid: str | None = None,
        sender_number: str | None = None,
        sender_name: str | None = None,
        body: str | None = None,
        quote_timestamp_ms: int | None = None,
        quote_author_uuid: str | None = None,
        quote_text: str | None = None,
        attachments: list[dict[str, Any]] | None = None,
        reactions: list[dict[str, Any]] | None = None,
        edited_at_ms: int | None = None,
        is_deleted: bool = False,
        is_view_once: bool = False,
        source: str = "live",
    ) -> str:
        """Insert or merge a message. Returns 'inserted' or 'deduplicated'."""
        if direction not in ("incoming", "outgoing"):
            raise ValueError(f"Invalid message direction: {direction!r}")

        resolved_uuid, resolved_num, contact_display = self.resolve_identity(
            uuid=sender_uuid, number=sender_number
        )
        if direction == "outgoing":
            self_uuid, self_num = self.get_self_identity()
            resolved_uuid = resolved_uuid or self_uuid
            resolved_num = resolved_num or self_num
            dedup_sender = "self"
        else:
            dedup_sender = resolved_uuid or resolved_num or "unknown"

        norm_sender_name = _nonempty(sender_name) or contact_display
        norm_quote_author = normalize_uuid(quote_author_uuid) or _nonempty(quote_author_uuid)
        attachments_json = json.dumps(attachments, separators=(",", ":")) if attachments else None
        reactions_json = json.dumps(reactions, separators=(",", ":")) if reactions else None
        ingested_at = now_ms()
        stored_body = "" if is_deleted else (body if body is not None else "")

        started_tx = not self._in_tx()
        if started_tx:
            self.conn.execute("BEGIN IMMEDIATE")
        try:
            existing = self.conn.execute(
                """
                SELECT id, body, sender_uuid, sender_number, sender_name,
                       received_at_ms, quote_timestamp_ms, quote_author_uuid, quote_text,
                       attachments_json, reactions_json, edited_at_ms, is_deleted,
                       is_view_once, source
                FROM messages
                WHERE conversation_id = ? AND timestamp_ms = ? AND direction = ? AND dedup_sender = ?
                """,
                (conversation_id, timestamp_ms, direction, dedup_sender),
            ).fetchone()

            if existing:
                merged_deleted = 1 if (existing["is_deleted"] or is_deleted) else 0
                if merged_deleted:
                    merged_body = ""
                elif edited_at_ms and (not existing["edited_at_ms"] or edited_at_ms >= existing["edited_at_ms"]):
                    merged_body = stored_body or existing["body"] or ""
                else:
                    merged_body = existing["body"] if existing["body"] else stored_body

                merged_edited = max(existing["edited_at_ms"] or 0, edited_at_ms or 0) or None
                merged_source = _combine_source(existing["source"], source)

                self.conn.execute(
                    """
                    UPDATE messages SET
                        received_at_ms = COALESCE(received_at_ms, ?),
                        sender_uuid = COALESCE(sender_uuid, ?),
                        sender_number = COALESCE(sender_number, ?),
                        sender_name = COALESCE(NULLIF(sender_name, ''), ?),
                        body = ?,
                        quote_timestamp_ms = COALESCE(quote_timestamp_ms, ?),
                        quote_author_uuid = COALESCE(quote_author_uuid, ?),
                        quote_text = COALESCE(quote_text, ?),
                        attachments_json = COALESCE(attachments_json, ?),
                        reactions_json = COALESCE(?, reactions_json),
                        edited_at_ms = ?,
                        is_deleted = ?,
                        is_view_once = MAX(is_view_once, ?),
                        source = ?
                    WHERE id = ?
                    """,
                    (
                        received_at_ms,
                        resolved_uuid,
                        resolved_num,
                        norm_sender_name,
                        merged_body,
                        quote_timestamp_ms,
                        norm_quote_author,
                        quote_text,
                        attachments_json,
                        reactions_json,
                        merged_edited,
                        merged_deleted,
                        int(is_view_once),
                        merged_source,
                        existing["id"],
                    ),
                )
                result = "deduplicated"
            else:
                self.conn.execute(
                    """
                    INSERT INTO messages (
                        conversation_id, timestamp_ms, received_at_ms, direction, dedup_sender,
                        sender_uuid, sender_number, sender_name, body,
                        quote_timestamp_ms, quote_author_uuid, quote_text,
                        attachments_json, reactions_json, edited_at_ms,
                        is_deleted, is_view_once, source, ingested_at_ms
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (
                        conversation_id,
                        timestamp_ms,
                        received_at_ms,
                        direction,
                        dedup_sender,
                        resolved_uuid,
                        resolved_num,
                        norm_sender_name,
                        stored_body,
                        quote_timestamp_ms,
                        norm_quote_author,
                        quote_text,
                        attachments_json,
                        reactions_json,
                        edited_at_ms,
                        int(is_deleted),
                        int(is_view_once),
                        source,
                        ingested_at,
                    ),
                )
                result = "inserted"

            self.conn.execute(
                """
                UPDATE conversations
                SET last_message_at_ms = CASE
                        WHEN last_message_at_ms IS NULL OR ? > last_message_at_ms THEN ?
                        ELSE last_message_at_ms
                    END,
                    updated_at_ms = ?
                WHERE id = ?
                """,
                (timestamp_ms, timestamp_ms, ingested_at, conversation_id),
            )

            if started_tx:
                self.conn.execute("COMMIT")
            return result
        except Exception:
            if started_tx:
                self.conn.execute("ROLLBACK")
            raise

    def apply_edit_message(
        self,
        *,
        conversation_id: str,
        target_timestamp_ms: int,
        new_body: str,
        edited_at_ms: int,
    ) -> bool:
        cur = self.conn.execute(
            """
            UPDATE messages
            SET body = ?, edited_at_ms = ?
            WHERE conversation_id = ? AND timestamp_ms = ? AND is_deleted = 0
            """,
            (new_body, edited_at_ms, conversation_id, target_timestamp_ms),
        )
        return cur.rowcount > 0

    def apply_remote_delete(
        self,
        *,
        conversation_id: str,
        target_timestamp_ms: int,
    ) -> bool:
        cur = self.conn.execute(
            """
            UPDATE messages
            SET is_deleted = 1, body = ''
            WHERE conversation_id = ? AND timestamp_ms = ?
            """,
            (conversation_id, target_timestamp_ms),
        )
        return cur.rowcount > 0

    def apply_reaction(
        self,
        *,
        conversation_id: str,
        target_timestamp_ms: int,
        emoji: str,
        reactor_id: str,
        is_remove: bool = False,
        timestamp_ms: int | None = None,
    ) -> bool:
        started_tx = not self._in_tx()
        if started_tx:
            self.conn.execute("BEGIN IMMEDIATE")
        try:
            row = self.conn.execute(
                "SELECT id, reactions_json FROM messages WHERE conversation_id = ? AND timestamp_ms = ?",
                (conversation_id, target_timestamp_ms),
            ).fetchone()
            if not row:
                if started_tx:
                    self.conn.execute("COMMIT")
                return False
            reactions: list[dict[str, Any]] = (
                json.loads(row["reactions_json"]) if row["reactions_json"] else []
            )
            reactions = [r for r in reactions if r.get("from") != reactor_id]
            if not is_remove:
                reactions.append(
                    {
                        "emoji": emoji,
                        "from": reactor_id,
                        "timestamp_ms": timestamp_ms or now_ms(),
                    }
                )
            self.conn.execute(
                "UPDATE messages SET reactions_json = ? WHERE id = ?",
                (json.dumps(reactions, separators=(",", ":")) if reactions else None, row["id"]),
            )
            if started_tx:
                self.conn.execute("COMMIT")
            return True
        except Exception:
            if started_tx:
                self.conn.execute("ROLLBACK")
            raise

    def resolve_conversation_id(self, identifier: str) -> str | None:
        """Resolve canonical ID, bare UUID, E.164 number, or bare group ID to conversations.id."""
        raw = identifier.strip()
        if not raw:
            return None

        direct = self.conn.execute("SELECT id FROM conversations WHERE id = ?", (raw,)).fetchone()
        if direct:
            return direct["id"]

        if raw.startswith("dm:"):
            inner = raw[3:]
        elif raw.startswith("group:"):
            norm_g = normalize_group_id(raw[6:])
            if norm_g:
                row = self.conn.execute(
                    "SELECT id FROM conversations WHERE group_id = ?", (norm_g,)
                ).fetchone()
                if row:
                    return row["id"]
            return None
        else:
            inner = raw

        norm_uuid = normalize_uuid(inner)
        if norm_uuid:
            row = self.conn.execute(
                "SELECT id FROM conversations WHERE peer_uuid = ? OR id = ?",
                (norm_uuid, f"dm:{norm_uuid}"),
            ).fetchone()
            if row:
                return row["id"]

        norm_num = normalize_phone(inner)
        if norm_num:
            row = self.conn.execute(
                "SELECT id FROM conversations WHERE peer_number = ? OR id = ?",
                (norm_num, f"dm:{norm_num}"),
            ).fetchone()
            if row:
                return row["id"]
            contact = self.lookup_contact(number=norm_num)
            if contact and contact["uuid"]:
                row = self.conn.execute(
                    "SELECT id FROM conversations WHERE id = ?",
                    (f"dm:{contact['uuid']}",),
                ).fetchone()
                if row:
                    return row["id"]

        norm_g = normalize_group_id(inner)
        if norm_g:
            row = self.conn.execute(
                "SELECT id FROM conversations WHERE group_id = ?", (norm_g,)
            ).fetchone()
            if row:
                return row["id"]

        return None

    def get_conversation(self, conversation_id: str) -> dict[str, Any] | None:
        resolved = self.resolve_conversation_id(conversation_id)
        if not resolved:
            return None
        row = self.conn.execute("SELECT * FROM conversations WHERE id = ?", (resolved,)).fetchone()
        if not row:
            return None
        return self._format_conversation(row)

    def _format_conversation(
        self,
        row: sqlite3.Row,
        *,
        message_count: int | None = None,
        last_msg: sqlite3.Row | None = None,
    ) -> dict[str, Any]:
        out: dict[str, Any] = {
            "conversation_id": row["id"],
            "kind": row["kind"],
            "title": row["title"] or row["peer_number"] or row["peer_uuid"] or row["group_id"],
            "peer_uuid": row["peer_uuid"],
            "peer_number": row["peer_number"],
            "group_id": row["group_id"],
            "is_archived": bool(row["is_archived"]),
            "is_blocked": bool(row["is_blocked"]),
            "last_message_at": ms_to_iso(row["last_message_at_ms"]),
            "last_message_at_ms": row["last_message_at_ms"],
            "source": row["source"],
        }
        if row["kind"] == "group":
            out["description"] = row["description"]
            out["is_member"] = None if row["is_member"] is None else bool(row["is_member"])
        if message_count is not None:
            out["message_count"] = message_count
        if last_msg is not None:
            preview = (last_msg["body"] or "").strip()
            if len(preview) > 200:
                preview = preview[:197] + "..."
            out["last_message_direction"] = last_msg["direction"]
            out["last_message_sender"] = (
                last_msg["sender_name"] or last_msg["sender_number"] or last_msg["sender_uuid"]
            )
            out["last_message_preview"] = preview
        return out

    def list_conversations(
        self,
        *,
        kind: str = "all",
        query: str | None = None,
        since_ms: int | None = None,
        limit: int = 50,
        offset: int = 0,
    ) -> list[dict[str, Any]]:
        if kind not in ("all", "dm", "group"):
            raise ValueError("kind must be 'all', 'dm', or 'group'.")
        limit = max(1, min(int(limit), 200))
        offset = max(0, int(offset))

        clauses = []
        params: list[Any] = []
        if kind != "all":
            clauses.append("c.kind = ?")
            params.append(kind)
        if since_ms is not None:
            clauses.append("c.last_message_at_ms >= ?")
            params.append(since_ms)
        if _nonempty(query):
            like = f"%{query.strip()}%"
            clauses.append(
                "(c.title LIKE ? COLLATE NOCASE OR c.peer_number LIKE ? COLLATE NOCASE "
                "OR c.peer_uuid LIKE ? COLLATE NOCASE OR c.description LIKE ? COLLATE NOCASE)"
            )
            params.extend([like, like, like, like])

        where_sql = ("WHERE " + " AND ".join(clauses)) if clauses else ""
        rows = self.conn.execute(
            f"""
            SELECT c.*,
                   (SELECT COUNT(*) FROM messages m WHERE m.conversation_id = c.id AND m.is_deleted = 0) AS msg_count
            FROM conversations c
            {where_sql}
            ORDER BY (c.last_message_at_ms IS NULL) ASC, c.last_message_at_ms DESC, c.updated_at_ms DESC
            LIMIT ? OFFSET ?
            """,
            (*params, limit, offset),
        ).fetchall()

        results = []
        for row in rows:
            last_msg = self.conn.execute(
                """
                SELECT direction, sender_name, sender_number, sender_uuid, body
                FROM messages
                WHERE conversation_id = ? AND is_deleted = 0
                ORDER BY timestamp_ms DESC, id DESC
                LIMIT 1
                """,
                (row["id"],),
            ).fetchone()
            results.append(
                self._format_conversation(
                    row, message_count=row["msg_count"], last_msg=last_msg
                )
            )
        return results

    def _format_message(self, row: sqlite3.Row, *, include_conversation: bool = False) -> dict[str, Any]:
        item: dict[str, Any] = {
            "id": row["id"],
            "timestamp": ms_to_iso(row["timestamp_ms"]),
            "timestamp_ms": row["timestamp_ms"],
            "direction": row["direction"],
            "sender_name": row["sender_name"] or row["sender_number"] or row["sender_uuid"],
            "sender_uuid": row["sender_uuid"],
            "sender_number": row["sender_number"],
            "body": row["body"] or "",
            "is_deleted": bool(row["is_deleted"]),
            "source": row["source"],
        }
        if include_conversation:
            item["conversation_id"] = row["conversation_id"]
            if "conversation_title" in row.keys():
                item["conversation_title"] = row["conversation_title"]
            if "conversation_kind" in row.keys():
                item["conversation_kind"] = row["conversation_kind"]
        if row["edited_at_ms"] is not None:
            item["edited_at"] = ms_to_iso(row["edited_at_ms"])
        if row["quote_timestamp_ms"] is not None or row["quote_text"]:
            item["quote"] = {
                "timestamp_ms": row["quote_timestamp_ms"],
                "author_uuid": row["quote_author_uuid"],
                "text": row["quote_text"],
            }
        if row["attachments_json"]:
            try:
                item["attachments"] = json.loads(row["attachments_json"])
            except json.JSONDecodeError:
                pass
        if row["reactions_json"]:
            try:
                item["reactions"] = json.loads(row["reactions_json"])
            except json.JSONDecodeError:
                pass
        return item

    def read_messages(
        self,
        *,
        conversation_id: str,
        since_ms: int | None = None,
        until_ms: int | None = None,
        limit: int = 50,
        order: str = "asc",
        include_deleted: bool = False,
    ) -> dict[str, Any]:
        if order not in ("asc", "desc"):
            raise ValueError("order must be 'asc' or 'desc'.")
        limit = max(1, min(int(limit), 500))

        resolved = self.resolve_conversation_id(conversation_id)
        if not resolved:
            raise KeyError("Conversation not found.")

        conv = self.get_conversation(resolved)
        clauses = ["conversation_id = ?"]
        params: list[Any] = [resolved]
        if not include_deleted:
            clauses.append("is_deleted = 0")
        if since_ms is not None:
            clauses.append("timestamp_ms >= ?")
            params.append(since_ms)
        if until_ms is not None:
            clauses.append("timestamp_ms <= ?")
            params.append(until_ms)

        where_sql = " AND ".join(clauses)
        # Select the most recent `limit` messages within the window so reading a long
        # conversation without `since` returns the newest context, then order as requested.
        rows = self.conn.execute(
            f"""
            SELECT * FROM messages
            WHERE {where_sql}
            ORDER BY timestamp_ms DESC, id DESC
            LIMIT ?
            """,
            (*params, limit + 1),
        ).fetchall()

        has_more = len(rows) > limit
        rows = rows[:limit]
        if order == "asc":
            rows = list(reversed(rows))

        return {
            "conversation": conv,
            "count": len(rows),
            "has_more": has_more,
            "messages": [self._format_message(r) for r in rows],
        }

    def search_messages(
        self,
        *,
        query: str,
        conversation_id: str | None = None,
        direction: str = "all",
        since_ms: int | None = None,
        until_ms: int | None = None,
        limit: int = 50,
    ) -> list[dict[str, Any]]:
        cleaned = query.strip() if isinstance(query, str) else ""
        if not cleaned:
            raise ValueError("query must be a non-empty string.")
        if direction not in ("all", "incoming", "outgoing"):
            raise ValueError("direction must be 'all', 'incoming', or 'outgoing'.")
        limit = max(1, min(int(limit), 200))

        resolved_conv: str | None = None
        if conversation_id:
            resolved_conv = self.resolve_conversation_id(conversation_id)
            if not resolved_conv:
                return []

        clauses = ["m.is_deleted = 0"]
        params: list[Any] = []
        if resolved_conv:
            clauses.append("m.conversation_id = ?")
            params.append(resolved_conv)
        if direction != "all":
            clauses.append("m.direction = ?")
            params.append(direction)
        if since_ms is not None:
            clauses.append("m.timestamp_ms >= ?")
            params.append(since_ms)
        if until_ms is not None:
            clauses.append("m.timestamp_ms <= ?")
            params.append(until_ms)

        fts_expr = _build_fts_query(cleaned)
        rows: list[sqlite3.Row] = []
        if fts_expr:
            try:
                rows = self.conn.execute(
                    f"""
                    SELECT m.*, c.title AS conversation_title, c.kind AS conversation_kind
                    FROM messages_fts f
                    JOIN messages m ON m.id = f.rowid
                    JOIN conversations c ON c.id = m.conversation_id
                    WHERE messages_fts MATCH ? AND {' AND '.join(clauses)}
                    ORDER BY m.timestamp_ms DESC, m.id DESC
                    LIMIT ?
                    """,
                    (fts_expr, *params, limit),
                ).fetchall()
            except sqlite3.OperationalError:
                rows = []

        if not rows:
            # Substring fallback (covers punctuation-only or partial-token queries).
            like = f"%{cleaned}%"
            rows = self.conn.execute(
                f"""
                SELECT m.*, c.title AS conversation_title, c.kind AS conversation_kind
                FROM messages m
                JOIN conversations c ON c.id = m.conversation_id
                WHERE m.body LIKE ? COLLATE NOCASE AND {' AND '.join(clauses)}
                ORDER BY m.timestamp_ms DESC, m.id DESC
                LIMIT ?
                """,
                (like, *params, limit),
            ).fetchall()

        return [self._format_message(r, include_conversation=True) for r in rows]

    def list_contacts(
        self,
        *,
        query: str | None = None,
        limit: int = 100,
    ) -> list[dict[str, Any]]:
        limit = max(1, min(int(limit), 500))
        clauses = []
        params: list[Any] = []
        if _nonempty(query):
            like = f"%{query.strip()}%"
            clauses.append(
                "(name LIKE ? COLLATE NOCASE OR profile_name LIKE ? COLLATE NOCASE "
                "OR given_name LIKE ? COLLATE NOCASE OR family_name LIKE ? COLLATE NOCASE "
                "OR username LIKE ? COLLATE NOCASE OR number LIKE ? COLLATE NOCASE "
                "OR uuid LIKE ? COLLATE NOCASE)"
            )
            params.extend([like] * 7)
        where_sql = ("WHERE " + " AND ".join(clauses)) if clauses else ""
        rows = self.conn.execute(
            f"""
            SELECT * FROM contacts
            {where_sql}
            ORDER BY LOWER(COALESCE(NULLIF(name, ''), NULLIF(profile_name, ''), NULLIF(given_name, ''), number, uuid)) ASC
            LIMIT ?
            """,
            (*params, limit),
        ).fetchall()

        out = []
        for r in rows:
            display = _best_display_name(
                name=r["name"],
                profile_name=r["profile_name"],
                given_name=r["given_name"],
                family_name=r["family_name"],
                username=r["username"],
                number=r["number"],
                uuid=r["uuid"],
            )
            conv_key = r["uuid"] or r["number"]
            out.append(
                {
                    "id": r["id"],
                    "conversation_id": f"dm:{conv_key}" if conv_key else None,
                    "display_name": display,
                    "name": r["name"],
                    "profile_name": r["profile_name"],
                    "username": r["username"],
                    "number": r["number"],
                    "uuid": r["uuid"],
                    "is_blocked": bool(r["is_blocked"]),
                    "source": r["source"],
                }
            )
        return out

    def list_groups(
        self,
        *,
        query: str | None = None,
        member_only: bool = False,
        limit: int = 100,
    ) -> list[dict[str, Any]]:
        limit = max(1, min(int(limit), 500))
        clauses = ["kind = 'group'"]
        params: list[Any] = []
        if member_only:
            clauses.append("(is_member = 1 OR is_member IS NULL)")
        if _nonempty(query):
            like = f"%{query.strip()}%"
            clauses.append("(title LIKE ? COLLATE NOCASE OR description LIKE ? COLLATE NOCASE)")
            params.extend([like, like])

        rows = self.conn.execute(
            f"""
            SELECT * FROM conversations
            WHERE {' AND '.join(clauses)}
            ORDER BY (last_message_at_ms IS NULL) ASC, last_message_at_ms DESC, LOWER(COALESCE(title, group_id)) ASC
            LIMIT ?
            """,
            (*params, limit),
        ).fetchall()

        out = []
        for r in rows:
            raw_members = json.loads(r["members_json"]) if r["members_json"] else []
            enriched_members = []
            for m in raw_members:
                if isinstance(m, dict):
                    muuid = normalize_uuid(m.get("uuid"))
                    mnum = normalize_phone(m.get("number"))
                    ruuid, rnum, rname = self.resolve_identity(uuid=muuid, number=mnum)
                    enriched_members.append(
                        {
                            "uuid": ruuid,
                            "number": rnum,
                            "display_name": rname or rnum or ruuid,
                        }
                    )
                elif isinstance(m, str):
                    muuid = normalize_uuid(m)
                    mnum = normalize_phone(m)
                    ruuid, rnum, rname = self.resolve_identity(uuid=muuid, number=mnum)
                    enriched_members.append(
                        {
                            "uuid": ruuid,
                            "number": rnum,
                            "display_name": rname or rnum or ruuid or m,
                        }
                    )
            out.append(
                {
                    "conversation_id": r["id"],
                    "group_id": r["group_id"],
                    "name": r["title"],
                    "description": r["description"],
                    "is_member": None if r["is_member"] is None else bool(r["is_member"]),
                    "is_blocked": bool(r["is_blocked"]),
                    "members": enriched_members,
                    "last_message_at": ms_to_iso(r["last_message_at_ms"]),
                    "source": r["source"],
                }
            )
        return out

    def get_stats(self) -> dict[str, Any]:
        counts = self.conn.execute(
            """
            SELECT
                (SELECT COUNT(*) FROM conversations) AS conversations,
                (SELECT COUNT(*) FROM conversations WHERE kind = 'group') AS groups,
                (SELECT COUNT(*) FROM contacts) AS contacts,
                (SELECT COUNT(*) FROM messages WHERE is_deleted = 0) AS messages,
                (SELECT COUNT(*) FROM messages WHERE is_deleted = 0 AND source IN ('live', 'both')) AS live_messages,
                (SELECT COUNT(*) FROM messages WHERE is_deleted = 0 AND source IN ('backfill', 'both')) AS backfill_messages,
                (SELECT MAX(timestamp_ms) FROM messages WHERE is_deleted = 0) AS latest_ts
            """
        ).fetchone()
        last_live_sync = self.get_metadata("last_live_sync_ms")
        last_backfill = self.get_metadata("last_backfill_at_ms")
        return {
            "conversation_count": counts["conversations"],
            "group_count": counts["groups"],
            "contact_count": counts["contacts"],
            "message_count": counts["messages"],
            "live_message_count": counts["live_messages"],
            "backfill_message_count": counts["backfill_messages"],
            "latest_message_at": ms_to_iso(counts["latest_ts"]),
            "last_live_sync_at": ms_to_iso(int(last_live_sync)) if last_live_sync else None,
            "last_backfill_at": ms_to_iso(int(last_backfill)) if last_backfill else None,
        }
