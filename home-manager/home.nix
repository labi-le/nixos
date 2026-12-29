{
  pkgs,
  lib,
  config,
  user,
  ...
}:

let

  username = user.name;
  homeDirectory = "/home/${username}";

in
{
  imports = [ ./modules ];
  stylix.targets.river.enable = false;
  home.username = username;
  home.homeDirectory = homeDirectory;

  home.stateVersion = "26.05";

  home.activation.unifyDownloads = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
    if [ -L "$HOME/Downloads" ]; then
      target="$(${pkgs.coreutils}/bin/readlink "$HOME/Downloads")"
      if [ "$target" = "/tmp" ] || [ "$target" = "/tmp/downloads" ]; then
        ${pkgs.coreutils}/bin/rm -- "$HOME/Downloads"
      fi
    fi
    ${pkgs.coreutils}/bin/install -d -m 0755 "$HOME/Downloads"
  '';

  programs.home-manager.enable = true;
  home.enableNixpkgsReleaseCheck = false;
  home.pointerCursor.enable = true;

  programs.equibop.enable = true;
}
