# nix-hosts

Machine configuration assembled from:

- [nix-dotfiles](https://github.com/ncwade/nix-dotfiles): Home Manager profiles and user programs.
- [nix-config-defense-unicorns](https://github.com/ncwade/nix-config-defense-unicorns): employer host definitions and Git identity rules.

This repository owns NixOS, nix-darwin, system preferences, Homebrew, per-machine accounts, and provisioning. Both Git inputs select `main` and are pinned to exact commits in `flake.lock`. `nix-hosts` and `nix-dotfiles` are public; the employer flake is private. Darwin evaluation needs access to that private input.

The [declarative configuration review](docs/declarative-review.md) records the
remaining runtime and provisioning boundaries, along with findings from the host review.

## Tycho personal server

`nixosConfigurations.tycho` manages the Framework Desktop (Ryzen AI Max+ 395,
64 GB RAM, 1 TB NVMe). It includes Tailscale, BookOrbit, and tsidp. All live book
and application data stays on Tycho; encrypted nightly backups go to NAS1 and
are included in NAS1's regular offsite rsync. See the [BookOrbit deployment and
recovery guide](docs/bookorbit.md) for setup and validation.
NAS1's existing SMB documents share mounts on demand at `/mnt/nas1/docs` for
`ncwade`; provision its runtime credential before use as described in the
[Tycho setup guide](docs/tycho.md#nas1-documents-share).

Thermostat monitoring uses Home Assistant, InfluxDB, and Grafana on Tycho.
See [setup, data quality, and recovery](docs/home-monitoring.md).
Tycho also self-hosts Inkling 2 Mini via `llama.cpp` (ROCm/HIP) for Tailscale Aperture;
see [the LLM guide](docs/llm.md).
[Tailscale Services](docs/tailscale-services.md) publishes the applications
through a shared tagged host and documents enrollment and recovery.

Build its dedicated USB installer on this Mac using the existing Docker Desktop
Linux environment (avoids case-sensitivity problems in the Mac's Nix store):

```console
mise run build:tycho-iso
```

Flash `artifacts/tycho/tycho-installer-x86_64.iso` to USB and boot with Ethernet
connected. The live environment accepts Luna's 1Password SSH key at
`nixos@tycho-installer.local`. From Luna, start installation with:

```console
ssh -t nixos@tycho-installer.local 'sudo tmux new-session -A -s tycho-install install-tycho'
```

It asks you to choose and confirm erasing the NVMe, installs the bundled system,
and prompts for your account password. After shutdown, remove the USB and power
on, then connect to `ncwade@tycho.local`. Secure Boot must already be disabled;
firmware changes can still require a temporary display. See the [installation and setup guide](docs/tycho.md)
for tailnet enrollment, backups, and rebuilds.

## NAS1 storage server

`nixosConfigurations.nas1` runs the NAS on its existing 16 GB boot device.
The five data drives are preserved, and only `/mnt/Data/documents` is mounted
and shared at `smb://nas1/docs`. The existing rsync.net backup runs daily at
midnight Central. See the [NAS1 operations and recovery guide](docs/nas1.md) for
preservation checks, operation, and recovery.

## Use

Personal macOS hosts (`luna` and `sungrave`) share the base configuration, while `sungrave` (`hosts/sungrave`) additionally hosts filtered Apple Mail (read-only + draft saving) and Contacts (read/create/update, no delete) via `apple-pim` and Signal via `signal-mcp` ([Signal MCP guide](docs/signal-mcp.md)) over Tailscale Services, and runs the persistent Antigravity CLI Remote Control daemon (`com.google.antigravity-cli-daemon`).

Build and activate Darwin hosts as your normal user so private SSH flake inputs use your user SSH agent and Nix cache, elevating with `sudo` only for profile activation. Both `mise` tasks default to the current Mac's `LocalHostName` and accept an explicit host name (`luna`, `sungrave`, or an employer host):

```console
nix flake check --no-build --all-systems
mise run build:darwin          # or: mise run build:darwin sungrave
mise run switch:darwin         # or: darwin-rebuild switch --sudo --flake .#sungrave
```

On `luna` and `sungrave`, [programs/1password-cli.nix](programs/1password-cli.nix) sets `OP_BIOMETRIC_UNLOCK_ENABLED=false` so the 1Password CLI (`op`) signs in standalone without needing the 1Password desktop app signed in. On a new host, add your account once via `op account add`, then sign into a shell session with `op_signin` (available in Fish, Zsh, and Bash). On `sungrave`, Git signing and SSH use macOS's `ssh-agent` (`/usr/bin/ssh-keygen` and `IdentityAgent=SSH_AUTH_SOCK`) rather than the 1Password desktop app; load your SSH key into `ssh-agent` on demand with `op_ssh_add` (default 8h lifetime, streamed straight from `op read` without touching disk).

Employer host names come from the private employer flake. The `homeConfigurations.mvm` output assembles the VM user profile; `scripts/mvm-home-manager.sh` targets this checkout at `~/src/github.com/ncwade/nix-hosts`.

## Build and update the servers

With Docker running, `mise run check:hosts` evaluates and builds both server
configurations. `mise run build:nas1` exports offline recovery artifacts to
`artifacts/nas1/build/`, and `mise run build:tycho-iso` writes the installer and
checksum to `artifacts/tycho/`. The tasks use a pinned x86_64 Linux builder.
On x86_64 Linux you can also build the system directly with Nix:

```console
nix build 'path:.#nixosConfigurations.nas1.config.system.build.toplevel'
nix build 'path:.#nixosConfigurations.tycho.config.system.build.toplevel'
```

Both server flakes already declare their complete roles. Tycho runs BookOrbit
and home monitoring. NAS1 runs the documents share, offsite backup, and
BookOrbit backup receiver. To deploy, reconcile a reviewed copy of the complete
source with `/etc/nixos` on the target, then run a remote NixOS rebuild. Keep a
copy of the previous source outside `/etc/nixos`. Wait for active backups and
imports to finish before testing or switching, and choose a window away from
scheduled jobs.

```sh
# Set both values for the server you are updating:
host=tycho
remote=ncwade@tycho.tailf3d82.ts.net
# For NAS1: host=nas1; remote=ncwade@192.168.3.63
ssh -t "$remote" "sudo nixos-rebuild build --flake path:/etc/nixos#$host --no-write-lock-file"
ssh -t "$remote" "sudo nixos-rebuild test --flake path:/etc/nixos#$host --no-write-lock-file"
# Verify the host and applications before making the generation persistent.
ssh -t "$remote" "sudo nixos-rebuild switch --flake path:/etc/nixos#$host --no-write-lock-file"
```

For Tycho, check a fresh SSH connection, BookOrbit, Home Assistant, and Grafana.
For NAS1, check SSH, the documents mount, SMB access, and the backup receiver.
The ISO and disk installer are for recovery or installation only.

## Update user configuration

Keep the checkouts side by side. Validate local edits without updating the published pin:

```console
nix flake check --no-build --all-systems --no-write-lock-file \
  --override-input nix-dotfiles path:../nix-dotfiles
```

After publishing the user-config changes:

```console
nix flake update nix-dotfiles
nix flake check --no-build --all-systems
```

Commit the updated lock file. Roll back a dependency update by restoring its previous lock-file revision. [Employer configuration](docs/employer-flakes.md) follows the same workflow.

## Migration and history

Machine-file history was extracted from the cleaned `ncwade/nix-config` branches as of `679e37ce806288f07c390ba6848e2a6f50ddf781`. Commits touching only user files were omitted; surviving commit IDs changed during extraction. Shared license/ignore history is retained in both new repositories.

Only cleaned branches were migrated. Old pull-request references and editor checkpoints were not imported. Older revisions are historical records and may refer to files that now belong in `nix-dotfiles`.

The original `nix-config` repository is retained; this migration does not purge GitHub-held references in that repository. Use this checkout for future machine changes. No host configuration was activated as part of the migration.
