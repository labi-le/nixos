{ ... }:

{
  boot.kernelParams = [
    "mitigations=off"
  ];
  boot.blacklistedKernelModules = [
    "snd_pcsp"
    "pcspkr"
  ];
}
