{ pkgs }:
# Qwen4 support (`tokenizer.ggml.pre = "qwen4"`, arch `qwen4exp`) is newer than
# the nixpkgs pin, so this builds master at a pinned commit.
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
  # The chat UI's lock file differs from nixpkgs' pin, so its hash does too.
  # Regenerate from the pinned source:
  #   prefetch-npm-deps ui/apps/chat/package-lock.json
  npmDepsHash = "sha256-ogXf1Ay3TnCLbkMcXVHdZhxL3PzJdlMT+RyXpcy/Qrw=";
  # The newer tree renamed the python tests nixpkgs disables
  # (test-conversion-fp8, test-kv-cache-scales) and they need torch.
  doCheck = false;
})
