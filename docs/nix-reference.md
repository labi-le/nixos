# Nix Reference

## Project Structure

```text
/
├── flake.nix                  # Flake definition with inputs and outputs
├── overlays.nix               # Custom package overlays
├── settings.nix               # Common settings
├── modules/                   # NixOS modules
│   ├── base.nix               # Base modules import
│   ├── packages.nix           # System packages
│   ├── packages-desktop.nix   # Desktop packages
│   ├── packages-server.nix    # Server packages
│   ├── shell.nix              # ZSH configuration
│   ├── users.nix              # User management + Home Manager
│   └── ...
├── hosts/                     # Host-specific configurations
│   ├── configuration.nix
│   ├── configuration-fx516.nix
│   ├── configuration-notebook.nix
│   └── configuration-server.nix
└── home-manager/              # Home Manager configuration
    ├── home.nix
    └── modules/               # HM modules: sway, waybar, alacritty, etc.
```

## Adding A Package

### From A Flake Input

1. Add an input in `flake.nix`:

```nix
omp.url = "github:can1357/oh-my-pi";
```

2. Expose it in `overlays.nix`:

```nix
omp = inputs.omp.packages.${system}.default;
```

### From A Local Package

1. Create `pkgs/name.nix`:

```nix
{ pkgs ? import <nixpkgs> { }
,
}:

pkgs.writeShellScriptBin "my-script" ''
  #!/bin/sh
  echo "Hello"
'';
```

2. Expose it in `overlays.nix`:

```nix
my-script = prev.callPackage ./pkgs/my-script.nix { };
```

3. Add it to the relevant package list:

- `modules/packages.nix` for all hosts.
- `modules/packages-desktop.nix` for desktop hosts: `pc`, `fx516`, and
  `notebook`.
- `modules/packages-server.nix` for servers.

## Adding A Command Alias

Add aliases in `modules/shell.nix` under `programs.zsh.shellAliases`:

```nix
programs.zsh.shellAliases = {
  eh = "grep -o '^[^=]*'";
};
```

## Secrets Management With agenix

Secrets live in `secrets/` as encrypted `.age` files. Recipients are declared
in `agenix-rules.nix` at the repository root; `agenix` discovers it from the
current directory or any parent, so run it inside the repository.

### Edit A Secret

```bash
EDITOR=nvim agenix -e secrets/work/gitlab-work.age -i ~/.ssh/age_pq_identity
```

Recipients in `agenix-rules.nix` are post-quantum public keys `age1pq1...`,
stored in `age-keys/<host>.pub` and read with `builtins.readFile`. `pc`,
`server` and `notebook` keep their age identity at `~/.ssh/age_pq_identity`,
and `age.identityPaths` in `modules/base.nix` lists only that path on those
hosts so system activation decrypts with it. Hosts without a post-quantum
identity still list the SSH host keys. `age` refuses to mix post-quantum and SSH
recipients in one file, so a secret's recipient list flips from SSH host keys
to `age1pq1...` keys in one rekey. `agenix -c` in 0.18.0 rejects post-quantum
recipients with `cannot check non-SSH recipient`.

Rekey every secret readable from the current host after changing
`agenix-rules.nix`: `make agenix-rekey` decrypts post-quantum files with
`~/.ssh/age_pq_identity` and legacy files with
`/etc/ssh/ssh_host_ed25519_key` through sudo, then encrypts to the recipients
in the rules. Secrets that cannot be decrypted on the current host are
skipped.

`make backup-keys` stores `~/.ssh/age_pq_identity` passphrase-encrypted at
`secrets/keys/<host>_age_pq_identity.age` (`age -p` is post-quantum safe).
`make restore-keys` restores it to `~/.ssh/age_pq_identity`, and
`make bootstrap-livecd` installs it into a fresh system root. A host loses
decryption for its secrets when this file is lost and no backup exists.

### Encrypt A Secret

```bash
age -p -o secrets/mysecret.age <<< "secret content"
```

### Use A Secret

```nix
age.secrets.mysecret = {
  file = ./secrets/mysecret.age;
  owner = "labile";
  group = "users";
};
```

### SSH Keys

```bash
# SSH key management commands
```

## Monitor Configuration

Monitors are configured per host in the host configuration, such as
`hosts/configuration.nix`. The values below are the pc host's:

```nix
monitors = {
  "DP-1" = {
    mode = "2560x1440@179.999Hz";
    geometry = "1920 0";
    position = "right";
    primary = true;
  };
  "DP-2" = {
    mode = "1920x1080@165.002Hz";
    geometry = "0 0";
    position = "left";
  };
};
```

Use the exact refresh the panel reports: niri only matches a mode string that
matches the DRM mode bit for bit (`1920x1080@165` does not match a 165.002 Hz
mode and niri silently falls back to the preferred mode). Read the refresh from
the EDID instead of guessing:

```bash
niri msg outputs     # current mode plus every mode the output offers
nix run nixpkgs#wlr-randr   # outside niri, or for sway
```

## Main Hosts

- `pc`: main desktop with Home Manager.
- `fx516`: laptop with Home Manager.
- `notebook`: second laptop with Home Manager.
- `server`: server without Home Manager.

## Desktop And Server Package Configuration

Set one of these in `hosts/configuration.nix`:

```nix
packages.desktop = true;  # enable desktop packages
packages.server = true;   # enable server packages
```

## Frequently Used Commands

Run these from the project root with `make`:

```bash
make switch              # apply configuration (NixOS)
make boot                # reboot into new configuration
make upgrade             # update flake and apply configuration
make fmt                 # format nix files
make disko               # run disko for disk partitioning
make cleanup             # remove old generations and apply configuration
make optimise            # optimise nix store
make bootstrap-livecd HOST=server  # decrypt keys, generate hardware-<host>.nix, and run nixos-install from LiveCD
```

## Rebuild Memory Cap

`switch`, `boot`, `upgrade` and `dry-run` run inside a user `systemd-run` scope
with `-p MemoryHigh=$MEMORY_HIGH -p MemoryMax=$MEMORY_MAX -p MemorySwapMax=0`
(`MEMORY_HIGH` defaults to `25%` and `MEMORY_MAX` to `31.25%` of physical RAM,
8.19 GB and 10.24 GB on the 32 GB pc; raise per run with
`make MEMORY_MAX=16G switch`). A full evaluation of one host peaked at 4.0 GB
(pc) and 2.7 GB (server) RSS, measured 2026-10-01 on a 32 GiB box whose zram
swap was full, so the quarter cap leaves room for the evaluation while a
runaway one is killed instead of thrashing the machine. The scope covers the
rebuild client, where evaluation happens; builds run in nix-daemon, outside it,
and would need a `MemoryMax` on that unit to be capped too. The scope belongs to
the user manager, so the recipe has to run as the logged-in user
(`make switch`), not under `sudo make`.

## ChromaDB As Persistent Memory

ChromaDB runs at `192.168.1.2:8000` and is connected via MCP. Data persists
between sessions.

### Collections

- `code-<project>` — codebase index (e.g. `code-nixos`). Auto-managed.
- `memory-nixos` — agent memory: decisions, context, progress.

### Session Start

Query recent memory to restore context:

```
chroma_query_documents(
  collection: "memory-nixos",
  query_texts: ["recent decisions and progress"],
  n_results: 10
)
```

### Session End

Save key decisions and progress:

```
chroma_add_documents(
  collection: "memory-nixos",
  documents: ["<description>"],
  ids: ["<type>-<topic>-<YYYY-MM-DD>"],
  metadatas: [{"type": "decision|progress|problem|pattern", "date": "<YYYY-MM-DD>"}]
)
```

### What To Save

- Architectural decisions and reasoning.
- Current task context and progress.
- Known problems and workarounds.
- Project patterns the agent must follow.

## Internal Binary Cache

Served at `https://cache.labile.cc` by harmonia on `server`, which signs
narinfos with its key from `secrets/harmonia-key.age` (signing key exists only
on `server`) and serves its own `/nix/store`.

Pushes happen automatically after every local build via
`nix.settings.post-build-hook` (`modules/cache-push.nix`): non-fatal, capped
at 600 s with `ConnectTimeout 5`, skipped on `server`. Manual backfill still
works:

```bash
cache-push <installable-or-store-path>...
```

The post-build hook runs `nix copy --to ssh://${CACHE_PUSH_TARGET:-labile@labile.cc}`
with `cache-push-key` and `ConnectTimeout=5`; the manual `cache-push` helper
defaults its target to `pet` and relies on your SSH config. Set
`CACHE_PUSH_TARGET` to point either one elsewhere.
The local cache has priority `-1` so it wins over `cache.nixos.org`
(`10`) and cachix mirrors (`20+`). Rotating the signing key requires updating
the public key constant in `settings.nix`. Automatic GC runs on the 1st and
15th of each month on `server` and evicts cache paths pushed by other hosts;
clients refetch evicted paths from the upstream cache. See `docs/nvme.md` for
the tradeoff that makes this necessary.

## Nginx / ACME Operations

Force restart all ACME order-renew units on the server:

```bash
sudo systemctl start $(systemctl list-units --all --plain --no-legend 'acme-order-renew-*.service' | awk '{print $1}')
```

Nothing needs this on a schedule any more. The units are oneshot, so a lost
renewal used to stay failed until the next daily timer run — ZeroSSL answered
`502` on `newNonce` on 2026-10-11, lego exhausted its six attempts, and the
script's own `exit 11` (renewal failed inside the last third of the cert's
lifetime) kept the unit red, and the alert re-firing, for the rest of the day.
`modules/zerossl.nix` now sets `Restart = "on-failure"` on every order-renew
unit, which is what upstream nixpkgs does: `RestartSec = 15 * 60` (the
Failed-Validation-limit arithmetic the module comments about) is already in
this pin but the matching `Restart` landed upstream later. That module also
hashes each renewal unit's `serviceConfig` into the `restartTriggers` of its
`acme-<cert>.service`, so a change to the renewal policy or environment is
picked up on the next `make switch` rather than only when the unit next runs —
nixpkgs' own trigger covers the renewal script alone. The command above is now
only for forcing a retry sooner than 15 minutes.
