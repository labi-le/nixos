{ config, lib, ... }:

let
  cfg = config.mySystem.automation;
  roles = [
    "firekeeper"
    "verifier"
  ];
in
{
  options.mySystem.automation.projects = lib.mkOption {
    type = lib.types.attrsOf (
      lib.types.submodule {
        options.observers = lib.mkOption {
          type = lib.types.listOf (lib.types.enum roles);
          default = roles;
          description = "Automation roles that observe this repository.";
        };
      }
    );
    default = { };
    description = "Repositories watched by automated agents and the observers assigned to each.";
  };

  options.mySystem.automation.repositoriesByObserver = lib.mkOption {
    type = lib.types.attrsOf (lib.types.listOf lib.types.str);
    readOnly = true;
    internal = true;
    description = "Repositories each observer watches, derived from mySystem.automation.projects.";
  };

  config.mySystem.automation.projects = {
    "labi-le/maksut" = { };
    "labi-le/murmur" = { };
    "labi-le/sub-preprocessor" = { };
    "labi-le/nixos" = { };
    "labi-le/ytsteer" = { };
    "labi-le/belphegor" = { };
    "labi-le/andromalius" = { observers = [ "verifier" ]; };
  };

  config.mySystem.automation.repositoriesByObserver = lib.genAttrs roles (
    role:
    lib.attrNames (
      lib.filterAttrs (_: project: lib.elem role project.observers) cfg.projects
    )
  );
}
