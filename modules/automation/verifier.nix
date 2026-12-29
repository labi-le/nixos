{ config, lib, ... }:

let
  cfg = config.mySystem.automation.verifier;
in
{
  options.mySystem.automation.verifier = {
    enable = lib.mkEnableOption "the maki pull-request verifier (pr-review)";
    repositories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = config.mySystem.automation.repositoriesByObserver.verifier;
      description = "Repositories watched by the verifier (pr-review).";
    };
  };

  config = lib.mkIf cfg.enable {
    services.pr-review = {
      enable = true;
      inherit (cfg) repositories;
    };
  };
}
