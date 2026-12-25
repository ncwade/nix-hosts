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
