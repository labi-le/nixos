{ pkgs, ... }:

{
  imports = [
    ./../modules/drive-link.nix
    ./../modules/home-drive.nix
    ./../modules/base.nix
    ./../modules/sound.nix
    ./../modules/greeter.nix
    ./../modules/uxplay.nix
    ./../modules/obs.nix
    ./../modules/wayland.nix
    ./../modules/niri.nix
    ./../modules/nfs.nix
    ./../modules/thunar.nix
    ./../modules/kernel-cachyos.nix
    ./../modules/swap.nix
    ./../modules/oom.nix
    ./../modules/tmpfs.nix
    ./../modules/radeon.nix
    # ./../modules/vm.nix
    ./../modules/adb.nix
    ./../modules/vial.nix
    ./../modules/firefox.nix
    ./../modules/gamepad.nix
    ./../modules/syncthing/pc.nix
    ./../modules/k3s.nix
    ./../modules/steam.nix
    ./../modules/esync.nix
    ./../modules/bluetooth.nix
    ./../modules/amd
    ./../modules/work-mount.nix
    ./../modules/btop.nix
    ./../modules/maki
  ];

  mySystem.traits = {
    llmSecrets = true;
    cachePush = true;
    keychronStatus = true;
    workMount = true;
  };

  # The box can hard-hang with no logs at all (a too-deep Curve Optimizer did it
  # for five days in July 2026). The FCH timer reboots it after 60s instead of
  # waiting for the reset button; systemd stops feeding /dev/watchdog on any
  # hang, so this costs nothing while the machine is healthy.
  boot.kernelModules = [ "sp5100_tco" ];
  systemd.settings.Manager.RuntimeWatchdogSec = "60s";

  services.belphegor = {
    enable = true;
    notify = false;
  };
  services.hardware.openrgb.enable = true;
  systemd.services.openrgb.preStart = ''
    config=/var/lib/OpenRGB/OpenRGB.json
    if [ -f "$config" ]; then
      ${pkgs.jq}/bin/jq '.Detectors.detectors."Keychron RGB QMK/ZMK Keyboard" = false' "$config" > "$config.new" \
        && ${pkgs.coreutils}/bin/mv -f "$config.new" "$config"
    fi
  '';
  services.udev.extraRules = ''
    SUBSYSTEM=="hidraw", ACTION=="add|remove", RUN+="${pkgs.openrgb-rescan}/bin/openrgb-rescan"
    ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme[0-9]n[0-9]", ATTRS{model}=="Netac NVMe SSD 2TB*", ATTR{queue/discard_max_bytes}="4194304"
  '';
  systemd.services.openrgb-boot-rescan = {
    wants = [ "openrgb.service" ];
    after = [ "openrgb.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${pkgs.openrgb-rescan}/bin/openrgb-rescan";
    };
  };
  systemd.timers.openrgb-boot-rescan = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "20s";
      Unit = "openrgb-boot-rescan.service";
    };
  };
  virtualisation.waydroid.enable = true;

  # GPU profile lives in the repo instead of being hand-placed in /etc. Raw
  # YAML rather than services.lact.settings: that option renders through
  # pkgs.formats.yaml, which quotes map keys, and lactd then dies on the fan
  # curve with `invalid type: string "40", expected i32`.
  environment.etc."lact/config.yaml".source = ./lact-pc.yaml;
  systemd.services.lactd.restartTriggers = [ ./lact-pc.yaml ];
  systemd.services.lactd.preStart = "${pkgs.coreutils}/bin/rm -f /run/lactd.sock";

  programs.dconf.enable = true;
  system.stateVersion = "24.11";

  ide = {
    # goland.enable = true;
    phpstorm = {
      # enable = true;
      extraVmOptions = ''
        -Xmx8192m
        -Xms2048m
      '';
    };
    # idea.enable = true;
    # rustrover.enable = true;
    # pycharm.enable = true;
    # rider.enable = true;
  };

  packages.desktop = true;

  network = {
    lanInterface = "eno1";
    wakeOnLan = true;
  };
  monitors = {
    "DP-1" = {
      mode = "2560x1440@179.999Hz";
      geometry = "1920 0";
      position = "right";
      primary = true;
    };
    "DP-2" = {
      mode = "1920x1080@165.002Hz";
      geometry = "0 0";
      position = "left";
    };
  };

  # fbcon sizes the text grid to the *smallest* connected output (here DP-2's
  # 1920x1080) while the shared framebuffer is the bounding box (2560x1440), so
  # the greeter painted only the top-left 1920x1080 of DP-1. Pinning DP-1's
  # console mode to 1920x1080 makes the console cover the whole scanout; the
  # monitor upscales it, and sway still picks 2560x1440@180 from EDID after
  # login. Console only -- KMS clients ignore this.
  boot.kernelParams = [ "video=DP-1:1920x1080" ];

  audio = {
    lowLatency = true;
  };

  steamGamescope = {
    width = 2560;
    height = 1440;
    refresh = 180;
  };

  homeDrive.device = "/dev/disk/by-uuid/fbd1306f-612b-4032-bd8c-445087dd7782";

}
