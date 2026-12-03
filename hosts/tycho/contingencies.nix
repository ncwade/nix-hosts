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
  services.contingencies.providers.terrainDemSourcePath =
    "/var/lib/contingencies-geo/public/us-terrarium.pmtiles";
  services.contingencies.providers.aoiDemDir =
    "/var/lib/contingencies-geo/public";
}
