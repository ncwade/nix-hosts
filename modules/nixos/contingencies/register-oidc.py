"""Register exact-callback OIDC client for Contingencies through tsidp's admin grant.

Run as root on Tycho before contingencies.service starts. Never print responses or secrets.
"""

import argparse
import grp
import os
import sys
import time
from html.parser import HTMLParser
from pathlib import Path
from urllib.error import URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


class ClientForm(HTMLParser):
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


def write_secret(path: Path, value: str, gid: int) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    with open(tmp_path, "w", encoding="utf-8") as handle:
        handle.write(value.strip() + "\n")
    os.chown(tmp_path, 0, gid)
    os.chmod(tmp_path, 0o440)
    os.replace(tmp_path, path)


def main() -> None:
    parser = argparse.ArgumentParser(description="Auto-register Contingencies OIDC client in tsidp")
    parser.add_argument("--issuer", required=True)
    parser.add_argument("--name", required=True)
    parser.add_argument("--redirect-uri", required=True)
    parser.add_argument("--client-id-file", required=True)
    parser.add_argument("--client-secret-file", required=True)
    parser.add_argument("--group", required=True)
    args = parser.parse_args()

    os.umask(0o077)
    gid = grp.getgrnam(args.group).gr_gid
    id_path = Path(args.client_id_file)
    secret_path = Path(args.client_secret_file)

    if (
        id_path.exists()
        and id_path.stat().st_size > 0
        and secret_path.exists()
        and secret_path.stat().st_size > 0
    ):
        os.chown(id_path, 0, gid)
        os.chmod(id_path, 0o440)
        os.chown(secret_path, 0, gid)
        os.chmod(secret_path, 0o440)
        print("contingencies: existing OIDC registration preserved")
        return

    base_url = args.issuer.rstrip("/")
    listing = wait_for_listing(base_url)
    if args.name in listing:
        raise RuntimeError(
            "Client already exists in tsidp but local secret files are missing; recover or delete the stale client before re-registering"
        )

    body = urlencode({"name": args.name, "redirect_uris": args.redirect_uri}).encode("utf-8")
    with urlopen(Request(base_url + "/new", data=body), timeout=20) as resp:
        response_html = resp.read().decode("utf-8", errors="replace")

    form = ClientForm()
    form.feed(response_html)
    client_id = form.fields.get("Client ID", "").strip()
    client_secret = form.fields.get("Client Secret", "").strip()
    if not client_id or not client_secret:
        raise RuntimeError("tsidp registration failed; response suppressed")

    write_secret(id_path, client_id, gid)
    write_secret(secret_path, client_secret, gid)
    print("contingencies: registered confidential OIDC client with exact HTTPS callback")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(
            f"contingencies OIDC registration failed ({type(exc).__name__}): {exc}",
            file=sys.stderr,
        )
        raise SystemExit(1) from None
