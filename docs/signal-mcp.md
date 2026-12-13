# Sungrave Signal MCP

`personal.signalMcp` runs a tailnet-only Signal message archive and MCP server on
`sungrave`, following the same `launchd.user.agents` + `mcp-proxy` + Tailscale
Service pattern as `apple-pim` (`https://pim.tailf3d82.ts.net/mcp`).

## Architecture

All state and processes stay strictly local to `sungrave` and are never exposed
outside the tailnet:

| Component | Launchd Agent / Path | Role |
| --- | --- | --- |
| `signal-cli` daemon | `launchd.user.agents.signal-cli` | Linked-device JSON-RPC daemon listening on `~/.local/state/signal-mcp/signal-cli.sock` (`0700` dir, `--scrub-log`, `--no-receive-stdout`, `--receive-mode manual`). |
| Durable ingestor | `launchd.user.agents.signal-mcp-ingest` | Always-on subscriber connected to `signal-cli.sock`; persists every incoming message, synced outgoing message, edit, reaction, and remote delete into `~/.local/state/signal-mcp/messages.db` (SQLite WAL + FTS5, mode `0600`) even when no MCP client is connected. Periodically syncs contacts and groups. |
| MCP server | `launchd.user.agents.signal-mcp` | `mcp-proxy` listening on `127.0.0.1:8789` (`--log-level WARNING`) fronting `signal-mcp-server`. |
| Tailscale Service | `svc:signal` (`https://signal.tailf3d82.ts.net/mcp`) | Published by `tailnet-services-publish` on `sungrave-services` (`tag:sungrave-services`). |
| History backfill | `signal-mcp-backfill` | Re-runnable CLI that decrypts Signal Desktop's local SQLCipher DB using the macOS Keychain secret and loads historical messages into `messages.db`, de-duplicated against live messages. |

### Safety & privacy guarantees

- **Tailnet-only**: `mcp-proxy` binds `127.0.0.1:8789` only; `signal-cli` uses a
  `0700` UNIX domain socket with no TCP listener.
- **No message-content logging**:
  - `signal-cli` runs with `--scrub-log` and `--no-receive-stdout`.
  - `signal-mcp-ingest` logs only connection state transitions and integer counts.
  - `mcp-proxy` runs with `--log-level WARNING`.
  - `signal-mcp-backfill` outputs aggregate counts only and never prints keys or message bodies.
- **Sending disabled by default**: `personal.signalMcp.enableSend` defaults to
  `false` (`SIGNAL_MCP_ENABLE_SEND=0`). When disabled, `send_message` is omitted
  from `tools/list` and blocked with an explicit policy error if invoked directly.

## Initial setup on Sungrave

### 1. Apply the nix-darwin configuration

```sh
sudo darwin-rebuild switch --flake .#sungrave
```

Note: Signal Desktop (`/Applications/Signal.app`) is already declared via the
`"signal"` Homebrew cask in `programs/homebrew.nix` (and enforced by
`personal.signalMcp.installSignalDesktop = true`).

### 2. Approve the Tailscale Service (`svc:signal`)

After `tailnet-services-publish` advertises `svc:signal`, approve `sungrave-services`
for `svc:signal` in the Tailscale admin console (Services) and ensure your tailnet
ACL grants reach `svc:signal` (just like `svc:pim`).

Verify from a tailnet client:

```sh
curl -fsS https://signal.tailf3d82.ts.net/status
```

### 3. Link `signal-cli` as a secondary device (live messages)

Run the linking helper on `sungrave`:

```sh
signal-mcp-link
```

1. A QR code and `sgnl://linkdevice?...` URI will be printed in the terminal.
2. On your phone, open **Signal → Settings → Linked Devices → Link New Device**
   and scan the QR code.
3. Confirm the device name (`sungrave-signal-mcp`).
4. `signal-mcp-link` completes linking over the running daemon socket and requests
   an initial contacts/groups sync. `signal-mcp-ingest` automatically detects the
   newly linked account within ~15 seconds and subscribes to live messages.

Verify status (prints non-sensitive counts only):

```sh
signal-mcp-ctl status
```

### 4. Link Signal Desktop and backfill older history

`signal-cli` only receives messages sent *after* linking. To import older history:

1. Open `/Applications/Signal.app` on `sungrave` (in the GUI session).
2. On your phone, open **Signal → Settings → Linked Devices → Link New Device**
   and scan Signal Desktop's QR code.
3. When prompted on your phone and Signal Desktop, **accept the message-history
   transfer** and wait until Signal Desktop finishes importing past messages.
4. Run the backfill importer on `sungrave`:

   ```sh
   signal-mcp-backfill
   ```

5. **macOS Keychain prompt**: On the first run, macOS will display a GUI dialog
   from `/usr/bin/security` requesting access to the **`Signal Safe Storage`**
   keychain item (`Signal Key`). Click **Allow** (for one-time access) or
   **Always Allow** (to allow future re-runs without prompting).
   - If you run `signal-mcp-backfill` over SSH while the login keychain is locked,
     either run it from a local GUI terminal on `sungrave` or unlock the login
     keychain first (`security unlock-keychain ~/Library/Keychains/login.keychain-db`).

6. `signal-mcp-backfill` copies `~/Library/Application Support/Signal/sql/db.sqlite`
   (plus `-wal`/`-shm`) into a private `0700` temporary directory so Signal Desktop
   is never locked or modified, decrypts the snapshot in memory, and imports
   conversations, contacts, groups, and messages into `~/.local/state/signal-mcp/messages.db`
   using the same canonical conversation IDs (`dm:<uuid>`, `group:<base64>`) and
   `(conversation_id, timestamp_ms, direction, dedup_sender)` deduplication key as
   live ingestion.

Useful flags for re-running backfill:

```sh
# Dry run (decrypt and count without modifying messages.db)
signal-mcp-backfill --dry-run

# Incremental backfill from a specific date
signal-mcp-backfill --since 2026-01-01
```

## MCP tools (`https://signal.tailf3d82.ts.net/mcp`)

| Tool | Description |
| --- | --- |
| `list_conversations` | List DM and group conversations ordered by most recent message, with previews and counts. Supports `kind`, `query`, `since`, `limit`, `offset`. |
| `read_messages` | Read messages for a conversation (`conversation_id`, phone number, UUID, or group ID) with `since`, `until`, `limit`, and `order` (`asc`/`desc`). |
| `search_messages` | Full-text search (SQLite FTS5) across live and backfilled messages, filterable by `conversation_id`, `direction`, `since`, `until`, `limit`. |
| `list_contacts` | List known contacts merged from `signal-cli` and Signal Desktop. Supports `query`, `limit`. |
| `list_groups` | List known groups with membership metadata and resolved member names. Supports `query`, `member_only`, `limit`. |
| `get_status` | Operational health: daemon connection, linked state, send-enabled flag, and store counts. |
| `send_message` | **Disabled by default.** Only advertised and permitted when `personal.signalMcp.enableSend = true`. |

## Enabling `send_message` (opt-in)

Sending is off by default. To explicitly enable it later, set in
`hosts/sungrave/default.nix`:

```nix
personal.signalMcp.enableSend = true;
```

and run `sudo darwin-rebuild switch --flake .#sungrave`.
