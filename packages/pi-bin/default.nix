{
  fetchurl,
  lib,
  makeWrapper,
  stdenvNoCC,
}:
let
  version = "1.10.0";
  asset = "pi-darwin-arm64.tar.gz";
  src = fetchurl {
    url = "https://github.com/earendil-works/pi/releases/download/v${version}/${asset}";
    hash = "sha256-9ismfD9aR7XPLFYPiDtZn1ML4XKeWjO030dp6bMrH48=";
  };
in
stdenvNoCC.mkDerivation {
  pname = "pi-bin";
  inherit version src;
  sourceRoot = ".";
  nativeBuildInputs = [ makeWrapper ];
  dontBuild = true;
  # Preserve the Bun-compiled binary's code signature; stripping invalidates it
  # and the macOS kernel would kill the binary on launch.
  dontStrip = true;
  # Pi resolves runtime assets relative to the executable, so keep the
  # release tree intact under libexec and expose the binary via a wrapper.
  installPhase = ''
    runHook preInstall

    mkdir -p $out/libexec
    cp -R pi $out/libexec/pi
    chmod 755 $out/libexec/pi/pi

    makeWrapper $out/libexec/pi/pi $out/bin/pi

    runHook postInstall
  '';
  meta = {
    description = "Pre-built Pi coding agent CLI (darwin-arm64), version-pinned";
    homepage = "https://pi.dev";
    license = lib.licenses.mit;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    mainProgram = "pi";
    platforms = [ "aarch64-darwin" ];
  };
}
