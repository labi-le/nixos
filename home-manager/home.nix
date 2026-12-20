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
  # Home Manager needs a bit of information about you and the paths it should
  # manage.
  home.username = username;
  home.homeDirectory = homeDirectory;

  # This value determines the Home Manager release that your configuration is
  # compatible with. This helps avoid breakage when a new Home Manager release
  # introduces backwards incompatible changes.
  #
  # You should not change this value, even if you update Home Manager. If you do
  # want to update the value, then make sure to first check the Home Manager
  # release notes.
  home.stateVersion = "26.05"; # Please read the comment before changing.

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
