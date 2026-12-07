{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  fetchurl,
  unzip,
}:

let
  version = "3.20.0";

  src = fetchFromGitHub {
    owner = "omarshahine";
    repo = "apple-pim";
    tag = "v${version}";
    hash = "sha256-+DNL8C61ro5uOTZrU/oQnOWumQ1YXbOePtB7ND0lhzg=";
  };

  signedClis = fetchurl {
    url = "https://github.com/omarshahine/apple-pim/releases/download/v${version}/apple-pim-clis-${version}-universal.zip";
    hash = "sha256-sWBUopDaBqNc8VH1dnTnrJM0IW+k9LllU1kuCP+bg/k=";
  };

  signedHelper = fetchurl {
    url = "https://github.com/omarshahine/apple-pim/releases/download/v${version}/apple-pim-helper-${version}.zip";
    hash = "sha256-BqCYXF5Y41dI8CBpg2iA6eeUJiKTfYgXeWiwry2dKYg=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "apple-pim";
  inherit version src;

  nativeBuildInputs = [ unzip ];

  dontBuild = true;
  dontConfigure = true;
  # Preserve Developer ID signatures on the upstream universal CLIs and helper .app.
  dontFixup = true;

  installPhase = ''
    runHook preInstall

    local base="$out/share/apple-pim"
    mkdir -p "$base/mcp-server/dist" "$base/swift/.build/release"

    cp mcp-server/dist/server.js "$base/mcp-server/dist/server.js"
    cp mcp-server/package.json "$base/mcp-server/package.json"

    unzip -q ${signedClis} -d "$base/swift/.build/release"
    chmod 0755 \
      "$base/swift/.build/release/calendar-cli" \
      "$base/swift/.build/release/reminder-cli" \
      "$base/swift/.build/release/contacts-cli" \
      "$base/swift/.build/release/mail-cli"

    unzip -q ${signedHelper} -d "$base"

    runHook postInstall
  '';

  meta = {
    description = "Native macOS Apple PIM MCP server and Developer ID-signed CLIs";
    homepage = "https://github.com/omarshahine/apple-pim";
    license = lib.licenses.mit;
    platforms = lib.platforms.darwin;
  };
}
