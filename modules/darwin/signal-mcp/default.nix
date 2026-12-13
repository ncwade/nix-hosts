{
  config,
  lib,
  pkgs,
  username,
  ...
}:

let
  cfg = config.personal.signalMcp;
  enableSendEnv = if cfg.enableSend then "1" else "0";

  commonEnv = {
    HOME = "/Users/${username}";
    SIGNAL_CLI_DATA_DIR = cfg.signalDataDir;
    SIGNAL_MCP_DB_PATH = cfg.dbPath;
    SIGNAL_MCP_SOCKET_PATH = cfg.socketPath;
    SIGNAL_MCP_DEVICE_NAME = cfg.deviceName;
    SIGNAL_MCP_ENABLE_SEND = enableSendEnv;
    SIGNAL_MCP_SYNC_INTERVAL_SECONDS = toString cfg.syncIntervalSeconds;
    SIGNAL_DESKTOP_DIR = cfg.signalDesktopDir;
    SIGNAL_CLI_BIN = "${cfg.signalCliPackage}/bin/signal-cli";
    SIGNAL_MCP_QRENCODE_BIN = "${pkgs.qrencode}/bin/qrencode";
  }
  // lib.optionalAttrs (cfg.account != null) {
    SIGNAL_MCP_ACCOUNT = cfg.account;
  };

  mkConfiguredBin =
    name: target:
    pkgs.writeShellScriptBin name ''
      export SIGNAL_CLI_DATA_DIR=${lib.escapeShellArg cfg.signalDataDir}
      export SIGNAL_MCP_DB_PATH=${lib.escapeShellArg cfg.dbPath}
      export SIGNAL_MCP_SOCKET_PATH=${lib.escapeShellArg cfg.socketPath}
      export SIGNAL_MCP_DEVICE_NAME=${lib.escapeShellArg cfg.deviceName}
      export SIGNAL_MCP_ENABLE_SEND=${lib.escapeShellArg enableSendEnv}
      export SIGNAL_DESKTOP_DIR=${lib.escapeShellArg cfg.signalDesktopDir}
      export SIGNAL_CLI_BIN=${lib.escapeShellArg "${cfg.signalCliPackage}/bin/signal-cli"}
      export SIGNAL_MCP_QRENCODE_BIN=${lib.escapeShellArg "${pkgs.qrencode}/bin/qrencode"}
      ${lib.optionalString (cfg.account != null) "export SIGNAL_MCP_ACCOUNT=${lib.escapeShellArg cfg.account}"}
      exec ${lib.escapeShellArg target} "$@"
    '';

  signalCliDaemonScript = pkgs.writeShellScript "signal-cli-daemon" ''
    set -euo pipefail
    umask 077
    /bin/mkdir -p ${lib.escapeShellArg cfg.stateDir} ${lib.escapeShellArg cfg.signalDataDir}
    /bin/chmod 0700 ${lib.escapeShellArg cfg.stateDir} ${lib.escapeShellArg cfg.signalDataDir}
    /bin/rm -f ${lib.escapeShellArg cfg.socketPath}
    exec ${lib.escapeShellArg "${cfg.signalCliPackage}/bin/signal-cli"} \
      --scrub-log \
      --data-dir ${lib.escapeShellArg cfg.signalDataDir} \
      daemon \
      --socket ${lib.escapeShellArg cfg.socketPath} \
      --no-receive-stdout \
      --receive-mode manual \
      --ignore-attachments \
      --ignore-stories \
      --ignore-avatars \
      --ignore-stickers
  '';

  linkBin = mkConfiguredBin "signal-mcp-link" "${cfg.package}/bin/signal-mcp-link";
  backfillBin = mkConfiguredBin "signal-mcp-backfill" "${cfg.package}/bin/signal-mcp-backfill";
  ctlBin = mkConfiguredBin "signal-mcp-ctl" "${cfg.package}/bin/signal-mcp-ctl";
in
{
  options.personal.signalMcp = {
    enable = lib.mkEnableOption "Signal message store, signal-cli daemon, backfill tools, and tailnet-only MCP server";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix {
        signal-cli = cfg.signalCliPackage;
      };
      description = "The signal-mcp package providing server, ingestor, backfill, and operator CLI tools.";
    };

    signalCliPackage = lib.mkOption {
      type = lib.types.package;
      default = pkgs.signal-cli;
      description = "The signal-cli package run in JSON-RPC daemon mode.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8789;
      description = "Loopback HTTP port for mcp-proxy (127.0.0.1 only).";
    };

    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "signal";
      description = "Tailscale Service name (exposed as svc:<serviceName>).";
    };

    tailnetDomain = lib.mkOption {
      type = lib.types.str;
      default = "tailf3d82.ts.net";
      description = "Tailnet MagicDNS suffix.";
    };

    exposeTailscaleService = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Publish signal-mcp as a Tailscale Service via personal.tailnetServices.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/.local/state/signal-mcp";
      description = "Persistent state directory (mode 0700) for SQLite store, UNIX socket, and signal-cli data.";
    };

    signalDataDir = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/signal-cli";
      description = "Persistent signal-cli --data-dir path (mode 0700).";
    };

    dbPath = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/messages.db";
      description = "Durable SQLite WAL database path for live and backfilled messages.";
    };

    socketPath = lib.mkOption {
      type = lib.types.str;
      default = "${cfg.stateDir}/signal-cli.sock";
      description = "Local UNIX domain socket for signal-cli JSON-RPC daemon.";
    };

    logDir = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/Library/Logs";
      description = "Directory for launchd operational logs (message contents are never logged).";
    };

    deviceName = lib.mkOption {
      type = lib.types.str;
      default = "sungrave-signal-mcp";
      description = "Device display name used when linking signal-cli to Signal.";
    };

    account = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Optional explicit Signal account E.164 number; when null, auto-detects the linked account.";
    };

    enableSend = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Allow the MCP send_message tool to send live Signal messages. Disabled by default.";
    };

    syncIntervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Interval in seconds between periodic contact/group metadata syncs from signal-cli.";
    };

    signalDesktopDir = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/Library/Application Support/Signal";
      description = "Signal Desktop application data directory used by signal-mcp-backfill.";
    };

    installSignalDesktop = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Ensure the Signal Desktop Homebrew cask ('signal') is declared for history backfill.";
    };
  };

  config = lib.mkIf cfg.enable {
    personal.tailnetServices.services.${cfg.serviceName} = lib.mkIf cfg.exposeTailscaleService {
      port = cfg.port;
    };

    homebrew.casks = lib.mkIf cfg.installSignalDesktop [ "signal" ];

    environment.systemPackages = [
      cfg.signalCliPackage
      linkBin
      backfillBin
      ctlBin
    ];

    system.activationScripts.postActivation.text = ''
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0700 ${lib.escapeShellArg cfg.stateDir}
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0700 ${lib.escapeShellArg cfg.signalDataDir}
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0755 ${lib.escapeShellArg cfg.logDir}
    '';

    # 1. Persistent signal-cli JSON-RPC daemon over a local UNIX socket.
    # Uses --scrub-log and --no-receive-stdout so message contents never hit logs,
    # and --receive-mode manual so messages are only pulled while signal-mcp-ingest is subscribed.
    launchd.user.agents.signal-cli = {
      environment = {
        HOME = "/Users/${username}";
      };
      command = "${signalCliDaemonScript}";
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 15;
        Umask = 63; # 0077
        StandardOutPath = "${cfg.logDir}/signal-cli.log";
        StandardErrorPath = "${cfg.logDir}/signal-cli.log";
      };
    };

    # 2. Always-on durable ingestor persisting live Signal messages + contacts/groups to SQLite.
    launchd.user.agents.signal-mcp-ingest = {
      environment = commonEnv;
      command = lib.escapeShellArg "${cfg.package}/bin/signal-mcp-ingest";
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 10;
        Umask = 63; # 0077
        StandardOutPath = "${cfg.logDir}/signal-mcp-ingest.log";
        StandardErrorPath = "${cfg.logDir}/signal-mcp-ingest.log";
      };
    };

    # 3. MCP server exposed over loopback Streamable HTTP (/mcp) via mcp-proxy,
    # matching apple-pim-mcp and proxied exclusively onto the tailnet via Tailscale Service.
    launchd.user.agents.signal-mcp = {
      path = [
        "/usr/bin"
        "/bin"
        "/usr/sbin"
        "/sbin"
      ];
      environment = commonEnv;
      command = lib.concatStringsSep " " [
        (lib.escapeShellArg "${pkgs.mcp-proxy}/bin/mcp-proxy")
        "--host"
        "127.0.0.1"
        "--port"
        (toString cfg.port)
        "--log-level"
        "WARNING"
        "--pass-environment"
        "--"
        (lib.escapeShellArg "${cfg.package}/bin/signal-mcp-server")
      ];
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 15;
        Umask = 63; # 0077
        StandardOutPath = "${cfg.logDir}/signal-mcp.log";
        StandardErrorPath = "${cfg.logDir}/signal-mcp.log";
      };
    };
  };
}
