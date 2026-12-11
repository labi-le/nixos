{
  lib,
  pkgs,
  ...
}:

let
  gigaam = pkgs.python3Packages.callPackage ./package.nix { };
  python = pkgs.python3.withPackages (
    ps: with ps; [
      fastapi
      gigaam
      python-multipart
      uvicorn
      websockets
    ]
  );
  port = 8098;
in
{
  systemd.services.gigaam = {
    description = "GigaAM v4 Russian ASR with an OpenAI-compatible API";
    wantedBy = [ "multi-user.target" ];
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    path = [
      pkgs.coreutils
      pkgs.ffmpeg
    ];
    environment = {
      GIGAAM_API_MODEL = "gigaam-v4";
      GIGAAM_DOWNLOAD_ROOT = "/var/lib/gigaam";
      GIGAAM_LANGUAGE = "ru";
      GIGAAM_MODEL = "v4_rnnt";
      GIGAAM_PORT = toString port;
      GIGAAM_STREAM_CONTEXT_MS = "160";
      GIGAAM_THREADS = "8";
      HOME = "/var/lib/gigaam";
      OMP_NUM_THREADS = "8";
    };
    serviceConfig = {
      DynamicUser = true;
      StateDirectory = "gigaam";
      StateDirectoryMode = "0750";
      ExecStart = "${python}/bin/python ${./server.py}";
      Restart = "always";
      RestartSec = 5;
      TimeoutStartSec = 0;
      MemoryHigh = "4G";
      MemoryMax = "6G";
      PrivateTmp = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      NoNewPrivileges = true;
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
}
