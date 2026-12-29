{ config, lib, ... }:

let
  cfg = config.mySystem.automation.firekeeper;
in
{
  options.mySystem.automation.firekeeper.repositories = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    readOnly = true;
    description = "Repositories watched by the firekeeper (buer).";
  };

  config.mySystem.automation.firekeeper.repositories =
    config.mySystem.automation.repositoriesByObserver.firekeeper;

  config.services.buer.repositories = cfg.repositories;
}
