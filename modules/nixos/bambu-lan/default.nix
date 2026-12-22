{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.personal.bambuLan;
  bambuBin = lib.getExe cfg.package;
  dataDir = "${cfg.stateDir}/data";

  setupHelper = pkgs.writeShellApplication {
    name = "bambu-lan-setup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      set -euo pipefail

      if [ "$(id -u)" -ne 0 ]; then
        echo "bambu-lan-setup must be run as root (try: sudo bambu-lan-setup)" >&2
        exit 1
      fi

      install -d -m 0750 -o bambu-lan -g bambu-lan ${lib.escapeShellArg cfg.stateDir} ${lib.escapeShellArg dataDir}

      uid=$(id -u bambu-lan)
      gid=$(id -g bambu-lan)

      setpriv --reuid="$uid" --regid="$gid" --clear-groups -- \
        env \
          HOME=${lib.escapeShellArg cfg.stateDir} \
          BAMBU_LAN_CONFIG_DIR=${lib.escapeShellArg cfg.stateDir} \
          BAMBU_LAN_DATA_DIR=${lib.escapeShellArg dataDir} \
          ${bambuBin} setup

      if [ -f ${lib.escapeShellArg "${cfg.stateDir}/config.toml"} ]; then
        chown bambu-lan:bambu-lan ${lib.escapeShellArg "${cfg.stateDir}/config.toml"}
        chmod 0600 ${lib.escapeShellArg "${cfg.stateDir}/config.toml"}
      fi

      echo "Next steps:"
      echo "  sudo bambu-lan-doctor"
      echo "  sudo systemctl restart bambu-lan"
    '';
  };

  doctorHelper = pkgs.writeShellApplication {
    name = "bambu-lan-doctor";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    text = ''
      set -euo pipefail

      if [ "$(id -u)" -ne 0 ]; then
        echo "bambu-lan-doctor must be run as root (try: sudo bambu-lan-doctor)" >&2
        exit 1
      fi

      uid=$(id -u bambu-lan)
      gid=$(id -g bambu-lan)

      exec setpriv --reuid="$uid" --regid="$gid" --clear-groups -- \
        env \
          HOME=${lib.escapeShellArg cfg.stateDir} \
          BAMBU_LAN_CONFIG_DIR=${lib.escapeShellArg cfg.stateDir} \
          BAMBU_LAN_DATA_DIR=${lib.escapeShellArg dataDir} \
          BAMBU_URL=${lib.escapeShellArg "http://127.0.0.1:${toString cfg.port}"} \
          ${bambuBin} doctor
    '';
  };
in
{
  imports = [ ../tailnet-services ];

  options.personal.bambuLan = {
    enable = lib.mkEnableOption "bambu-lan offline Bambu Lab printer server published as a Tailscale Service";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      description = "bambu-lan package used to run the server and CLI helpers.";
    };

    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "bambu-lan";
      description = "Tailscale Service name (published as svc:<serviceName>).";
    };

    url = lib.mkOption {
      type = lib.types.str;
      default = "https://bambu-lan.tailf3d82.ts.net";
      description = "Canonical Tailscale HTTPS URL for bambu-lan.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8088;
      description = "Loopback HTTP port for bambu-lan.";
    };

    redirectPort = lib.mkOption {
      type = lib.types.port;
      default = 8089;
      description = "Loopback port for HTTP-to-HTTPS shortcut redirects.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/bambu-lan";
      description = "State directory holding runtime config.toml and cache data.";
    };

    demo = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Run bambu-lan in simulated demo mode without a physical printer.";
    };

    demoModel = lib.mkOption {
      type = lib.types.str;
      default = "X2D";
      description = "Printer model code simulated when demo mode is enabled.";
    };
  };

  config = lib.mkIf cfg.enable {
    users.users.bambu-lan = {
      isSystemUser = true;
      group = "bambu-lan";
      home = cfg.stateDir;
    };
    users.groups.bambu-lan = { };

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 bambu-lan bambu-lan -"
      "d ${dataDir} 0750 bambu-lan bambu-lan -"
    ];

    environment.systemPackages = [
      cfg.package
      setupHelper
      doctorHelper
    ];

    systemd.services.bambu-lan = {
      description = "bambu-lan offline Bambu Lab printer server";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      unitConfig.ConditionPathExists = lib.optionals (!cfg.demo) [
        "${cfg.stateDir}/config.toml"
      ];
      environment = {
        BAMBU_LAN_CONFIG_DIR = cfg.stateDir;
        BAMBU_LAN_DATA_DIR = dataDir;
        PYTHONUNBUFFERED = "1";
      };
      serviceConfig = {
        Type = "simple";
        User = "bambu-lan";
        Group = "bambu-lan";
        WorkingDirectory = cfg.stateDir;
        ExecStart = lib.concatStringsSep " " (
          [
            bambuBin
            "serve"
            "--bind"
            "127.0.0.1"
            "--port"
            (toString cfg.port)
          ]
          ++ lib.optionals cfg.demo [
            "--demo"
            "--model"
            (lib.escapeShellArg cfg.demoModel)
          ]
        );
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ReadWritePaths = [ cfg.stateDir ];
        CapabilityBoundingSet = "";
        LockPersonality = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        UMask = "0077";
      };
    };

    personal.tailnetServices.services.${cfg.serviceName} = {
      port = cfg.port;
      redirectPort = cfg.redirectPort;
      after = [ "bambu-lan.service" ];
    };

    services.nginx = {
      enable = true;
      virtualHosts."${cfg.serviceName}-shortcut" = {
        listen = [
          {
            addr = "127.0.0.1";
            port = cfg.redirectPort;
          }
        ];
        locations."/".return = "308 ${cfg.url}$request_uri";
      };
    };
  };
}
