{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.naberius;
  port = 8098;
  modelDir = "${builtins.storePath "/nix/store/gfcaxsphw76a1h7v9xpldi360lp9v1l7-onnx"}";
  onnxruntime = pkgs.callPackage ../../pkgs/onnxruntime-1.23.2.nix { };
in
{
  options.services.naberius = {
    enable = lib.mkEnableOption "the naberius GigaAM transcription service";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ../../pkgs/naberius.nix {
        src = builtins.path {
          path = /home/labile/naberius;
          filter = path: type: let base = baseNameOf path; in !(base == "target" || base == ".git");
        };
      };
      defaultText = lib.literalExpression "pkgs.callPackage ../../pkgs/naberius.nix { src = <local checkout>; }";
      description = "The naberius binary to run.";
    };

    bindAddress = lib.mkOption {
      type = lib.types.str;
      default = "0.0.0.0";
      description = "Address the HTTP and WebSocket listeners bind to, together with the fixed port 8098.";
    };

    executionProvider = lib.mkOption {
      type = lib.types.enum [
        "cpu"
        "rocm"
      ];
      default = "cpu";
      description = "ONNX Runtime execution provider. ROCm is selectable but numerically broken on gfx1031.";
    };
  };

  config = lib.mkMerge [
    {
      age.secrets.naberius-env = {
        file = ../../secrets/naberius-env.age;
        mode = "0400";
      };
    }
    (lib.mkIf cfg.enable {
    systemd.services.naberius = {
      description = "naberius GigaAM v4 transcription service";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = {
        NABERIUS_BIND_ADDR = "${cfg.bindAddress}:${toString port}";
        NABERIUS_EXECUTION_PROVIDER = cfg.executionProvider;
        NABERIUS_MODEL_DIR = modelDir;
        ORT_DYLIB_PATH = "${onnxruntime}/lib/libonnxruntime.so";
        LD_LIBRARY_PATH = "${onnxruntime}/lib";
      };
      serviceConfig = {
        EnvironmentFile = config.age.secrets.naberius-env.path;
        ExecStart = "${cfg.package}/bin/naberius";
        DynamicUser = true;
        StateDirectory = "naberius";
        StateDirectoryMode = "0750";
        Restart = "always";
        RestartSec = 5;
        TimeoutStartSec = 0;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        NoNewPrivileges = true;
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      }
      // lib.optionalAttrs (cfg.executionProvider == "rocm") {
        SupplementaryGroups = [ "video" ];
        DeviceAllow = [
          "/dev/kfd rw"
          "/dev/dri rw"
        ];
      };
    };

    networking.firewall.extraCommands = lib.mkAfter ''
      iptables -A nixos-fw -i br-+ -p tcp --dport ${toString port} -j nixos-fw-accept
    '';
    })
  ];
}
