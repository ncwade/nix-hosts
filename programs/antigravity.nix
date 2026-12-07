{
  config,
  lib,
  pkgs,
  ...
}:

let
  antigravityKeyPath = "${config.home.homeDirectory}/.ssh/antigravity/signing_ed25519";
  gitSshSignAntigravity = pkgs.writeShellApplication {
    name = "git-ssh-sign-antigravity";
    runtimeInputs = [ ];
    text = ''
      signing_key="${antigravityKeyPath}"
      onepassword_sign="/Applications/1Password.app/Contents/MacOS/op-ssh-sign"

      is_sign=0
      prev=""
      for arg in "$@"; do
        if [ "$prev" = "-Y" ] && [ "$arg" = "sign" ]; then
          is_sign=1
          break
        fi
        if [ "$arg" = "-Ysign" ]; then
          is_sign=1
          break
        fi
        prev="$arg"
      done

      if [ "''${ANTIGRAVITY_AGENT:-}" = "1" ] && [ "$is_sign" -eq 1 ] && [ -r "$signing_key" ]; then
        args=()
        skip_next=0
        for arg in "$@"; do
          if [ "$skip_next" -eq 1 ]; then
            args+=("$signing_key")
            skip_next=0
            continue
          fi
          case "$arg" in
            -U)
              ;;
            -f)
              args+=("-f")
              skip_next=1
              ;;
            -f*)
              args+=("-f$signing_key")
              ;;
            *)
              args+=("$arg")
              ;;
          esac
        done
        unset SSH_AUTH_SOCK
        exec /usr/bin/ssh-keygen "''${args[@]}"
      fi

      exec "$onepassword_sign" "$@"
    '';
  };
in
{
  # Scope unattended commit signing to personal repos on personal macOS hosts; Defense
  # Unicorns repos and interactive (non-Antigravity) sessions continue using
  # 1Password's op-ssh-sign, and core.sshCommand stays 1Password-gated for push.
  programs.git.includes = lib.mkAfter [
    {
      condition = "gitdir/i:~/src/github.com/ncwade/";
      contents.gpg.ssh.program = "${gitSshSignAntigravity}/bin/git-ssh-sign-antigravity";
    }
  ];

  # Keep ~/.ssh/config unmanaged (matching rex.nix); ~/.ssh/config includes
  # ~/.ssh/config.d/*.conf before `Host *`. Prevent OpenSSH from contacting
  # 1Password or hanging on prompts during unattended Tailscale SSH sessions.
  home.file.".ssh/config.d/antigravity-tycho.conf".text = ''
    # Managed by nix-hosts (programs/antigravity.nix).
    Match host tycho,tycho.tailf3d82.ts.net,100.107.121.58 exec "test -n \"$ANTIGRAVITY_AGENT\""
        IdentityAgent none
        PubkeyAuthentication no
        BatchMode yes
  '';
}
