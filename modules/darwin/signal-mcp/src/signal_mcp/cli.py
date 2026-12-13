"""Operator CLI helpers for linking signal-cli and inspecting Signal MCP status.

Privacy invariant: never print or log message bodies, queries, or decrypted keys.
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

from .ingest import sync_contacts_and_groups
from .rpc import SignalRpcClient, SignalRpcError, extract_account_ids, rpc_call_once
from .server import is_send_enabled
from .store import SignalStore


def _render_qr(uri: str) -> None:
    qrencode = os.environ.get("SIGNAL_MCP_QRENCODE_BIN") or shutil.which("qrencode")
    if qrencode:
        proc = subprocess.run(
            [qrencode, "-t", "ANSIUTF8", "-m", "2", uri],
            check=False,
        )
        if proc.returncode == 0:
            return
    sys.stdout.write("(qrencode unavailable; paste or encode the URI above as a QR code)\n")


def link_main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(
        prog="signal-mcp-link",
        description=(
            "Link sungrave's signal-cli instance as a secondary device on your Signal account. "
            "Displays a QR code and sgnl:// URI to scan from Signal on your phone."
        ),
    )
    parser.add_argument(
        "--device-name",
        default=os.environ.get("SIGNAL_MCP_DEVICE_NAME", "sungrave-signal-mcp"),
        help="Linked device display name shown in Signal -> Settings -> Linked Devices.",
    )
    parser.add_argument(
        "--socket",
        default=os.environ.get(
            "SIGNAL_MCP_SOCKET_PATH",
            str(Path.home() / ".local/state/signal-mcp/signal-cli.sock"),
        ),
        help="Path to signal-cli daemon UNIX socket.",
    )
    parser.add_argument(
        "--data-dir",
        default=os.environ.get(
            "SIGNAL_CLI_DATA_DIR",
            str(Path.home() / ".local/state/signal-mcp/signal-cli"),
        ),
        help="Path to signal-cli persistent data directory (used if daemon socket is not running).",
    )
    parser.add_argument(
        "--db-path",
        default=os.environ.get(
            "SIGNAL_MCP_DB_PATH",
            str(Path.home() / ".local/state/signal-mcp/messages.db"),
        ),
        help="Path to Signal MCP SQLite store.",
    )
    parser.add_argument(
        "--timeout",
        type=int,
        default=180,
        help="Seconds to wait for QR scan confirmation (default: 180).",
    )
    args = parser.parse_args(argv)

    sock_path = Path(args.socket).expanduser()
    if sock_path.exists():
        _link_via_daemon(
            sock_path=sock_path,
            db_path=Path(args.db_path).expanduser(),
            device_name=args.device_name,
            timeout=args.timeout,
        )
        return

    _link_via_cli(
        data_dir=Path(args.data_dir).expanduser(),
        device_name=args.device_name,
    )


def _link_via_daemon(
    *,
    sock_path: Path,
    db_path: Path,
    device_name: str,
    timeout: int,
) -> None:
    try:
        with SignalRpcClient(sock_path, timeout=float(timeout)) as client:
            start_res = client.call("startLink")
            uri = (
                start_res.get("deviceLinkUri")
                if isinstance(start_res, dict)
                else str(start_res)
            )
            if not uri:
                sys.stderr.write("signal-mcp-link: signal-cli did not return a deviceLinkUri.\n")
                sys.exit(1)

            sys.stdout.write(
                "\nScan this QR code in Signal on your phone:\n"
                "  Signal -> Settings -> Linked Devices -> Link New Device\n\n"
            )
            _render_qr(uri)
            sys.stdout.write(f"\nDevice link URI:\n{uri}\n\nWaiting for confirmation on phone...\n")
            sys.stdout.flush()

            finish_res = client.call(
                "finishLink",
                {"deviceLinkUri": uri, "deviceName": device_name},
            )
            acct_num = finish_res.get("number") if isinstance(finish_res, dict) else None
            sys.stdout.write("Linked successfully!\n")

            # Request contacts/groups sync from primary device and refresh local store.
            try:
                sync_params: dict[str, Any] = {"account": acct_num} if acct_num else {}
                client.call("sendSyncRequest", sync_params)
            except SignalRpcError:
                pass

            try:
                with SignalStore(db_path) as store:
                    c_cnt, g_cnt = sync_contacts_and_groups(client, store, acct_num)
                sys.stdout.write(
                    f"Initial metadata sync complete: contacts={c_cnt}, groups={g_cnt}.\n"
                )
            except SignalRpcError:
                sys.stdout.write(
                    "Linked; signal-mcp-ingest will complete initial contact/group sync automatically.\n"
                )
    except (OSError, SignalRpcError) as exc:
        sys.stderr.write(f"signal-mcp-link: failed via daemon socket ({exc}).\n")
        sys.exit(1)


def _link_via_cli(*, data_dir: Path, device_name: str) -> None:
    signal_cli = os.environ.get("SIGNAL_CLI_BIN") or shutil.which("signal-cli")
    if not signal_cli:
        sys.stderr.write("signal-mcp-link: signal-cli binary not found.\n")
        sys.exit(1)

    data_dir.mkdir(parents=True, exist_ok=True)
    os.chmod(data_dir, 0o700)

    proc = subprocess.Popen(
        [signal_cli, "--scrub-log", "--data-dir", str(data_dir), "link", "-n", device_name],
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
        text=True,
    )
    assert proc.stdout is not None
    uri_line = proc.stdout.readline().strip()
    if not uri_line:
        rc = proc.wait()
        sys.stderr.write(f"signal-mcp-link: signal-cli link exited with code {rc} before printing a URI.\n")
        sys.exit(rc or 1)

    sys.stdout.write(
        "\nScan this QR code in Signal on your phone:\n"
        "  Signal -> Settings -> Linked Devices -> Link New Device\n\n"
    )
    _render_qr(uri_line)
    sys.stdout.write(f"\nDevice link URI:\n{uri_line}\n\nWaiting for confirmation on phone...\n")
    sys.stdout.flush()

    rc = proc.wait()
    if rc != 0:
        sys.stderr.write(f"signal-mcp-link: linking failed with exit code {rc}.\n")
        sys.exit(rc)
    sys.stdout.write("Linked successfully!\n")


def ctl_main(argv: list[str] | None = None) -> None:
    parser = argparse.ArgumentParser(
        prog="signal-mcp-ctl",
        description="Inspect Signal MCP daemon/store status or trigger metadata sync.",
    )
    parser.add_argument(
        "action",
        choices=["status", "sync"],
        nargs="?",
        default="status",
        help="Command to execute (default: status).",
    )
    parser.add_argument(
        "--socket",
        default=os.environ.get(
            "SIGNAL_MCP_SOCKET_PATH",
            str(Path.home() / ".local/state/signal-mcp/signal-cli.sock"),
        ),
    )
    parser.add_argument(
        "--db-path",
        default=os.environ.get(
            "SIGNAL_MCP_DB_PATH",
            str(Path.home() / ".local/state/signal-mcp/messages.db"),
        ),
    )
    args = parser.parse_args(argv)
    sock_path = Path(args.socket).expanduser()
    db_path = Path(args.db_path).expanduser()

    if args.action == "sync":
        if not sock_path.exists():
            sys.stderr.write("signal-mcp-ctl: signal-cli daemon socket not found.\n")
            sys.exit(1)
        try:
            with SignalRpcClient(sock_path, timeout=30.0) as client:
                accts = extract_account_ids(client.call("listAccounts"))
                if not accts:
                    sys.stderr.write("signal-mcp-ctl: no linked account found.\n")
                    sys.exit(1)
                summary = []
                with SignalStore(db_path) as store:
                    for acct in accts:
                        aid = acct["number"] or acct["uuid"]
                        try:
                            client.call("sendSyncRequest", {"account": aid} if aid else {})
                        except SignalRpcError:
                            pass
                        c_cnt, g_cnt = sync_contacts_and_groups(client, store, aid)
                        summary.append({"contacts_synced": c_cnt, "groups_synced": g_cnt})
                sys.stdout.write(json.dumps({"ok": True, "accounts": summary}, indent=2) + "\n")
                return
        except (OSError, SignalRpcError) as exc:
            sys.stderr.write(f"signal-mcp-ctl: sync failed ({exc}).\n")
            sys.exit(1)

    daemon_info: dict[str, Any] = {
        "signal_cli_connected": False,
        "signal_cli_version": None,
        "linked": False,
        "account_count": 0,
    }
    if sock_path.exists():
        try:
            ver = rpc_call_once(sock_path, "version", timeout=3.0)
            accts = extract_account_ids(rpc_call_once(sock_path, "listAccounts", timeout=3.0))
            daemon_info = {
                "signal_cli_connected": True,
                "signal_cli_version": ver.get("version") if isinstance(ver, dict) else str(ver),
                "linked": len(accts) > 0,
                "account_count": len(accts),
            }
        except (OSError, SignalRpcError):
            pass

    stats: dict[str, Any] = {}
    if db_path.exists():
        with SignalStore(db_path) as store:
            stats = store.get_stats()

    sys.stdout.write(
        json.dumps(
            {
                "send_enabled": is_send_enabled(),
                "socket_path": str(sock_path),
                "db_path": str(db_path),
                **daemon_info,
                **stats,
            },
            indent=2,
        )
        + "\n"
    )


def main(argv: list[str] | None = None) -> None:
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] not in ("link", "ctl"):
        sys.stderr.write("Usage: python -m signal_mcp.cli <link|ctl> [args...]\n")
        sys.exit(2)
    cmd, rest = args[0], args[1:]
    if cmd == "link":
        link_main(rest)
    else:
        ctl_main(rest)


if __name__ == "__main__":
    main()

