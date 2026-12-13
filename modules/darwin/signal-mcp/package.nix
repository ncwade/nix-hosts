{
  lib,
  stdenvNoCC,
  makeWrapper,
  python3,
  signal-cli,
  qrencode,
}:

let
  pythonEnv = python3.withPackages (ps: [
    ps.sqlcipher3
    ps.cryptography
  ]);
in
stdenvNoCC.mkDerivation {
  pname = "signal-mcp";
  version = "0.1.0";

  src = ./src;

  nativeBuildInputs = [ makeWrapper ];

  dontBuild = true;
  dontConfigure = true;

  installPhase = ''
    runHook preInstall

    local site="$out/lib/signal-mcp"
    mkdir -p "$site" "$out/bin"
    cp -r signal_mcp "$site/signal_mcp"

    makeWrapper ${pythonEnv}/bin/python3 "$out/bin/signal-mcp-server" \
      --set PYTHONPATH "$site" \
      --add-flags "-m" \
      --add-flags "signal_mcp.server"

    makeWrapper ${pythonEnv}/bin/python3 "$out/bin/signal-mcp-ingest" \
      --set PYTHONPATH "$site" \
      --add-flags "-m" \
      --add-flags "signal_mcp.ingest"

    makeWrapper ${pythonEnv}/bin/python3 "$out/bin/signal-mcp-backfill" \
      --set PYTHONPATH "$site" \
      --add-flags "-m" \
      --add-flags "signal_mcp.backfill"

    makeWrapper ${pythonEnv}/bin/python3 "$out/bin/signal-mcp-link" \
      --set PYTHONPATH "$site" \
      --set SIGNAL_CLI_BIN "${signal-cli}/bin/signal-cli" \
      --set SIGNAL_MCP_QRENCODE_BIN "${qrencode}/bin/qrencode" \
      --add-flags "-m" \
      --add-flags "signal_mcp.cli" \
      --add-flags "link"

    makeWrapper ${pythonEnv}/bin/python3 "$out/bin/signal-mcp-ctl" \
      --set PYTHONPATH "$site" \
      --add-flags "-m" \
      --add-flags "signal_mcp.cli" \
      --add-flags "ctl"

    runHook postInstall
  '';

  meta = {
    description = "Local durable Signal SQLite store, live signal-cli ingestor, Signal Desktop backfill importer, and MCP server";
    license = lib.licenses.mit;
    platforms = lib.platforms.darwin;
  };
}
