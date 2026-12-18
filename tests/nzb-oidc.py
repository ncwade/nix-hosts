#!/usr/bin/env python3
"""Offline tests for NZB OIDC client parsing and Bindery provider seeding."""

import importlib.util
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]


def load_module(name: str, rel_path: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / rel_path)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


register_mod = load_module("register_oidc", "modules/nixos/nzb/register-oidc.py")
seed_mod = load_module("seed_bindery_oidc", "modules/nixos/nzb/seed-bindery-oidc.py")


class RegisterOidcTest(unittest.TestCase):
    def test_client_form_parser(self):
        html = """
        <form>
          <input aria-label="Client ID" value="cid-123" />
          <input aria-label="Client Secret" value="csec-456" />
        </form>
        """
        form = register_mod.ClientForm()
        form.feed(html)
        self.assertEqual(form.fields, {"Client ID": "cid-123", "Client Secret": "csec-456"})

    def test_register_client_fails_if_already_listed(self):
        with self.assertRaises(RuntimeError):
            register_mod.register_client(
                "https://idp.tailf3d82.ts.net",
                "<ul><li>Tycho bindery</li></ul>",
                "Tycho bindery",
                "https://bindery.tailf3d82.ts.net/api/v1/auth/oidc/tailscale/callback",
            )

    def test_idempotent_preservation_without_network(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "bindery.env").write_text("BINDERY_OIDC_TAILSCALE_CLIENT_SECRET=s1\n")
            (state / "bindery-client-id").write_text("c1\n")
            (state / "nzbget.env").write_text("OAUTH2_PROXY_CLIENT_ID=c2\n")
            (state / "prowlarr.env").write_text("OAUTH2_PROXY_CLIENT_ID=c3\n")

            with (
                mock.patch.object(register_mod.grp, "getgrnam", return_value=mock.Mock(gr_gid=0)),
                mock.patch.object(register_mod.os, "chown"),
                mock.patch.object(register_mod.os, "chmod"),
                mock.patch.object(register_mod, "wait_for_listing", side_effect=AssertionError("unexpected network call")),
                mock.patch(
                    "sys.argv",
                    [
                        "register-oidc.py",
                        "--issuer",
                        "https://idp.tailf3d82.ts.net",
                        "--state-dir",
                        str(state),
                        "--bindery-url",
                        "https://bindery.tailf3d82.ts.net",
                        "--nzbget-url",
                        "https://nzbget.tailf3d82.ts.net",
                        "--prowlarr-url",
                        "https://prowlarr.tailf3d82.ts.net",
                        "--bookorbit-group",
                        "bookorbit",
                    ],
                ),
            ):
                register_mod.main()


class SeedBinderyOidcTest(unittest.TestCase):
    def test_skips_missing_database(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertFalse(
                seed_mod.seed_providers(
                    Path(tmp) / "missing.db",
                    "cid-1",
                    "https://idp.tailf3d82.ts.net",
                    "home-monitoring-admin",
                )
            )

    def test_seeds_and_upserts_preserving_other_providers(self):
        with tempfile.TemporaryDirectory() as tmp:
            db_path = Path(tmp) / "bindery.db"
            conn = sqlite3.connect(str(db_path))
            conn.execute("CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT, updated_at TEXT)")
            existing = [
                {
                    "id": "other",
                    "name": "Other",
                    "issuer": "https://other.example",
                    "client_id": "other-id",
                    "client_secret": "keep",
                    "scopes": ["openid"],
                },
                {
                    "id": "tailscale",
                    "name": "Old",
                    "issuer": "https://old.example",
                    "client_id": "old-id",
                    "client_secret": "old-sec",
                    "scopes": ["openid"],
                },
            ]
            conn.execute(
                "INSERT INTO settings (key, value, updated_at) VALUES (?, ?, ?)",
                ("auth.oidc.providers", json.dumps(existing), "2026-01-01T00:00:00Z"),
            )
            conn.commit()
            conn.close()

            self.assertTrue(
                seed_mod.seed_providers(
                    db_path,
                    "new-ts-id",
                    "https://idp.tailf3d82.ts.net/",
                    "home-monitoring-admin",
                )
            )

            conn = sqlite3.connect(str(db_path))
            raw = conn.execute(
                "SELECT value FROM settings WHERE key = ?", ("auth.oidc.providers",)
            ).fetchone()[0]
            conn.close()

            providers = json.loads(raw)
            self.assertEqual([p["id"] for p in providers], ["other", "tailscale"])
            self.assertEqual(providers[0]["client_secret"], "keep")
            self.assertEqual(
                providers[1],
                {
                    "id": "tailscale",
                    "name": "Tailscale",
                    "issuer": "https://idp.tailf3d82.ts.net",
                    "client_id": "new-ts-id",
                    "client_secret": "",
                    "scopes": ["openid", "profile", "email"],
                    "allowed_groups": ["home-monitoring-admin"],
                },
            )


if __name__ == "__main__":
    unittest.main()
