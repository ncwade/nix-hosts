{
  config,
  lib,
  pkgs,
  ...
}:

let
  antigravityKeyPath = "${config.home.homeDirectory}/.ssh/antigravity/signing_ed25519";
  fallbackSignProgram = config.programs.git.settings.gpg.ssh.program;
  gitSshSignAntigravity = pkgs.writeShellApplication {
    name = "git-ssh-sign-antigravity";
    runtimeInputs = [ ];
    text = ''
      signing_key="${antigravityKeyPath}"
      fallback_sign=${lib.escapeShellArg fallbackSignProgram}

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

      exec "$fallback_sign" "$@"
    '';
  };
  rexSkillMd = pkgs.runCommand "rex-skill.md" { } ''
    cat <<'EOF' > "$out"
    ---
    name: rex
    description: Use the rex CLI to manage Rex sessions, open tabs, arrange panes, run commands, inspect terminal output, and control connected Rex apps.
    ---

    EOF
    ${config.programs.rex.package}/bin/rex skill show >> "$out"
  '';
in
{
  programs.pi.manageRexSkill = false;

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
  home.file = {
    ".gemini/config/skills/rex/SKILL.md".source = rexSkillMd;
    ".agents/skills/rex/SKILL.md".source = rexSkillMd;
    ".ssh/config.d/antigravity-tycho.conf".text = ''
      # Managed by nix-hosts (programs/antigravity.nix).
      Match host tycho,tycho.tailf3d82.ts.net,100.107.121.58 exec "test -n \"$ANTIGRAVITY_AGENT\""
          IdentityAgent none
          PubkeyAuthentication no
          BatchMode yes
    '';
  };

  home.activation.configureAntigravityMcp = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    mcp_dir="${config.home.homeDirectory}/.gemini/config"
    mcp_file="$mcp_dir/mcp_config.json"
    jq=${lib.escapeShellArg "${pkgs.jq}/bin/jq"}
    safari_browse_cmd="/run/current-system/sw/bin/safari-browse"

    if [ -n "''${DRY_RUN:-}" ]; then
      echo "Would configure safari-browse MCP server in $mcp_file"
    else
      /bin/mkdir -p "$mcp_dir"

      write_mcp_atomically() {
        local tmp_file
        tmp_file="$(/usr/bin/mktemp "$mcp_dir/.mcp_config.json.XXXXXX")"
        if "$@" > "$tmp_file"; then
          /bin/chmod 0600 "$tmp_file"
          /bin/mv -f "$tmp_file" "$mcp_file"
          return 0
        fi
        /bin/rm -f "$tmp_file"
        return 1
      }

      if [ ! -s "$mcp_file" ]; then
        write_mcp_atomically "$jq" -n --arg cmd "$safari_browse_cmd" \
          '{ mcpServers: { "safari-browse": { command: $cmd, args: ["mcp"] } } }'
      elif "$jq" -e 'type == "object"' "$mcp_file" >/dev/null 2>&1; then
        if ! "$jq" -e --arg cmd "$safari_browse_cmd" \
          '.mcpServers["safari-browse"] == { command: $cmd, args: ["mcp"] }' \
          "$mcp_file" >/dev/null 2>&1; then
          write_mcp_atomically "$jq" --arg cmd "$safari_browse_cmd" \
            '.mcpServers = ((.mcpServers // {}) + { "safari-browse": { command: $cmd, args: ["mcp"] } })' \
            "$mcp_file"
        fi
      else
        echo "configureAntigravityMcp: $mcp_file is not a valid JSON object; skipping safari-browse MCP update" >&2
      fi
    fi
  '';
}
