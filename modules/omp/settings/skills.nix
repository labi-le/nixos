{
  lib,
  pkgs,
  agentDir,
}:

let
  pins = import ../../skills-pins.nix { inherit lib pkgs; };
  skillLinks = lib.mapAttrsToList (
    name: dir: "L+ ${agentDir}/skills/${name} - - - - ${dir}"
  ) pins.vendoredSkills;
in
{
  links = skillLinks;
  names = builtins.attrNames pins.vendoredSkills;
}
