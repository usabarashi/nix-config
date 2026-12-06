{ pkgs }:
# Qwen4 support (`tokenizer.ggml.pre = "qwen4"`, arch `qwen4exp`) is newer than
# the nixpkgs pin, so this builds master at a pinned commit. Trial only: the
# daily service keeps the nixpkgs build.
#
# Delete this package and the LLAMA_BIN_QWEN4 branch once nixpkgs reaches a
# release that loads the Qwen4 GGUF.
pkgs.llama-cpp.overrideAttrs (old: {
  version = "0.0.0-unstable-2026-12-04";
  src = pkgs.fetchFromGitHub {
    owner = "ggml-org";
    repo = "llama.cpp";
    rev = "0570c970176489f4e89d9168822e1b0516a349d0";
    hash = "sha256-rC4Xaur7f8QgjqXaDNEWDmo5Qhfp/3bDIWWbbPfgjN8=";
  };
  # The UI source is still `tools/ui`, but master moved it out of the path
  # nixpkgs' recipe expects (`ui/apps/chat`), and CMake then falls back to a
  # Hugging Face asset download that the sandbox blocks. Build without the UI:
  # the API works, but `GET /` returns 404, so SwiftBar's "Open Web UI" action
  # opens nothing for this entry.
  npmRoot = null;
  npmDeps = null;
  npmDepsHash = null;
  # The newer tree renamed the python tests nixpkgs disables
  # (test-conversion-fp8, test-kv-cache-scales) and they need torch.
  doCheck = false;
  preConfigure = "";
  nativeBuildInputs = builtins.filter (
    p:
    !(builtins.elem p [
      pkgs.nodejs_latest
      pkgs.npmHooks.npmConfigHook
    ])
  ) old.nativeBuildInputs;
})
