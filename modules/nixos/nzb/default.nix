{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.personal.nzb;
  defaultBinderyImage = "ghcr.io/vavallee/bindery:1.56.0@sha256:fd8c42389fc2f3d00da8773adacc3589e8987962983f266cb9a50a363c92f1ad";
  mkShortcutVhost =
    app:
    lib.nameValuePair "${app.name}-shortcut" {
      listen = [
        {
          addr = "127.0.0.1";
          port = app.redirectPort;
        }
      ];
      locations."/".return = "308 ${app.url}$request_uri";
    };
  mkOauth2ProxyService =
    {
      name,
      proxyPort,
      upstreamPort,
      url,
      upstreamUnit,
    }:
    lib.nameValuePair "nzb-oauth2-proxy-${name}" {
      description = "OIDC proxy (tsidp) for ${name}";
      wantedBy = [ "multi-user.target" ];
      requires = [ "nzb-oidc-register.service" ];
      wants = [
        "network-online.target"
        "tsidp.service"
        upstreamUnit
      ];
      after = [
        "network-online.target"
        "nzb-oidc-register.service"
        "tsidp.service"
        upstreamUnit
      ];
      serviceConfig = {
        Type = "simple";
        DynamicUser = true;
        EnvironmentFile = "${cfg.oidc.stateDir}/${name}.env";
        ExecStart = lib.concatStringsSep " " [
          (lib.getExe pkgs.oauth2-proxy)
          "--provider=oidc"
          "--oidc-issuer-url=${lib.escapeShellArg cfg.oidc.issuer}"
          "--scope=${lib.escapeShellArg "openid profile email"}"
          "--http-address=127.0.0.1:${toString proxyPort}"
          "--upstream=http://127.0.0.1:${toString upstreamPort}"
          "--redirect-url=${lib.escapeShellArg "${url}/oauth2/callback"}"
          "--cookie-name=_oauth2_proxy_${name}"
          "--cookie-secure=true"
          "--cookie-samesite=lax"
          "--reverse-proxy=true"
          "--trusted-proxy-ip=127.0.0.1/32"
          "--skip-provider-button=true"
          "--insecure-oidc-allow-unverified-email=true"
          "--email-domain=*"
          "--oidc-groups-claim=groups"
          "--allowed-group=${lib.escapeShellArg cfg.oidc.allowedGroup}"
          "--code-challenge-method=S256"
          "--pass-basic-auth=false"
          "--pass-authorization-header=false"
          "--set-xauthrequest=false"
        ];
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        CapabilityBoundingSet = "";
        LockPersonality = true;
      };
    };
  tailnetApps = [
    {
      name = "bindery";
      port = cfg.bindery.port;
      redirectPort = cfg.bindery.redirectPort;
      url = cfg.bindery.url;
      after = [ "podman-bindery.service" ];
    }
    {
      name = "nzbget";
      port = cfg.nzbget.proxyPort;
      redirectPort = cfg.nzbget.redirectPort;
      url = cfg.nzbget.url;
      after = [
        "nzbget.service"
        "nzb-oauth2-proxy-nzbget.service"
      ];
    }
    {
      name = "prowlarr";
      port = cfg.prowlarr.proxyPort;
      redirectPort = cfg.prowlarr.redirectPort;
      url = cfg.prowlarr.url;
      after = [
        "prowlarr.service"
        "nzb-oauth2-proxy-prowlarr.service"
      ];
    }
  ];
in
{
  imports = [ ../tailnet-services ];

  options.personal.nzb = {
    enable = lib.mkEnableOption "NZB book acquisition stack (Bindery, NZBGet, Prowlarr) integrated with BookOrbit";

    downloadsDir = lib.mkOption {
      type = lib.types.str;
      default = "/srv/books/.nzb-downloads";
      description = "Host directory for NZBGet staging inside /srv/books to permit atomic moves and hardlinks.";
    };

    oidc = {
      issuer = lib.mkOption {
        type = lib.types.str;
        default = "https://idp.tailf3d82.ts.net";
        description = "Tailscale IdP (tsidp) issuer base URL.";
      };
      allowedGroup = lib.mkOption {
        type = lib.types.str;
        default = "home-monitoring-admin";
        description = "Required tsidp groups claim value for NZB stack SSO access.";
      };
      stateDir = lib.mkOption {
        type = lib.types.str;
        default = "/var/lib/nzb-oidc";
        description = "Root-owned state directory holding registered OIDC client env files.";
      };
    };

    bindery = {
      image = lib.mkOption {
        type = lib.types.str;
        default = defaultBinderyImage;
        description = "Digest-pinned Bindery OCI container image.";
      };
      port = lib.mkOption {
        type = lib.types.port;
        default = 8787;
        description = "Loopback HTTP port for Bindery.";
      };
      redirectPort = lib.mkOption {
        type = lib.types.port;
        default = 8788;
        description = "Loopback port for Bindery HTTP-to-HTTPS shortcut redirects.";
      };
      url = lib.mkOption {
        type = lib.types.str;
        default = "https://bindery.tailf3d82.ts.net";
        description = "Canonical Tailscale HTTPS URL for Bindery.";
      };
    };

    nzbget = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 6789;
        description = "Loopback HTTP port for NZBGet.";
      };
      redirectPort = lib.mkOption {
        type = lib.types.port;
        default = 6790;
        description = "Loopback port for NZBGet HTTP-to-HTTPS shortcut redirects.";
      };
      proxyPort = lib.mkOption {
        type = lib.types.port;
        default = 6791;
        description = "Loopback port for NZBGet oauth2-proxy fronted by svc:nzbget.";
      };
      url = lib.mkOption {
        type = lib.types.str;
        default = "https://nzbget.tailf3d82.ts.net";
        description = "Canonical Tailscale HTTPS URL for NZBGet.";
      };
    };

    prowlarr = {
      port = lib.mkOption {
        type = lib.types.port;
        default = 9696;
        description = "Loopback HTTP port for Prowlarr.";
      };
      redirectPort = lib.mkOption {
        type = lib.types.port;
        default = 9697;
        description = "Loopback port for Prowlarr HTTP-to-HTTPS shortcut redirects.";
      };
      proxyPort = lib.mkOption {
        type = lib.types.port;
        default = 9698;
        description = "Loopback port for Prowlarr oauth2-proxy fronted by svc:prowlarr.";
      };
      url = lib.mkOption {
        type = lib.types.str;
        default = "https://prowlarr.tailf3d82.ts.net";
        description = "Canonical Tailscale HTTPS URL for Prowlarr.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.personal.bookorbit.enable;
        message = "personal.nzb requires personal.bookorbit.enable for shared bookorbit UID/GID 2000 and /srv/books directories.";
      }
    ];

    systemd.tmpfiles.rules = [
      "d /var/lib/bindery 0750 bookorbit bookorbit -"
      "d ${cfg.oidc.stateDir} 0750 root bookorbit -"
      "d ${cfg.downloadsDir} 2770 bookorbit bookorbit -"
      "d ${cfg.downloadsDir}/complete 2770 bookorbit bookorbit -"
      "d ${cfg.downloadsDir}/incomplete 2770 bookorbit bookorbit -"
      "d ${cfg.downloadsDir}/nzb 2770 bookorbit bookorbit -"
      "d ${cfg.downloadsDir}/tmp 2770 bookorbit bookorbit -"
    ];

    services.nzbget = {
      enable = true;
      user = "nzbget";
      group = "bookorbit";
      settings = {
        ControlIP = "127.0.0.1";
        ControlPort = cfg.nzbget.port;
        ControlUsername = "";
        ControlPassword = "";
        MainDir = cfg.downloadsDir;
        DestDir = "${cfg.downloadsDir}/complete";
        InterDir = "${cfg.downloadsDir}/incomplete";
        NzbDir = "${cfg.downloadsDir}/nzb";
        QueueDir = "/var/lib/nzbget/queue";
        TempDir = "${cfg.downloadsDir}/tmp";
        UMask = "0002";
        Unpack = true;
        DirectUnpack = true;
        UnrarCmd = "${pkgs.unrar}/bin/unrar";
        SevenZipCmd = "${pkgs.p7zip}/bin/7z";
      };
    };

    systemd.services =
      {
        nzbget.serviceConfig = {
          NoNewPrivileges = true;
          ProtectHome = true;
          PrivateTmp = true;
        };

        nzb-oidc-register = {
          description = "Register NZB stack OIDC clients with tsidp if absent";
          wantedBy = [
            "podman-bindery.service"
            "nzb-oauth2-proxy-nzbget.service"
            "nzb-oauth2-proxy-prowlarr.service"
          ];
          before = [
            "podman-bindery.service"
            "nzb-oauth2-proxy-nzbget.service"
            "nzb-oauth2-proxy-prowlarr.service"
          ];
          wants = [
            "network-online.target"
            "tsidp.service"
          ];
          after = [
            "network-online.target"
            "tsidp.service"
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            User = "root";
            Group = "root";
            UMask = "0077";
            ExecStart = lib.concatStringsSep " " [
              "${pkgs.python3}/bin/python3"
              "${./register-oidc.py}"
              "--issuer"
              (lib.escapeShellArg cfg.oidc.issuer)
              "--state-dir"
              (lib.escapeShellArg cfg.oidc.stateDir)
              "--bindery-url"
              (lib.escapeShellArg cfg.bindery.url)
              "--nzbget-url"
              (lib.escapeShellArg cfg.nzbget.url)
              "--prowlarr-url"
              (lib.escapeShellArg cfg.prowlarr.url)
              "--bookorbit-group"
              "bookorbit"
            ];
          };
        };

        podman-bindery = {
          requires = [ "nzb-oidc-register.service" ];
          after = [
            "nzb-oidc-register.service"
            "tsidp.service"
          ];
          preStart = lib.mkBefore ''
            ${pkgs.util-linux}/bin/setpriv --reuid=2000 --regid=2000 --clear-groups \
              ${pkgs.python3}/bin/python3 ${./seed-bindery-oidc.py} \
              --db /var/lib/bindery/bindery.db \
              --client-id-file ${lib.escapeShellArg "${cfg.oidc.stateDir}/bindery-client-id"} \
              --issuer ${lib.escapeShellArg cfg.oidc.issuer} \
              --allowed-group ${lib.escapeShellArg cfg.oidc.allowedGroup}
          '';
        };
      }
      // builtins.listToAttrs [
        (mkOauth2ProxyService {
          name = "nzbget";
          proxyPort = cfg.nzbget.proxyPort;
          upstreamPort = cfg.nzbget.port;
          url = cfg.nzbget.url;
          upstreamUnit = "nzbget.service";
        })
        (mkOauth2ProxyService {
          name = "prowlarr";
          proxyPort = cfg.prowlarr.proxyPort;
          upstreamPort = cfg.prowlarr.port;
          url = cfg.prowlarr.url;
          upstreamUnit = "prowlarr.service";
        })
      ];

    services.prowlarr = {
      enable = true;
      openFirewall = false;
      settings = {
        server = {
          bindaddress = "127.0.0.1";
          port = cfg.prowlarr.port;
        };
        auth = {
          method = "External";
          required = "DisabledForLocalAddresses";
        };
        update = {
          mechanism = "external";
          automatically = false;
        };
        log.analyticsEnabled = false;
      };
    };

    virtualisation.oci-containers = {
      backend = lib.mkDefault "podman";
      containers.bindery = {
        image = cfg.bindery.image;
        user = "2000:2000";
        environmentFiles = [ "${cfg.oidc.stateDir}/bindery.env" ];
        environment = {
          BINDERY_PORT = toString cfg.bindery.port;
          BINDERY_DB_PATH = "/config/bindery.db";
          BINDERY_DATA_DIR = "/config";
          BINDERY_LIBRARY_DIR = "/books/ebooks";
          BINDERY_AUDIOBOOK_DIR = "/books/audiobooks";
          BINDERY_DOWNLOAD_DIR = "/books/.nzb-downloads/complete";
          BINDERY_DOWNLOAD_PATH_REMAP = "${cfg.downloadsDir}/complete:/books/.nzb-downloads/complete";
          BINDERY_TRUSTED_PROXY = "127.0.0.1/32,::1/128";
          BINDERY_OIDC_REDIRECT_BASE_URL = cfg.bindery.url;
          BINDERY_LOCAL_AUTH_ENABLED = "false";
          BINDERY_OIDC_AUTO_PROVISION = "true";
          BINDERY_OIDC_DEFAULT_ROLE = "admin";
          BINDERY_OIDC_ADMIN_GROUP = cfg.oidc.allowedGroup;
          BINDERY_OIDC_GROUP_CLAIM = "groups";
          BINDERY_OIDC_TAILSCALE_ISSUER = cfg.oidc.issuer;
          BINDERY_ALLOW_LAN_OIDC = "true";
          BINDERY_DOWNLOAD_ALLOW_LOOPBACK = "true";
          BINDERY_COOKIE_SECURE = "always";
          BINDERY_PUID = "2000";
          BINDERY_PGID = "2000";
          BINDERY_LOG_LEVEL = "info";
          HOME = "/tmp";
          TZ = "America/Chicago";
        };
        volumes = [
          "/var/lib/bindery:/config"
          "/srv/books:/books"
        ];
        extraOptions = [
          "--network=host"
          # Pin Tailscale MagicDNS so Podman does not snapshot a pre-MagicDNS
          # /etc/resolv.conf if tailscaled is restarting during activation/boot.
          "--dns=100.100.100.100"
          "--read-only"
          "--tmpfs=/tmp:rw,nosuid,nodev"
          "--cap-drop=ALL"
          "--security-opt=no-new-privileges"
        ];
      };
    };

    personal.tailnetServices.services = builtins.listToAttrs (
      map (app: {
        name = app.name;
        value = {
          inherit (app) port redirectPort after;
        };
      }) tailnetApps
    );

    services.nginx = {
      enable = true;
      virtualHosts = builtins.listToAttrs (map mkShortcutVhost tailnetApps);
    };
  };
}
