{
  pkgs,
  config,
  lib,
  ...
}:
let
  cfg = config.services.maksut-python-sandbox;
  externalIpFile = config.services.external-ip.addressFile;
  startScript = pkgs.writeShellScript "maksut-python-sandbox-start" ''
    set -euo pipefail
    args=(
      --socket /run/maksut-python-sandbox/sandbox.sock
      --image ${cfg.image}
      --docker-bin ${config.virtualisation.docker.package}/bin/docker
      --nft-bin ${pkgs.nftables}/bin/nft
      --socket-mode 0666
    )
    ${lib.optionalString cfg.publicEgress ''
      ip=$(${pkgs.gnugrep}/bin/grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' ${externalIpFile} || true)
      if [ -z "$ip" ]; then
        echo "host external IP is unavailable in ${externalIpFile}" >&2
        exit 1
      fi
      args+=(--host-public-ip "$ip")
    ''}
    exec ${pkgs.python3}/bin/python3 /home/labile/projects/maksut/tools/python_sandbox_supervisor.py "''${args[@]}"
  '';
in
{
  imports = [ ./external-ip.nix ];

  options.services.maksut-python-sandbox.image = lib.mkOption {
    type = lib.types.str;
    description = "Digest-pinned sandbox image reference (sha256:<id> or name@sha256:<digest>).";
  };

  options.services.maksut-python-sandbox.publicEgress = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = "Enable fail-closed public-only IPv4 TCP/UDP egress and its nftables policy.";
  };

  config = {
    virtualisation.docker.enable = true;

    services.external-ip.reloadUnits = lib.optionals cfg.publicEgress [
      "maksut-python-sandbox.service"
    ];

    virtualisation.docker.daemon.settings.runtimes.runsc = {
      path = "${pkgs.gvisor}/bin/runsc";
    };

    systemd.services.maksut-python-sandbox = {
      description = "Maksut disposable Python sandbox supervisor";
      after = [
        "docker.service"
        "external-ip.service"
      ];
      requires = [ "docker.service" ];
      wants = [ "external-ip.service" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "simple";
        Environment = [
          "MAKSUT_SANDBOX_PUBLIC_EGRESS=${lib.boolToString cfg.publicEgress}"
        ];
        ExecStart = "${startScript}";
        RuntimeDirectory = "maksut-python-sandbox";
        RuntimeDirectoryMode = "0755";
        RuntimeDirectoryPreserve = "yes";
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
      };
    };
  };
}
