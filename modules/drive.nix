{
  config,
  lib,
  pkgs,
  ...
}:

let
  lanSubnet = config.network.lanSubnet;
in
{
  options.drive.hddDevice = lib.mkOption {
    type = lib.types.str;
    default = "/dev/disk/by-uuid/d4cd9ea9-f656-438b-bd3f-e7bbbbd9e373";
    description = "Backing block device for the /hdd4tb ext4 mount.";
  };

  config = {
    boot.zfs.extraPools = [ "data" ];

    fileSystems."/hdd4tb" = {
      device = config.drive.hddDevice;
      fsType = "ext4";
      options = [
        "x-systemd.device-timeout=30s"
        "x-systemd.mount-timeout=5min"
        "nofail"
      ];
    };

    services.nfs = {
      server = {
        enable = true;
        exports = ''
          /drive ${lanSubnet}(rw,async,no_subtree_check,insecure)
          /drive/code ${lanSubnet}(rw,async,no_subtree_check,insecure)
          /drive/sync ${lanSubnet}(rw,async,no_subtree_check,insecure)
          /drive/state ${lanSubnet}(rw,async,no_subtree_check,insecure)
          /drive/tmp ${lanSubnet}(rw,async,no_subtree_check,insecure)
          /hdd4tb/torrents ${lanSubnet}(rw,async,no_subtree_check,insecure)
        '';
        nproc = 16;
      };
      settings = {
        nfsd = {
          udp = false;
          vers2 = false;
          vers3 = false;
          vers4 = true;
        };
        mountd.port = 20048;
      };
    };

    systemd.services.nfs-server.unitConfig = {
      RequiresMountsFor = [
        "/drive"
        "/drive/code"
        "/drive/sync"
        "/drive/state"
        "/drive/tmp"
        "/hdd4tb/torrents"
      ];
      AssertPathIsMountPoint = [
        "/drive"
        "/drive/code"
        "/drive/sync"
        "/drive/state"
        "/drive/tmp"
        "/hdd4tb"
      ];
      PartOf = [
        "drive.mount"
        "drive-code.mount"
        "drive-sync.mount"
        "drive-state.mount"
        "drive-tmp.mount"
        "hdd4tb.mount"
      ];
    };

    systemd.services.drive-torrents-empty-cleanup = {
      description = "Remove the retired /drive/torrents directory when empty";
      wantedBy = [ "multi-user.target" ];
      requires = [ "zfs-mount.service" ];
      after = [ "zfs-mount.service" ];
      unitConfig = {
        ConditionPathIsDirectory = "/drive/torrents";
        ConditionDirectoryNotEmpty = "!/drive/torrents";
      };
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = pkgs.writeShellScript "drive-torrents-empty-cleanup" ''
          set -euo pipefail

          target=/drive/torrents

          if [ ! -d "$target" ]; then
            exit 0
          fi

          if [ -L "$target" ]; then
            echo "refusing to remove $target: it is a symlink" >&2
            exit 1
          fi

          if ${pkgs.util-linux}/bin/findmnt --mountpoint "$target" >/dev/null 2>&1; then
            echo "refusing to remove $target: it is a mountpoint" >&2
            exit 1
          fi

          ${pkgs.coreutils}/bin/rmdir -- "$target"
        '';
      };
    };

    networking.firewall.interfaces.${config.network.lanInterface} = {
      allowedTCPPorts = [
        2049
        111
        20048
      ];
      allowedUDPPorts = [
        111
        20048
      ];
    };
  };
}
