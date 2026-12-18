{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.tts;
  port = 8099;
  phenex = pkgs.callPackage ../../pkgs/phenex.nix { };
  modelDir = "/var/lib/tts/models-gguf";
  talkerFile = "qwen-talker-1.7b-customvoice-Q8_0.gguf";
  codecFile = "qwen-tokenizer-12hz-Q8_0.gguf";
  downloadModels = pkgs.writeShellScript "tts-download-models" ''
    set -euo pipefail
    dir="''${TTS_MODEL_DIR:?}"
    mkdir -p "$dir"
    download() {
      local name="$1"
      local url="$2"
      if [ -s "$dir/$name" ]; then
        return
      fi
      local tmp="$dir/$name.part"
      ${lib.getExe pkgs.curl} -fL --retry 3 --retry-delay 2 -o "$tmp" "$url"
      mv "$tmp" "$dir/$name"
    }
    download "${talkerFile}" "https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF/resolve/main/${talkerFile}"
    download "${codecFile}" "https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF/resolve/main/${codecFile}"
  '';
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
          TTS_MODEL_DIR = modelDir;
          TTS_HOST = cfg.bindAddress;
          TTS_PORT = toString port;
          HSA_TOOLS_DISABLE_REGISTER = "1";
        };
        serviceConfig = {
          EnvironmentFile = config.age.secrets.tts-env.path;
          ExecStartPre = downloadModels;
          ExecStart = "${phenex}/bin/phenex";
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
          SupplementaryGroups = [ "video" "render" ];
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
