{ pkgs, ... }:

{
  virtualisation.docker = {
    enable = true;
    daemon.settings = {
      default-ulimits = {
        nofile = {
          Name = "nofile";
          Soft = 65536;
          Hard = 65536;
        };
      };
    };
  };

  environment.systemPackages = with pkgs; [
    ctop
    docker-compose
  ];

  systemd.services.docker-cache-prune = {
    description = "Prune outdated unused Docker images and build cache";
    path = [ pkgs.docker ];
    serviceConfig = {
      Type = "oneshot";
    };
    script = ''
      set -euo pipefail
      docker image prune -af --filter "until=168h" --filter "label!=keep=true"
      docker builder prune -af --filter "until=168h"
    '';
  };

  systemd.timers.docker-cache-prune = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "weekly";
      Persistent = true;
      RandomizedDelaySec = "1h";
    };
  };
}
