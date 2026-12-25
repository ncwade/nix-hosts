{
  config,
  lib,
  pkgs,
  username,
  ...
}:

let
  cfg = config.personal.safariBrowse;
  appsDir = builtins.dirOf cfg.appPath;
  stateDir = "/Users/${username}/.local/state/safari-browse";
  appStamp = "${stateDir}/nix-app-store-path";
  extPath = "${cfg.appPath}/Contents/PlugIns/SafariBrowseExtension.appex";
  lsregister = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister";

  cliWrapper = pkgs.writeShellScriptBin "safari-browse" ''
    exec ${lib.escapeShellArg "${cfg.appPath}/Contents/Helpers/safari-browse"} "$@"
  '';
in
{
  options.personal.safariBrowse = {
    enable = lib.mkEnableOption "SafariBrowse.app and safari-browse CLI";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./package.nix { };
      description = "The safari-browse-app package containing the notarized Developer ID SafariBrowse.app.";
    };

    appPath = lib.mkOption {
      type = lib.types.str;
      default = "/Users/${username}/Applications/SafariBrowse.app";
      description = "Stable installation path for SafariBrowse.app outside /nix/store.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ cliWrapper ];

    # Install SafariBrowse.app at a stable path outside /nix/store so Safari
    # extension enablement and website permissions survive darwin-rebuild switches.
    # Keep the store-path stamp outside the .app bundle so its sealed signature stays intact.
    system.activationScripts.postActivation.text = ''
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0755 ${lib.escapeShellArg appsDir}
      /usr/bin/install -d -o ${lib.escapeShellArg username} -g staff -m 0700 ${lib.escapeShellArg stateDir}

      current_safari_browse_store=""
      if [ -f ${lib.escapeShellArg appStamp} ]; then
        current_safari_browse_store="$(/bin/cat ${lib.escapeShellArg appStamp} 2>/dev/null || true)"
      fi

      if [ ! -d ${lib.escapeShellArg cfg.appPath} ] || [ "$current_safari_browse_store" != ${lib.escapeShellArg "${cfg.package}"} ]; then
        /bin/chmod -R u+w ${lib.escapeShellArg cfg.appPath} 2>/dev/null || true
        /bin/rm -rf ${lib.escapeShellArg cfg.appPath}
        /usr/bin/ditto \
          ${lib.escapeShellArg "${cfg.package}/Applications/SafariBrowse.app"} \
          ${lib.escapeShellArg cfg.appPath}
        /bin/chmod -R u+w ${lib.escapeShellArg cfg.appPath}
        /usr/sbin/chown -R ${lib.escapeShellArg username}:staff ${lib.escapeShellArg cfg.appPath}
        printf '%s\n' ${lib.escapeShellArg "${cfg.package}"} > ${lib.escapeShellArg appStamp}
        /usr/sbin/chown ${lib.escapeShellArg username}:staff ${lib.escapeShellArg appStamp}
        /bin/chmod 0600 ${lib.escapeShellArg appStamp}

        safari_browse_uid="$(/usr/bin/id -u ${lib.escapeShellArg username})"
        if [ -x ${lib.escapeShellArg lsregister} ]; then
          /bin/launchctl asuser "$safari_browse_uid" /usr/bin/sudo --user=${lib.escapeShellArg username} -- \
            ${lib.escapeShellArg lsregister} -f ${lib.escapeShellArg cfg.appPath} >/dev/null 2>&1 \
            || ${lib.escapeShellArg lsregister} -f ${lib.escapeShellArg cfg.appPath} >/dev/null 2>&1 \
            || true
        fi
        /bin/launchctl asuser "$safari_browse_uid" /usr/bin/sudo --user=${lib.escapeShellArg username} -- \
          /usr/bin/pluginkit -a ${lib.escapeShellArg extPath} >/dev/null 2>&1 \
          || true
      fi
    '';
  };
}
