{ config, user, ... }:
{
  imports = [
    ./boot.nix
    ./sudo.nix
    ./systemd.nix
    ./journald.nix
    ./shell.nix
    ./tmux.nix
    ./monitors.nix
    ./backlight.nix
    ./docker.nix
    ./polkit.nix
    ./nvme.nix
    ./keyring.nix
    ./locale.nix
    ./users.nix
    ./terminal.nix
    ./env.nix
    ./network
    ./packages.nix
    ./ssh.nix
    ./builders.nix
    ./hotkeys.nix
    ./nix-search-tv.nix
    ./nix-ld.nix
    ./cache-push.nix
    ./opencode-secrets.nix
    ./omp
    ./jcode
    ./yazi.nix
    ./nixvim
    ./stylix.nix
  ];

  age.identityPaths =
    if builtins.elem config.networking.hostName [ "pc" "server" "notebook" ] then [
      "${config.users.users.${user.name}.home}/.ssh/age_pq_identity"
    ] else [
      "/etc/ssh/ssh_host_rsa_key"
      "/etc/ssh/ssh_host_ed25519_key"
    ];
}
