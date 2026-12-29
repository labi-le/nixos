{ ... }:
{
  imports = [
    ../buer
    ../pr-review
    ./builder.nix
    ./firekeeper.nix
    ./verifier.nix
  ];
}
