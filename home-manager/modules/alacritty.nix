{ osConfig, pkgs, ... }:

{
  programs.alacritty = {
    enable = osConfig.terminal.name == "alacritty";
    package = pkgs.alacritty-graphics;
    settings = {
      window.class = {
        instance = osConfig.terminal.appId;
        general = osConfig.terminal.appId;
      };
      keyboard.bindings = [
        {
          key = "Enter";
          mods = "Shift";
          chars = builtins.fromJSON ''"\u001b[13;2u"'';
        }
      ];
    };
  };
}
