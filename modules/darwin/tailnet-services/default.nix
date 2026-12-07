{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.personal.tailnetServices;
  socket = "${cfg.runtimeDir}/tailscaled.sock";
  ts = "${pkgs.tailscale}/bin/tailscale --socket=${lib.escapeShellArg socket}";
  apps = lib.mapAttrsToList (name: app: app // { inherit name; }) cfg.services;
  ctl = pkgs.writeShellScriptBin "tailnet-services-ctl" ''
    exec ${ts} "$@"
  '';
in
{
  options.personal.tailnetServices = {
    enable = lib.mkEnableOption "dedicated tagged tailscaled for macOS Tailscale Services";

    hostName = lib.mkOption {
      type = lib.types.str;
      default = "sungrave-services";
      description = "Tailscale node hostname for the dedicated Services daemon.";
    };

    tag = lib.mkOption {
      type = lib.types.str;
      default = "tag:sungrave-services";
      description = "Tailscale ACL tag required to advertise Tailscale Services.";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/tailnet-services";
      description = "Persistent state directory for the dedicated tailscaled identity.";
    };

    runtimeDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/run/tailnet-services";
      description = "Runtime socket directory for the dedicated tailscaled daemon.";
    };

    services = lib.mkOption {
      default = { };
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            port = lib.mkOption {
              type = lib.types.port;
              description = "Local loopback port proxied by this Tailscale Service.";
            };
          };
        }
      );
      description = "Named Tailscale Services (svc:<name>) to publish on HTTPS 443.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.versionAtLeast pkgs.tailscale.version "1.94";
        message = "The shared Tailscale Services host requires Tailscale 1.94 or later.";
      }
    ];

    # Provide a scoped wrapper without adding pkgs.tailscale to PATH so
    # /usr/local/bin/tailscale (Tailscale.app) is never shadowed.
    environment.systemPackages = [ ctl ];

    # Dedicated userspace node for Tailscale Services; Tailscale.app stays untouched.
    launchd.daemons.tailnet-services = {
      script = ''
        set -euo pipefail
        /usr/bin/install -d -o root -g wheel -m 0700 ${lib.escapeShellArg cfg.stateDir}
        /usr/bin/install -d -o root -g wheel -m 0700 ${lib.escapeShellArg cfg.runtimeDir}
        exec ${pkgs.tailscale}/bin/tailscaled \
          --tun=userspace-networking \
          --statedir=${lib.escapeShellArg cfg.stateDir} \
          --state=${lib.escapeShellArg "${cfg.stateDir}/tailscaled.state"} \
          --socket=${lib.escapeShellArg socket} \
          --port=0
      '';
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 10;
        StandardOutPath = "/var/log/tailnet-services.log";
        StandardErrorPath = "/var/log/tailnet-services.log";
      };
    };

    # Idempotent oneshot publisher; retries on non-zero exit until tailnet-services
    # is enrolled with the expected tag, then exits 0.
    launchd.daemons.tailnet-services-publish = {
      script = ''
        set -euo pipefail
        if [ ! -S ${lib.escapeShellArg socket} ]; then
          echo "tailnet-services-publish: waiting for ${socket}" >&2
          exit 1
        fi

        ${ts} status --json | ${pkgs.jq}/bin/jq -e --arg tag ${lib.escapeShellArg cfg.tag} \
          '.BackendState == "Running" and ((.Self.Tags // []) | index($tag) != null)' >/dev/null

        ${ts} set --hostname=${lib.escapeShellArg cfg.hostName} \
          --accept-dns=false --accept-routes=false

        ${lib.concatMapStringsSep "\n" (app: ''
          ${ts} serve --service=svc:${app.name} --https=443 --yes http://127.0.0.1:${toString app.port}
        '') apps}
      '';
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = {
          SuccessfulExit = false;
        };
        ThrottleInterval = 15;
        StandardOutPath = "/var/log/tailnet-services-publish.log";
        StandardErrorPath = "/var/log/tailnet-services-publish.log";
      };
    };
  };
}
