{
  lib,
  fetchFromGitHub,
  llama-cpp,
}:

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
    cmakeFlags = map (
      flag:
      if lib.hasPrefix "-DLLAMA_BUILD_COMMIT" flag then "-DLLAMA_BUILD_COMMIT:STRING=571cefad" else flag
    ) old.cmakeFlags;
    doCheck = false;
    # GGML_METAL_DEVICES=0 in nixpkgs' preCheck leaves no GPU device.
    disabledTests = (old.disabledTests or [ ]) ++ [ "test-metal-graph-optimize" ];
  })
