{
  lib,
  pkgs,
  username,
  ...
}:
let
  posixOpSignin = ''
    op_signin() {
      local env_cmd
      env_cmd="$(command op signin "$@")" || return $?
      eval "$env_cmd"
    }
  '';
  opSshAdd = pkgs.writeShellApplication {
    name = "op_ssh_add";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      lifetime="''${OP_SSH_KEY_LIFETIME:-8h}"
      ref="''${OP_SSH_KEY_REF:-}"

      while [ "$#" -gt 0 ]; do
        case "$1" in
          -t|--lifetime)
            if [ "$#" -lt 2 ]; then
              printf '%s\n' "op_ssh_add: $1 requires a value (e.g. 8h)" >&2
              exit 2
            fi
            lifetime="$2"
            shift 2
            ;;
          -h|--help)
            cat <<'EOF'
      Usage: op_ssh_add [-t <lifetime>] [op-reference | item-title-or-id]

      Load an SSH private key from 1Password CLI into macOS ssh-agent without
      writing it to disk. Defaults to a single SSH Key item (or one titled
      "SSH Key") and an 8h agent lifetime (override via OP_SSH_KEY_REF and
      OP_SSH_KEY_LIFETIME).
      EOF
            exit 0
            ;;
          *)
            ref="$1"
            shift
            ;;
        esac
      done

      if [ -z "''${SSH_AUTH_SOCK:-}" ] || [[ "$SSH_AUTH_SOCK" == */2BUA8C4S2C.com.1password/t/agent.sock ]]; then
        launchd_sock="$(/bin/launchctl getenv SSH_AUTH_SOCK 2>/dev/null || true)"
        if [ -n "$launchd_sock" ] && [ -S "$launchd_sock" ]; then
          export SSH_AUTH_SOCK="$launchd_sock"
        else
          printf '%s\n' "op_ssh_add: no usable ssh-agent socket found (SSH_AUTH_SOCK=''${SSH_AUTH_SOCK:-unset})" >&2
          exit 1
        fi
      fi

      if [[ "$ref" == op://* ]]; then
        case "$ref" in
          *\?*)
            case "$ref" in
              *ssh-format=*) secret_ref="$ref" ;;
              *) secret_ref="''${ref}&ssh-format=openssh" ;;
            esac
            ;;
          *)
            secret_ref="''${ref}?ssh-format=openssh"
            ;;
        esac
      else
        items_json="$(op item list --categories "SSH Key" --format json)"
        if [ -n "$ref" ]; then
          match="$(printf '%s' "$items_json" | jq -r --arg ref "$ref" '
            [ .[] | select(.id == $ref or .title == $ref) ]
            | if length == 1 then "\(.[0].vault.id)/\(.[0].id)"
              elif length == 0 then "NONE"
              else "MULTI"
              end
          ')"
        else
          match="$(printf '%s' "$items_json" | jq -r '
            if length == 1 then "\(.[0].vault.id)/\(.[0].id)"
            elif length == 0 then "NONE"
            else
              ([ .[] | select(.title == "SSH Key") ]) as $named
              | if ($named | length) == 1 then "\($named[0].vault.id)/\($named[0].id)"
                else "MULTI"
                end
            end
          ')"
        fi

        case "$match" in
          NONE)
            if [ -n "$ref" ]; then
              printf 'op_ssh_add: no matching SSH Key item found in 1Password for %s.\n' "$ref" >&2
            else
              printf '%s\n' "op_ssh_add: no matching SSH Key item found in 1Password." >&2
            fi
            exit 1
            ;;
          MULTI)
            printf '%s\n' "op_ssh_add: multiple SSH Key items found; pass one explicitly:" >&2
            printf '%s' "$items_json" | jq -r '.[] | "  \(.title) (vault: \(.vault.name), id: \(.id))"' >&2
            exit 1
            ;;
          *)
            secret_ref="op://''${match}/private key?ssh-format=openssh"
            ;;
        esac
      fi

      op read "$secret_ref" | /usr/bin/ssh-add -t "$lifetime" -
    '';
  };
in
{
  # Run 1Password CLI (`op`) in standalone mode on personal Macs so CLI sign-in
  # (`op account add` / `op_signin`) does not require the 1Password desktop app
  # to be signed in or unlocked.
  environment.variables.OP_BIOMETRIC_UNLOCK_ENABLED = "false";

  programs.zsh.interactiveShellInit = lib.mkAfter posixOpSignin;
  programs.bash.interactiveShellInit = lib.mkAfter posixOpSignin;

  home-manager.users.${username} = {
    home.packages = [ opSshAdd ];
    home.sessionVariables.OP_BIOMETRIC_UNLOCK_ENABLED = "false";
    xdg.configFile."fish/conf.d/1password-cli.fish".text = ''
      # Managed by nix-hosts (programs/1password-cli.nix).
      # Disable 1Password desktop-app integration so `op` signs in purely via the CLI.
      set -gx OP_BIOMETRIC_UNLOCK_ENABLED false

      function op_signin --description 'Sign in to 1Password CLI without the desktop app'
          set -l env_lines (command op signin $argv)
          or return $status
          set -l normalized (string replace -r '^set -x ' 'set -gx ' -- $env_lines)
          printf '%s\n' $normalized | source
      end
    '';
  };
}
