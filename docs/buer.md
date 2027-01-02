# buer — GitHub triage / fix bot

`buer` is [upstream roboomp](https://github.com/stencil-hq/roboomp)
with a local image overlay: three containers on the server,
wired to one webhook endpoint. It triages issues opened in the allowlisted
repositories, labels them, then either reproduces and fixes them on a fresh branch
with a PR (the upstream four-section body ending in `Fixes #N`, so the issue auto-closes on merge),
answers a question, or comments on a proposal. It also reviews pull requests opened by
someone other than the bot. Follow-up comments from `labi-le` resume the same
omp session on the same per-issue worktree.

## Why upstream-as-is instead of a Nix-native rewrite

The container *is* the trust boundary, and Nix cannot reproduce it cheaply:

- The orchestration process drops every agent subprocess to its own slot user
  (`omp-1`…`omp-8`, uid `2000+i`, shared gid `omp` 2000, six regular slots and
  two light slots) created by `entrypoint.sh`. That only happens as root on
  Linux, so a host-native run either needs root plus N generated system users
  or loses per-task isolation.
- The PAT lives in the `buer-gh-proxy` container only, on an `internal: true`
  network, behind HMAC-signed requests with a ±30 s skew window. Host-native
  same-uid execution would let the agent read both the PAT and the HMAC key out
  of `/proc/<pid>/environ` and bypass the pre-publish gates.
- The pinned roboomp build supplies the `omp_rpc` client the orchestrator drives
  over `omp --mode rpc`, and its Dockerfile installs the matching `omp` release
  binary into the same image. Pinning both to `v19.8.15` keeps the RPC protocol
  and the client aligned. Rebuilding the image in `dockerTools` would mean
  reimplementing the Python/Node build, the dashboard bundle, `mise` and the
  slot users.

The pinned pair is roboomp `v0.2.0` and oh-my-pi `v19.8.15`. The host `omp`
from `pkgs/omp-release.nix` is a separate build; only the container-internal
pair has to match. The wire format changed between `v18.8.9` and `v18.10.0`
(`sdk/*/omp-rpc/*wire*`), so roboomp and its `omp`/`omp-rpc` pins move as one
unit with the images.

## Layout

| Path | Role |
|---|---|
| `modules/buer/default.nix` | NixOS module: images build unit, compose unit, watchdog unit plus timer, agenix secret (the nginx vhost lives in `modules/nginx.nix`) |
| `modules/buer/docker-compose.yml` | Worker, GitHub proxy and secretless Nix daemon; versioned private store volume and per-service environment allowlists |
| `modules/buer/agent-AGENTS.md` | Global instruction file staged into the agent's `~/.agent/AGENTS.md` |
| `modules/buer/commit-style.md` | Commit and PR title rule staged into the agent's `~/.agent/rules/commit-style.md` |
| `modules/buer/robomp-idle-compaction.patch` | Idle-compaction RPC patch applied to `src/robomp/worker.py` and `config.py` |
| `modules/buer/robomp-commit-gate.patch` | Commit message and PR title gate in `src/robomp/host_tools.py`, plus the prompt wording update |
| `modules/buer/robomp-agent-home.patch` | Skip empty stage directories and merge-copy in `_stage_agent_home` so `/config/agent` files survive the first task |
| `modules/buer/robomp-webhook-token.patch` | Make the proxy's hook list and ensure endpoints use `ROBOMP_WEBHOOK_TOKEN` and report `webhook_admin` to the console |
| `secrets/buer-env.age` | `GITHUB_TOKEN`, `ROBOMP_WEBHOOK_TOKEN`, `ROBOMP_LITELLM_KEY`, `GITHUB_WEBHOOK_SECRET`, `ROBOMP_GH_PROXY_HMAC_KEY` — recipients in `agenix-rules.nix` (server key) |

## Wiring

- **Source pin**: `fetchFromGitHub` on `stencil-hq/roboomp` tag `v0.2.0`,
  hash `sha256-Iv6fwT87+7d1cVcXWYkPFMLOs3v0TSoyKAQQrzq5HcY=`. `buer-images.service`
  builds the `base` target with `OMP_VERSION=19.8.15`,
  `OMP_RPC_SPEC=omp-rpc @ git+https://github.com/can1357/oh-my-pi@v19.8.15#subdirectory=sdk/python/omp-rpc`
  and `MISE_VERSION=2026.12.13`. The `base` target is enough: compilers and
  language runtimes come from the Nix toolchain layer, and the prebuilt `omp`
  release binary is installed by the upstream Dockerfile.
- **Images**: `buer-images.service` builds upstream
  `roboomp:v0.2.0-src-<source-revision>`, then worker
  `roboomp:v0.2.0-nix-<revision>` and daemon
  `roboomp-nix:v0.2.0-<revision>`. The proxy uses the source-versioned image;
  only the worker receives the Nix client/toolchain layer. `<revision>` is the
  first 12 hex digits of the generated context and patched source paths' hash.
  The marker `/drive/state/buer/image-rev` includes the patched source, the
  generated context, every image tag and `ompVersion`. First build downloads
  the pinned `omp` and `mise` binaries, builds the console bundle, installs the
  pinned `omp-rpc` client and realizes the toolchain closure;
  `TimeoutStartSec=infinity`.
- **State**: `/drive/state/buer` on the ZFS `data/state` dataset is bind-mounted at
  `/data` — clone pool, per-issue worktrees, cargo toolchain/target caches,
  `robomp.sqlite`, JSON logs. Cargo caches matter here: murmur is a Rust repo, so
  every fix task builds it. The directory is created by `buer-images.service`
  (`install -d`), **not** by a `systemd.tmpfiles.rules` entry: tmpfiles refuses
  the path with `Detected unsafe path transition /drive (owned by labile) →
  /drive/state (owned by root)` and would silently create nothing, so a `d
  /drive/state/buer …` rule is dead weight here. The v0.2.0 SQLite migration
  adds the new columns and tables in place; on the first start the unit removes
  the old partial `_pool` clone and `/data/cache` once (marker
  `.roboomp-0.2.0-migrated`), as the upstream upgrade notes require, and the
  new code replaces old linked checkouts on their next task while keeping
  `.omp-session`.
- **Model**: a LiteLLM virtual key (alias `buer-agent`) with no `models`
  restriction, so discovery sees every proxy group; it is injected as
  `ROBOMP_LITELLM_KEY`. `robomp.toml` pins
  `llm-labile/deepseek-v4.1-flash` in `[agent].model` for every task kind;
  `ROBOMP_RELEASE_MODEL` stays unset. `[agent].thinking = "off"` makes the
  worker omit `--thinking`, and `config.yml` sets `defaultThinkingLevel: auto`
  (matching the host omp config) with
  `providers.autoThinkingMaxEffort = "high"`, so omp chooses the level itself
  but caps it at `high`; roboomp's `ThinkingLevel` schema accepts `off |
  minimal | low | medium | high | xhigh | max` but not `auto`. `[gateway]`
  declares `type = "openai-compat"`, `url = "http://litellm:4000/v1"`,
  `token_env = "ROBOMP_LITELLM_KEY"`, `provider = "llm-labile"` and
  `discovery = "litellm"`; `robomp provision` renders
  `/srv/agent-home/.omp/agent/models.yml` from it, and the gateway token is
  forwarded to the agent subprocess by env name. The URL is the external
  docker network `litellm` that `modules/litellm` creates, not
  `https://llm.labile.cc`, because a container reaching the server's own public
  address depends on router hairpin NAT.
- **Config**: `robomp.toml` is generated in the module and placed in a read-only
  `/config` bundle with the agent home files:
  `/config/agent/.agent/AGENTS.md`, `/config/agent/.agent/rules/*`,
  `/config/agent/.omp/agent/rules/*`, `/config/agent/.omp/agent/extensions/*`,
  `/config/agent/.omp/agent/config.yml` and the humanizer skill. The gates and
  rules under `.omp/agent` are the same files as the host omp configuration in
  `modules/omp/{extensions,rules}`. `robomp.toml` sets
  `[agent].omp_command = "/config/buer-omp"`; the wrapper appends explicit
  `-e /srv/agent-home/.omp/agent/extensions/<gate>.ts` arguments and execs
  `/usr/local/bin/omp`, keeping the worker's `--no-extensions` so a worktree's
  `.omp/extensions` never runs; the wrapper omits `-e` for `--no-tools` (used by
  `retro.py`) and for `--help`/`--version`. Both the orchestrator and
  `buer-gh-proxy` mount
  the bundle at `/config`. At boot `entrypoint.sh` runs `robomp provision`,
  which rebuilds the root-owned `/srv/agent-home` from the image stage and
  `/config/agent`; compose only passes secrets, container paths, concurrency
  and the idle-compaction knobs.
- **Compaction**: `config.yml` is generated from
  `modules/omp/settings/compaction.nix`, shared with the host omp config, and
  staged at `/config/agent/.omp/agent/config.yml`, so buer uses the same
  `extendedContext = true`, `compaction.thresholdPercent = 70` (700k of the 1M
  window), `methodOrder = ["snapcompact", "remote", "soft"]`,
  `idleMethodOrder = ["spotlight"]` and `keepRecentTokens = 40000`.
  `eval.js = false` is set alongside the
  compaction settings, matching the host omp config: `file-edit-gate.ts` gates
  `eval` language `py` but leaves JS eval to the runtime, so disabling JS eval
  closes that bypass of the edit and comment gates. Snapcompact needs one
  installed outline font
  covering the transcript; the worker image had none, so snapcompact failed its
  font preflight and every pass fell through to `handoff` (session
  `01a27d50-68ae-76b1-ab8e-9ecafafc6fe3` compacted at 692 494 and 690 956
  tokens before the fix). `toolchainContext` copies `DejaVuSans.ttf` into
  `/usr/share/fonts/truetype/dejavu/`. RPC mode never calls
  `enableIdleMaintenance` (only the interactive TUI does), so the copied
  `compaction.idle*` settings do nothing in buer by themselves; the
  `robomp-idle-compaction.patch` worker patch sends RPC `compact` before the
  resumed prompt when the session JSONL has been idle for
  `ROBOMP_IDLE_COMPACT_TIMEOUT_SECONDS` (180) and `context_usage.tokens` reached
  `ROBOMP_IDLE_COMPACT_THRESHOLD_TOKENS` (100000). That runs on a cold cache,
  so rewriting history does not bust a warm prefix.
- **Ingress** (vhost lives in `modules/nginx.nix`, helper `buer`):
  `buer.labile.cc` exposes `/webhook/github` → `127.0.0.1:6543` to GitHub, and
  everything else to `ip_whitelist.conf` sources only, with non-whitelisted
  requests answered 404 through the `@buer404` remap. The console is served at
  root because the SolidJS router uses history mode with absolute paths:
  `/`, `/queue`, `/runs/:id`, `/logs`, `/repos/:owner/:name`, `/setup`,
  `/assets/` and `/api/` all proxy to roboomp. Old `/ui` and `/ui/` links
  redirect 302 to `/`. Wildcard DNS for `*.labile.cc` already points at this
  host, so no record is needed. The bind port is written both here
  (`BUER_BIND_PORT`) and in the vhost, the same duplication `llm.labile.cc`
  carries.
- **Dashboard control surface**: `buer-replay-token` writes
  `/run/buer/replay-token.env` (`openssl rand -hex 32`, tmpfs, mode 0600) before
  `buer` starts; the value becomes `ROBOMP_REPLAY_TOKEN`, which locks the
  console and the inspection API (`/api/*`, `/events`, `/issues`, `/releases`,
  `/notes`, `POST /replay`). A browser exchanges the token for an HttpOnly
  session cookie through `POST /api/session`; scripts send
  `X-Robomp-Replay-Token`. The token is not inlined in the page, so a tab asks
  for it once; it rotates on boot. `buer` requires the token unit and lists the
  file last in `EnvironmentFile`, so a missing file fails loudly. A blank token
  disables the lock and leaves the console open behind the nginx whitelist.
- **Secrets reach the containers only through the compose allowlists**:
  `GITHUB_TOKEN` and `ROBOMP_WEBHOOK_TOKEN` appear in `buer-gh-proxy`'s block
  alone; the orchestrator never sees them. `ROBOMP_GH_PROXY_HMAC_KEY` and
  `GITHUB_WEBHOOK_SECRET` are in both, as upstream requires.
  `ROBOMP_LITELLM_KEY` and the per-boot `ROBOMP_REPLAY_TOKEN` reach the
  orchestrator only; `/config` contains no secrets.
- **Label sync**: `buer-labels.timer` runs `labels_sync.py` every 15 minutes and
  `buer.service` `ExecStartPost` runs it after each start, so a newly added
  repository gets its taxonomy labels on deploy. The script dry-runs
  `/api/setup/repos/<repo>/labels` and calls the write pass only when a label
  with action `create` is missing; recolor-only drift is left for the manual
  console action.
- **Webhook management**: `ROBOMP_WEBHOOK_TOKEN` is a fine-grained PAT owned by
  `labi-le` (All repositories, `Webhooks: Read and write`, no expiration),
  because GitHub refuses to raise `int8-ptr` to repository admin (`422`,
  verified 2026-10-12) and the hooks API needs admin. A fine-grained token
  cannot be shared by `int8-ptr` because it only covers repositories its owner
  owns; All repositories also covers repositories created later, so adding a
  repo needs only `mySystem.automation.projects` in
  `modules/automation/builder.nix`. The local
  `robomp-webhook-token.patch` makes `/gh/v1/hooks`, `/gh/v1/ensure_webhook`,
  and `/gh/v1/repo_access`'s new `webhook_admin` field use
  `app.state.hooks` (constructed with `GITHUB_WEBHOOK_SECRET` so it can sign
  hooks); delivery listing and redelivery already used it. The proxy still
  gates hook operations by `ROBOMP_REPO_ALLOWLIST` and only writes
  `<ROBOMP_PUBLIC_URL>/webhook/github`. `buer-watchdog` uses
  `ROBOMP_WEBHOOK_TOKEN` for hook and delivery listings, while the comment
  activity scan keeps `GITHUB_TOKEN` because a webhooks-only token cannot read
  issues or pull requests. `ensure_webhook` subscribes to upstream
  `WEBHOOK_EVENTS`, which includes `workflow_run`; the console reports
  `missing events: workflow_run` until its `Ensure webhook` action repairs the
  hook, and the release sentinel stays off so the extra events are ignored.
- **External reviewer**: `[bot].reviewer_bots = ["chatgpt-codex-connector", "gemini-code-assist"]`.
  The router matches the login after stripping `[bot]` (`_reviewer_bot_login`), so
  each value is a bare app slug; `[rate_limit].unlimited` carries the same
  slugs with the `[bot]` suffix restored. An inline review comment from a listed bot on
  a **bot-authored** PR arrives as `pull_request_review_comment.created`, is
  queued as `handle_review` with `directive=True`, and the bot amends the
  branch in response — no `@`-mention needed. Review *bodies* without inline
  comments (`pull_request_review`) have no route and are ignored. The mention
  that starts a review must come from an identity with a Codex account connected
  to GitHub: the bot's own `@codex review` is answered with "To use Codex here,
  create a Codex account and connect to github" and runs nothing (verified
  2026-10-12 on PR #163, reply three seconds after the ping; the rule that made
  the bot ping from `agent-AGENTS.md` was removed for that reason). Codex's
  review is also triggered without any mention by its own setting —
  `https://app.chatgpt.com/settings/code-review`, per-repository **Automatic
  review** under *Review code* plus the **Personal preferences** toggle and its
  **Review trigger** — and only there can it be made automatic; check that the
  trigger covers pull requests authored by others. The router's per-submitter
  cap also has to be lifted for it: `[rate_limit].unlimited` carries the login
  **with** the suffix (`chatgpt-codex-connector[bot]`), because
  `rate_limit_unlimited` only strips a leading `@` — unlike the reviewer-bot and
  maintainer allowlists, which do strip `[bot]`. Without that entry a Codex
  review with four or more inline comments is answered `202 skipped` for every
  comment past the third in the hour (`login=chatgpt-codex-connector[bot]
  association=NONE used=3 cap=3`, 34 such drops in six hours before the entry
  existed), so the finding never becomes a task at all. `[rate_limit].default`
  is 10 rather than upstream's 3 for the same reason: the cap is per commenter
  across every repository, so a busy hour on one pull request quietly costs
  findings on the rest.
- **A failed hook delivery is silent and permanent**: GitHub does not retry,
  and a lost event leaves no trace past the delivery record — the request
  reaches neither container. Verified 2026-10-12: the first inline Codex review
  on PR #163 died at the edge with `500` and `use of closed network connection`,
  the proxy log had no line for it, `events` had no row, and the bot therefore
  never saw the finding. Detect with
  `gh api repos/<owner>/<repo>/hooks/<hook>/deliveries` — anything but `202` is
  a loss. Recover by re-POSTing a rebuilt event: take the comment body and id
  from `GET /repos/<owner>/<repo>/pulls/<n>/comments`, wrap it in the
  `pull_request_review_comment` shape the router reads
  (`comment.user.login`, `comment.body`, `pull_request.number`,
  `pull_request.user.login`, `repository.full_name`), HMAC-SHA256 the body with
  the proxy's `GITHUB_WEBHOOK_SECRET`, and send `X-GitHub-Event`,
  `X-GitHub-Delivery` (a fresh UUID, or the original GUID when it never
  arrived) and `X-Hub-Signature-256: sha256=<hmac>` to
  `https://buer.labile.cc/webhook/github`. The plain
  `/deliveries/<id>/attempts` redelivery works through
  `ROBOMP_WEBHOOK_TOKEN` (`Webhooks: Read and write`); without it the bot gets
  `404` because `int8-ptr` cannot be repository admin.
- **Delivery watchdog**: `buer-watchdog.service` (oneshot, three-minute timer)
  runs `modules/buer/watchdog.py` over two sources. The one that needs no
  privileges does the real work: it lists the repository's recent comments
  through the API and compares each of them with the robot's own `events` table
  (`payload_json LIKE '%issuecomment-<id>%'`), so a comment with **no row** is a
  delivery that never arrived and a row skipped with `rate limit` is a directive
  the router threw away — both are rebuilt from the API object, signed with
  `GITHUB_WEBHOOK_SECRET` and posted to `http://127.0.0.1:6543/webhook/github`,
  loopback so a replay never rides the path that lost the original. The
  deliveries list used to need a repository admin token: the bot cannot get
  one because GitHub refuses to raise a bot account to repository admin
  (`422 Cannot assign int8-ptr permission of admin`, verified 2026-10-12).
  With `ROBOMP_WEBHOOK_TOKEN` set, the watchdog reads hooks and deliveries
  through it and keeps the bot token for the activity scan; a fine-grained
  `Webhooks: Read and write` token cannot read issues or pull request comments.
  State lives in `/var/lib/buer-watch/state.json` — one key per delivery and
  one per comment, with a 30-minute `retry_after` after a rate-limit drop — the
  per-run budget is five replays, and the unit runs with `--lookback 3900 --retry-after 900`: a
  replay the router drops for rate limiting is retried every 15 minutes for up to
  65 minutes, because the router's window is an hour wide and an entry older than
  the lookback is never a candidate again. The two numbers only work together,
  and with the shipped 900 s lookback the retry stamp could never be reached. The
  lookback is capped by the API: `GET /hooks/<id>/deliveries` answers one page of
  the newest 100 deliveries, so at the repo's busiest hour a 65-minute-old entry
  can already have fallen off the page. The activity scan reads the same window,
  which is why it is the source that matters. The first-ever run trims itself to
  300 s so an install does not resurrect history. Every GitHub read goes through
  `request_json`, which turns protocol failures such as `IncompleteRead` or a
  truncated JSON body into `OSError`; the per-repo handlers log one `error:` line
  and the run still exits 0, so a GitHub hiccup cannot leave the unit failed and
  fire the "unit failed" alert until the next tick clears it.
  `buer-images`, `buer` and the watchdog declare `RequiresMountsFor` under
  `[Unit]`, where systemd applies the `/drive/state` dependency.
  `buer.service` also hashes `composeEnv` into
  `restartTriggers`: an `EnvironmentFile` that is a store path changes its *path*
  without changing the unit text, so an env edit alone would leave the running
  container on the old values.
- **Local source edits over the pinned tag**: `robompSource` copies the pinned
  tree, applies one substitution and four patches. (1) `[agent].max_event_history`
  is set to 500 000 in `robomp.toml`, using the field upstream added after
  v19.4.3: `omp_rpc` retains every notification of the current turn and aborts
  the task with "Event history limit was exceeded" once the window rolls past
  the caller's `start_index`; the observed rate is ≈135 events/s, so the
  upstream 50 000 was already exhausted six minutes into a turn, while a
  40-minute turn can reach roughly 330 000. The window holds parsed notification
  dicts, so the ceiling costs on the order of a few hundred megabytes per
  running task. (2) `robomp-idle-compaction.patch` adds the idle-compaction RPC
  settings and resume hook described above to `src/robomp/config.py` and
  `src/robomp/worker.py`, and marks light slots with `ROBOMP_LIGHT_SLOT=1` so
  the image's `cargo-slot` wrapper refuses native builds with the
  `request_build_slot` message instead of a relay permission error. (3)
  `robomp-commit-gate.patch` adds the commit and PR title gate described below
  to `src/robomp/host_tools.py` and updates the commit instructions in
  `src/robomp/prompts/system_append.md`. (4) `robomp-agent-home.patch` makes
  `_stage_agent_home` skip the empty `/srv/agent-home-stage/.omp/agent`
  directory the image creates and merge-copy non-empty stage files instead of
  deleting the provisioned `.omp/agent` (models.yml, config.yml, humanizer) on
  the first task. (5)
  `time.localtime` in place of `time.gmtime` in the pretty console formatter of
  `src/robomp/logging_config.py` makes its prefix follow `TZ`; the JSON file
  handler keeps `time.gmtime`, so the JSONL stays UTC with a `Z` suffix, which
  is what the DB and the dashboard expect.
- **Commit gate and rules**: `modules/buer/commit-style.md` is staged as a user
  rule at `~/.agent/rules/commit-style.md`; the host rules `commit-style.md`,
  `code-comments.md` and `project-naming.md` from `modules/omp/rules` are
  staged under `~/.omp/agent/rules` as well, and `agent-AGENTS.md` repeats the
  commit contract in always-loaded context. `gh_push_branch` and `gh_open_pr`
  enforce the commit subject before publishing: every commit in
  `origin/<base>..HEAD` must be a single line
  `COMPONENT: imperative description`, at most 70 characters, with at least
  one word and at most three words before the colon, no trailing period, no
  body, no trailers, no `fix(scope):` conventional prefix and no generated
  trailer; merge commits are refused and the error tells the agent to rebase
  onto `origin/<base>`. The PR title passed to `gh_open_pr` must satisfy the
  same subject rule. `Fixes #N` stays in the PR body, where GitHub reads it,
  and the prompt's old `fix(scope):` plus `Fixes #N` body wording is replaced.
  The explicit omp extensions add the host-level tool gates on top: commit
  commands and PR titles through `bash`/`eval` are checked by `commit-gate.ts`,
  comment markers and commented-out code are refused by `comment-gate.ts`,
  in-place `sed`/inline Python edits and bash `grep` are refused by
  `file-edit-gate.ts`, and pushes to a protected or mismatched upstream branch
  are refused by `git-upstream-gate.ts`.
- **Time**: the worker and proxy containers set `TZ=:/etc/localtime-host` and
  bind-mount the host `/etc/localtime` at that path, so the zone is whatever
  `time.timeZone` in `modules/locale.nix` renders there (`Europe/Moscow`) —
  `date`, file mtimes and the offset on bot commits match the host instead of
  the image's built-in `Etc/UTC`. The destination is deliberately not
  `/etc/localtime`: the robomp images ship that path as a symlink to
  `/usr/share/zoneinfo/Etc/UTC`, a bind mount follows the destination symlink,
  and the host file would replace the container's `Etc/UTC` zone, so anything
  resolving that name — the postgres image does, for its `timezone` GUC — would
  silently read Moscow. The path form rather than the zone name keeps working
  in images without tzdata, and Go reads it too (`TZ=:<abs path>` is honoured
  by the `initLocal` branch for absolute paths).

## Build offload to pc

The server does not compile Rust. Every cargo invocation from the host or from
the worker is funnelled through `cargo-slot`, which runs it on `pc`:

- `pkgs/cargo-slot.nix` builds `pkgs/cargo-slot.sh` as `cargo-slot`. Slots are
  lock files in `/drive/tmp/cargo-slots` (`r1`…`r5`, shared with `pc` because
  the `/drive` export is mounted on both hosts), so at most five remote builds
  run at once and a sixth waits for a slot instead of oversubscribing `pc`.
  The command runs there under `nix develop <root>#default`
  when the checkout has a `flake.nix`, under `nix-shell <root>` when it only has
  `shell.nix`, else directly, wrapped in `systemd-run --user --scope` with
  `MemoryMax=11G`.
- `CARGO_TARGET_DIR` is mapped to `/home/labile/.cache/cargo-pc/<mangled name>`
  on `pc`, guarded by a shared `flock` on `<target>.lock` and evicted by
  `--evict-remote` when `pc` drops below 60 G free. A tree that `pc` cannot see
  at the same path (for example `/home/labile/projects/maksut`) is mirrored
  with `rsync` into `/home/labile/.cache/cargo-pc/src/<hash>` first, so no
  project has to move for remote compilation.
- Local compilation is refused: without `CARGO_SLOT_REMOTE` or with
  `pc` unreachable, `cargo-slot` exits 255 instead of falling back to the
  server. `CARGO_SLOT_ALLOW_LOCAL=1` is the explicit escape hatch.
- `tools/omp_worker.py`-style sandboxes reach the same path through
  `cargo-slot-relay` (`pkgs/cargo-slot-relay.py`): a root systemd service owns
  `/run/cargo-slot/socket` (mode 0666) and mounts it into the worker at
  `/run/cargo-slot`. The relay checks peer uid (root, labile or the six regular
  container slot users `omp-1`…`omp-6`, uid 2001–2006), reads only workspaces under
  `/drive/state/buer/workspaces` (the container sees it as
  `/data/workspaces`), requires a slot user to own the workspace directory it
  requests (root and labile may access any workspace), stages them for
  `labile`, strips the request environment to a fixed `HOME=/home/labile` and
  `CARGO_SLOT_DIR=/drive/tmp/cargo-slots`, and drops to `labile` through an
  absolute `setpriv` before running `cargo-slot`. The container never holds an
  SSH key and cannot run arbitrary commands on `pc`.
- Server-side caches are gone (`/drive/tmp/cargo-cache`, `/drive/tmp/sccache`,
  `/drive/tmp/*target*`); the only remaining state is the slot lock directory
  and the `pc` cache under `/home/labile/.cache/cargo-pc`.

## sub-preprocessor toolchain and isolation

The firekeeper allowlist is derived from `mySystem.automation.projects` in
`modules/automation/builder.nix` (currently
`labi-le/maksut,labi-le/murmur,labi-le/sub-preprocessor,labi-le/belphegor,labi-le/nixos,labi-le/ytsteer,labi-le/andromalius`)
and also feeds the delivery watchdog. Onboarding does not enable automerge.
Keep a new repository's GitHub webhook inactive until image build, slot-user
verification and deployment complete; activate and replay/trigger only afterward.

The generated Dockerfile/context in `modules/buer/default.nix` installs Nix
and a realized `mkShell` closure containing `go`, `gcc`, `gopls`, `gnumake`,
`golangci-lint` and `goreleaser`. Its nixpkgs pin is
`9ae611a455b90cf061d8f332b977e387bda8e1ca`, NAR hash
`sha256-md8WlXOlfnIeHeOScMTTHFyf2d6iaTwPl2apR5EQ3P4=`, matching the target
repository's `flake.lock` at onboarding. `NIX_PATH` points at that immutable
source; no mutable channel or host toolchain supplies `<nixpkgs>`. Updating the
target lock requires an explicit matching pin update here.

`buer-nix` is a scratch-based image containing the closure, Nix configuration
and dedicated passwd/group entries, not the orchestrator payload. It owns the
Docker-managed `buer-nix-<revision>` volume mounted at `/nix`. The worker mounts
the same volume **read-only**, connects through its Unix daemon socket, and
waits for `nix store info --store daemon` health. No host `/nix`, Nix daemon,
Docker socket, credentials, workspace or agent-home mount reaches the daemon.
The proxy does not mount the store. Versioned volumes prevent an older store
from hiding a newer image's toolchain; old volumes are deliberately retained
for rollback and require operator cleanup once rollback is no longer needed.

The daemon trusts only root and permits root plus slot users `omp-1`…`omp-8`
(UID/GID 2001–2008: six regular slots and two light slots). Builds run as
`nixbld1`…`nixbld6` (UID 30001–30006, GID 30000), one build user per regular
slot, so six concurrent tasks that each start a Nix build do not queue behind
each other. `sandbox=false` avoids requiring privileged containers or namespace
capabilities: the **secretless daemon container is the build boundary**, not a
Nix per-build sandbox. Build processes can reach the network and other files
in that container. Signed cache.nixos.org substitution remains enabled; slots
are not trusted to change daemon policy. Nix builds are limited to one job and
two cores per invocation; project `go test` processes remain subject to the
worker's existing resource policy.

Upstream `worker._build_extra_env` masks the secret env keys; it does not
remove `PATH`, `NIX_PATH` or `NIX_REMOTE`. The runtime overlay supplies private
`TMPDIR` and XDG directories. Upstream slot execution uses UID/GID `2000+i`
and supplementary GID 2000. The image's `nix-shell` wrapper sets `GOPATH` and
`GOCACHE` under those workspace-private XDG directories, avoiding writes to
the root-owned `/srv/agent-home`. It delegates to the pinned real `nix-shell`;
the repository's own `shell.nix`, shell hook and review instructions stay intact.

Run verification in the assigned slot/worktree through `nix-shell` (Go) or
`cargo-slot` (Rust, which never compiles on the server):

```sh
nix-shell --run 'go build ./...'
nix-shell --run 'make test'
nix-shell --run 'make race'
nix-shell --run 'make fmt'
nix-shell --run 'make lint'
nix-shell --run 'make bench'
```

For Rust repositories (`labi-le/maksut`) the same rule applies with
`cargo-slot`, which forwards to `pc` through the relay:

```sh
cargo-slot cargo check --all-targets
cargo-slot cargo test
cargo-slot cargo clippy --all-targets
cargo-slot cargo fmt -- --check
```

The target shell sets `CGO_ENABLED=0`; `make race` explicitly overrides it to
`1` and uses the included C compiler. Never run bare `make`: its default is
the live service. Preserve the target's numbered agreement and separate
performance/architecture review requirements; installing a toolchain does
not replace those gates. No target source or production config is mounted
from the host by this integration.

## What it reacts to

Every agent run starts from a webhook delivery that `github_events.py` routes;
there is no polling and no generic "run a prompt on event X" switch, so a new
event type means a route upstream plus a webhook subscription here.

| Trigger | Task | Gates |
|---|---|---|
| `issues.opened` / `reopened` | `triage_issue`: classify → repro → fix → PR | repo in `[github].repo_allowlist`; `[rate_limit]` (OWNER/MEMBER/COLLABORATOR bypass) |
| `issue_comment.created` | resume that issue's session and answer; a maintainer **mention** or a configured reviewer bot turns it into an authoritative directive | `[bot].maintainers`, `[bot].reviewer_bots` |
| `pull_request.opened` / `reopened` / `ready_for_review`, author ≠ bot | `review_pr`: `COMMENT` review with inline comments | `[pr_review].enabled` |
| `pull_request_review_comment.created` on a bot PR | amend that branch and push; a listed reviewer bot's comment is authoritative without a mention | PR authored by the bot; `[bot].reviewer_bots` |
| `pull_request.closed` with `merged` | `cleanup_workspace`: drop worktree, local branch and caches | — |
| `workflow_run.completed` on the default branch or a `v…` tag whose commit starts with `[release].commit_prefix` | `handle_release_ci`: repair a release whose CI failed, up to `[release].max_rounds` rounds, `release_*` host tools | `[release].enabled` (**off** here) and a `Workflow runs` hook subscription |
| question-type issue with no reply | close it | `[question_autoclose]` |
| `POST /api/triage` / `POST /replay` | `triage` / `retry` an issue or a stored event | `ROBOMP_REPLAY_TOKEN`, i.e. the dashboard |

## GitHub-side prerequisites

1. `int8-ptr` (bot) must be a collaborator with **Write** on every repository in
   `[github].repo_allowlist`; it is not a member of `labi-le`'s private repos and
   gets `404` until invited and the invitation is accepted.
2. The bot needs a **classic** PAT: a fine-grained token owned by a personal
   account can only be scoped to repositories that account *owns* — its
   "Repository access" picker offers only *Public repositories* and *All
   repositories (… you own)*, so `labi-le/murmur` cannot be selected at all and
   every API call returns `404 Not Found` even though the account is a write
   collaborator. Create the token at
   `https://github.com/settings/tokens/new` with scopes **`repo`** (and
   **`workflow`** if the bot may touch `.github/workflows`).
3. Repository webhook: payload URL `https://buer.labile.cc/webhook/github`,
   content type `application/json`, secret = `GITHUB_WEBHOOK_SECRET` from the
   agenix secret, events **Issues, Issue comments, Pull requests, Pull request
   reviews, Pull request review comments, Workflow runs**. GitHub's `ping` must
   return `202`. With `ROBOMP_WEBHOOK_TOKEN` set, the console's Repositories
   page lists the hook and its `Ensure webhook` action creates or repairs it;
   without that token a repo admin has to create it by hand.
4. `[bot].maintainers = ["labi-le"]` is what lets your `@int8-ptr <text>`
   comments act as authoritative directives and keeps follow-up comments
   resuming the same session.
5. Repository setting **Automatically delete head branches** is on for
   `labi-le/murmur` (enabled 2026-10-12) — otherwise every merged
   `farm/<hex>/<slug>` branch outlives its PR. The two deletions are
   independent and harmless together: robomp queues `cleanup_workspace` on
   `pull_request.closed` with `merged: true` and removes the worktree plus the
   local branch, while a later reopen gets a fresh branch, so the remote one
   disappearing changes nothing for the next run.

## Operations

```sh
# state of the stack
systemctl status buer-images buer
journalctl -fu buer
curl -fsS http://127.0.0.1:6543/healthz

# dashboard, whitelisted sources only (LAN or the current MY_IP):
#   https://buer.labile.cc/               from any allowed client (/ui 302s here)
#   ssh -L 6543:127.0.0.1:6543 server     then http://127.0.0.1:6543/
#   The console asks for the per-boot token from /run/buer/replay-token.env
#   once per browser; scripts send X-Robomp-Replay-Token.

# one-shot prompt against the gateway, exactly as the tasks do it
docker exec -e HOME=/srv/agent-home buer omp -p --model llm-labile/deepseek-v4.1-flash "say ok"

# rebuild images by hand (same commands the unit runs)
systemctl start buer-images

# re-enqueue a stored event / synthesize an issue event inside the container
docker compose --project-directory /nix/store/<flake-source> exec buer \
  robomp triage labi-le/murmur#<n>

# validate the generated config and diagnose the deployment
docker exec buer robomp config check
docker exec buer robomp doctor --online

# inspect durable state
sqlite3 /drive/state/buer/robomp.sqlite 'select state,count(*) from events group by state'
sqlite3 /drive/state/buer/robomp.sqlite 'select * from issues order by updated_at desc limit 5'
```

- Run container-side commands **without a login shell**: `docker exec buer omp …`
  is right; a login shell resets `PATH` through Debian's `/etc/profile`.
- Changing the model, allowlist, bot login or author identity means editing the
  `robompConfig` table in `modules/buer/default.nix` and switching.
- Rotating the PAT or the LiteLLM key means re-encrypting `secrets/buer-env.age`
  (recipients already declared) and switching: the unit carries
  `restartTriggers` on that file's hash, so the containers are recreated with
  the new values. A bare `systemctl restart buer` is not available over ssh —
  polkit demands interactive authentication — and `docker restart` would be
  wrong here anyway, since a container keeps the environment it was created
  with.
- Bumping roboomp or the container `omp` means changing `roboompTag`,
  `ompVersion`, the source hash and the pinned `OMP_RPC_SPEC` URL together;
  the marker changes and the next switch rebuilds the affected images.

## Known gaps

- No repo-specific pre-publish gates are configured in `robomp.toml`, so the
  only enforced checks before publishing are the commit gate, identity gate,
  clean-tree gate and the agent's own runs. PR bodies come from the upstream
  template, but the evidence behind them is the agent's own Rust/Go runs.
  Verify with each repo's explicit Makefile targets and required review passes
  rather than trusting the PR body. In sub-preprocessor, run those targets
  through `nix-shell`.
- Reviews are submitted as `COMMENT` only (upstream never approves or requests
  changes) and a pull request authored by the bot is never reviewed by the bot —
  that path is dropped in `github_events.route` as `bot-authored PR`.
- The release sentinel is disabled; enabling it requires the *Workflow runs*
  webhook event, `Actions: Read` on the PAT, and the fact that it may push to the
  default branch and move an existing release tag.
- `ROBOMP_MAX_CONCURRENCY=6` and `ROBOMP_LIGHT_CONCURRENCY=2` on this host:
  triage and PR reviews can use two extra light slots that do not block
  regular work but refuse native builds until they move to a regular slot.
  Each task may build through the private Nix daemon, which allows one job and
  two cores per invocation; Rust compilation still funnels through the five
  `pc` cargo slots, so a sixth concurrent cargo task waits for a slot instead
  of oversubscribing `pc`.
