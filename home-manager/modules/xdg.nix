{ config, ... }:
{
  xdg = {
    enable = true;
    userDirs.download = "${config.home.homeDirectory}/Downloads";
    terminal-exec = {
      enable = true;
    };
  };
}
