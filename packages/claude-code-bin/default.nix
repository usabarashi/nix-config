# Claude Code native binary fetched from Google Cloud Storage, managed independently of nixpkgs.
#
# Version, URL, and hash live in ../bins.json. Refresh them with
# `nix run .#update-bins -- claude-code-bin`.
{
  callPackage,
  lib,
  stdenvNoCC,
}:
let
  pinned = callPackage ../bin-source.nix { } "claude-code-bin";
in
stdenvNoCC.mkDerivation {
  pname = "claude-code-bin";
  inherit (pinned) version src;

  dontUnpack = true;
  dontBuild = true;
  dontStrip = true;
  installPhase = "install -Dm755 $src $out/bin/claude";
  meta = {
    description = "Pre-built Claude Code native binary (darwin-arm64), version-pinned";
    license = lib.licenses.unfree;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    mainProgram = "claude";
    inherit (pinned) platforms;
  };
}
