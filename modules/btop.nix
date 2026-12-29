{
  config,
  lib,
  pkgs,
  user,
  ...
}:
with lib;

let
  cfg = config.services.btop;
  configFile = pkgs.writeText "btop.conf" ''
    show_swap = true
  '';
in
{
  options.services.btop = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = "Deploy the btop user config for the primary user.";
    };

    user = mkOption {
      type = types.str;
      default = user.name;
      description = "User whose btop config this module manages.";
    };
  };

  config = mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d /home/${cfg.user}/.config/btop 0755 ${cfg.user} - - -"
      "L+ /home/${cfg.user}/.config/btop/btop.conf - - - - ${configFile}"
    ];
  };
}
