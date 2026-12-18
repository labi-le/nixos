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
  codecFile = "qwen-tokenizer-12hz-Q8_0.gguf";
  codecUrl = "https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF/resolve/b7ee2e8c7459c3bea99da23e3d178125a7d1713c/${codecFile}";
  codecSha256 = "1883beeed99348fc35e23dd225e9082f93f6f8c109330a33d935baa8acdbfd94";
  talkerFile = "qwen-talker-1.7b-base-ru-stress-Q8_0.gguf";
  talkerSha256 = "de5ab0b516de7f6f6d04e9375e3a59a7b4e4ff714c5a898f89269588d2223596";
  legacyTalkerFile = "qwen-talker-1.7b-customvoice-Q8_0.gguf";
  refWavFile = "ref.wav";
  refWavSha256 = "9420677cb818b135df544df097110fd35308bfa643a88684d33e0b94e096498d";
  refTextFile = "ref.txt";
  refText = "Спокойный вечер опустился на тихий город.";
  converter = ./convert-ru-stress-q8.py;
  python = pkgs.python3.withPackages (ps: [
    ps.numpy
    ps.gguf
  ]);
  downloadModels = pkgs.writeShellScript "tts-download-models" ''
    set -euo pipefail
    dir="''${TTS_MODEL_DIR:?}"
    mkdir -p "$dir"
    curl="${lib.getExe pkgs.curl}"
    sha256sum="${lib.getExe' pkgs.coreutils "sha256sum"}"
    check_sha() {
      local file="$1"
      local want="$2"
      [ -f "$file" ] || return 1
      local got
      got="$("$sha256sum" "$file")"
      [ "''${got%% *}" = "$want" ]
    }
    fetch() {
      local name="$1"
      local url="$2"
      local want="$3"
      local dst="$dir/$name"
      if check_sha "$dst" "$want"; then
        return
      fi
      local tmp="$dst.part"
      rm -f "$tmp"
      "$curl" -fL --retry 3 --retry-delay 2 -o "$tmp" "$url"
      if ! check_sha "$tmp" "$want"; then
        rm -f "$tmp"
        echo "tts: sha256 mismatch for $name" >&2
        exit 1
      fi
      mv -f "$tmp" "$dst"
    }
    fetch "${codecFile}" "${codecUrl}" "${codecSha256}"
    rm -f "$dir/${legacyTalkerFile}"
    if ! check_sha "$dir/${talkerFile}" "${talkerSha256}"; then
      rm -f "$dir/${talkerFile}" "$dir/${talkerFile}.tmp"
      "${python}/bin/python3" ${converter} "$dir/${talkerFile}"
    fi
    if ! check_sha "$dir/${refWavFile}" "${refWavSha256}"; then
      rm -f "$dir/${refWavFile}.part"
      install -m 0644 ${./ref-ono-anna-ru.wav} "$dir/${refWavFile}.part"
      mv -f "$dir/${refWavFile}.part" "$dir/${refWavFile}"
    fi
    printf '%s' "${refText}" > "$dir/${refTextFile}.part"
    mv -f "$dir/${refTextFile}.part" "$dir/${refTextFile}"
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
          PHENEX_REF_AUDIO = "${modelDir}/${refWavFile}";
          PHENEX_REF_TEXT = refText;
          PHENEX_VOICE_ALIASES = "ono_anna,vivian";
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
