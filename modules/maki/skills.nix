{ lib, pkgs, skillsDir }:

let
  pins = import ../skills-pins.nix { inherit lib pkgs; };
  allSkills = pins.vendoredSkills // pins.skillsFromDir ./skills;
in
lib.mapAttrsToList (name: dir: "L+ ${skillsDir}/${name} - - - - ${dir}") allSkills
