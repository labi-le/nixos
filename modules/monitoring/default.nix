{ ... }:

{
  imports = [
    ./contact-points.nix
    ./container-state.nix
    ./failures.nix
    ./frp.nix
    ./litellm.nix
    ./openwrt-murmur.nix
    ./pr-review.nix
    ./storage.nix
    ./tidal-syncer.nix
  ];
}
