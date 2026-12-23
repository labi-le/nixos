# Nix Project Rules

## Module Routing

- Use the `nix-routing` skill. `docs/routes.toml` is the routing registry the
  `nix-control` `route`/`route_file`/`routes_audit` tools read. `route` and
  `route_file` attach `registry_warning` when the registry is out of date:
  update `docs/routes.toml` and rerun `routes_audit` before finishing.
- `routes_audit` reports `needs_update`, dead paths, duplicate owners, missing
  note anchors, unrouted `.nix` files, and host-scope drift against each host's
  real import closure.
- Keep one fact in one place: current values live in the modules, incident
  history and measurements in the per-service documents under `docs/`, and
  longer routing knowledge in `docs/routes-notes.md` referenced by a route's
  `doc` field.
- Routing is navigation, not proof. `confident` only says the registry matched
  well; read the module before editing, and verify a route that leans on note
  text.
- For external NixOS/Home Manager package or option documentation, use MCP
  tools such as `nixos_nix`.

## Required Tooling

- Use Context7 MCP for library and framework documentation before implementing
  any feature or answering programming questions. Call
  `context7_resolve-library-id`, then `context7_query-docs`.
- Check available skills before work and use only the ones that are relevant to
  the current task.
- Use `nixos_nix` and `nixos_nix_versions` for NixOS/Home Manager packages,
  options, and version history. Do not scrape web pages or search GitHub for
  nixpkgs documentation.
- Fetch fresh context before writing or modifying Nix files. Check current
  options first. For non-Nix libraries, use Context7.

## Conventions

- Add new packages through `overlays.nix` following existing patterns.
- Use agenix for secrets management.

## Architecture And Decision Rules

- Use overlay-first package wiring. If a package comes from a flake input and is
  used in NixOS modules, expose it in `overlays.nix` first, then consume it as
  `pkgs.<name>` in modules. Avoid direct `inputs.<name>...` package references
  inside modules.
- Measure before and after performance-related changes with the same command.
- Use the narrowest dataset or index that satisfies the runtime use case. Use
  broader data only for exploratory or debugging workflows.
- Treat evaluation and deprecation warnings as defects in the same task. Do not
  leave them unresolved.
- When overriding shell handlers, use explicit merge ordering such as
  `lib.mkAfter` or `lib.mkBefore` to avoid accidental override by other modules.
- If `flake.nix` inputs change, include the corresponding `flake.lock` update in
  the same change set.

## Makefile Resource Limits

The `switch`, `boot`, `upgrade`, and `dry-run` targets use a user scope
with `MEMORY_HIGH=25%` for reclaim/throttling and `MEMORY_MAX=31.25%` as an
emergency hard limit, both relative to physical RAM. Swap remains disabled
inside that scope. The hard limit can still cause an OOM kill; these settings
do not guarantee that a build fits in memory or completes.

Build parallelism defaults to `MAX_JOBS=max(1, nproc/4)` and `CPUS=1`.
These control concurrent local derivations and the suggested cores per
derivation, respectively. A quarter of the online cores is split across
derivations, with a floor of one: 4 jobs of 1 core on a 16-core host.
Override them explicitly, for example:
`make switch MAX_JOBS=2 CPUS=2 MEMORY_HIGH=8G MEMORY_MAX=12G`.

The scope covers the client, evaluation, and direct descendants. Work
delegated to the separately running Nix daemon or remote builders does
not inherit its memory limits. The nix-control rebuild tool has its own
invocation and does not consume these Makefile variables.

## Verification Gate

- Verification succeeds only when `switch` exits 0 with no failed units and no
  new evaluation or deprecation warnings. The expected `Git tree is dirty`
  warning is excluded.
- For performance-sensitive changes, include a quick benchmark check in the
  verification output.

## Agent Commit and MR Text Gate

OMP and jcode allow only empty MR/PR descriptions and nonempty, single-line
titles of at most 70 Unicode characters. Creation requires both values
explicitly, including an empty description. The gates inspect `git push`
push options, inline `push.pushOption` settings and `gh`/`glab` creation
and editing commands. Files, templates, editors and generated text are
refused; ordinary pushes and metadata-only edits remain allowed.

The same gate covers OMP's own commit path. Eval cells are parsed before
they run: a draft from `commit.draft()` must commit with a literal
single-line subject, and a body, a `fixes` trailer, a runtime-built
subject or an unchecked `amend` is refused. `omp commit`, which writes
the message with a model, is refused except with `--dry-run`.

Verify OMP with `bun test modules/omp/commit-gate.test.ts` and jcode with
`JCODE_GATE_MATRIX_DIR="$PWD" make gate-matrix`. The matrix creates and
removes its Git fixtures inside the working tree. Its Git commands do
not publish anything.

These are command and source checks, not a sandbox. They do not inspect
inherited Git configuration or intercept arbitrary HTTP/MCP requests,
raw plumbing such as `git commit-tree`, or values assembled at runtime.
After a switch, start a new OMP process to load the deployed extension.

## OMP Skills

`modules/omp/settings/skills.nix` owns the declared OMP skill names and links.
Each system activation runs `modules/omp/skills-prune.sh` from
`modules/omp/install.nix` for `~/.omp/agent/skills` and from
`modules/jcode/default.nix` for `~/.jcode/skills`, removing undeclared
non-hidden entries. Removing a declaration therefore removes the old installed
entry on the next switch. Symlink targets are preserved; a symlink in place of
the skills directory makes cleanup fail. Project skills, `managed-skills` and
Maki are outside this cleanup's scope.

Verify with `bun test modules/omp/skills-prune.test.ts`
and `shellcheck modules/omp/skills-prune.sh`. Start a new OMP process after
switching to refresh the skill list.
