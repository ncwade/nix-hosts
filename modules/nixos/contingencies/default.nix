{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.personal.contingencies;
in
{
  imports = [
    ../tailnet-services
    ./geo.nix
  ];

  options.personal.contingencies = {
    enable = lib.mkEnableOption "Contingencies mission-planning service on Tycho";

    url = lib.mkOption {
      type = lib.types.str;
      default = "https://contingencies.tailf3d82.ts.net";
      description = "Public tailnet HTTPS URL for Contingencies.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 3004;
      description = "External loopback HTTP port fronted for svc:contingencies.";
    };

    appPort = lib.mkOption {
      type = lib.types.port;
      default = 3006;
      description = "Internal loopback port for Contingencies API/app when fronted by nginx.";
    };

    redirectPort = lib.mkOption {
      type = lib.types.port;
      default = 3005;
      description = "Loopback HTTP redirect port for Contingencies HTTP -> HTTPS.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.contingencies = {
      enable = true;
      host = "127.0.0.1";
      port = if cfg.geo.enable then cfg.appPort else cfg.port;
      publicUrl = cfg.url;
      oidc = {
        enable = true;
        issuer = "https://idp.tailf3d82.ts.net";
        clientIdFile = "/var/lib/contingencies/secrets/oidc-client-id";
        clientSecretFile = "/var/lib/contingencies/secrets/oidc-client-secret";
        scopes = "openid profile email";
        displayName = "Tailscale";
        autoRedirect = true;
        # Include both contingencies-admin and existing home-monitoring-admin so
        # initial admin/owner access works immediately with the existing tsidp ACL.
        adminGroups = [
          "contingencies-admin"
          "home-monitoring-admin"
        ];
        defaultOrgName = "Contingencies";
        allowLocalOtp = false;
      };
      ai = {
        mode = "openai";
        baseUrl = "https://aperture.tailf3d82.ts.net/v1";
        model = "tycho/inkling-2-mini";
      };
    };

    systemd.services.contingencies-oidc-register = {
      description = "Register Contingencies OIDC client with tsidp if secrets are absent";
      wantedBy = [ "contingencies.service" ];
      before = [ "contingencies.service" ];
      requires = [ "contingencies-secrets.service" ];
      wants = [
        "network-online.target"
        "tsidp.service"
      ];
      after = [
        "contingencies-secrets.service"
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
          (lib.escapeShellArg config.services.contingencies.oidc.issuer)
          "--name"
          (lib.escapeShellArg "Tycho contingencies")
          "--redirect-uri"
          (lib.escapeShellArg "${cfg.url}/api/auth/oidc/callback")
          "--client-id-file"
          (lib.escapeShellArg (toString config.services.contingencies.oidc.clientIdFile))
          "--client-secret-file"
          (lib.escapeShellArg (toString config.services.contingencies.oidc.clientSecretFile))
          "--group"
          (lib.escapeShellArg config.services.contingencies.group)
        ];
      };
    };

    systemd.services.contingencies = {
      requires = [ "contingencies-oidc-register.service" ];
      after = [ "contingencies-oidc-register.service" ];
    };

    personal.tailnetServices.services.contingencies = {
      port = cfg.port;
      redirectPort = cfg.redirectPort;
      after = [ "contingencies.service" ];
    };

    services.nginx = {
      enable = true;
      virtualHosts =
        {
          contingencies-shortcut = {
            listen = [
              {
                addr = "127.0.0.1";
                port = cfg.redirectPort;
              }
            ];
            locations."/".return = "308 ${cfg.url}$request_uri";
          };
        }
        // lib.optionalAttrs cfg.geo.enable {
          contingencies-proxy = {
            listen = [
              {
                addr = "127.0.0.1";
                port = cfg.port;
              }
            ];
            locations."/geo/" = {
              alias = "${cfg.geo.dataDir}/public/";
              extraConfig = ''
                types {
                  application/vnd.pmtiles pmtiles;
                  application/x-protobuf pbf;
                }
                default_type application/octet-stream;
                sendfile on;
                etag on;
                add_header Cache-Control "public, max-age=86400" always;
                add_header Access-Control-Allow-Origin "${cfg.url}" always;
                add_header Vary "Origin" always;
              '';
            };
            locations."/" = {
              proxyPass = "http://127.0.0.1:${toString cfg.appPort}";
              extraConfig = ''
                proxy_http_version 1.1;
                proxy_set_header Host $host;
                proxy_set_header X-Forwarded-Proto https;
                proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
                proxy_read_timeout 120s;
                client_max_body_size 50m;
              '';
            };
          };
        };
    };

    systemd.services.nginx = lib.mkIf cfg.geo.enable {
      serviceConfig.ReadOnlyPaths = [ "${cfg.geo.dataDir}/public" ];
    };
  };
}
