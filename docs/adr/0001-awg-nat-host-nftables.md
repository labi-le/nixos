# Host-side NAT for the AmneziaWG tunnel

## Status

Accepted. Implemented in `modules/awg/default.nix` (`awg-nat.service`) and
`modules/awg/compose.nix` since 2026-09-21.

## Context

`modules/awg/compose.nix` runs the `amnezia-wg-easy` container with
`--network=host`, so the `wg0` interface and its NAT have always lived in the
host network namespace. The container boundary never mattered for the rules.

The NAT itself is two rules, issued by the image through its
`WG_POST_UP`/`WG_POST_DOWN` variables, which the `awg-env` secret fills with
`iptables -t nat` commands:

- hairpin DNAT: a VPN client that connects to the server's own public address
  gets redirected to the LAN address `192.168.1.2`;
- masquerade: VPN traffic leaving `enp42s0` gets the host's LAN source address.

On 2026-09-21 `server` moved from the CachyOS kernel to nixpkgs `linuxPackages`
(`modules/kernel-server.nix`). The image's `iptables` commands stopped working
that day.

## Decision

The two rules are installed on the host by `awg-nat.service`, in a dedicated
nftables table `table ip awg`. The container no longer installs any NAT.

- `awg-nat-apply` builds the table with the `table ip awg` / `delete table ip
  awg` / redefine idiom and feeds it to `nft -f -`. `ExecStart` and
  `ExecReload` both run it, so a reload replaces the table's contents in one
  kernel transaction and there is no window without masquerade.
- `WG_POST_UP` and `WG_POST_DOWN` are pinned to `"true"` in
  `modules/awg/compose.nix`. Container `-e` flags win over `--env-file`, so
  this neutralises the broken commands without editing the secret.
- The WAN address for the hairpin rule comes from
  `/run/external-ip/address`, published by `external-ip.service`
  (`modules/external-ip.nix`). Masquerade is installed even when the address is
  missing; the unit then exits 1 and `Restart = "on-failure"` retries every
  30 seconds until the hairpin rule can be added.
- Teardown runs from `ExecStopPost` through `awg-nat-teardown`, which deletes
  the table only when `$SERVICE_RESULT` is `success`. `ExecStop` never runs
  when a service failed to start, which is the exit-1 path above, and an
  unconditional `ExecStopPost` deleted the masquerade chain it had just
  installed on every resolution failure.
- `awg-nat.service` is ordered after `network-online.target`,
  `dnsmasq.service` and `external-ip.service`, and
  `docker-amnezia-wg-easy.service` gets `after`/`wants` on it, so the rules
  exist before the tunnel starts.
- `external-ip.service` lists `awg-nat.service` in
  `services.external-ip.reloadUnits`. It calls `try-reload-or-restart`, which
  is a no-op on an inactive unit, so a deliberately stopped `awg-nat` is not
  restarted by the hourly address refresh.

The masquerade rule matches `ip saddr 10.8.0.0/24 oifname "enp42s0"`, the
tunnel's own address space, instead of the secret's catch-all
`-o enp42s0 -j MASQUERADE`.

## Why the container cannot do it

Measured on `server` on 2026-09-21. The kernel facts were re-checked against
the current `nixosConfigurations.server` evaluation on 2026-12-29; the Docker
and image facts were not.

- The nixpkgs 6.18 kernel is built without `CONFIG_NETFILTER_XTABLES_LEGACY`
  (checked for 6.18.68: the option is `not set`, `IP_NF_IPTABLES=m`, and the
  modules tree ships no `ip_tables.ko` or `iptable_nat.ko`). Legacy
  `iptables` inside the container fails with
  `Table does not exist (do you need to insmod?)`.
- The host's `table ip nat` is a hybrid: docker's rules in it were written
  through iptables-nft, while the VM's rules (`vm-tap0-dnat-udp5353`,
  `vm-tap0-masq`, from the `ngate-wrapped` input's `network/ifup.sh`) are
  native nft. Any `iptables` binary refuses to touch it with
  `table 'nat' is incompatible, use 'nft' tool`.
- The image ships no `nft` binary, so the rules cannot be issued correctly
  from inside the container under any backend.

## Alternatives

- Pin the kernel to 6.12 LTS, which still builds `ip_tables` and
  `iptable_nat`. Rejected: it trades a cached, prebuilt kernel for an older
  series pinned indefinitely, to keep NAT rules that never belonged inside
  the container.
- Rebuild 6.18 with `NETFILTER_XTABLES_LEGACY=y`. Rejected: it restores the
  symbols but forces a local kernel build on every future bump, for the same
  misplaced rules.
- Keep the NAT in the container and add `nft` to the image. Rejected: the
  image is pinned by digest (`ghcr.io/w0rng/amnezia-wg-easy@sha256:6b3aaa1f`),
  so this means maintaining a derived image for two rules the host already
  installs.

## Consequences

- The tunnel's NAT is declared in this repository and rebuilt on every
  switch, instead of living in an encrypted secret.
- `awg-nat.service` depends on `external-ip.service`. When the public address
  cannot be resolved, the tunnel works for outbound traffic but hairpin
  access through the public address is missing until the address appears.
- NAT for the tunnel is split from the tunnel's own lifecycle: the rules are
  installed and removed by `awg-nat.service`, not by the container. Anyone
  debugging NAT on `server` has to look at `table ip awg` in addition to
  `table ip nat`.
- `networking.nftables.enable` must stay `false` while `modules/awg/default.nix`
  uses `networking.firewall.extraCommands` with `iptables` syntax; the
  nftables firewall module rejects that combination (`docs/fail2ban.md`).
