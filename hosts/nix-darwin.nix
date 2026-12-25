{
  lib,
  pkgs,
  username,
  ...
}:

{
  imports = [
    ../programs/homebrew.nix
  ];
  nix.enable = false;
  system.stateVersion = 4;

  nixpkgs.hostPlatform = "aarch64-darwin";
  nixpkgs.overlays = [
    # Work around upstream clang-23 -Wincompatible-pointer-types failure in
    # gfxstream's MacNative.m (pulled in by colima -> krunkit -> libkrun-efi -> rutabaga_gfx).
    # Remove once nixpkgs fixes pkgs.gfxstream on aarch64-darwin.
    (_final: prev: {
      gfxstream = prev.gfxstream.overrideAttrs (old: {
        env = (old.env or { }) // {
          NIX_CFLAGS_COMPILE = toString [
            (old.env.NIX_CFLAGS_COMPILE or "")
            "-Wno-error=incompatible-pointer-types"
          ];
        };
      });
      # Work around Cargo 1.100 OUT_DIR layout mismatch in television 0.15.9's build.rs,
      # which uses out_dir.ancestors().nth(4) to place target/<triple>/assets/tv.1.
      # Remove once nixpkgs fixes pkgs.television.
      television = prev.television.overrideAttrs (old: {
        postPatch =
          (old.postPatch or "")
          + ''
            substituteInPlace build.rs \
              --replace-fail 'out_dir
                    .ancestors()
                    .nth(4)
                    .unwrap()' 'PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("target").join(std::env::var("TARGET").unwrap())'
          '';
      });
    })
  ];

  system.primaryUser = username;
  users.users.${username} = {
    name = username;
    home = "/Users/${username}";
  };

  programs.zsh.enable = true;
  programs.fish.enable = true;
  environment.shells = [ pkgs.fish ];
  # Allow nix-darwin to adopt /etc/shells cleanly on Macs where
  # /run/current-system/sw/bin/fish was previously appended manually.
  environment.etc."shells".knownSha256Hashes = [
    "86104fd10646092ca284494c40d14b53430cff5ebcb088f7603d8aa8ac753102"
  ];
  system.activationScripts.postActivation.text = ''
    fish_shell="/run/current-system/sw/bin/fish"
    if { [ -x "$fish_shell" ] || [ -x "$systemConfig/sw/bin/fish" ]; } && /usr/bin/grep -Fxq "$fish_shell" /etc/shells; then
      current_shell="$(/usr/bin/dscl . -read ${lib.escapeShellArg "/Users/${username}"} UserShell 2>/dev/null | /usr/bin/awk '{print $2}')"
      if [ "$current_shell" != "$fish_shell" ]; then
        /usr/bin/dscl . -create ${lib.escapeShellArg "/Users/${username}"} UserShell "$fish_shell"
      fi
    fi
  '';
  environment.systemPackages = [
    pkgs.fastfetch
    pkgs.neovim
    pkgs.starship
  ];
  fonts.packages = [
    pkgs.jetbrains-mono
    pkgs.nerd-fonts.jetbrains-mono
  ];
  security.pam.services.sudo_local = {
    touchIdAuth = true;
    reattach = true;
  };
}
