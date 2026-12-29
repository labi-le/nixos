{ pkgs, ... }:

{
  imports = [ ./props.nix ];

  boot.kernelParams = [
    "nvme_core.default_ps_max_latency_us=15000"
    "threadirqs"
  ];
  boot.kernelPackages = pkgs.linuxPackages;
  boot.blacklistedKernelModules = [
    "sctp"
  ];
  boot.extraModprobeConfig = ''
    install sctp /bin/false
  '';
}
