{ pkgs, ... }:

let
  swaySession =
    pkgs.writeTextFile {
      name = "sway-wayland-session";
      destination = "/share/wayland-sessions/sway.desktop";
      text = ''
        [Desktop Entry]
        Type=Application
        Name=Sway
        Comment=i3-compatible Wayland compositor
        Exec=sway --unsupported-gpu
        DesktopNames=sway;X-NIXOS-SYSTEMD-AWARE
      '';
    }
    // {
      providedSessions = [ "sway" ];
    };
in

 {
   mySystem.user.autologin = true;

   services.displayManager = {
    sessionPackages = [ swaySession ];

    ly = {
      enable = true;
      settings = {
        animation = "matrix";
        clock = "%F %T";
        hide_version_string = true;
        tty = 1;
        xinitrc = null;
      };
    };
  };
}
