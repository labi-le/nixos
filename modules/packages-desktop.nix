{ pkgs }:

with pkgs;
[
  obsidian
  libreoffice
  glib
  gsettings-desktop-schemas
  libnotify
  home-manager
  xdg-utils
  dconf

  (google-chrome.override {
    commandLineArgs = [
      "--enable-features=AcceleratedVideoEncoder"
      "--ignore-gpu-blocklist"
      "--enable-zero-copy"
    ];
  })
  vivaldi
  yam

  pcsx2
  qbittorrent
  postman
  r2modman

  # audacity
  ayugram-desktop
  vlc
  quickemu
]
