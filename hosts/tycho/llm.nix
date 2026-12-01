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
    dflash2.enable = true;
  };
}
