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
      port = cfg.nzbget.port;
      redirectPort = cfg.nzbget.redirectPort;
      url = cfg.nzbget.url;
      after = [ "nzbget.service" ];
    }
    {
      name = "prowlarr";
      port = cfg.prowlarr.port;
      redirectPort = cfg.prowlarr.redirectPort;
      url = cfg.prowlarr.url;
      after = [ "prowlarr.service" ];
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

    systemd.services.nzbget.serviceConfig = {
      NoNewPrivileges = true;
      ProtectHome = true;
      PrivateTmp = true;
    };

    services.prowlarr = {
      enable = true;
      openFirewall = false;
      settings = {
        server = {
          bindaddress = "127.0.0.1";
          port = cfg.prowlarr.port;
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
