{
  pkgs,
  config,
  lib,
  ...
}:
{
  options.services.maksut-python-sandbox.image = lib.mkOption {
    type = lib.types.str;
    description = "Digest-pinned sandbox image reference (sha256:<id> or name@sha256:<digest>).";
  };

  config = {
    virtualisation.docker.enable = true;

    virtualisation.docker.daemon.settings.runtimes.runsc = {
      path = "${pkgs.gvisor}/bin/runsc";
    };

    systemd.services.maksut-python-sandbox = {
      description = "Maksut disposable Python sandbox supervisor";
      after = [ "docker.service" ];
      requires = [ "docker.service" ];
      wantedBy = [ "multi-user.target" ];

      serviceConfig = {
        Type = "simple";
        ExecStart = lib.concatStringsSep " " [
          "${pkgs.python3}/bin/python3"
          "/home/labile/projects/maksut/tools/python_sandbox_supervisor.py"
          "--socket /run/maksut-python-sandbox/sandbox.sock"
          "--image ${config.services.maksut-python-sandbox.image}"
          "--docker-bin ${config.virtualisation.docker.package}/bin/docker"
          "--socket-mode 0666"
        ];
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
