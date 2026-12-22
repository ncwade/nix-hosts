{
  lib,
  fetchFromGitHub,
  python3Packages,
  ffmpeg-headless,
}:

python3Packages.buildPythonApplication {
  pname = "bambu-lan";
  version = "0.2.0-unstable-2026-11-16";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "canndurmaz";
    repo = "bambu-lan";
    rev = "73d3ae0680e6cf796ddab9b267f3d5f2baff78d8";
    hash = "sha256-dwDiHhC69/GPXEDRkntxUejRwhDw+Y2G9Wu0I7mZnpo=";
  };

  postPatch = ''
    # FFmpeg 9+ enables TLS peer verification by default (-tls_verify true),
    # which rejects Bambu Lab printers' self-signed device certificates.
    substituteInPlace bambu_lan/camera.py \
      --replace-fail \
        'return FfmpegSource(["-rtsp_transport", "tcp", "-timeout", "10000000", "-i", url], fps, "RTSP stream")' \
        'return FfmpegSource(["-rtsp_transport", "tcp", "-tls_verify", "0", "-timeout", "10000000", "-i", url], fps, "RTSP stream")'
  '';

  build-system = [ python3Packages.setuptools ];

  dependencies =
    with python3Packages;
    [
      fastapi
      uvicorn
      paho-mqtt
      httpx
      rich
      typer
      python-multipart
    ]
    ++ uvicorn.optional-dependencies.standard;

  makeWrapperArgs = [
    "--prefix"
    "PATH"
    ":"
    (lib.makeBinPath [ ffmpeg-headless ])
  ];

  nativeCheckInputs = [ python3Packages.unittestCheckHook ];
  unittestFlags = [
    "-s"
    "tests"
    "-v"
  ];
  pythonImportsCheck = [ "bambu_lan" ];

  meta = {
    description = "Offline (LAN-only) Bambu Lab printer server: web dashboard + CLI, made for Tailscale";
    homepage = "https://github.com/canndurmaz/bambu-lan";
    license = lib.licenses.mit;
    mainProgram = "bambu";
  };
}
