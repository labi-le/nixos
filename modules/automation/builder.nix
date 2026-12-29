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
    default = {
      "labi-le/maksut" = {
        observers = roles;
      };
      "labi-le/murmur" = {
        observers = roles;
      };
      "labi-le/sub-preprocessor" = {
        observers = roles;
      };
      "labi-le/belphegor" = {
        observers = [ "verifier" ];
      };
    };
    description = "Repositories watched by automated agents and the observers assigned to each.";
  };

  options.mySystem.automation.repositoriesByObserver = lib.mkOption {
    type = lib.types.attrsOf (lib.types.listOf lib.types.str);
    default = lib.genAttrs roles (
      role:
      lib.attrNames (
        lib.filterAttrs (_: project: lib.elem role project.observers) cfg.projects
      )
    );
    description = "Repositories each observer watches, derived from mySystem.automation.projects.";
  };
}
