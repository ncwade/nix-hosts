# Bambu Lab printer control on Tycho (`bambu-lan`)

`modules/nixos/bambu-lan/default.nix` (`hosts/tycho/bambu-lan.nix`) runs
[`canndurmaz/bambu-lan`](https://github.com/canndurmaz/bambu-lan) on Tycho and
publishes its web dashboard and HTTP API over the tailnet as `svc:bambu-lan`
(`https://bambu-lan.tailf3d82.ts.net`) through the shared `tycho-services` host.

## Architecture

| Component | Setting |
| --- | --- |
| Package | `canndurmaz/bambu-lan` (pinned commit `73d3ae0680e6cf796ddab9b267f3d5f2baff78d8`) with `ffmpeg-headless` wrapped on `PATH` |
| System user / group | `bambu-lan:bambu-lan` |
| Loopback bind | `127.0.0.1:8088` |
| HTTP → HTTPS redirect | `127.0.0.1:8089` (nginx `308` to `https://bambu-lan.tailf3d82.ts.net$request_uri`) |
| Tailscale Service | `svc:bambu-lan` (`https://bambu-lan.tailf3d82.ts.net`) |
| State and config | `/var/lib/bambu-lan` (`config.toml` mode `0600`, cache/data under `/var/lib/bambu-lan/data`) |
| Access control | Tailscale ACLs directly (optional bearer token in `config.toml`), keeping both the web dashboard and `bambu` CLI usable |

The systemd unit uses `ConditionPathExists = [ "/var/lib/bambu-lan/config.toml" ]`
so Tycho boots and activates cleanly before printer credentials are provisioned.
It connects to the printer over Tycho's existing home LAN; printer credentials
stay in `/var/lib/bambu-lan/config.toml` and are never stored in git or
`/nix/store`.

## Printer prerequisites

On the Bambu Lab printer touchscreen:

1. **Settings → Network/LAN:** enable **LAN Only Mode**.
2. Enable **Developer Mode** (required for third-party control commands on
   current firmware).
3. Note the printer's **IP address** and 8-character **LAN access code**.
4. **Settings → Device:** note the **serial number**.

## Deploy and provision on Tycho

1. Rebuild and activate Tycho using the
   [remote rebuild procedure](../README.md#build-and-update-the-servers).
2. Run the interactive setup helper as root (writes `/var/lib/bambu-lan/config.toml`
   owned by `bambu-lan:bambu-lan` with mode `0600`):

   ```sh
   sudo bambu-lan-setup
   ```

   Keep server bind set to `127.0.0.1` and port `8088` (the systemd unit also
   passes `--bind 127.0.0.1 --port 8088`). Optionally enable a shared bearer
   token on top of Tailscale ACLs.
3. Verify connectivity and start the service:

   ```sh
   sudo bambu-lan-doctor
   sudo systemctl start bambu-lan
   systemctl status bambu-lan
   ```

## Tailscale Services and ACL grants

1. In the Tailscale admin console (**Services → Advertise → Define a Service**),
   create `bambu-lan` (`svc:bambu-lan`, ports `tcp:443` and `tcp:80`, allowing
   `tag:tycho-services`).
2. Approve the `tycho-services` host advertisement for `svc:bambu-lan`. If
   `svc:bambu-lan` was defined after `tailnet-services-publish` started, clear
   and re-advertise it on Tycho:

   ```sh
   sudo tailscale --socket=/run/tailnet-services/tailscaled.sock serve clear svc:bambu-lan
   sudo systemctl restart tailnet-services-publish.service
   ```

3. In **Access Controls**, add a `grants` rule for your tailnet identity:

   ```json
   {
     "src": ["ncwade@github"],
     "dst": ["svc:bambu-lan"],
     "ip": ["tcp:80", "tcp:443"]
   }
   ```

## Remote CLI usage

From any tailnet device with `bambu` installed:

```sh
export BAMBU_URL=https://bambu-lan.tailf3d82.ts.net
# If [server].token is set in config.toml:
# export BAMBU_TOKEN=...

bambu status
bambu dash
```

## Verification

On Tycho:

```sh
systemctl status bambu-lan nginx tailnet-services-publish
sudo bambu-lan-doctor
curl -fsS http://127.0.0.1:8088/api/info
```

From Luna (note that the first HTTPS request triggers ACME certificate issuance):

```sh
curl -fsS https://bambu-lan.tailf3d82.ts.net/api/info
curl -fsSI http://bambu-lan.tailf3d82.ts.net/api/info
```
