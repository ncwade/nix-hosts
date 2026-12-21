{ lib, ... }:
{
  # On AC power, sleep the display without putting the laptop to sleep.
  # nix-darwin's power.sleep.* options use systemsetup, which applies to both
  # battery and AC power, so set charger-only (-c) power policy via pmset.
  system.activationScripts.power.text = lib.mkAfter ''
    /usr/bin/pmset -c sleep 0 displaysleep 10
  '';
}
