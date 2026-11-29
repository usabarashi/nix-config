# git-tools native binaries fetched from GitHub Releases, managed independently of nixpkgs.
#
# Building from source requires full Xcode (the FoundationModels @Generable macro
# plugin ships only with Xcode), which a Nix sandbox cannot provide, so the
# pre-built release archive is used instead.
#
# Provides: git-commit-message, git-branch-name, git-branch-clean, git-secret-check
#
# Version, URL, and hash live in ../bins.json. Refresh them with
# `nix run .#update-bins -- git-tools-bin`.
{
  callPackage,
  lib,
  stdenvNoCC,
}:
let
  pinned = callPackage ../bin-source.nix { } "git-tools-bin";
in
stdenvNoCC.mkDerivation {
  pname = "git-tools-bin";
  inherit (pinned) version src;

  dontBuild = true;
  dontStrip = true;
  installPhase = ''
    runHook preInstall
    for tool in git-commit-message git-branch-name git-branch-clean git-secret-check; do
      install -Dm755 "$tool" "$out/bin/$tool"
    done
    runHook postInstall
  '';
  meta = {
    description = "Pre-built git-tools binaries (darwin-arm64): Git subcommands generating Conventional Commits messages and branch names, cleaning merged branches, and scanning staged changes for secrets via Apple's on-device model";
    homepage = "https://github.com/usabarashi/git-tools";
    license = lib.licenses.unfree;
    sourceProvenance = with lib.sourceTypes; [ binaryNativeCode ];
    inherit (pinned) platforms;
  };
}
