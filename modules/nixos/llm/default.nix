{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.personal.llm;

  basePackage =
    if cfg.backend == "rocm" then
      pkgs.llama-cpp.override {
        rocmSupport = true;
        rocmGpuTargets = cfg.rocmGpuTargets;
      }
    else
      pkgs.llama-cpp.override {
        vulkanSupport = true;
      };

  llamaCppPackage = basePackage.overrideAttrs (finalAttrs: prevAttrs: {
    version = "b12818";
    src = pkgs.fetchFromGitHub {
      owner = "ggml-org";
      repo = "llama.cpp";
      tag = finalAttrs.version;
      hash = "sha256-bgUVm5Z4KU/bM8cX0Oit/HN4qFCEKCCDWfVXz2y5uPw=";
    };
    nativeBuildInputs = lib.remove pkgs.nodejs_latest (
      lib.remove pkgs.npmHooks.npmConfigHook prevAttrs.nativeBuildInputs
    );
    npmDeps = null;
    npmDepsHash = null;
    npmRoot = null;
    preConfigure = "";
    cmakeFlags =
      (lib.filter (
        f:
        !(
          lib.hasPrefix "-DLLAMA_BUILD_NUMBER=" f
          || lib.hasPrefix "-DLLAMA_BUILD_COMMIT=" f
        )
      ) prevAttrs.cmakeFlags)
      ++ [
        (lib.cmakeBool "LLAMA_BUILD_UI" false)
        (lib.cmakeBool "LLAMA_USE_PREBUILT_UI" false)
        (lib.cmakeFeature "LLAMA_BUILD_NUMBER" "12818")
        (lib.cmakeFeature "LLAMA_BUILD_COMMIT" "a386950")
      ];
    doCheck = false;
  });

  deviceName = if cfg.backend == "rocm" then "ROCm0" else "Vulkan0";
  modelPath = "${cfg.modelsDir}/${cfg.modelFile}";
  mmprojPath = lib.optionalString (cfg.mmprojFile != null) "${cfg.modelsDir}/${cfg.mmprojFile}";
  dsparkPath = "${cfg.modelsDir}/${cfg.dspark.file}";
  dflash2Path = "${cfg.modelsDir}/${cfg.dflash2.file}";
  routerMode = cfg.extraModels != { };
  presetPath = "/etc/llama-cpp/models-preset.ini";

  presetLine = key: val: "${key} = ${val}";
  modelsPresetText =
    let
      sharedLines =
        [
          (presetLine "device" deviceName)
          (presetLine "n-gpu-layers" "99")
          (presetLine "fit" cfg.fit)
          (presetLine "flash-attn" "on")
          (presetLine "jinja" "true")
          (presetLine "load-mode" "none")
          (presetLine "parallel" (toString cfg.parallel))
          (presetLine "batch-size" (toString cfg.batchSize))
          (presetLine "ubatch-size" (toString cfg.ubatchSize))
        ]
        ++ lib.optional (cfg.threads != null) (presetLine "threads" (toString cfg.threads))
        ++ lib.optional (cfg.cacheRam != null) (presetLine "cache-ram" (toString cfg.cacheRam))
        ++ lib.optional cfg.kvUnified (presetLine "kv-unified" "true")
        ++ lib.optional (cfg.cacheTypeK != null) (presetLine "cache-type-k" cfg.cacheTypeK)
        ++ lib.optional (cfg.cacheTypeV != null) (presetLine "cache-type-v" cfg.cacheTypeV)
        ++ [
          (presetLine "temp" "1.0")
          (presetLine "top-k" "0")
          (presetLine "top-p" "1.0")
          (presetLine "min-p" "0.0")
        ]
        ++ lib.optional (cfg.mmprojFile != null) (presetLine "mmproj" mmprojPath)
        ++ lib.optionals cfg.dspark.enable [
          (presetLine "spec-type" "draft-dspark")
          (presetLine "spec-draft-model" dsparkPath)
          (presetLine "spec-draft-n-max" "2")
          (presetLine "spec-draft-ngl" "99")
          (presetLine "spec-draft-device" deviceName)
        ]
        ++ lib.optionals cfg.dflash2.enable [
          (presetLine "spec-type" "draft-dflash2")
          (presetLine "spec-draft-model" dflash2Path)
          (presetLine "spec-draft-device" deviceName)
          (presetLine "spec-draft-ngl" "99")
          (presetLine "spec-draft-n-max" (toString cfg.dflash2.nMax))
          (presetLine "spec-draft-n-min" (toString cfg.dflash2.nMin))
          (presetLine "spec-draft-p-min" cfg.dflash2.pMin)
          (presetLine "spec-draft-sampling" cfg.dflash2.sampling)
        ]
        ++ [
          (presetLine "stop-timeout" (toString cfg.router.stopTimeout))
        ];

      primarySection = [
        "[${cfg.modelAlias}]"
        (presetLine "model" modelPath)
        (presetLine "ctx-size" (toString cfg.ctxSize))
        (presetLine "load-on-startup" "true")
      ];

      extraSections = lib.concatMap (
        name:
        let
          m = cfg.extraModels.${name};
        in
        [
          ""
          "[${name}]"
          (presetLine "model" "${cfg.modelsDir}/${m.modelFile}")
          (presetLine "ctx-size" (toString m.ctxSize))
          (presetLine "load-on-startup" (lib.boolToString m.loadOnStartup))
        ]
      ) (builtins.attrNames cfg.extraModels);
    in
    lib.concatStringsSep "\n" (
      [
        "version = 1"
        ""
        "[*]"
      ]
      ++ sharedLines
      ++ [ "" ]
      ++ primarySection
      ++ extraSections
      ++ [ "" ]
    );

  fetchFiles =
    [
      {
        repo = cfg.modelRepo;
        file = cfg.modelFile;
        sha256 = cfg.modelSha256;
      }
    ]
    ++ lib.optional (cfg.mmprojFile != null) {
      repo = cfg.modelRepo;
      file = cfg.mmprojFile;
      sha256 = cfg.mmprojSha256;
    }
    ++ lib.optional cfg.dspark.enable {
      repo = cfg.modelRepo;
      file = cfg.dspark.file;
      sha256 = cfg.dspark.sha256;
    }
    ++ lib.optional cfg.dflash2.enable {
      repo = cfg.dflash2.repo;
      file = cfg.dflash2.file;
      sha256 = cfg.dflash2.sha256;
    };

  fetchModels = pkgs.writeShellApplication {
    name = "llm-fetch-models";
    runtimeInputs = [
      pkgs.curl
      pkgs.coreutils
    ];
    text = ''
      set -euo pipefail

      if [ "$(id -u)" -ne 0 ]; then
        echo "llm-fetch-models must be run as root (try: sudo llm-fetch-models)" >&2
        exit 1
      fi

      install -d -m 0750 -o root -g llama-cpp ${lib.escapeShellArg cfg.modelsDir}

      fetch_one() {
        local repo="$1"
        local file="$2"
        local expected="$3"
        local dest="${cfg.modelsDir}/$file"
        local part="$dest.part"
        local url="https://huggingface.co/$repo/resolve/main/$file"

        if [ -f "$dest" ] && printf '%s  %s\n' "$expected" "$dest" | sha256sum -c --status -; then
          chown root:llama-cpp "$dest"
          chmod 0640 "$dest"
          echo "Verified existing $dest"
          return 0
        fi

        echo "Downloading $url -> $dest"
        curl -fL --retry 3 --continue-at - -o "$part" "$url"
        printf '%s  %s\n' "$expected" "$part" | sha256sum -c -
        chown root:llama-cpp "$part"
        chmod 0640 "$part"
        mv "$part" "$dest"
      }

      ${lib.concatMapStringsSep "\n" (entry: ''
        fetch_one ${lib.escapeShellArg entry.repo} ${lib.escapeShellArg entry.file} ${lib.escapeShellArg entry.sha256}
      '') fetchFiles}

      echo "All model files verified in ${cfg.modelsDir}."
      echo "Start or restart the service with: sudo systemctl restart llama-cpp"
    '';
  };
in
{
  imports = [ ../tailnet-services ];

  options.personal.llm = {
    enable = lib.mkEnableOption "Local llama.cpp OpenAI-compatible server published as a Tailscale Service";

    backend = lib.mkOption {
      type = lib.types.enum [
        "vulkan"
        "rocm"
      ];
      default = "vulkan";
      description = "GPU compute backend used by llama.cpp.";
    };

    rocmGpuTargets = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "gfx1151" ];
      description = "AMDGPU targets compiled when backend is rocm.";
    };

    package = lib.mkOption {
      type = lib.types.package;
      default = llamaCppPackage;
      description = "llama.cpp package used to run llama-server.";
    };

    serviceName = lib.mkOption {
      type = lib.types.str;
      default = "llm";
      description = "Tailscale Service name (published as svc:<serviceName>).";
    };

    url = lib.mkOption {
      type = lib.types.str;
      default = "https://llm.tailf3d82.ts.net";
      description = "Canonical Tailscale HTTPS URL for the LLM service.";
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 8080;
      description = "Loopback HTTP port for llama-server.";
    };

    redirectPort = lib.mkOption {
      type = lib.types.port;
      default = 8081;
      description = "Loopback port for HTTP-to-HTTPS shortcut redirects.";
    };

    modelsDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/llama-cpp/models";
      description = "Directory holding downloaded GGUF weights and projectors.";
    };

    modelAlias = lib.mkOption {
      type = lib.types.str;
      default = "inkling-2-mini";
      description = "Model ID exposed by the OpenAI-compatible API.";
    };

    modelRepo = lib.mkOption {
      type = lib.types.str;
      default = "unsloth/Inkling-2-Mini-GGUF";
      description = "Hugging Face repository hosting the GGUF files.";
    };

    modelFile = lib.mkOption {
      type = lib.types.str;
      default = "Inkling-2-Mini-UD-Q8_K_XL.gguf";
      description = "Primary model GGUF filename.";
    };

    modelSha256 = lib.mkOption {
      type = lib.types.str;
      default = "2da51788d43a17e1f033bec420fa83ba9cb87ac1f0130dc9135a4d2ed2678b68";
      description = "Expected SHA-256 digest for modelFile.";
    };

    mmprojFile = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "mmproj-F16.gguf";
      description = "Optional multimodal vision projector GGUF filename.";
    };

    mmprojSha256 = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = "3bff75ffeb2d6e0371ba7bd42e30d26a7d98aea681fa44b03b5a20891cfa2c5f";
      description = "Expected SHA-256 digest for mmprojFile.";
    };

    dspark = {
      enable = lib.mkEnableOption "DSpark speculative decoding draft model";

      file = lib.mkOption {
        type = lib.types.str;
        default = "dspark-Inkling-2-Mini-Q8_0.gguf";
        description = "DSpark draft GGUF filename.";
      };

      sha256 = lib.mkOption {
        type = lib.types.str;
        default = "3da00cf7c31bbe5662b3c0d373ecf782d74d32ef43990acc158ce60c2add72e0";
        description = "Expected SHA-256 digest for dspark.file.";
      };
    };

    dflash2 = {
      enable = lib.mkEnableOption "DFlash2 block-diffusion speculative decoding draft model";

      repo = lib.mkOption {
        type = lib.types.str;
        default = "maternion/Inkling-2-Mini-DFlash2-GGUF";
        description = "Hugging Face repository hosting the DFlash2 draft GGUF.";
      };

      file = lib.mkOption {
        type = lib.types.str;
        default = "Inkling-2-Mini-DFlash2-Draft-Q8_0.gguf";
        description = "DFlash2 draft GGUF filename.";
      };

      sha256 = lib.mkOption {
        type = lib.types.str;
        default = "fb1401ea63549d7f669d2b7a676ef364b09b6866464478d9303e333631a7b168";
        description = "Expected SHA-256 digest for dflash2.file.";
      };

      nMax = lib.mkOption {
        type = lib.types.ints.positive;
        default = 7;
        description = "Maximum number of tokens to draft per step (--spec-draft-n-max).";
      };

      nMin = lib.mkOption {
        type = lib.types.ints.unsigned;
        default = 0;
        description = "Minimum number of draft tokens per step (--spec-draft-n-min).";
      };

      sampling = lib.mkOption {
        type = lib.types.enum [
          "probabilistic"
          "greedy"
        ];
        default = "probabilistic";
        description = "Draft token sampling strategy (--spec-draft-sampling).";
      };

      pMin = lib.mkOption {
        type = lib.types.str;
        default = "0.0";
        description = "Minimum draft probability cutoff (--spec-draft-p-min).";
      };
    };

    ctxSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 65536;
      description = "Context window size passed to llama-server.";
    };

    parallel = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Number of concurrent slots in llama-server.";
    };

    kvUnified = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Share a single unified KV cache pool across concurrent slots (--kv-unified).";
    };

    cacheTypeK = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "KV cache data type for keys (--cache-type-k).";
    };

    cacheTypeV = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "KV cache data type for values (--cache-type-v).";
    };

    threads = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Number of CPU threads passed via --threads.";
    };

    batchSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2048;
      description = "Logical maximum batch size passed via --batch-size.";
    };

    ubatchSize = lib.mkOption {
      type = lib.types.ints.positive;
      default = 512;
      description = "Physical maximum batch size passed via --ubatch-size.";
    };

    cacheRam = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = null;
      description = "Maximum host RAM in MiB for prompt cache checkpoints passed via --cache-ram.";
    };

    fit = lib.mkOption {
      type = lib.types.enum [
        "on"
        "off"
      ];
      default = "off";
      description = "Automatic memory fitting mode passed via --fit.";
    };

    extraModels = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            modelFile = lib.mkOption {
              type = lib.types.str;
              description = "GGUF filename relative to personal.llm.modelsDir.";
            };
            ctxSize = lib.mkOption {
              type = lib.types.ints.positive;
              default = 65536;
              description = "Context window size for this preset entry.";
            };
            loadOnStartup = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Whether llama-server router loads this model automatically on startup.";
            };
          };
        }
      );
      default = { };
      description = "Additional model aliases served alongside modelAlias via llama-server router mode.";
    };

    router = {
      modelsMax = lib.mkOption {
        type = lib.types.ints.positive;
        default = 1;
        description = "Maximum simultaneously loaded models in router mode (--models-max).";
      };

      stopTimeout = lib.mkOption {
        type = lib.types.ints.positive;
        default = 15;
        description = "Seconds to wait before terminating an unloaded child model in router mode.";
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = cfg.mmprojFile == null || cfg.mmprojSha256 != null;
        message = "personal.llm.mmprojSha256 must be set when personal.llm.mmprojFile is configured.";
      }
      {
        assertion = !(cfg.dspark.enable && cfg.dflash2.enable);
        message = "personal.llm.dspark.enable and personal.llm.dflash2.enable cannot both be enabled at the same time.";
      }
    ];

    users.users.llama-cpp = {
      isSystemUser = true;
      group = "llama-cpp";
      extraGroups = [
        "render"
        "video"
      ];
    };
    users.groups.llama-cpp = { };

    systemd.tmpfiles.rules = [
      "d /var/lib/llama-cpp 0750 llama-cpp llama-cpp -"
      "d ${cfg.modelsDir} 0750 root llama-cpp -"
      "d /var/cache/llama-cpp 0750 llama-cpp llama-cpp -"
    ];

    environment.systemPackages = [ fetchModels ];

    environment.etc."llama-cpp/models-preset.ini" = lib.mkIf routerMode {
      text = modelsPresetText;
    };

    services.llama-cpp = {
      enable = true;
      package = cfg.package;
      openFirewall = false;
      settings =
        if routerMode then
          {
            host = "127.0.0.1";
            port = cfg.port;
            models-preset = presetPath;
            models-max = cfg.router.modelsMax;
            models-autoload = true;
            no-ui = true;
          }
        else
          {
            host = "127.0.0.1";
            port = cfg.port;
            model = modelPath;
            alias = cfg.modelAlias;
            ctx-size = cfg.ctxSize;
            parallel = cfg.parallel;
            batch-size = cfg.batchSize;
            ubatch-size = cfg.ubatchSize;
            fit = cfg.fit;
            n-gpu-layers = 99;
            device = deviceName;
            load-mode = "none";
            flash-attn = "on";
            jinja = true;
            no-ui = true;
            temp = "1.0";
            top-p = "1.0";
            top-k = 0;
            min-p = "0.0";
          }
          // lib.optionalAttrs (cfg.threads != null) {
            threads = cfg.threads;
          }
          // lib.optionalAttrs (cfg.cacheRam != null) {
            cache-ram = cfg.cacheRam;
          }
          // lib.optionalAttrs cfg.kvUnified {
            kv-unified = true;
          }
          // lib.optionalAttrs (cfg.cacheTypeK != null) {
            cache-type-k = cfg.cacheTypeK;
          }
          // lib.optionalAttrs (cfg.cacheTypeV != null) {
            cache-type-v = cfg.cacheTypeV;
          }
          // lib.optionalAttrs (cfg.mmprojFile != null) {
            mmproj = mmprojPath;
          }
          // lib.optionalAttrs cfg.dspark.enable {
            model-draft = dsparkPath;
            spec-type = "draft-dspark";
            spec-draft-n-max = 2;
            n-gpu-layers-draft = 99;
            spec-draft-device = deviceName;
          }
          // lib.optionalAttrs cfg.dflash2.enable {
            spec-draft-model = dflash2Path;
            spec-type = "draft-dflash2";
            spec-draft-n-max = cfg.dflash2.nMax;
            spec-draft-n-min = cfg.dflash2.nMin;
            spec-draft-sampling = cfg.dflash2.sampling;
            spec-draft-p-min = cfg.dflash2.pMin;
            spec-draft-ngl = 99;
            spec-draft-device = deviceName;
          };
    };

    systemd.services.llama-cpp = {
      restartTriggers = lib.optional routerMode config.environment.etc."llama-cpp/models-preset.ini".source;
      unitConfig.ConditionPathExists =
        [ modelPath ]
        ++ lib.optional (cfg.mmprojFile != null) mmprojPath
        ++ lib.optional cfg.dspark.enable dsparkPath
        ++ lib.optional cfg.dflash2.enable dflash2Path;
      preStart = ''
        for dev in /dev/dri/renderD128 ${lib.optionalString (cfg.backend == "rocm") "/dev/kfd"}; do
          found=0
          for _ in $(${pkgs.coreutils}/bin/seq 1 30); do
            if [ -e "$dev" ]; then
              found=1
              break
            fi
            ${pkgs.coreutils}/bin/sleep 1
          done
          if [ "$found" -ne 1 ]; then
            echo "Timed out waiting for $dev" >&2
            exit 1
          fi
        done
      '';
      environment =
        {
          XDG_CACHE_HOME = "/var/cache/llama-cpp";
        }
        // lib.optionalAttrs (cfg.backend == "rocm") {
          ROCBLAS_USE_HIPBLASLT = "1";
        }
        // lib.optionalAttrs (cfg.backend == "vulkan") {
          MESA_SHADER_CACHE_DIR = "/var/cache/llama-cpp";
          GGML_VK_ALLOW_GRAPHICS_QUEUE = "1";
        };
      serviceConfig = {
        DynamicUser = lib.mkForce false;
        User = "llama-cpp";
        Group = "llama-cpp";
        SupplementaryGroups = [
          "render"
          "video"
        ];
        PrivateUsers = lib.mkForce false;
        MemoryDenyWriteExecute = lib.mkForce false;
        PrivateTmp = true;
        NoNewPrivileges = true;
        ProtectHome = true;
        ReadOnlyPaths = [ cfg.modelsDir ];
        LimitMEMLOCK = "infinity";
        MemorySwapMax = 0;
        Nice = -5;
        IOSchedulingClass = "best-effort";
        IOSchedulingPriority = 2;
        RestartSec = lib.mkForce 15;
      };
    };

    personal.tailnetServices.services.${cfg.serviceName} = {
      port = cfg.port;
      redirectPort = cfg.redirectPort;
      after = [ "llama-cpp.service" ];
    };

    services.nginx = {
      enable = true;
      virtualHosts."${cfg.serviceName}-shortcut" = {
        listen = [
          {
            addr = "127.0.0.1";
            port = cfg.redirectPort;
          }
        ];
        locations."/".return = "308 ${cfg.url}$request_uri";
      };
    };
  };
}
