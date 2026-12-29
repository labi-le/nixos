{ config, lib, ... }:

let
  cfg = config.mySystem.automation.verifier;
in
{
  options.mySystem.automation.verifier.repositories = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    readOnly = true;
    description = "Repositories watched by the verifier (pr-review).";
  };

  config.mySystem.automation.verifier.repositories =
    config.mySystem.automation.repositoriesByObserver.verifier;

  config.services.pr-review = {
    enable = lib.mkDefault true;
    repositories = cfg.repositories;
  };
}
