"""Register exact-callback OIDC clients for the NZB stack through tsidp.

Run as root on Tycho before Bindery or oauth2-proxy services start.
Never print responses or secrets.
"""

import argparse
import base64
import grp
import os
import secrets
import sys
import time
from html.parser import HTMLParser
from pathlib import Path
from urllib.error import URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


class ClientForm(HTMLParser):
    """Extract Client ID and Client Secret inputs from tsidp's /new HTML."""

    def __init__(self) -> None:
        super().__init__()
        self.fields: dict[str, str] = {}

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = dict(attrs)
        if tag == "input":
            label = attr_map.get("aria-label")
            value = attr_map.get("value")
            if label in ("Client ID", "Client Secret") and value:
                self.fields[label] = value


def wait_for_listing(base_url: str, attempts: int = 15, delay_seconds: float = 2.0) -> str:
    last_error: Exception | None = None
    url = base_url.rstrip("/") + "/"
    for attempt in range(attempts):
        try:
            with urlopen(url, timeout=15) as resp:
                if resp.status == 200:
                    return resp.read().decode("utf-8", errors="replace")
                last_error = RuntimeError(f"HTTP {resp.status}")
        except (URLError, OSError, TimeoutError) as exc:
            last_error = exc
        if attempt + 1 < attempts:
            time.sleep(delay_seconds)
    raise RuntimeError(f"tsidp unreachable ({type(last_error).__name__})")


def write_secret(path: Path, content: str, gid: int, mode: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    with open(tmp_path, "w", encoding="utf-8") as handle:
        handle.write(content)
    os.chown(tmp_path, 0, gid)
    os.chmod(tmp_path, mode)
    os.replace(tmp_path, path)


def register_client(base_url: str, listing: str, name: str, redirect_uri: str) -> tuple[str, str]:
    if name in listing:
        raise RuntimeError(
            f"Client {name!r} already exists in tsidp but local secret files are missing; "
            "recover or delete the stale client before re-registering"
        )
    body = urlencode({"name": name, "redirect_uris": redirect_uri}).encode("utf-8")
    with urlopen(Request(base_url + "/new", data=body), timeout=20) as resp:
        response_html = resp.read().decode("utf-8", errors="replace")

    form = ClientForm()
    form.feed(response_html)
    client_id = form.fields.get("Client ID", "").strip()
    client_secret = form.fields.get("Client Secret", "").strip()
    if not client_id or not client_secret:
        raise RuntimeError(f"tsidp registration failed for {name!r}; response suppressed")
    return client_id, client_secret


def is_nonempty(path: Path) -> bool:
    return path.exists() and path.stat().st_size > 0


def ensure_permissions(path: Path, gid: int, mode: int) -> None:
    os.chown(path, 0, gid)
    os.chmod(path, mode)


def main() -> None:
    parser = argparse.ArgumentParser(description="Auto-register NZB OIDC clients in tsidp")
    parser.add_argument("--issuer", required=True)
    parser.add_argument("--state-dir", required=True)
    parser.add_argument("--bindery-url", required=True)
    parser.add_argument("--nzbget-url", required=True)
    parser.add_argument("--prowlarr-url", required=True)
    parser.add_argument("--bookorbit-group", required=True)
    args = parser.parse_args()

    os.umask(0o077)
    state_dir = Path(args.state_dir)
    bookorbit_gid = grp.getgrnam(args.bookorbit_group).gr_gid
    base_url = args.issuer.rstrip("/")

    bindery_env = state_dir / "bindery.env"
    bindery_id_file = state_dir / "bindery-client-id"
    nzbget_env = state_dir / "nzbget.env"
    prowlarr_env = state_dir / "prowlarr.env"

    listing: str | None = None

    def get_listing() -> str:
        nonlocal listing
        if listing is None:
            listing = wait_for_listing(base_url)
        return listing

    if is_nonempty(bindery_env) and is_nonempty(bindery_id_file):
        ensure_permissions(bindery_env, 0, 0o600)
        ensure_permissions(bindery_id_file, bookorbit_gid, 0o440)
        print("bindery: existing OIDC registration preserved")
    else:
        cid, csec = register_client(
            base_url,
            get_listing(),
            "Tycho bindery",
            args.bindery_url.rstrip("/") + "/api/v1/auth/oidc/tailscale/callback",
        )
        write_secret(bindery_id_file, cid + "\n", bookorbit_gid, 0o440)
        write_secret(
            bindery_env,
            f"BINDERY_OIDC_TAILSCALE_CLIENT_SECRET={csec}\n",
            0,
            0o600,
        )
        print("bindery: registered confidential OIDC client with exact HTTPS callback")

    for name, env_path, url in (
        ("nzbget", nzbget_env, args.nzbget_url),
        ("prowlarr", prowlarr_env, args.prowlarr_url),
    ):
        if is_nonempty(env_path):
            ensure_permissions(env_path, 0, 0o600)
            print(f"{name}: existing OIDC registration preserved")
            continue
        cid, csec = register_client(
            base_url,
            get_listing(),
            f"Tycho {name}",
            url.rstrip("/") + "/oauth2/callback",
        )
        cookie_secret = base64.urlsafe_b64encode(secrets.token_bytes(32)).decode("ascii")
        write_secret(
            env_path,
            (
                f"OAUTH2_PROXY_CLIENT_ID={cid}\n"
                f"OAUTH2_PROXY_CLIENT_SECRET={csec}\n"
                f"OAUTH2_PROXY_COOKIE_SECRET={cookie_secret}\n"
            ),
            0,
            0o600,
        )
        print(f"{name}: registered confidential OIDC client with exact HTTPS callback")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(
            f"nzb OIDC registration failed ({type(exc).__name__}): {exc}",
            file=sys.stderr,
        )
        raise SystemExit(1) from None
