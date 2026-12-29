{ lib, ... }:
{
  options.services.buer.repositories = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [ ];
    description = "Repositories buer may triage, push to and watch; set from modules/automation/firekeeper.nix.";
  };
}
