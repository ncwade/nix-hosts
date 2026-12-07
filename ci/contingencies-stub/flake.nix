{
  description = "Minimal NixOS module stub for private contingencies input during public CI evaluation";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs = _: {
    nixosModules.default =
      {
        config,
        lib,
        pkgs,
        ...
      }:
      {
        options.services.contingencies = lib.mkOption {
          default = { };
          type = lib.types.submodule {
            freeformType = (pkgs.formats.json { }).type;
            options = {
              enable = lib.mkEnableOption "contingencies stub";
              group = lib.mkOption {
                type = lib.types.str;
                default = "contingencies";
              };
              oidc = lib.mkOption {
                default = { };
                type = lib.types.submodule {
                  freeformType = (pkgs.formats.json { }).type;
                  options = {
                    issuer = lib.mkOption {
                      type = lib.types.str;
                      default = "";
                    };
                    clientIdFile = lib.mkOption {
                      type = lib.types.str;
                      default = "";
                    };
                    clientSecretFile = lib.mkOption {
                      type = lib.types.str;
                      default = "";
                    };
                  };
                };
              };
              providers = lib.mkOption {
                default = { };
                type = lib.types.submodule {
                  freeformType = (pkgs.formats.json { }).type;
                };
              };
            };
          };
        };

        config = lib.mkIf config.services.contingencies.enable {
          systemd.services.contingencies.serviceConfig.ExecStart = lib.mkDefault "/bin/true";
        };
      };
  };
}
