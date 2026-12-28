{
  lib,
  fetchFromGitHub,
  llama-cpp,
}:

# Experiment-only llama.cpp pin: the first upstream commit with the disk prompt
# cache (server: implement disk cache, 571cefad8a0a65ffe1301f55d919b841d0da36bb).
# It is four commits ahead of v1.2.0; keep the nixpkgs input unchanged so this
# pin does not drag in an unrelated dependency update.
(llama-cpp.override {
  cpuArchDynamicDispatch = false;
  blasSupport = true;
}).overrideAttrs
  (old: {
    version = "1.2.0-571cefad";
    src = fetchFromGitHub {
      owner = "ggml-org";
      repo = "llama.cpp";
      rev = "571cefad8a0a65ffe1301f55d919b841d0da36bb";
      hash = "sha256-7+aARfFSmzEiymDQ6ZnpY/J3Os5U+0jFgJun/STxfVc=";
    };
    # This is an experiment-only pin; skip the test build so the pinned server
    # can be compared without rebuilding the whole upstream test suite.
    doCheck = false;
    # nixpkgs' llama-cpp sets `GGML_METAL_DEVICES=0` in preCheck, which in this
    # build makes the test process register zero Metal devices; skip the graph
    # test that requires a GPU device for the same reason as the main package.
    disabledTests = (old.disabledTests or [ ]) ++ [ "test-metal-graph-optimize" ];
  })
