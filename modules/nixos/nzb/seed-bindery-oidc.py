"""Seed the Tailscale tsidp OIDC provider into Bindery's SQLite settings.

Run as UID/GID 2000 (bookorbit:bookorbit) before podman-bindery starts so
SQLite never creates root-owned WAL/SHM files.
"""

import argparse
import json
import sqlite3
import sys
from datetime import datetime, timezone
from pathlib import Path

PROVIDERS_KEY = "auth.oidc.providers"


def seed_providers(db_path: Path, client_id: str, issuer: str, allowed_group: str) -> bool:
    if not db_path.exists() or db_path.stat().st_size == 0:
        print("bindery OIDC seed skipped: database does not exist yet")
        return False

    conn = sqlite3.connect(str(db_path), timeout=10.0)
    try:
        has_table = conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='settings'"
        ).fetchone()
        if not has_table:
            print("bindery OIDC seed skipped: settings table does not exist yet")
            return False

        row = conn.execute(
            "SELECT value FROM settings WHERE key = ?", (PROVIDERS_KEY,)
        ).fetchone()
        existing: list[dict] = []
        if row and row[0]:
            parsed = json.loads(row[0])
            if isinstance(parsed, list):
                existing = [p for p in parsed if isinstance(p, dict) and p.get("id") != "tailscale"]

        tailscale_provider = {
            "id": "tailscale",
            "name": "Tailscale",
            "issuer": issuer.rstrip("/"),
            "client_id": client_id,
            "client_secret": "",
            "scopes": ["openid", "profile", "email"],
            "allowed_groups": [allowed_group] if allowed_group else [],
        }
        updated = existing + [tailscale_provider]
        now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        conn.execute(
            """
            INSERT INTO settings (key, value, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at
            """,
            (PROVIDERS_KEY, json.dumps(updated), now),
        )
        conn.commit()
    finally:
        conn.close()

    print("bindery OIDC provider seeded for tailscale")
    return True


def main() -> None:
    parser = argparse.ArgumentParser(description="Seed Tailscale OIDC provider in Bindery DB")
    parser.add_argument("--db", required=True)
    parser.add_argument("--client-id-file", required=True)
    parser.add_argument("--issuer", required=True)
    parser.add_argument("--allowed-group", required=True)
    args = parser.parse_args()

    client_id = Path(args.client_id_file).read_text(encoding="utf-8").strip()
    if not client_id:
        raise RuntimeError("Bindery OIDC client ID file is empty")

    seed_providers(Path(args.db), client_id, args.issuer, args.allowed_group)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(f"bindery OIDC seed failed ({type(exc).__name__}): {exc}", file=sys.stderr)
        raise SystemExit(1) from None
