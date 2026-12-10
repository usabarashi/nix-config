{ pkgs }:
# v1.1.1 loads the Qwen4 GGUF (`tokenizer.ggml.pre = "qwen4"`); the patch is
# only for the Web UI date, which a nixpkgs update does not carry.
pkgs.llama-cpp.overrideAttrs (old: {
  # The UI's system message comes from localStorage, so a date written at server
  # start goes stale; the patch recomputes it per request.
  patches = (old.patches or [ ]) ++ [ ./llama-cpp-qwen4-ui-date.patch ];
})
