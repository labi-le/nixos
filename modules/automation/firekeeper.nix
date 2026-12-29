{ config, lib, ... }:

let
  cfg = config.mySystem.automation.firekeeper;
in
{
  options.mySystem.automation.firekeeper.repositories = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = config.mySystem.automation.repositoriesByObserver.firekeeper;
    description = "Repositories watched by the firekeeper (buer).";
  };

  config.services.buer.repositories = cfg.repositories;
}
