{
  config,
  lib,
  pkgs,
  username,
  ...
}:

let
  cfg = config.personal.applePim;
  appsDir = builtins.dirOf cfg.helperAppPath;
  stateDir = "/Users/${username}/.local/state/apple-pim";
  helperStamp = "${stateDir}/helper-version";
  lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";

  readonlyBin = pkgs.writeShellScriptBin "apple-pim-mail-readonly" ''
    exec ${pkgs.nodejs}/bin/node ${./readonly-wrapper.mjs} \
      ${lib.escapeShellArg "${cfg.package}/share/apple-pim/mcp-server/dist/server.js"} "$@"
  '';

  pimConfigJson = builtins.toJSON {
    calendars = {
      enabled = false;
      mode = "all";
      items = [ ];
    };
    reminders = {
      enabled = false;
      mode = "all";
      items = [ ];
    };
    contacts = {
      enabled = true;
      mode = "all";
      items = [ ];
    };
    mail = {
      enabled = true;
    };
  };
in
{
  options.personal.applePim = {
    enable = lib.mkEnableOption "filtered Apple Mail and Contacts MCP server via apple-pim and mcp-proxy";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      description = "The apple-pim package providing dist/server.js, signed CLIs, and Apple PIM Helper.app.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8788;
      description = "Loopback HTTP port for mcp-proxy (127.0.0.1 only).";
    };

    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "pim";
      description = "Tailscale Service name (exposed as svc:<serviceName>).";
    };

    tailnetDomain = lib.mkOption {
      type = lib.types.str;
      default = "tailf3d82.ts.net";
      description = "Tailnet MagicDNS suffix.";
    };

    logDir = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/Library/Logs";
      description = "Directory for launchd stdout/stderr logs.";
    };

    helperAppPath = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/Applications/Apple PIM Helper.app";
      description = "Stable location for the Developer ID-signed Apple PIM Helper.app TCC bridge.";
    };

    defaultFromAccount = lib.mkOption {
      type = lib.types.str;
      default = "me@ncwade.com";
      description = "Default sender address or Mail account name used by save_draft when from_account is omitted.";
    };

    exposeTailscaleService = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Publish apple-pim as a Tailscale Service via personal.tailnetServices.";
    };
  };

  config = lib.mkIf cfg.enable {
    personal.tailnetServices.services.${cfg.serviceName} = lib.mkIf cfg.exposeTailscaleService {
      port = cfg.port;
    };

    home-manager.users.${username}.home.file.".config/apple-pim/config.json".text = pimConfigJson + "\n";

    # Install Developer ID-signed Apple PIM Helper.app at a stable path outside /nix/store
    # so Full Disk Access, Automation, and Contacts TCC grants (kTCCServiceAddressBook)
    # survive darwin-rebuild switches.
    # Keep the version stamp outside the .app bundle so its sealed signature stays intact.
    system.activationScripts.postActivation.text = ''
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0755 ${lib.escapeShellArg appsDir}
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0755 ${lib.escapeShellArg cfg.logDir}
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0755 ${lib.escapeShellArg stateDir}

      current_helper_ver=""
      if [ -f ${lib.escapeShellArg helperStamp} ]; then
        current_helper_ver="$(/bin/cat ${lib.escapeShellArg helperStamp} 2>/dev/null || true)"
      fi

      if [ ! -d ${lib.escapeShellArg cfg.helperAppPath} ] || [ "$current_helper_ver" != ${lib.escapeShellArg cfg.package.version} ]; then
        /bin/rm -rf ${lib.escapeShellArg cfg.helperAppPath}
        /usr/bin/ditto \
          ${lib.escapeShellArg "${cfg.package}/share/apple-pim/Apple PIM Helper.app"} \
          ${lib.escapeShellArg cfg.helperAppPath}
        /usr/sbin/chown -R ${lib.escapeShellArg username}:staff ${lib.escapeShellArg cfg.helperAppPath}
        printf '%s\n' ${lib.escapeShellArg cfg.package.version} > ${lib.escapeShellArg helperStamp}
        /usr/sbin/chown ${lib.escapeShellArg username}:staff ${lib.escapeShellArg helperStamp}
        if [ -x ${lib.escapeShellArg lsregister} ]; then
          ${lib.escapeShellArg lsregister} -f ${lib.escapeShellArg cfg.helperAppPath} >/dev/null 2>&1 || true
        fi
      fi
    '';

    # Runs in the user GUI session so Apple PIM Helper.app can access Mail.app, Envelope Index, and Contacts.
    launchd.user.agents.apple-pim-mcp = {
      path = [
        pkgs.nodejs
        "/usr/bin"
        "/bin"
        "/usr/sbin"
        "/sbin"
      ];
      environment = {
        HOME = "/Users/${username}";
        APPLE_PIM_HELPER_APP = cfg.helperAppPath;
        APPLE_PIM_SAVE_DRAFT_SCRIPT = "${./save-draft.applescript}";
        APPLE_PIM_DEFAULT_FROM = cfg.defaultFromAccount;
      };
      command = lib.concatStringsSep " " [
        (lib.escapeShellArg "${pkgs.mcp-proxy}/bin/mcp-proxy")
        "--host"
        "127.0.0.1"
        "--port"
        (toString cfg.port)
        "--pass-environment"
        "--"
        (lib.escapeShellArg "${readonlyBin}/bin/apple-pim-mail-readonly")
      ];
      serviceConfig = {
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 15;
        StandardOutPath = "${cfg.logDir}/apple-pim-mcp.log";
        StandardErrorPath = "${cfg.logDir}/apple-pim-mcp.log";
      };
    };
  };
}
