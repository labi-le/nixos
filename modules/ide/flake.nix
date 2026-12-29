{
  description = "Wrapped ide with custom options";

  outputs =
    _:
    {
      nixosModules.default = ./module.nix;
    };
}
