{
  config,
  lib,
  pkgs,
  username,
  ...
}:

let
  cfg = config.personal.antigravityRemote;
in
{
  options.personal.antigravityRemote = {
    enable = lib.mkEnableOption "persistent Antigravity CLI Remote Control headless daemon";

    instanceName = lib.mkOption {
      type = lib.types.str;
      default = "sungrave";
      description = "Instance name shown in the Antigravity Remote Control dashboard (userSettings.cliRemoteControlHostname in ~/.gemini/config/config.json).";
    };

    binaryPath = lib.mkOption {
      type = lib.types.str;
      default = "/opt/homebrew/bin/agy";
      description = "Path to the agy executable.";
    };

    workingDirectory = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}";
      description = "Working directory for the Remote Control daemon.";
    };

    logDir = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/Library/Logs";
      description = "Directory for launchd stdout/stderr logs.";
    };

    installHomebrewCask = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Declare the antigravity-cli Homebrew cask.";
    };
  };

  config = lib.mkIf cfg.enable {
    homebrew.casks = lib.mkIf cfg.installHomebrewCask [ "antigravity-cli" ];

    system.activationScripts.postActivation.text = ''
      if [ ! -d ${lib.escapeShellArg cfg.logDir} ]; then
        /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0755 ${lib.escapeShellArg cfg.logDir}
      fi
    '';

    launchd.user.agents.antigravity-remote-control = {
      path = [
        "/Users/${username}/.local/share/mise/shims"
        "/Users/${username}/.local/bin"
        "/Users/${username}/.cargo/bin"
        "/Users/${username}/.nix-profile/bin"
        "/etc/profiles/per-user/${username}/bin"
        "/run/current-system/sw/bin"
        "/nix/var/nix/profiles/default/bin"
        "/opt/homebrew/bin"
        "/opt/homebrew/sbin"
        "/usr/local/bin"
        "/usr/bin"
        "/bin"
        "/usr/sbin"
        "/sbin"
      ];
      environment = {
        HOME = "/Users/${username}";
        USER = username;
        LOGNAME = username;
        AGY_CLI_DISABLE_AUTO_UPDATE = "true";
      };
      script = ''
        set -euo pipefail

        config_dir="$HOME/.gemini/config"
        config_file="$config_dir/config.json"
        instance_name=${lib.escapeShellArg cfg.instanceName}
        jq=${lib.escapeShellArg "${pkgs.jq}/bin/jq"}

        /bin/mkdir -p "$config_dir"

        write_config_atomically() {
          local tmp_file
          tmp_file="$(/usr/bin/mktemp "$config_dir/.config.json.XXXXXX")"
          if "$@" > "$tmp_file"; then
            /bin/chmod 0600 "$tmp_file"
            /bin/mv -f "$tmp_file" "$config_file"
            return 0
          fi
          /bin/rm -f "$tmp_file"
          return 1
        }

        if [ -f "$config_file" ]; then
          if "$jq" -e 'type == "object"' "$config_file" >/dev/null 2>&1; then
            if ! "$jq" -e --arg name "$instance_name" '.userSettings.cliRemoteControlHostname == $name' "$config_file" >/dev/null 2>&1; then
              write_config_atomically "$jq" --arg name "$instance_name" \
                '.userSettings = ((.userSettings // {}) + { cliRemoteControlHostname: $name })' \
                "$config_file"
            fi
          else
            echo "antigravity-remote-control: $config_file is not a valid JSON object; skipping cliRemoteControlHostname update" >&2
          fi
        else
          write_config_atomically "$jq" -n --arg name "$instance_name" \
            '{ userSettings: { cliRemoteControlHostname: $name } }'
        fi

        if [ ! -x ${lib.escapeShellArg cfg.binaryPath} ]; then
          echo "antigravity-remote-control: waiting for "${lib.escapeShellArg cfg.binaryPath} >&2
          exit 1
        fi

        exec ${lib.escapeShellArg cfg.binaryPath} remote-control serve
      '';
      serviceConfig = {
        Label = "com.google.antigravity-cli-daemon";
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 15;
        WorkingDirectory = cfg.workingDirectory;
        StandardOutPath = "${cfg.logDir}/antigravity-cli-daemon.log";
        StandardErrorPath = "${cfg.logDir}/antigravity-cli-daemon.log";
      };
    };
  };
}
