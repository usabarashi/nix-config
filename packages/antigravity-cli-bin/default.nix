{
  lib,
  stdenvNoCC,
  fetchurl,
}:

# Antigravity CLI (agy), the Go binary that replaces Gemini CLI.
# Distributed as a closed-source, pre-signed Mach-O via the public GCS bucket;
# version, URL, and sha512 are published in the auto-updater manifest at
# https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json
# Pinned here so `agy update` cannot drift the store path out from under Nix.
let
  version = "1.6.6";
  buildId = "5246849309868032";
  src = fetchurl {
    url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-${buildId}/darwin-arm/cli_mac_arm64.tar.gz";
    hash = "sha512-ZkFxo5SXTK0/4GjMe7OziFr+Lk+vO7ZfHzwpa50tdkqYTXY8XXkgrRB+vTCkn5/lh2EiK40NW8nDgxXy62mvTA==";
  };
in
stdenvNoCC.mkDerivation {
  pname = "antigravity-cli-bin";
  inherit version src;

  sourceRoot = ".";
  dontBuild = true;
  # Preserve Google's code signature; stripping invalidates it and the binary
  # would be killed by the macOS kernel on launch.
  dontStrip = true;

  installPhase = ''
    runHook preInstall

    mkdir -p $out/bin
    install -m755 antigravity $out/bin/antigravity
    ln -s antigravity $out/bin/agy

    runHook postInstall
  '';

  meta = {
    description = "Antigravity CLI (agy) - Google's Go-based terminal coding agent, successor to Gemini CLI";
    homepage = "https://antigravity.google/";
    license = lib.licenses.unfree;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "aarch64-darwin" ];
    mainProgram = "agy";
  };
}
