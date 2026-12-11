{ ... }:
{
  imports = [ ../../modules/nixos/llm ];

  personal.llm = {
    enable = true;
    backend = "rocm";
    ctxSize = 262144;
    parallel = 3;
    kvUnified = true;
    cacheTypeK = "q8_0";
    cacheTypeV = "q8_0";
    batchSize = 2048;
    ubatchSize = 1024;
    threads = 8;
    cacheRam = 8192;
    dflash2.enable = true;
    extraModels."inkling-2-mini-wargaming" = {
      modelFile = "Inkling-2-Mini-Phase2-V3-A2-SFT-Q4_K_M-UD.gguf";
      ctxSize = 65536;
      loadOnStartup = false;
    };
  };
}
