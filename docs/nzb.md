# NZB book acquisition stack on Tycho

`modules/nixos/nzb/default.nix` (`hosts/tycho/nzb.nix`) deploys **Bindery**
(`v1.56.0`, digest-pinned), **NZBGet** (`26.3`), and **Prowlarr** (`3.1.0`) on
Tycho, integrated with BookOrbit's local library at `/srv/books/{ebooks,audiobooks}`
and authenticated through **tsidp** (`https://idp.tailf3d82.ts.net`).

## Architecture and permissions

| Service | Runtime | Loopback bind | Tailscale Service |
| --- | --- | --- | --- |
| Bindery | Podman (`2000:2000`, `--read-only`, native OIDC) | `127.0.0.1:8787` | `svc:bindery` (`https://bindery.tailf3d82.ts.net`) |
| NZBGet | `nzbget.service` (`nzbget:bookorbit`) + `nzb-oauth2-proxy-nzbget` | `127.0.0.1:6789` (upstream) / `127.0.0.1:6791` (OIDC proxy) | `svc:nzbget` (`https://nzbget.tailf3d82.ts.net`) |
| Prowlarr | `prowlarr.service` (`DynamicUser`, `External` auth) + `nzb-oauth2-proxy-prowlarr` | `127.0.0.1:9696` (upstream) / `127.0.0.1:9698` (OIDC proxy) | `svc:prowlarr` (`https://prowlarr.tailf3d82.ts.net`) |

- **Unified `tsidp` SSO:** `nzb-oidc-register.service` registers three
  confidential OIDC clients (`Tycho bindery`, `Tycho nzbget`, `Tycho prowlarr`)
  with `tsidp` and writes secrets to `/var/lib/nzb-oidc/`.
  - **Bindery** uses native OIDC (`BINDERY_LOCAL_AUTH_ENABLED=false`,
    `BINDERY_OIDC_TAILSCALE_ISSUER=https://idp.tailf3d82.ts.net`,
    `BINDERY_OIDC_ADMIN_GROUP=home-monitoring-admin`), with `seed-bindery-oidc.py`
    ensuring the `tailscale` provider entry exists in SQLite before startup.
  - **NZBGet** and **Prowlarr** sit behind `oauth2-proxy` (`--allowed-group=home-monitoring-admin`)
    on `127.0.0.1:6791` and `127.0.0.1:9698`, while Bindery and BookOrbit call
    their loopback upstream ports (`127.0.0.1:6789` and `127.0.0.1:9696`) directly.
- **Shared staging inside `/srv/books`:** NZBGet writes downloads to
  `/srv/books/.nzb-downloads/{complete,incomplete,nzb,tmp}` (`2770 bookorbit:bookorbit`,
  `UMask = "0002"`). Because `/srv/books` is a single bind mount inside both
  `podman-bindery` and `podman-bookorbit` (`/srv/books:/books`), Bindery moves
  or hardlinks completed downloads into `/srv/books/{ebooks,audiobooks}`
  atomically on the same ext4 filesystem.
- **Isolation:** `nzbget` cannot write to `/srv/books/ebooks` or
  `/srv/books/audiobooks` (`0750 bookorbit:bookorbit`), and `bookorbit`/Bindery
  cannot read `/var/lib/nzbget/nzbget.conf` (`0700 nzbget`).
- **Backup exclusion:** `modules/nixos/bookorbit/backup.sh` excludes
  `/.nzb-downloads/` from nightly restic snapshots.
- **State directories:** `/var/lib/bindery`, `/var/lib/nzbget`,
  `/var/lib/private/prowlarr`, and `/var/lib/nzb-oidc`.

## Tailscale Services and ACL grants

1. In the Tailscale admin console (**Services -> Advertise -> Define a Service**),
   create three Services allowing `tag:tycho-services` on `tcp:443` and `tcp:80`:
   - `svc:bindery`
   - `svc:nzbget`
   - `svc:prowlarr`
2. Approve `tycho-services` for all three Services, then if the Services were
   created after activation, restart the publisher on Tycho:

   ```sh
   sudo systemctl restart tailnet-services-publish.service
   ```

3. Merge access grants into your Tailscale ACL policy for your user/group (the
   existing `tsidp` grant in [Home Monitoring](home-monitoring.md#tailscale-sso-for-home-assistant-and-grafana)
   already supplies `groups: ["home-monitoring-admin"]`):

   ```json
   {
     "src": ["ncwade@github"],
     "dst": ["svc:bindery", "svc:nzbget", "svc:prowlarr"],
     "ip": ["tcp:80", "tcp:443"]
   }
   ```

## Post-deploy setup

No separate application login passwords are needed — sign in to all three UIs
via Tailscale (`tsidp`). Only your external Usenet provider and indexer API keys
need to be entered once:

### 1. NZBGet (`https://nzbget.tailf3d82.ts.net`)

1. Sign in via Tailscale (`tsidp`).
2. Add your Usenet provider server(s) under **Settings -> News-Servers**.
3. Optionally configure categories (e.g., `ebooks`, `audiobooks`) under
   **Settings -> Categories**; keep destination directories under
   `/srv/books/.nzb-downloads/complete` (or empty to use `DestDir`).

### 2. Prowlarr (`https://prowlarr.tailf3d82.ts.net`)

1. Sign in via Tailscale (`tsidp`).
2. Add your Usenet indexers under **Indexers**.
3. Copy the API key from **Settings -> General** for Bindery (and optionally
   BookOrbit).

### 3. Bindery (`https://bindery.tailf3d82.ts.net`)

1. Sign in with **Tailscale** (your `ncwade@github` account in
   `home-monitoring-admin` is auto-provisioned as `admin`).
2. Under **Settings -> Indexers**, connect Prowlarr at `http://127.0.0.1:9696`
   using Prowlarr's API key.
3. Under **Settings -> Download clients**, add NZBGet at
   `http://127.0.0.1:6789` (leave username and password blank). (`BINDERY_DOWNLOAD_PATH_REMAP`
   already maps `/srv/books/.nzb-downloads/complete` to `/books/.nzb-downloads/complete`.)
4. Under **Settings -> File Naming**, set **Import Mode** to **Copy** (or
   **Move** for Usenet-only). Keep **File renaming** disabled inside BookOrbit
   so Libation and Bindery paths remain stable.
5. Under **Settings -> BookOrbit**, import your existing Audible and Kindle
   libraries from `http://127.0.0.1:3000` using a **read-only** `bok_` API key
   generated in BookOrbit (**Settings -> You -> API keys**). Leave the path
   remap empty because both containers mount `/srv/books` at `/books`. Run
   **Preview changes** before **Import libraries**.

### 4. *(Optional)* BookOrbit built-in Book Requests

If you also want ad-hoc requests inside BookOrbit:

1. Under **Settings -> Server -> Requests -> Download clients**, add NZBGet at
   `http://127.0.0.1:6789` (username/password blank) with remote-to-local path
   mapping `/srv/books/.nzb-downloads/complete` → `/books/.nzb-downloads/complete`.
2. Add Prowlarr Newznab feeds (with **Allow private addresses** enabled for
   `127.0.0.1:9696`).

## Verification

On Tycho:

```sh
systemctl status nzb-oidc-register nzbget nzb-oauth2-proxy-nzbget prowlarr nzb-oauth2-proxy-prowlarr podman-bindery nginx tailnet-services-publish
curl -fsS http://127.0.0.1:8787/api/v1/health
curl -fsS http://127.0.0.1:8787/api/v1/auth/oidc/providers
curl -fsSI http://127.0.0.1:6791/
curl -fsSI http://127.0.0.1:9698/
```
