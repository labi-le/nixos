{
  services.journald.settings.Journal = {
    Storage = "persistent";
    SystemMaxUse = "1G";
    SyncIntervalSec = "1s";
  };
}
