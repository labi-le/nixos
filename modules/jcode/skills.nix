{ lib, pkgs, jcodeDir }:

let
  pins = import ../skills-pins.nix { inherit lib pkgs; };
  allSkills = pins.vendoredSkills // pins.skillsFromDir ./skills;
in
{
  links = lib.mapAttrsToList (name: dir: "L+ ${jcodeDir}/skills/${name} - - - - ${dir}") allSkills;
  names = builtins.attrNames allSkills;
}
