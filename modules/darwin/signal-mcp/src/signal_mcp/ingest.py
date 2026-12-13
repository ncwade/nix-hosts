"""Always-on durable ingestor daemon for signal-cli JSON-RPC notifications.

Connects to signal-cli's UNIX socket, subscribes to incoming envelopes (including
syncMessage.sentMessage from linked devices), persists every message durably in
SQLite WAL, and periodically refreshes contacts and groups.

Privacy invariant: never log message bodies, queries, contact names, or phone numbers.
"""

from __future__ import annotations

import logging
import os
import signal
import socket
import sys
import time
from pathlib import Path
from typing import Any

from .rpc import SignalRpcClient, SignalRpcError, extract_account_ids
from .store import SignalStore, normalize_group_id, normalize_phone, normalize_uuid, now_ms

logger = logging.getLogger("signal_mcp.ingest")


def _extract_attachments(raw_list: Any) -> list[dict[str, Any]] | None:
    if not isinstance(raw_list, list) or not raw_list:
        return None
    out: list[dict[str, Any]] = []
    for att in raw_list:
        if not isinstance(att, dict):
            continue
        meta: dict[str, Any] = {}
        for src_key, dst_key in (
            ("contentType", "content_type"),
            ("filename", "filename"),
            ("fileName", "filename"),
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


def _extract_quote(raw_quote: Any) -> tuple[int | None, str | None, str | None]:
    if not isinstance(raw_quote, dict):
        return None, None, None
    ts = raw_quote.get("id") or raw_quote.get("timestamp")
    ts_int = int(ts) if isinstance(ts, (int, float)) else None
    author = (
        normalize_uuid(raw_quote.get("authorUuid"))
        or normalize_uuid(raw_quote.get("authorAci"))
        or normalize_uuid(raw_quote.get("author"))
        or normalize_phone(raw_quote.get("authorNumber"))
        or normalize_phone(raw_quote.get("author"))
    )
    text = raw_quote.get("text")
    return ts_int, author, text if isinstance(text, str) else None


def _extract_group_id(payload: dict[str, Any]) -> tuple[str | None, str | None]:
    group_info = payload.get("groupInfo") or payload.get("groupV2")
    if not isinstance(group_info, dict):
        return None, None
    gid = normalize_group_id(group_info.get("groupId") or group_info.get("id"))
    gname = group_info.get("groupName") or group_info.get("name")
    return gid, (gname if isinstance(gname, str) and gname.strip() else None)


def _ingest_message_payload(
    store: SignalStore,
    *,
    payload: dict[str, Any],
    direction: str,
    sender_uuid: str | None,
    sender_number: str | None,
    sender_name: str | None,
    peer_uuid: str | None,
    peer_number: str | None,
    peer_name: str | None,
    envelope_ts: int | None,
    received_at_ms: int | None,
    source: str = "live",
) -> bool:
    """Process a dataMessage or sentMessage payload into SignalStore."""
    gid, gname = _extract_group_id(payload)
    if gid:
        conv_id = store.upsert_group_conversation(group_id=gid, name=gname, source=source)
    else:
        conv_id = store.upsert_dm_conversation(
            peer_uuid=peer_uuid,
            peer_number=peer_number,
            title=peer_name,
            source=source,
        )
    if not conv_id:
        return False

    # Handle remote delete inside dataMessage/sentMessage
    remote_del = payload.get("remoteDelete")
    if isinstance(remote_del, dict) and isinstance(remote_del.get("timestamp"), (int, float)):
        store.apply_remote_delete(
            conversation_id=conv_id,
            target_timestamp_ms=int(remote_del["timestamp"]),
        )
        return True

    # Handle reaction inside dataMessage/sentMessage
    reaction = payload.get("reaction")
    if isinstance(reaction, dict) and isinstance(reaction.get("targetSentTimestamp"), (int, float)):
        emoji = str(reaction.get("emoji") or "")
        is_remove = bool(reaction.get("isRemove", False))
        reactor = (
            sender_uuid
            or sender_number
            or ("self" if direction == "outgoing" else "unknown")
        )
        ts = payload.get("timestamp") or envelope_ts
        store.apply_reaction(
            conversation_id=conv_id,
            target_timestamp_ms=int(reaction["targetSentTimestamp"]),
            emoji=emoji,
            reactor_id=reactor,
            is_remove=is_remove,
            timestamp_ms=int(ts) if isinstance(ts, (int, float)) else None,
        )
        return True

    body = payload.get("message")
    attachments = _extract_attachments(payload.get("attachments"))
    quote_ts, quote_author, quote_text = _extract_quote(payload.get("quote"))
    is_view_once = bool(payload.get("viewOnce", False))
    ts = payload.get("timestamp") or envelope_ts
    if not isinstance(ts, (int, float)):
        return False

    # Skip empty bookkeeping dataMessages (e.g. timer updates with no text/attachments/quote)
    if body is None and not attachments and quote_ts is None and not is_view_once:
        return False

    store.upsert_message(
        conversation_id=conv_id,
        timestamp_ms=int(ts),
        received_at_ms=received_at_ms,
        direction=direction,
        sender_uuid=sender_uuid,
        sender_number=sender_number,
        sender_name=sender_name,
        body=body if isinstance(body, str) else "",
        quote_timestamp_ms=quote_ts,
        quote_author_uuid=quote_author,
        quote_text=quote_text,
        attachments=attachments,
        is_view_once=is_view_once,
        source=source,
    )
    return True


def ingest_envelope(store: SignalStore, params: dict[str, Any]) -> bool:
    """Ingest a single signal-cli `receive` JSON-RPC notification params object."""
    if not isinstance(params, dict):
        return False
    envelope = params.get("envelope")
    if not isinstance(envelope, dict):
        return False

    account_num = normalize_phone(params.get("account"))
    if account_num:
        store.set_self_identity(number=account_num)

    src_uuid = normalize_uuid(envelope.get("sourceUuid") or envelope.get("source"))
    src_num = normalize_phone(envelope.get("sourceNumber") or envelope.get("source"))
    src_name = envelope.get("sourceName")
    if not isinstance(src_name, str) or not src_name.strip():
        src_name = None

    env_ts = envelope.get("timestamp")
    env_ts_int = int(env_ts) if isinstance(env_ts, (int, float)) else None
    srv_ts = envelope.get("serverReceivedTimestamp") or envelope.get("serverTimestamp")
    received_at_ms = int(srv_ts) if isinstance(srv_ts, (int, float)) else now_ms()

    # Keep contact profile name fresh when observed on incoming envelopes.
    if (src_uuid or src_num) and src_name:
        self_uuid, self_num = store.get_self_identity()
        is_self = (src_uuid and self_uuid and src_uuid == self_uuid) or (
            src_num and self_num and src_num == self_num
        )
        if not is_self:
            store.upsert_contact(
                uuid=src_uuid,
                number=src_num,
                profile_name=src_name,
                source="live",
            )

    # 1. Standard incoming dataMessage
    data_msg = envelope.get("dataMessage")
    if isinstance(data_msg, dict):
        return _ingest_message_payload(
            store,
            payload=data_msg,
            direction="incoming",
            sender_uuid=src_uuid,
            sender_number=src_num,
            sender_name=src_name,
            peer_uuid=src_uuid,
            peer_number=src_num,
            peer_name=src_name,
            envelope_ts=env_ts_int,
            received_at_ms=received_at_ms,
        )

    # 2. Incoming editMessage
    edit_msg = envelope.get("editMessage")
    if isinstance(edit_msg, dict):
        target_ts = edit_msg.get("targetSentTimestamp")
        edited_data = edit_msg.get("dataMessage")
        if isinstance(target_ts, (int, float)) and isinstance(edited_data, dict):
            gid, gname = _extract_group_id(edited_data)
            conv_id = (
                store.upsert_group_conversation(group_id=gid, name=gname, source="live")
                if gid
                else store.upsert_dm_conversation(
                    peer_uuid=src_uuid, peer_number=src_num, title=src_name, source="live"
                )
            )
            if conv_id and isinstance(edited_data.get("message"), str):
                edited_ts = edited_data.get("timestamp") or env_ts_int or now_ms()
                updated = store.apply_edit_message(
                    conversation_id=conv_id,
                    target_timestamp_ms=int(target_ts),
                    new_body=edited_data["message"],
                    edited_at_ms=int(edited_ts),
                )
                if not updated:
                    # Target wasn't in store yet; insert edited body at target_ts
                    store.upsert_message(
                        conversation_id=conv_id,
                        timestamp_ms=int(target_ts),
                        received_at_ms=received_at_ms,
                        direction="incoming",
                        sender_uuid=src_uuid,
                        sender_number=src_num,
                        sender_name=src_name,
                        body=edited_data["message"],
                        edited_at_ms=int(edited_ts),
                        source="live",
                    )
                return True

    # 3. Synced outgoing message (sent from phone or Signal Desktop)
    sync_msg = envelope.get("syncMessage")
    if isinstance(sync_msg, dict):
        sent_msg = sync_msg.get("sentMessage")
        if isinstance(sent_msg, dict):
            self_uuid, self_num = store.get_self_identity()
            if src_uuid and not self_uuid:
                store.set_self_identity(uuid=src_uuid)
                self_uuid = src_uuid
            if src_num and not self_num:
                store.set_self_identity(number=src_num)
                self_num = src_num

            dest_uuid = normalize_uuid(sent_msg.get("destinationUuid") or sent_msg.get("destination"))
            dest_num = normalize_phone(sent_msg.get("destinationNumber") or sent_msg.get("destination"))

            # Outgoing edit inside syncMessage.sentMessage.editMessage
            sent_edit = sent_msg.get("editMessage")
            if isinstance(sent_edit, dict):
                target_ts = sent_edit.get("targetSentTimestamp")
                edited_data = sent_edit.get("dataMessage")
                if isinstance(target_ts, (int, float)) and isinstance(edited_data, dict):
                    gid, gname = _extract_group_id(edited_data)
                    if not gid:
                        gid, gname = _extract_group_id(sent_msg)
                    conv_id = (
                        store.upsert_group_conversation(group_id=gid, name=gname, source="live")
                        if gid
                        else store.upsert_dm_conversation(
                            peer_uuid=dest_uuid or self_uuid,
                            peer_number=dest_num or self_num,
                            source="live",
                        )
                    )
                    if conv_id and isinstance(edited_data.get("message"), str):
                        edited_ts = sent_msg.get("timestamp") or env_ts_int or now_ms()
                        store.apply_edit_message(
                            conversation_id=conv_id,
                            target_timestamp_ms=int(target_ts),
                            new_body=edited_data["message"],
                            edited_at_ms=int(edited_ts),
                        )
                        return True

            return _ingest_message_payload(
                store,
                payload=sent_msg,
                direction="outgoing",
                sender_uuid=self_uuid or src_uuid,
                sender_number=self_num or src_num or account_num,
                sender_name="Me",
                peer_uuid=dest_uuid or self_uuid,
                peer_number=dest_num or self_num,
                peer_name=None,
                envelope_ts=env_ts_int,
                received_at_ms=received_at_ms,
            )

    return False


def sync_contacts_and_groups(
    client: SignalRpcClient,
    store: SignalStore,
    account: str | None,
    *,
    on_notification: Any = None,
) -> tuple[int, int]:
    """Sync contacts and groups from signal-cli JSON-RPC into SignalStore."""
    base_params: dict[str, Any] = {}
    if account:
        base_params["account"] = account

    contact_count = 0
    group_count = 0

    contacts_params = dict(base_params)
    contacts_params["allRecipients"] = True
    try:
        contacts = client.call("listContacts", contacts_params, on_notification=on_notification)
    except SignalRpcError:
        contacts = client.call("listContacts", base_params, on_notification=on_notification)

    if isinstance(contacts, list):
        for item in contacts:
            if not isinstance(item, dict):
                continue
            profile = item.get("profile") if isinstance(item.get("profile"), dict) else {}
            given = item.get("givenName") or profile.get("givenName")
            family = item.get("familyName") or profile.get("familyName")
            profile_full = item.get("profileName")
            if not profile_full and (given or family):
                profile_full = " ".join(p for p in (given, family) if isinstance(p, str) and p.strip())
            cid = store.upsert_contact(
                uuid=item.get("uuid"),
                number=item.get("number"),
                username=item.get("username"),
                name=item.get("name") or item.get("nickName"),
                profile_name=profile_full,
                given_name=given,
                family_name=family,
                is_blocked=item.get("isBlocked") if isinstance(item.get("isBlocked"), bool) else None,
                source="live",
            )
            if cid:
                contact_count += 1

    groups = client.call("listGroups", base_params, on_notification=on_notification)
    if isinstance(groups, list):
        for grp in groups:
            if not isinstance(grp, dict):
                continue
            gid = grp.get("id")
            if not gid:
                continue
            members_raw = grp.get("members") if isinstance(grp.get("members"), list) else None
            conv_id = store.upsert_group_conversation(
                group_id=gid,
                name=grp.get("name"),
                description=grp.get("description"),
                is_member=grp.get("isMember") if isinstance(grp.get("isMember"), bool) else None,
                is_blocked=grp.get("isBlocked") if isinstance(grp.get("isBlocked"), bool) else None,
                members=members_raw,
                source="live",
            )
            if conv_id:
                group_count += 1

    store.set_metadata("last_live_sync_ms", str(now_ms()))
    return contact_count, group_count


def run_ingestor(
    *,
    socket_path: str | Path,
    db_path: str | Path,
    configured_account: str | None = None,
    sync_interval_seconds: int = 300,
) -> None:
    stop = False

    def _handle_stop(signum: int, _frame: Any) -> None:
        nonlocal stop
        logger.info("Received signal %d; shutting down ingestor.", signum)
        stop = True

    signal.signal(signal.SIGTERM, _handle_stop)
    signal.signal(signal.SIGINT, _handle_stop)

    store = SignalStore(db_path)
    backoff = 2.0
    try:
        while not stop:
            sock_p = Path(socket_path).expanduser()
            if not sock_p.exists():
                logger.info("Waiting for signal-cli socket.")
                time.sleep(min(backoff, 15.0))
                backoff = min(backoff * 1.5, 15.0)
                continue

            client = SignalRpcClient(sock_p, timeout=30.0)
            try:
                client.connect()
                backoff = 2.0
                logger.info("Connected to signal-cli daemon socket.")

                ingested_since_log = 0

                def _handle_notif(msg: dict[str, Any]) -> None:
                    nonlocal ingested_since_log
                    if msg.get("method") == "receive":
                        if ingest_envelope(store, msg.get("params") or {}):
                            ingested_since_log += 1

                subscribed_accounts: set[str] = set()
                last_account_poll = 0.0
                last_sync = 0.0

                def _ensure_accounts_and_sync(force_sync: bool = False) -> None:
                    nonlocal last_account_poll, last_sync, subscribed_accounts
                    now_mono = time.monotonic()
                    accounts_changed = False

                    if force_sync or (now_mono - last_account_poll) >= 15.0:
                        last_account_poll = now_mono
                        raw_accts = client.call("listAccounts", on_notification=_handle_notif)
                        accts = extract_account_ids(raw_accts)
                        if configured_account:
                            active_keys = [configured_account]
                        else:
                            active_keys = [a["number"] or a["uuid"] for a in accts if a["number"] or a["uuid"]]

                        for a in accts:
                            store.set_self_identity(uuid=a.get("uuid"), number=a.get("number"))

                        new_set = set(active_keys)
                        for acct in sorted(new_set - subscribed_accounts):
                            client.call(
                                "subscribeReceive",
                                {"account": acct},
                                on_notification=_handle_notif,
                            )
                            subscribed_accounts.add(acct)
                            accounts_changed = True
                            logger.info("Subscribed to live receive stream for linked account.")

                        if not new_set and subscribed_accounts:
                            subscribed_accounts.clear()

                    if subscribed_accounts and (
                        force_sync
                        or accounts_changed
                        or (now_mono - last_sync) >= max(30, sync_interval_seconds)
                    ):
                        last_sync = now_mono
                        for acct in sorted(subscribed_accounts):
                            try:
                                c_cnt, g_cnt = sync_contacts_and_groups(
                                    client, store, acct, on_notification=_handle_notif
                                )
                                logger.info(
                                    "Synced metadata from signal-cli: contacts=%d groups=%d",
                                    c_cnt,
                                    g_cnt,
                                )
                            except SignalRpcError as exc:
                                logger.warning("Metadata sync failed (code=%s).", exc.code)

                _ensure_accounts_and_sync(force_sync=True)
                client.set_timeout(5.0)

                while not stop:
                    try:
                        msg = client.read_message()
                    except socket.timeout:
                        if ingested_since_log > 0:
                            logger.info("Persisted %d live message event(s).", ingested_since_log)
                            ingested_since_log = 0
                        client.set_timeout(30.0)
                        _ensure_accounts_and_sync(force_sync=False)
                        client.set_timeout(5.0)
                        continue

                    if msg is None:
                        logger.warning("signal-cli socket closed; reconnecting.")
                        break
                    if msg:
                        _handle_notif(msg)
            except (OSError, SignalRpcError) as exc:
                logger.warning("signal-cli ingestor transport error (%s); retrying.", type(exc).__name__)
                time.sleep(min(backoff, 30.0))
                backoff = min(backoff * 1.5, 30.0)
            finally:
                client.close()
    finally:
        store.close()


def main() -> None:
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
        stream=sys.stderr,
    )
    socket_path = os.environ.get(
        "SIGNAL_MCP_SOCKET_PATH",
        str(Path.home() / ".local/state/signal-mcp/signal-cli.sock"),
    )
    db_path = os.environ.get(
        "SIGNAL_MCP_DB_PATH",
        str(Path.home() / ".local/state/signal-mcp/messages.db"),
    )
    account = os.environ.get("SIGNAL_MCP_ACCOUNT") or None
    sync_interval = int(os.environ.get("SIGNAL_MCP_SYNC_INTERVAL_SECONDS", "300"))
    run_ingestor(
        socket_path=socket_path,
        db_path=db_path,
        configured_account=account,
        sync_interval_seconds=sync_interval,
    )


if __name__ == "__main__":
    main()
