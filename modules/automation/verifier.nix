{ config, lib, pkgs, user, ... }:

let
  cfg = config.mySystem.automation.verifier;
in
{
  options = {
    mySystem.automation.verifier.repositories = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      description = "Repositories watched by the verifier (pr-review).";
    };
  };

  config = {
    mySystem.automation.verifier.repositories =
      config.mySystem.automation.repositoriesByObserver.verifier;

    age.secrets.pr-review-env = {
      file = ../../secrets/pr-review-env.age;
      mode = "0400";
    };

    age.secrets.pr-review-llm-env = {
      file = ../../secrets/pr-review-llm-env.age;
      owner = user.name;
      group = config.users.users.${user.name}.group;
      mode = "0400";
    };

    services.pr-review = {
      enable = lib.mkDefault true;
      inherit (cfg) repositories;
      user = user.name;
      group = config.users.users.${user.name}.group;
      stateDir = "/drive/state/pr-review";
      envFile = config.age.secrets.pr-review-env.path;
      llmEnvFile = config.age.secrets.pr-review-llm-env.path;
      thinkingEffort = "swarm";
      extraPackages = with pkgs; [ jcode maki ];
    };
  };
}
