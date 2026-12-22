{ lib, pkgs, ... }:

{
  boot.kernelParams = [
    "nvme_core.default_ps_max_latency_us=0"
    "mitigations=off"
    "threadirqs"
  ];
  boot.kernelPackages = pkgs.linuxPackages_zen;
  boot.loader.systemd-boot.sortKey = "nixo-0-zen";
  specialisation.cachyos-lts.configuration = {
    boot.kernelPackages = lib.mkForce pkgs.linuxPackages_cachyos-lts;
    boot.loader.systemd-boot.sortKey = lib.mkForce "nixo-1-cachyos-lts";
  };
  boot.blacklistedKernelModules = [
    "snd_pcsp"
    "pcspkr"
  ];
}
