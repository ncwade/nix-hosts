"""Stdio MCP JSON-RPC 2.0 server backed by the durable Signal SQLite store.

Designed to run behind mcp-proxy (Streamable HTTP on 127.0.0.1 -> Tailscale Service),
matching sungrave's apple-pim deployment.

Safety & Privacy invariants:
- `send_message` is DISABLED by default behind `SIGNAL_MCP_ENABLE_SEND`. When disabled,
  it is neither advertised in `tools/list` nor executable via `tools/call`.
- Never log message bodies, queries, contact names, or phone numbers anywhere.
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path
from typing import Any

from . import __version__
from .rpc import SignalRpcError, extract_account_ids, rpc_call_once
from .store import SignalStore, normalize_group_id, normalize_phone, normalize_uuid, now_ms, parse_time_filter

SERVER_NAME = "signal-mcp"
SUPPORTED_PROTOCOL_VERSIONS = ("2025-03-26", "2024-11-05")


def is_send_enabled() -> bool:
    raw = os.environ.get("SIGNAL_MCP_ENABLE_SEND", "0").strip().lower()
    return raw in ("1", "true", "yes", "on")


READ_ONLY_ANNOTATIONS = {
    "readOnlyHint": True,
    "destructiveHint": False,
    "idempotentHint": True,
    "openWorldHint": False,
}

SEND_ANNOTATIONS = {
    "readOnlyHint": False,
    "destructiveHint": True,
    "idempotentHint": False,
    "openWorldHint": True,
}


BASE_TOOLS: list[dict[str, Any]] = [
    {
        "name": "list_conversations",
        "description": (
            "List Signal direct-message and group conversations ordered by most recent activity, "
            "with message counts and a short preview of the latest message."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "kind": {
                    "type": "string",
                    "enum": ["all", "dm", "group"],
                    "description": "Filter by conversation kind (default: 'all').",
                },
                "query": {
                    "type": "string",
                    "description": "Optional case-insensitive substring filter on conversation title, number, or description.",
                },
                "since": {
                    "type": ["string", "integer"],
                    "description": "Only return conversations with activity at or after this ISO-8601 timestamp/date or epoch ms.",
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 200,
                    "description": "Maximum number of conversations to return (default: 50, max: 200).",
                },
                "offset": {
                    "type": "integer",
                    "minimum": 0,
                    "description": "Pagination offset (default: 0).",
                },
            },
        },
        "annotations": READ_ONLY_ANNOTATIONS,
    },
    {
        "name": "read_messages",
        "description": (
            "Read messages from a Signal conversation with optional time filters. "
            "Selects the most recent `limit` messages within `[since, until]` and returns them "
            "in chronological order (`order='asc'`) by default."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "conversation_id": {
                    "type": "string",
                    "description": "Conversation ID (e.g. 'dm:<uuid>', 'group:<base64>'), or a peer phone number (+1...), UUID, or group ID.",
                },
                "since": {
                    "type": ["string", "integer"],
                    "description": "Include messages at or after this ISO-8601 timestamp/date or epoch ms.",
                },
                "until": {
                    "type": ["string", "integer"],
                    "description": "Include messages at or before this ISO-8601 timestamp/date or epoch ms.",
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 500,
                    "description": "Maximum number of messages to return (default: 50, max: 500).",
                },
                "order": {
                    "type": "string",
                    "enum": ["asc", "desc"],
                    "description": "Return order: 'asc' (oldest-to-newest, default) or 'desc' (newest-to-oldest).",
                },
                "include_deleted": {
                    "type": "boolean",
                    "description": "Include remotely deleted messages as tombstones (default: false).",
                },
            },
            "required": ["conversation_id"],
        },
        "annotations": READ_ONLY_ANNOTATIONS,
    },
    {
        "name": "search_messages",
        "description": (
            "Full-text search across stored Signal messages (both live and backfilled history), "
            "with optional conversation, direction, and time range filters."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Search query text (required, non-empty).",
                },
                "conversation_id": {
                    "type": "string",
                    "description": "Optional conversation ID, phone number, UUID, or group ID to restrict the search.",
                },
                "direction": {
                    "type": "string",
                    "enum": ["all", "incoming", "outgoing"],
                    "description": "Filter by message direction (default: 'all').",
                },
                "since": {
                    "type": ["string", "integer"],
                    "description": "Include messages at or after this ISO-8601 timestamp/date or epoch ms.",
                },
                "until": {
                    "type": ["string", "integer"],
                    "description": "Include messages at or before this ISO-8601 timestamp/date or epoch ms.",
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 200,
                    "description": "Maximum number of matches to return (default: 50, max: 200).",
                },
            },
            "required": ["query"],
        },
        "annotations": READ_ONLY_ANNOTATIONS,
    },
    {
        "name": "list_contacts",
        "description": "List known Signal contacts merged from live signal-cli sync and Signal Desktop backfill.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Optional case-insensitive substring filter on name, profile name, username, number, or UUID.",
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 500,
                    "description": "Maximum number of contacts to return (default: 100, max: 500).",
                },
            },
        },
        "annotations": READ_ONLY_ANNOTATIONS,
    },
    {
        "name": "list_groups",
        "description": "List known Signal groups with membership metadata and resolved member names.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "query": {
                    "type": "string",
                    "description": "Optional case-insensitive substring filter on group name or description.",
                },
                "member_only": {
                    "type": "boolean",
                    "description": "If true, exclude groups the account is no longer a member of (default: false).",
                },
                "limit": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 500,
                    "description": "Maximum number of groups to return (default: 100, max: 500).",
                },
            },
        },
        "annotations": READ_ONLY_ANNOTATIONS,
    },
    {
        "name": "get_status",
        "description": "Return Signal MCP health, signal-cli link/daemon status, store counts, and whether sending is enabled.",
        "inputSchema": {
            "type": "object",
            "properties": {},
        },
        "annotations": READ_ONLY_ANNOTATIONS,
    },
]

SEND_TOOL: dict[str, Any] = {
    "name": "send_message",
    "description": (
        "Send a live Signal message via signal-cli. Only available when explicitly enabled "
        "via personal.signalMcp.enableSend = true."
    ),
    "inputSchema": {
        "type": "object",
        "properties": {
            "conversation_id": {
                "type": "string",
                "description": "Target conversation ID ('dm:<uuid>', 'dm:<e164>', or 'group:<base64>').",
            },
            "recipient": {
                "type": "string",
                "description": "Direct recipient E.164 phone number or UUID (alternative to conversation_id/group_id).",
            },
            "group_id": {
                "type": "string",
                "description": "Target Signal group ID in base64 (alternative to conversation_id/recipient).",
            },
            "message": {
                "type": "string",
                "description": "Plain-text message body to send.",
            },
            "quote_timestamp_ms": {
                "type": "integer",
                "description": "Optional timestamp (ms) of a message to reply/quote.",
            },
            "quote_author": {
                "type": "string",
                "description": "Author UUID or phone number of the quoted message (required when quote_timestamp_ms is set).",
            },
        },
        "required": ["message"],
    },
    "annotations": SEND_ANNOTATIONS,
}


class SignalMcpServer:
    def __init__(
        self,
        *,
        db_path: str | Path,
        socket_path: str | Path,
        enable_send: bool = False,
        account: str | None = None,
    ) -> None:
        self.store = SignalStore(db_path)
        self.socket_path = Path(socket_path).expanduser()
        self.enable_send = enable_send
        self.account = account

    def close(self) -> None:
        self.store.close()

    def list_tools(self) -> list[dict[str, Any]]:
        tools = list(BASE_TOOLS)
        if self.enable_send:
            tools.append(SEND_TOOL)
        return tools

    def _probe_signal_cli(self) -> dict[str, Any]:
        if not self.socket_path.exists():
            return {"connected": False, "version": None, "linked": False, "account_count": 0}
        try:
            ver = rpc_call_once(self.socket_path, "version", timeout=3.0)
            accts = extract_account_ids(
                rpc_call_once(self.socket_path, "listAccounts", timeout=3.0)
            )
            version_str = ver.get("version") if isinstance(ver, dict) else str(ver)
            return {
                "connected": True,
                "version": version_str,
                "linked": len(accts) > 0,
                "account_count": len(accts),
            }
        except (OSError, SignalRpcError):
            return {"connected": False, "version": None, "linked": False, "account_count": 0}

    def _handle_send_message(self, args: dict[str, Any]) -> dict[str, Any]:
        if not self.enable_send:
            raise PermissionError(
                "Blocked by policy: send_message is disabled. "
                "Set personal.signalMcp.enableSend = true and rebuild to enable sending."
            )

        message = args.get("message")
        if not isinstance(message, str) or not message.strip():
            raise ValueError("'message' must be a non-empty string.")

        conv_arg = args.get("conversation_id")
        recipient_arg = args.get("recipient")
        group_arg = args.get("group_id")

        target_count = sum(1 for x in (conv_arg, recipient_arg, group_arg) if x)
        if target_count != 1:
            raise ValueError(
                "Provide exactly one of 'conversation_id', 'recipient', or 'group_id'."
            )

        send_params: dict[str, Any] = {"message": message}
        target_conv_id: str | None = None
        target_recipient: str | None = None
        target_group_id: str | None = None

        if conv_arg:
            if not isinstance(conv_arg, str):
                raise ValueError("'conversation_id' must be a string.")
            conv = self.store.get_conversation(conv_arg)
            if conv:
                target_conv_id = conv["conversation_id"]
                if conv["kind"] == "group":
                    target_group_id = conv["group_id"]
                else:
                    target_recipient = conv["peer_uuid"] or conv["peer_number"]
            elif conv_arg.startswith("group:"):
                target_group_id = normalize_group_id(conv_arg[6:])
            elif conv_arg.startswith("dm:"):
                target_recipient = conv_arg[3:]
            else:
                raise ValueError("Conversation not found in store.")
        elif recipient_arg:
            if not isinstance(recipient_arg, str) or not recipient_arg.strip():
                raise ValueError("'recipient' must be a non-empty string.")
            target_recipient = normalize_uuid(recipient_arg) or normalize_phone(recipient_arg) or recipient_arg.strip()
        elif group_arg:
            if not isinstance(group_arg, str) or not group_arg.strip():
                raise ValueError("'group_id' must be a non-empty string.")
            target_group_id = normalize_group_id(group_arg)

        if target_group_id:
            send_params["groupId"] = target_group_id
        elif target_recipient:
            send_params["recipient"] = [target_recipient]
        else:
            raise ValueError("Could not resolve target recipient or group.")

        quote_ts = args.get("quote_timestamp_ms")
        quote_author = args.get("quote_author")
        if quote_ts is not None:
            if not isinstance(quote_ts, int) or isinstance(quote_ts, bool):
                raise ValueError("'quote_timestamp_ms' must be an integer.")
            if not isinstance(quote_author, str) or not quote_author.strip():
                raise ValueError("'quote_author' is required when 'quote_timestamp_ms' is set.")
            send_params["quoteTimestamp"] = quote_ts
            send_params["quoteAuthor"] = quote_author.strip()

        if self.account:
            send_params["account"] = self.account
        else:
            accts = extract_account_ids(
                rpc_call_once(self.socket_path, "listAccounts", timeout=5.0)
            )
            if not accts:
                raise RuntimeError("No linked Signal account found in signal-cli.")
            acct_id = accts[0]["number"] or accts[0]["uuid"]
            if acct_id:
                send_params["account"] = acct_id

        result = rpc_call_once(self.socket_path, "send", send_params, timeout=30.0)
        sent_ts = result.get("timestamp") if isinstance(result, dict) else None
        ts_ms = int(sent_ts) if isinstance(sent_ts, (int, float)) else now_ms()

        # Persist sent message immediately (will deduplicate cleanly if syncMessage arrives).
        if not target_conv_id:
            if target_group_id:
                target_conv_id = self.store.upsert_group_conversation(
                    group_id=target_group_id, source="live"
                )
            elif target_recipient:
                target_conv_id = self.store.upsert_dm_conversation(
                    peer_uuid=normalize_uuid(target_recipient),
                    peer_number=normalize_phone(target_recipient),
                    source="live",
                )
        if target_conv_id:
            self_uuid, self_num = self.store.get_self_identity()
            self.store.upsert_message(
                conversation_id=target_conv_id,
                timestamp_ms=ts_ms,
                received_at_ms=ts_ms,
                direction="outgoing",
                sender_uuid=self_uuid,
                sender_number=self_num,
                sender_name="Me",
                body=message,
                quote_timestamp_ms=quote_ts if isinstance(quote_ts, int) else None,
                quote_author_uuid=quote_author if isinstance(quote_author, str) else None,
                source="live",
            )

        return {
            "sent": True,
            "conversation_id": target_conv_id,
            "timestamp_ms": ts_ms,
        }

    def call_tool(self, name: str, args: dict[str, Any]) -> dict[str, Any]:
        if name == "list_conversations":
            since_ms = parse_time_filter(args.get("since"))
            conversations = self.store.list_conversations(
                kind=args.get("kind", "all"),
                query=args.get("query"),
                since_ms=since_ms,
                limit=args.get("limit", 50),
                offset=args.get("offset", 0),
            )
            return {"count": len(conversations), "conversations": conversations}

        if name == "read_messages":
            conv_id = args.get("conversation_id")
            if not isinstance(conv_id, str) or not conv_id.strip():
                raise ValueError("'conversation_id' is required and must be a string.")
            since_ms = parse_time_filter(args.get("since"))
            until_ms = parse_time_filter(args.get("until"), end_of_day_if_date_only=True)
            return self.store.read_messages(
                conversation_id=conv_id,
                since_ms=since_ms,
                until_ms=until_ms,
                limit=args.get("limit", 50),
                order=args.get("order", "asc"),
                include_deleted=bool(args.get("include_deleted", False)),
            )

        if name == "search_messages":
            query = args.get("query")
            if not isinstance(query, str) or not query.strip():
                raise ValueError("'query' is required and must be a non-empty string.")
            since_ms = parse_time_filter(args.get("since"))
            until_ms = parse_time_filter(args.get("until"), end_of_day_if_date_only=True)
            matches = self.store.search_messages(
                query=query,
                conversation_id=args.get("conversation_id"),
                direction=args.get("direction", "all"),
                since_ms=since_ms,
                until_ms=until_ms,
                limit=args.get("limit", 50),
            )
            return {"count": len(matches), "messages": matches}

        if name == "list_contacts":
            contacts = self.store.list_contacts(
                query=args.get("query"),
                limit=args.get("limit", 100),
            )
            return {"count": len(contacts), "contacts": contacts}

        if name == "list_groups":
            groups = self.store.list_groups(
                query=args.get("query"),
                member_only=bool(args.get("member_only", False)),
                limit=args.get("limit", 100),
            )
            return {"count": len(groups), "groups": groups}

        if name == "get_status":
            daemon = self._probe_signal_cli()
            stats = self.store.get_stats()
            return {
                "server": SERVER_NAME,
                "version": __version__,
                "send_enabled": self.enable_send,
                "signal_cli_connected": daemon["connected"],
                "signal_cli_version": daemon["version"],
                "linked": daemon["linked"],
                "account_count": daemon["account_count"],
                **stats,
            }

        if name == "send_message":
            return self._handle_send_message(args)

        raise PermissionError(f"Unknown or disabled tool: '{name}'.")

    def handle_jsonrpc(self, msg: dict[str, Any]) -> dict[str, Any] | None:
        if not isinstance(msg, dict):
            return None
        method = msg.get("method")
        msg_id = msg.get("id")
        is_notification = "id" not in msg or msg_id is None

        if method == "initialize":
            params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
            req_ver = params.get("protocolVersion")
            chosen = (
                req_ver
                if isinstance(req_ver, str) and req_ver in SUPPORTED_PROTOCOL_VERSIONS
                else SUPPORTED_PROTOCOL_VERSIONS[0]
            )
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "protocolVersion": chosen,
                    "capabilities": {"tools": {"listChanged": False}},
                    "serverInfo": {"name": SERVER_NAME, "version": __version__},
                },
            }

        if method == "notifications/initialized":
            return None

        if method == "ping":
            if is_notification:
                return None
            return {"jsonrpc": "2.0", "id": msg_id, "result": {}}

        if method == "tools/list":
            if is_notification:
                return None
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {"tools": self.list_tools()},
            }

        if method == "tools/call":
            if is_notification:
                return None
            params = msg.get("params") if isinstance(msg.get("params"), dict) else {}
            tool_name = params.get("name")
            tool_args = params.get("arguments")
            if tool_args is None:
                tool_args = {}
            if not isinstance(tool_name, str) or not isinstance(tool_args, dict):
                return _tool_error(msg_id, "Invalid tools/call parameters.")
            try:
                payload = self.call_tool(tool_name, tool_args)
                return {
                    "jsonrpc": "2.0",
                    "id": msg_id,
                    "result": {
                        "content": [
                            {"type": "text", "text": json.dumps(payload, indent=2)}
                        ]
                    },
                }
            except (PermissionError, ValueError, KeyError, SignalRpcError, RuntimeError) as exc:
                return _tool_error(msg_id, str(exc))
            except Exception as exc:
                return _tool_error(msg_id, f"Internal error ({type(exc).__name__}).")

        if is_notification:
            return None
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "error": {"code": -32601, "message": f"Method not found: {method}"},
        }


def _tool_error(msg_id: Any, message: str) -> dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "id": msg_id,
        "result": {
            "content": [
                {
                    "type": "text",
                    "text": json.dumps({"success": False, "error": message}, indent=2),
                }
            ],
            "isError": True,
        },
    }


def run_stdio(server: SignalMcpServer) -> None:
    for line in sys.stdin:
        trimmed = line.strip()
        if not trimmed:
            continue
        try:
            parsed = json.loads(trimmed)
        except json.JSONDecodeError:
            resp = {
                "jsonrpc": "2.0",
                "id": None,
                "error": {"code": -32700, "message": "Parse error"},
            }
            sys.stdout.write(json.dumps(resp) + "\n")
            sys.stdout.flush()
            continue

        if isinstance(parsed, list):
            responses = []
            for item in parsed:
                r = server.handle_jsonrpc(item)
                if r is not None:
                    responses.append(r)
            if responses:
                sys.stdout.write(json.dumps(responses) + "\n")
                sys.stdout.flush()
        else:
            r = server.handle_jsonrpc(parsed)
            if r is not None:
                sys.stdout.write(json.dumps(r) + "\n")
                sys.stdout.flush()


def main() -> None:
    db_path = os.environ.get(
        "SIGNAL_MCP_DB_PATH",
        str(Path.home() / ".local/state/signal-mcp/messages.db"),
    )
    socket_path = os.environ.get(
        "SIGNAL_MCP_SOCKET_PATH",
        str(Path.home() / ".local/state/signal-mcp/signal-cli.sock"),
    )
    account = os.environ.get("SIGNAL_MCP_ACCOUNT") or None
    server = SignalMcpServer(
        db_path=db_path,
        socket_path=socket_path,
        enable_send=is_send_enabled(),
        account=account,
    )
    try:
        run_stdio(server)
    finally:
        server.close()


if __name__ == "__main__":
    main()
