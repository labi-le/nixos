{ config, user, ... }:

{
  age.secrets.tidal-syncer = {
    file = ../secrets/tidal-syncer.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };

  services.tidal-syncer = {
    enable = true;

    user = user.name;
    group = config.users.users.${user.name}.group;

    paths.music = "/drive/sync/music";

    tidalAuth = {
      clientId = "cgiF7TQuB97BUIu3";
      clientSecretFile = config.age.secrets.tidal-syncer.path;
    };

    scope.favorites = {
      tracks = true;
      albums = true;
      playlists = true;
    };

    daemon = {
      mode = "time_window";
      timeWindow = {
        start = "02:00";
        end = "06:00";
        min = "4h";
        max = "4h";
      };
    };

    log.level = "debug";

    metrics.enable = true;
    dashboard.enable = true;
  };

  systemd.services.tidal-syncer.unitConfig.AssertDirectoryNotEmpty = "/drive/sync/music";
}
