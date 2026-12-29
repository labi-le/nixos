{ lib, ... }:
{
  options.services.buer.repositories = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    default = [
      "labi-le/maksut"
      "labi-le/murmur"
      "labi-le/sub-preprocessor"
    ];
    description = "Repositories buer may triage, push to and watch.";
  };
}
