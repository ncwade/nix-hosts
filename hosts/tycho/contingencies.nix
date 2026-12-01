{ ... }:
{
  imports = [ ../../modules/nixos/contingencies ];

  personal.contingencies = {
    enable = true;
    geo = {
      enable = true;
      cutover = true;
      photonCutover = true;
      refresh.enable = true;
    };
  };

  services.contingencies.providers.pmtilesSourcePath =
    "/var/lib/contingencies-geo/public/us.pmtiles";
}
