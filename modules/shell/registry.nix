{ config, user, ... }:

{
  nix.registry.dev.to = {
    type = "path";
    path = "${config.users.users.${user.name}.home}/nix";
  };
}
