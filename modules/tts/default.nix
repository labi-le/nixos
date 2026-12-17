{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.tts;
  port = 8099;

  ps = pkgs.python314Packages;
  hf0 = ps.huggingface-hub_0;
  torchRocm = ps.torchWithRocm;
  tokenizers = (ps.tokenizers.override { huggingface-hub = hf0; }).overridePythonAttrs (old: {
    doCheck = false;
    nativeCheckInputs = [ ];
    postUnpack = "";
    postPatch = "";
  });
  accelerateRocm = (ps.accelerate.override {
    torch = torchRocm;
    huggingface-hub = hf0;
  }).overridePythonAttrs (old: {
    doCheck = false;
    nativeCheckInputs = [ ];
  });
  transformers4 = (ps.transformers_4.override {
    huggingface-hub = hf0;
    tokenizers = tokenizers;
  }).overridePythonAttrs (old: {
    doCheck = false;
    nativeCheckInputs = [ ];
    pythonRelaxDeps = (old.pythonRelaxDeps or [ ]) ++ [ "tokenizers" ];
    postPatch = (old.postPatch or "") + ''
      substituteInPlace src/transformers/dependency_versions_table.py \
        --replace-fail '"tokenizers": "tokenizers>=0.22.0,<=0.23.0"' '"tokenizers": "tokenizers>=0.22.0,<=0.23.3"'
    '';
    meta = old.meta // {
      broken = false;
    };
  });
  qwen-tts = ps.callPackage ../../pkgs/qwen-tts.nix {
    torch = torchRocm;
    accelerate = accelerateRocm;
    huggingface-hub = hf0;
    transformers = transformers4;
  };
  ttsPython = pkgs.python314.withPackages (_: [ qwen-tts ]);
in
{
  options.services.tts = {
    enable = lib.mkEnableOption "the tts Qwen3-TTS speech synthesis service";

    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "0.0.0.0";
      description = "Address the HTTP listener binds to, together with the fixed port 8099.";
    };
  };

  config = lib.mkMerge [
    {
      age.secrets.tts-env = {
        file = ../../secrets/tts-env.age;
        mode = "0400";
      };
    }
    (lib.mkIf cfg.enable {
      systemd.services.tts = {
        description = "tts Qwen3-TTS speech synthesis service";
        wantedBy = [ "multi-user.target" ];
        wants = [ "network-online.target" ];
        after = [ "network-online.target" ];
        environment = {
          TTS_BIND_ADDR = "${cfg.bindAddress}:${toString port}";
          TTS_MODEL_DIR = "/var/lib/tts/model";
          TTS_MODEL_REPO = "Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice";
          HF_HOME = "/var/lib/tts/hf";
          NUMBA_CACHE_DIR = "/var/lib/tts/numba";
          HSA_OVERRIDE_GFX_VERSION = "10.3.0";
          HSA_TOOLS_DISABLE_REGISTER = "1";
          TORCH_DISABLE_NATIVE_JIT = "1";
          PYTHONUNBUFFERED = "1";
        };
        serviceConfig = {
          EnvironmentFile = config.age.secrets.tts-env.path;
          ExecStartPre = "${ttsPython}/bin/python ${./download_model.py}";
          ExecStart = "${ttsPython}/bin/python ${./server.py}";
          DynamicUser = true;
          StateDirectory = "tts";
          StateDirectoryMode = "0750";
          Restart = "always";
          RestartSec = 5;
          TimeoutStartSec = 0;
          PrivateTmp = true;
          ProtectSystem = "strict";
          ProtectHome = true;
          NoNewPrivileges = true;
          SupplementaryGroups = [ "video" ];
          DeviceAllow = [
            "/dev/kfd rw"
            "/dev/dri/card1 rw"
            "/dev/dri/renderD128 rw"
          ];
          RestrictAddressFamilies = [
            "AF_INET"
            "AF_INET6"
            "AF_UNIX"
          ];
        };
      };

      networking.firewall.extraCommands = lib.mkAfter ''
        iptables -A nixos-fw -i br-+ -p tcp --dport ${toString port} -j nixos-fw-accept
      '';
    })
  ];
}
