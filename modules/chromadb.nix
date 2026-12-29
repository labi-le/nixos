{ config, ... }:
{
  imports = [ ./omp/index-repo.nix ];
  services.chromadb = {
    enable = true;
    host = config.services.index-repo.host;
    port = config.services.index-repo.port;
    openFirewall = true;
  };

  systemd.services.chromadb = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ "/var/lib/private/chromadb" ];
  };

  fileSystems."/var/lib/private/chromadb" = {
    device = "/drive/state/chromadb";
    fsType = "none";
    options = [
      "bind"
      "nofail"
      "x-systemd.requires=zfs-mount.service"
    ];
  };
}
