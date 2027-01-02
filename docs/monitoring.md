# Monitoring stack (server)

Prometheus (`127.0.0.1:3020`), Loki and Grafana Alloy all live in
`modules/grafana.nix`; the exporters and scrape jobs Prometheus polls are
declared there too. Grafana-managed alert rules are split one file per
concern under `modules/monitoring/`, all imported by
`modules/monitoring/default.nix`: `contact-points.nix` (shared Telegram
receivers), `storage.nix` (ZFS/SMART, see `docs/zfs-pool.md`),
`tidal-syncer.nix`, `frp.nix`, `container-state.nix` (the Docker
container-state textfile exporter service+timer) and `failures.nix` (this
page).

## OpenWrt and murmur

`modules/monitoring/openwrt-murmur.nix` adds a server-side SSH collector and the
`OpenWrt / murmur` dashboard at `/d/openwrt-murmur`. The collector runs every
60 seconds as `labile`, using that user's existing SSH identity and verified
host key for `root@router`. It does not install a daemon or store history on
the router. Prometheus retains the samples through the existing server node
exporter and datasource `prometheus`.

The collector reads process and system counters from `/proc`, then requests
aggregate connection, proxy-provider and rule-provider state through the
router's loopback controller. The controller credentials remain in
`/etc/murmur/controller.curl` on the router. Destination addresses, proxy names,
subscription URLs and raw errors are not exported. Provider/probe aggregation
uses two fixed probes, Cloudflare and Claude; untested or stale results are
unknown rather than healthy.

The service publishes atomically to
`/var/lib/prometheus-openwrt/router-murmur.prom`. Node exporter reads this
directory in addition to its existing textfile directory. A failed SSH or
invalid system snapshot replaces old data with failure/freshness metrics;
failed API requests omit only the affected API data. Check both
`openwrt_collector_success` and the age of
`openwrt_collector_last_success_timestamp_seconds`, because a stopped timer
cannot update its own health gauge.

The collector uses `ssh -F /dev/null` to avoid interactive SSH configuration
hooks, including the GPG startup-TTY hook. It still verifies the router against
the user's known-hosts file and uses the default key files with agent access
disabled. Targets must resolve without SSH config aliases or proxy commands.
On 2026-10-19 an exhausted local GPG agent blocked that hook before SSH opened
a connection, causing collection timeouts while murmur remained running.

Operational checks:

```sh
systemctl status openwrt-murmur-collector.timer
journalctl -u openwrt-murmur-collector.service --since today
curl -s http://127.0.0.1:3021/metrics
curl -sG http://127.0.0.1:3020/api/v1/query --data-urlencode 'query=openwrt_collector_success'
python3 modules/monitoring/openwrt-murmur-collector-test.py
```

Process RSS is split into anonymous, file-backed and shared pages; none is
labelled heap. Virtual size is not physical RAM consumption. System page cache
overlaps mapped executable pages, so adding those panels together double-counts
memory. CPU rates use clock ticks read from the router's auxiliary vector;
100 percent on the process panel means one busy core. Missing kernel features
such as PSI or `smaps` do not become zero-valued metrics.

This dashboard starts a history when deployed; it cannot reconstruct the night
before deployment. It does not measure live allocator bytes, buffer-pool
occupancy, cache hit rates or all failed connection attempts. Those need
in-process instrumentation or a dedicated profiling run. Existing controller
`/memory` streams report RSS, send a zero first frame and do not provide a heap
profile. The read-only collector does not trigger node health checks or HTTP
canaries, so its own traffic does not masquerade as user load.


## Telegram message format

All three contact points share one message template (`contact-points.nix`).
A notification is a status line — `FIRING` or `RESOLVED` plus the rule
title, which is the `alertname` label Grafana derives from the rule title and
which `group_by = [ "alertname" ]` guarantees is the same for every alert in
one message — then one line per alert from its `summary` annotation, then,
while firing, that alert's `command` annotation inside a Telegram `<pre>`
block. `<pre>` is the point of the whole layout: Telegram turns a formatted
block into a copyable element, so the first recovery command is a tap away
instead of a command to hand-pick out of a prose sentence. The rules
therefore carry two annotations: `summary` (short, instance-level, no
commands — it is also what the Grafana UI shows next to the rule title) and
`command` (one shell command per line, made target-specific with
`{{ $labels.* }}`). Resolved messages drop the command block and the frp
rule's matched log line, because recovery does not need a runbook. The
`evaluation error:` block survives in both states: with `execErrState =
"Error"` Grafana builds a `DatasourceError` instance that carries the rule's
annotations but none of the query labels, so without it such a page would be
a summary with an empty body and no hint that the cause was an evaluation
failure.

## Temporary filesystem capacity

The `storage-tmp-filling` rule in `storage.nix` warns through
`telegram-admin` when `/tmp` is at least 90% full for five minutes.
It evaluates once per minute using
`1 - node_filesystem_avail_bytes{mountpoint="/tmp"} / node_filesystem_size_bytes{mountpoint="/tmp"}`.
Missing data alerts; evaluation errors keep the last state. Notifications
repeat every six hours, matching the root-filesystem rule.

This covers the binary-cache incident where nginx could not buffer NAR
responses under `/tmp/nginx_proxy` because temporary build directories had
filled the server's tmpfs. The alert does not delete temporary files.

## Prometheus TSDB on the 4 TB disk

The `data` pool is deliberately small, so the one-year Prometheus TSDB lives on
the 4 TB ext4 disk that also holds torrents. The disk is mounted at `/hdd4tb`
(`modules/drive.nix`), the TSDB at `/hdd4tb/prometheus`.

Prometheus keeps its stock state path `/var/lib/prometheus2`: nixpkgs'
`services.prometheus.stateDir` only names a directory below `/var/lib`, so it
cannot point at another filesystem. `modules/grafana.nix` therefore declares
`fileSystems."/var/lib/prometheus2"` as a bind mount of `/hdd4tb/prometheus`,
orders it after `/hdd4tb`, and gives `prometheus.service`
`RequiresMountsFor`, `AssertPathIsMountPoint` and `PartOf=hdd4tb.mount`. If the
4 TB disk is missing or its mount fails, the bind unit fails and Prometheus
does not start, rather than starting on an empty database under the bind
mount's hidden root-filesystem directory; if the disk is later unmounted,
`PartOf` stops Prometheus instead of leaving it writing through that hidden
directory.

The one-time copy from the root filesystem completed on 2026-10-19. Its
verification compared 24 immutable TSDB blocks (96 files, 488,298,060 bytes)
against the new copy, restored any missing blocks first, and passed the live
API checks: 8 targets up, `headStats.numSeries = 31120`, a fresh
`node_memory_MemTotal_bytes` sample, and a historical sample at
2026-10-04T01:00Z. The old copy at
`/var/lib/prometheus2.premigration` was then deleted and no longer exists. The
one-shot migration, verification and cleanup units and their helper script
were removed from the configuration; `/hdd4tb/prometheus/.migrated` remains as
the record of the completed copy. Rollback to the old root-filesystem copy is
no longer available.

Retention is one year: `services.prometheus.retentionTime = "365d"` becomes
`--storage.tsdb.retention.time=365d`, there is no size cap and no remote
storage. Verify with:

```
curl -s localhost:3020/api/v1/status/flags | grep -E 'storage.tsdb.(path|retention)'
curl -s localhost:3020/api/v1/status/tsdb
df -h /hdd4tb
findmnt /var/lib/prometheus2
```

## Incident, 2026-09-23

Two independent failures on the same day exposed the same blind spot —
nothing in this stack watched process/container liveness or per-process
memory:

- `postfix-mailcow` and `dovecot-mailcow` crash-looped for over a day
  (6592 and 1444 restarts) after a kernel change. No systemd unit ever
  entered `failed` (Docker's own restart loop kept re-executing them), and
  Prometheus had no visibility into container state at all, so nothing
  paged while mail was down.
- The same day the server hung from memory exhaustion (`MemAvailable`
  19 GiB → 2.6 GiB, swap filled to 15.7 GiB, memory PSI `full` at 43%).
  The ~16 GiB culprit could not be identified after the fact because
  nothing recorded memory per process.

## Failure alerting (`modules/monitoring/failures.nix`)

Eight Grafana alert rules in the `failures` group, all routed to
`telegram-admin`. Every rule that watches a metric which can vanish
outright when its source dies has a sibling rule that pages on that
absence instead of going quiet, the same pairing `storage.nix` uses
between its pool-health rules and its `*-exporter-down` rules — the whole
point of this file is that a service dying silently (mailcow) or a check
itself dying silently (the SMART exporter false-negative from the same
day) must never be the reason nobody was paged.
The three event-based rules (`oom-kill`, `systemd-restart-loop`, `container-restart-loop`) route to `telegram-admin-events` instead, which disables resolved messages; these rules fire on metric increases over time windows (`[5m]` or `[15m]`), so their resolved state just means the window passed without further increases, not meaningful recovery.


**Systemd unit failed** (`systemd-unit-failed`, critical, `for = 2m`)
fires on `node_systemd_unit_state{state="failed"} > 0`. `noDataState =
"OK"`: the metric is one series per `(unit, state)` pair with node_exporter
`--collector.systemd` — a genuinely missing series set means node_exporter
itself is down, which `scrape-target-down` below already pages on, so
this rule does not need to duplicate it.

**Systemd restart loop** (`systemd-restart-loop`, critical, `for = 0s`)
fires on `increase(node_systemd_service_restart_total[15m]) > 5`, catching
a unit that restarts fast enough to never sit in `failed` long enough for
the rule above to see it (exactly mailcow's failure mode, had it been a
native systemd service instead of a container: `Restart=always` +
`RestartSec` short enough that `ActiveState` bounces back to `active`
between failures). Requires
`services.prometheus.exporters.node.extraFlags` to carry
`--collector.systemd.enable-restarts-metrics` (`modules/grafana.nix`);
without it `node_systemd_service_restart_total` does not exist.
`noDataState = "OK"` for the same node_exporter-liveness reason as above.

**Container restart loop** (`container-restart-loop`, critical, `for =
0s`) fires on `increase(docker_container_restart_count[15m]) or
(docker_container_restart_count unless docker_container_restart_count offset 15m)` > 3.
The first arm (`increase()`) catches containers that have been looping for a while;
the second arm catches newly created containers whose `docker_container_restart_count` did not exist 15 minutes ago.
The second arm is needed because `increase()` measures growth between samples in the window,
and a container that crashes from the moment of `docker compose up` (scrape interval 1 m)
already carries all its restarts in the first sample, so they are never counted as growth.
A long-lived container that starts looping later (the mailcow case) is still caught by the first arm.
One known side effect: a newly created container that inherited a `RestartCount` above 3 would fire once,
but Docker resets `RestartCount` on container recreation, so this cannot happen in practice.
`noDataState = "OK"`: total absence of `docker_container_restart_count` means the textfile exporter
died, which `container-state-stale` below pages on.

**Container down** (`container-down`, critical, `for = 5m`) fires on
`docker_container_running == 0 and on(name)
docker_container_restart_policy_info{policy="always"}`.
The join against restart-policy is deliberate: `unless-stopped` means
Docker restarts the container unless an operator stopped it, so a
container an operator stopped on purpose (`freqtrade`, `freqtrade-perp`,
`tg-sub-crawler` all use `unless-stopped`) would otherwise page for a
state the operator chose. Only `policy="always"` is watched, since Docker
itself is supposed to keep those containers running regardless of how they
stopped. Residual caveat: an `always` container stopped by hand still
pages — there is no metric that distinguishes an operator's `docker stop`
from an unexpected exit for that policy. Restart loops of `unless-stopped`
containers are still caught by `container-restart-loop` above. `noDataState =
"OK"` for the same textfile-exporter-liveness reason.

**Container unhealthy** (`container-unhealthy`, warning, `for = 5m`)
fires on `docker_container_healthy == 0`. Warning, not critical, because
an unhealthy check does not necessarily mean the service is down — it
means the container's own healthcheck script says something is wrong,
which is real but usually less urgent than the container being gone
outright. `docker_container_healthy` is omitted entirely for containers
with no configured healthcheck and while a container's health status is
`starting` (see `container-state.nix` below), so this rule does not fire
during a container's `start_period` — `mailcowdockerized-clamd-mailcow-1`
alone declares `start_period=6m0s`, longer than this rule's own `for =
5m`. `noDataState = "OK"`, same reasoning.
The metric is also omitted for stopped containers (Docker preserves the last health status after exit, which would cause false alerts for containers intentionally stopped in a failed state, like freqtrade with an unhealthy check).

**Container-state exporter stale** (`container-state-stale`, critical,
`for = 1m`) is the rule that makes the three rules above safe to leave
`noDataState = "OK"`: `(time() -
docker_container_exporter_last_run_timestamp_seconds > 180) or
absent(docker_container_exporter_last_run_timestamp_seconds)`. The
`absent()` branch covers the exporter having never run at all (fresh
install, unit disabled); the `time() - ... > 180` branch covers it having
stopped updating (timer disabled, the writer script erroring every run).
180s is roughly two exporter cycles rather than six: the sample itself is
up to one scrape interval old (`scrape_interval: 1m`), so a healthy
reading already sits near 60-90s, not the 30s the timer period alone would
suggest. The timer pins `AccuracySec = "1s"` so systemd cannot coalesce
its 30s period out toward its default ~1min accuracy window, which would
otherwise push the healthy reading toward the 180s threshold itself.

**OOM kill** (`oom-kill`, critical, `for = 0s`) fires immediately on
`increase(node_vmstat_oom_kill[5m]) > 0` — any kernel OOM kill is worth
paging on the moment it is observed; there is no benign case to debounce
against. This does not by itself explain *what* was killed or *why*
memory ran out; that is the per-process memory recording below.
`noDataState = "OK"`: `node_vmstat_oom_kill` disappearing means
node_exporter is down, covered by `scrape-target-down`.

**Scrape target down** (`scrape-target-down`, critical, `for = 5m`) fires
on `up{job!~"^(zfs|smartctl|tidal-syncer)$"} < 1`. Those three jobs are
excluded because `storage.nix` and `tidal-syncer.nix` already have
dedicated, more specific `up{job="..."} < 1` rules for them (with their
own summaries naming the exact unit to check); alerting twice for the
same cause would just be noise. Every other scrape job (`nodes`, `nginx`,
`process`, `sub-preprocessor`, `frp` if scraped) is covered here instead
of needing its own per-job rule. `noDataState = "Alerting"`, matching
`storage-zfs-exporter-down`'s reasoning exactly: `up` disappearing
entirely means the scrape target was dropped from the Prometheus config,
which is strictly worse than a target merely failing to respond, and must
never go quiet.

## Container-state exporter (`modules/monitoring/container-state.nix`)

A oneshot `docker-container-state-exporter.service` plus a
`docker-container-state-exporter.timer` (every 30s) runs `docker ps -aq`
then a single `docker inspect` over all container IDs, and writes a
node_exporter textfile-collector file at
`/var/lib/prometheus-node-textfile-collector/docker-container-state.prom`.
The write is atomic (temp file in the same directory, then `mv`) so
node_exporter's textfile collector — which globs that directory on every
scrape — never reads a half-written file. Metrics, all labelled `name`
(the container name with Docker's leading `/` stripped):

- `docker_container_running` — 0/1.
- `docker_container_restart_count` — Docker's own `RestartCount`.
- `docker_container_healthy` — 1 healthy, 0 unhealthy; the series is
  omitted entirely (not emitted as some third value) when the container
  has no healthcheck configured, or while its health status is
  `starting` (Docker's state for the whole of a container's
  `start_period` and again after every restart until the first passing
  check), so `container-unhealthy` above can treat its absence for a
  given container as "not applicable" rather than "unhealthy".
- `docker_container_restart_policy_info{policy="..."}` — always 1; a
  info-style metric so `container-down` can join on it by label.
- `docker_container_exporter_last_run_timestamp_seconds` — one series, no
  labels, the Unix timestamp of the last successful run; this is what
  `container-state-stale` watches.

node_exporter's textfile collector is enabled by pointing
`--collector.textfile.directory` at that same directory
(`modules/grafana.nix`); the collector itself is on by default in
node_exporter, so no `enabledCollectors` entry is needed for it.

## Per-process memory (`services.prometheus.exporters.process`)

`modules/grafana.nix` enables the process exporter
(`127.0.0.1:9256`, scraped as job `process`), grouped by
`process_names = [ { name = "{{.Comm}}"; cmdline = [ ".+" ]; } ]` — one
Prometheus series per distinct command name, matching every process
(`cmdline: [".+"]` matches all argv). Per-thread metrics are disabled via
`extraFlags = [ "-threads=false" ]`; the process exporter's own default is
enabled, and thread-level detail was never the gap this closes. This is
forensic and dashboard data, not an alert source: on the next
memory-exhaustion hang,
`namedprocess_namegroup_memory_bytes{memtype="resident"}` grouped
by `groupname` in Grafana identifies which command was holding the memory
that `oom-kill` (or a hang with no OOM kill at all, as happened on
2026-09-23 since swap absorbed the pressure instead) could not.

## Pull-request reviewer (`modules/monitoring/pr-review.nix`)

The webhook daemon (`andromalius serve`) and its sweep timer
(`andromalius sweep`) from the `andromalius` flake NixOS module
(`inputs.andromalius.nixosModules.default`, option `services.pr-review`) review
every non-bot pull request through a harness adapter selected by
`services.pr-review.harness`:
`jcode` (default) or `maki`. Repositories
are selected by the `verifier` observer in `mySystem.automation.projects`
(`modules/automation/builder.nix`); importing `modules/automation` enables the
service through `services.pr-review.enable`. Both adapters authenticate to LiteLLM with
the dedicated `pr-reviewer` key (`opencode-go` models) from
`secrets/pr-review-llm-env.age`, which `andromalius` bind-mounts inside the sandbox at
`/run/agenix/llm-labile-env` because the maki provider plugin reads that fixed
path; the shared `labile` key from `llm-labile-env` never enters the sandbox.
Up to five reviews run at once (`services.pr-review.concurrency`); further
dispatches wait for a free slot, and a duplicate dispatch of the same pull
request exits instead of reviewing it twice. A new push for a pull request with
a review in flight preempts the running review and waits for it to stop before
starting the new head.

A run retries the agent up to ten times with
10/20/30/45/60/90/120/150/180-second waits and a 900-second retry budget,
because the upstream intermittently answers `400 Invalid request parameter` for
the first request of a session. Maki exits 0 on that API error, so a run counts
as failed when no `findings.json` appears; a rejected publication POST is a
failure too. Every attempt (exit code, error class, upstream text, duration) and
the final `run=success` / `run=failed` line go to journald and, through Alloy,
to Loki as `job="pr-review"`.

Each pull request keeps a persistent review session under
`/drive/state/pr-review/sessions/`. A follow-up push resumes the same harness
session and points the agent at `.pr.delta.diff`; the session state is committed
only after the review is published. Sessions older than
`services.pr-review.sessionTtlSeconds` are removed by the sweep.

The per-repository outcome lands in
`/drive/state/pr-review/metrics/<repo-slug>.json`. A oneshot
`pr-review-metrics.service` plus a one-minute timer renders it atomically into
`/var/lib/prometheus-node-textfile-collector/pr-review.prom`:

- `pr_review_last_run_timestamp_seconds{repo}`;
- `pr_review_last_success_timestamp_seconds{repo}` (omitted until the first
  successful publication, so the dashboard shows No data instead of an age
  measured from the epoch);
- `pr_review_last_run_duration_seconds{repo}`;
- `pr_review_last_run_attempts{repo}`;
- `pr_review_consecutive_failures{repo}`;
- `pr_review_failed_last_run{repo}`: 1 when the last run failed to publish;
- `pr_review_last_error_info{repo,error,head,upstream}`: present only while the
  last run failed; carries the error class (`api_400`, `timeout`,
  `publish_500`, ...), the reviewed head, and up to 200 characters of the
  upstream response collapsed to one line and stripped of angle brackets, so
  the alert summary shows the actual reason instead of only the class.

Before launching the harness, `andromalius` fetches the live target branch tip
and runs `git merge-tree --write-tree` against the PR head. If the branch does
not merge cleanly, it skips the LLM agent and posts a `REQUEST_CHANGES` review
(`COMMENT` for self-authored PRs) naming the conflicting files, plus an
`@int8-ptr` issue comment when `int8-ptr` authored the PR. Reviews and conflict
notices are written in English. Findings have severities `P0` through `P3`;
`P0`, `P1` and `P2` are blocking and drive `REQUEST_CHANGES`, while `P3` is a
non-blocking note that never triggers `REQUEST_CHANGES` or bot directive pings.
After `services.pr-review.maxRounds` consecutive `REQUEST_CHANGES` rounds the
bot circuit breaker pauses automated reviews and bot fix directives until a
human maintainer review appears after the bot's latest review.

The webhook only reacts to pushes, so a failed run, a lost delivery or a base
branch advance that introduces a conflict after approval would leave a pull
request stale until the next push. `pr-review-sweep.timer` therefore checks
every open pull request every minute and re-delivers a signed `pull_request`
payload to the webhook for any head without a reviewer review, or any
already-approved head where GitHub reports `mergeable == false` without an
active `CHANGES_REQUESTED` or conflict notice; the head, reviewed-at-head,
conflict-reported, per-PR lock and failure-backoff checks make the sweep
idempotent and safe to run while a review is in progress. A run whose head
moved while the agent was working drops the result instead of posting it
against the old commit, so the next tick reviews the new head. The sweep
finishes in seconds and never runs a review itself, so a busy reviewer does not
delay the next reconciliation, and a missed delivery is retried within about a
minute of the hook coming back.

A head whose run exhausted its retries is not dispatched again for 15 minutes:
`andromalius` writes `backoff/<repo>-<number>.json` on failure and removes it
on success, and the sweep honours that marker. The sweep also removes expired
sessions and stale run directories.

`pr-review-exhausted` (warning, `telegram-admin`, `for = 2m`) fires on
`max by (repo, error, head, upstream) (pr_review_last_error_info) > 0`, so the
summary names the repository, head, error class and upstream detail; it
resolves when a run publishes.
The `PR review` dashboard (`/d/pr-review`) shows the last successful
publication, the failure streak, the last run's status and attempts, a
last-failure label table, duration and attempts over time, and the journal
stream. Operational checks: `systemctl status pr-review-hook
pr-review-metrics.timer`, `journalctl -u pr-review-hook -n 80`, and `cat
/drive/state/pr-review/metrics/*.json`.
