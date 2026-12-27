# Update: pick the newest arm64 enclosure from
# https://dl.earendil.com/pi-roam-mac/stable/appcast.xml, then update version,
# build, and hash (nix store prefetch-file --json <url>).
{
  fetchurl,
  lib,
  stdenvNoCC,
  undmg,
}:
let
  version = "1.12.0";
  build = "202612251826";
  src = fetchurl {
    url = "https://dl.earendil.com/pi-roam-mac/stable/files/Pi-Roam-${build}.dmg";
    hash = "sha256-vMLlIWgec09MmSiOSrL3FG8pAWlszDQRiFU43z0Q0cI=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "pi-roam";
  inherit version src;

  nativeBuildInputs = [ undmg ];
  sourceRoot = "Pi Roam.app";
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/Applications/Pi Roam.app"
    cp -R . "$out/Applications/Pi Roam.app"
    runHook postInstall
  '';

  meta = {
    description = "Pi Roam desktop app for macOS (arm64)";
    homepage = "https://pi.dev/roam";
    license = lib.licenses.unfree;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    platforms = [ "aarch64-darwin" ];
  };
}
