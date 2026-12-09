{ lib, pkgs, ... }:

{
  boot.kernelParams = [
    "nvme_core.default_ps_max_latency_us=0"
    "mitigations=off"
    "threadirqs"
  ];
  boot.kernelPackages = pkgs.linuxPackages_cachyos-lts;
  boot.loader.systemd-boot.sortKey = "nixo-lts";
  specialisation.rolling.configuration = {
    boot.kernelPackages = lib.mkForce pkgs.linuxPackages_cachyos;
    boot.loader.systemd-boot.sortKey = lib.mkForce "nixo-rolling";
  };
  boot.blacklistedKernelModules = [
    "snd_pcsp"
    "pcspkr"
  ];
}
