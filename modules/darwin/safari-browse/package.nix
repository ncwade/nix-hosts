{
  lib,
  stdenvNoCC,
  fetchurl,
  _7zz,
}:

let
  version = "0.1.0";
in
stdenvNoCC.mkDerivation {
  pname = "safari-browse-app";
  inherit version;

  src = fetchurl {
    url = "https://github.com/ncwade/safari-browse/releases/download/v${version}/SafariBrowse-${version}-arm64.dmg";
    hash = "sha256-uu56YmCNTxJE2uTsEJNtZq2nS0i+8RzQPngn+8wi8Co=";
  };

  nativeBuildInputs = [ _7zz ];

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;
  # Preserve the notarized Developer ID code signature on SafariBrowse.app.
  dontFixup = true;

  installPhase = ''
    runHook preInstall

    mkdir -p "$out/Applications"
    # Pass -sns- so APFS extended attributes (e.g. com.apple.provenance) are not
    # extracted as literal '*:com.apple.provenance' files, which breaks codesign.
    7zz x -y -sns- -o"$out/Applications" "$src" SafariBrowse.app

    test -d "$out/Applications/SafariBrowse.app/Contents/PlugIns/SafariBrowseExtension.appex"
    test -x "$out/Applications/SafariBrowse.app/Contents/Helpers/safari-browse"
    test -x "$out/Applications/SafariBrowse.app/Contents/Helpers/safari-browse-relay"

    runHook postInstall
  '';

  meta = {
    description = "SafariBrowse macOS app, Safari Web Extension, and CLI for safari-browse";
    homepage = "https://github.com/ncwade/safari-browse";
    license = lib.licenses.mit;
    platforms = [ "aarch64-darwin" ];
  };
}
