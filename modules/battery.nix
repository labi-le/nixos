{ config, pkgs, lib, ... }:
let
  powerProfile = pkgs.writeShellScriptBin "power-profile" ''
    set -euo pipefail

    if [ "$(< /sys/class/power_supply/ACAD/online)" = "1" ]; then
      governor=performance
      boost=1
      profile=balanced
    else
      governor=schedutil
      boost=0
      profile=low-power
    fi

    for g in /sys/devices/system/cpu/cpufreq/policy*/scaling_governor; do
      printf '%s\n' "$governor" > "$g"
    done

    printf '%s\n' "$boost" > /sys/devices/system/cpu/cpufreq/boost
    printf '%s\n' "$profile" > /sys/firmware/acpi/platform_profile
  '';
in
{
  # services.tlp = {
  #   enable = true;
  #   settings = {
  #     START_CHARGE_THRESH_BAT0 = 40;
  #     STOP_CHARGE_THRESH_BAT0 = 80;
  #
  #     PLATFORM_PROFILE_ON_AC = "balanced";
  #     # PLATFORM_PROFILE_ON_AC = "low-power";
  #     PLATFORM_PROFILE_ON_BAT = "balanced";
  #
  #     CPU_BOOST_ON_AC = 0;
  #     CPU_BOOST_ON_BAT = 0;
  #
  #     CPU_HWP_DYN_BOOST_ON_AC = 0;
  #     CPU_HWP_DYN_BOOST_ON_BAT = 0;
  #
  #     CPU_DRIVER_OPMODE_ON_AC = "active";
  #     CPU_DRIVER_OPMODE_ON_BAT = "active";
  #
  #     AMDGPU_ABM_LEVEL_ON_AC = 0;
  #     AMDGPU_ABM_LEVEL_ON_BAT = 3;
  #
  #     RUNTIME_PM_ON_AC = "auto";
  #     RUNTIME_PM_ON_BAT = "auto";
  #
  #     # CPU_SCALING_GOVERNOR_ON_AC = "powersave";
  #     CPU_SCALING_GOVERNOR_ON_BAT = "powersave";
  #
  #   };
  # };

  powerManagement.cpuFreqGovernor = lib.mkForce null;

  environment.systemPackages = with pkgs; [
    powertop
    acpi
    powerProfile
  ];

  systemd.services.power-profile = {
    description = "Apply AC/battery CPU power profile";
    wantedBy = [ "multi-user.target" ];
    after = [
      "systemd-modules-load.service"
      "systemd-udevd.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${powerProfile}/bin/power-profile";
    };
  };

  services.udev.extraRules = ''
    SUBSYSTEM=="power_supply", ATTR{type}=="Mains", RUN+="${config.systemd.package}/bin/systemctl --no-block restart power-profile.service"
  '';
}
