# Reverse proxy on `server`

nginx 1.31.9 (mainline, pinned in `overlays.nix`), `modules/nginx.nix`. Every
proxied vhost comes from the `proxy` helper, which pins `kTLS = true` *after*
merging caller arguments — passing `kTLS = false` as an argument is silently
overridden, so an exception needs `lib.recursiveUpdate` around the call, the
way `cache.labile.cc` does it.

The one non-proxied vhost is `s.labile.cc`: it serves the static
`pkgs.lightshot-jumpscare` tree straight from its store path through the
vhost's `root`, with the same `enableACME`/`forceSSL`/`kTLS` set the proxy
helper would give it.

`lib.recursiveUpdate` on a vhost only replaces scalar keys (`kTLS`,
`enableACME`, `forceSSL`) and recurses into attribute sets. Pointing it at
`locations."/".extraConfig` replaces the location's config string outright,
because a plain string and `lib.mkAfter …` are both non-attribute values, so
the right side wins and the module merge never sees the left. That silently
dropped `include ip_whitelist.conf; deny all;` from `llm.labile.cc`, which
served a supposedly internal vhost to the internet until commit `7c761f0`.
Per-vhost extra location config now goes through the helper's
`locationExtraConfig` argument, which appends instead of replacing.

## KTLS breaks concurrent HTTP/2 downloads

Measured: with `kTLS = true` on the cache vhost, 5 to 7 of every 200
concurrent HTTP/2 NAR fetches abort mid-body — HTTP 200 headers already
delivered, connection closed without a TLS `close_notify`. With KTLS off,
zero in 1480 requests. Clients see `SSL_read: SSL_ERROR_SYSCALL, errno 0` or
`unexpected eof while reading`, and — because a downloading client can no
longer send its flow-control updates — the misleading `curl (55) Failed
sending data to the peer` on what was purely a download. `nixos-rebuild`
retries five times per NAR and then fails the build with
`error: Cannot build ... 1 dependency failed`.

KTLS is therefore off for that vhost, and only that one, set through
`lib.recursiveUpdate` because the `proxy` helper would otherwise win.

Angie also logs, at the same time, the alert from
[nginx#651](https://github.com/nginx/nginx/issues/651) — KTLS with OpenSSL
3.2.0 or later makes `recv()` in `ngx_http_v2_lingering_close_handler` return
`-1`/`EIO` where it should return 0:

```
[alert] recv() failed (5: Input/output error) while processing HTTP/2
connection, client: <ip>, server: 0.0.0.0:443
```

**That alert is not the explanation for the aborts, and this file previously
claimed it was.** A reproducer on vanilla nginx 1.30.4 with OpenSSL 4.0.1
(loopback, `keepalive_requests` deliberately small, `limit_rate` holding
streams open, tried with both a static root and `proxy_pass`, with
`sendfile on` and 10 s `send_timeout`) emits exactly one such alert per
connection teardown and **never** aborts a request: 150 of 150 completed in
every arm. So both symptoms depend on KTLS, but the aborts are not produced
by the code path in nginx#651, and their mechanism is unidentified.
Differences not yet tested: Angie 1.11.8 versus vanilla nginx, OpenSSL 3.6.3
versus 4.0.1, a real network versus loopback.

KTLS stays on every other vhost. None of them serves bulk downloads, and
the reproducer says the alert alone costs nothing but log noise — but that is
an argument from a reproducer that does not reproduce the aborts, so treat it
as provisional.

## Measured

2026-09-02, from `pc` over the LAN, 48 distinct NARs replayed to the request
count shown, 25 concurrent, `curl` 8.21.0 with nghttp2 1.69.0:

|Arm|Failed requests|
|---|---|
|HTTP/2, KTLS on, 200 requests|5–7 of 200, repeatable over 6 rounds|
|HTTP/2, KTLS on, 40 requests|0 — no connection teardown inside the run|
|HTTP/1.1, KTLS on, 400 requests|0|
|HTTP/2, KTLS off, 1480 requests|0|

Throughput did not measurably change: 184.8 MB across 48 parallel NARs in
2.05 s, 90 MB/s, the same as a single HTTP/1.1 fetch measured before the
change. The box is not CPU-bound on TLS at LAN speed.

The isolated reproducer, vanilla nginx 1.30.4 with OpenSSL 4.0.1 on the same
kernel, 150 requests at 25 concurrent with `keepalive_requests 20`:

|Arm|nginx#651 alerts|Failed requests|
|---|---|---|
|HTTP/2, KTLS on, `lingering_close on`|7 — one per teardown|0|
|HTTP/2, KTLS off|0|0|
|HTTP/2, KTLS on, `lingering_close off`|0|0|
|HTTP/1.1, KTLS on|0|0|

`TlsTxSw` in `/proc/net/tls_stat` moved only in the KTLS-on arms, which is
what proves KTLS was engaged rather than silently falling back to userspace.

## Metrics and dashboard

`services.prometheus.exporters.nginx` runs `nginx-prometheus-exporter` on
`127.0.0.1:9113` and reads `http://localhost/nginx_status`; Prometheus scrapes
it as job `nginx`. The dashboard is provisioned at `/d/nginx` from
`modules/monitoring/dashboards/nginx.json`.

stub_status exposes only `nginx_up`, connection counters and a total request
count. Status classes, vhosts and client addresses come from the access log in
Loki (`job="nginx"`, `logtype="access"`, shipped by Alloy in
`modules/grafana.nix`). The status parser matches `HTTP/x.y" <status> `.

Alloy's query redaction replaces `?…` up to the next space, so it eats the
closing quote after `$scheme://$host$request_uri` on requests with a query
string. The dashboard's host regex treats that quote as optional; lines
without a query keep it.

## Verify

```sh
# reproduce: >100 requests over one multiplexed h2 connection
curl -sZ --parallel-max 25 --http2 -w '%{http_code}\n' \
  $(awk '{printf "--url %s -o /dev/null ", $0}' nars.txt) | grep -c '^000'
```

Zero is the pass. A non-zero count means KTLS came back on the vhost, or the
bug reached a vhost that still has it.

Two traps in checking this:

- **The alert is not in the journal.** `appendHttpConfig` sets
  `error_log /var/log/nginx/error.log`, so http-level alerts go to that file
  and `journalctl -u nginx` shows nothing at all for them.
- **A worker abort does not restart the unit.** `systemctl show nginx
  -p ExecMainStartTimestamp` stays put across these failures, so uptime
  proves nothing about whether connections were dropped.

```sh
curl -s http://127.0.0.1:9113/metrics | grep -E '^nginx_(up|http_requests_total)'
curl -sG http://127.0.0.1:3020/api/v1/query --data-urlencode 'query=nginx_up'
curl -sG http://127.0.0.1:3100/loki/api/v1/query \
  --data-urlencode 'query=sum(count_over_time({job="nginx", logtype="access"}[1h]))'
```
Expected: `nginx_up 1`, Prometheus returns value `1`, Loki returns a non-zero
count. `nginx_up 0` means the exporter lost `/nginx_status`; an empty Loki
result means Alloy's access log pipeline stopped.

## Unprivileged log access

`modules/nginx.nix` grants the configured primary user read-only ACL access
to `/var/log/nginx`. The directory grants listing and traversal; existing
log files, including rotated archives, grant reading only. A default ACL
on the directory carries access into newly created logs. No membership in
the nginx group or world-readable permissions is required. These logs can
contain sensitive request paths and query strings; access is limited to
the primary user.


## Boot-time race: nginx fails-to-start before external DNS works

`nginx -t` (the pre-start config test) resolves every `proxy_pass` hostname
at process startup, not lazily. On `server` a handful of vhosts proxy to
external hosts (e.g. `radio.gachibass.us.to`), and the host's stub resolver
is `dnsmasq` on `127.0.0.1:53` (`/etc/resolv.conf`), which forwards to the
router at `192.168.1.1`; the separate recursive `unbound` instance on
`127.0.0.1:5335` is not in this path at all (`resolveLocalQueries = false`
in `modules/unbound.nix`) and cannot answer for it — see
`docs/dns-resolver.md`.

The actual failure on 2026-09-21 was not a slow first recursive lookup: it
was that dnsmasq's start job was deleted as collateral damage of the
`local-fs.target` / `var-lib-private-chromadb.mount` / `drive.mount` /
`network.target` ordering cycle (see the `modules/drive.nix` row in
`docs/routes.toml`). unbound started at 15:04:07; `nginx-pre-start` then
failed at :10, :20, :30 and :41 and hit `start-limit-hit` at 15:04:51 — but
dnsmasq itself did not start until 15:16:39, so the host had no listener at
all on `127.0.0.1:53` for the first twelve minutes of the boot. No retry
budget, however large, covers a resolver that has not started yet; only
fixing the ordering cycle does. `nginx.service` was also only ordered after
`network.target`, so this fix additionally orders it after and wants both
`dnsmasq.service` and `network-online.target`. The latter is already wanted
by several other units on this host (`docker.service`, `unbound.service`,
`nfs-server.service`,
`loki.service`, `qbittorrent.service`, `tidal-syncer.service`,
`ngate-wrapped-vm.service`, every `acme-order-renew-*.service`), so pulling
it in here does not depend on another module doing it first — the `wants`
entry on `nginx.service` stands on its own regardless of what else on the
host happens to want it too.

nixpkgs sets `Restart = "always"`, `RestartSec = "10s"` and
`startLimitIntervalSec = 60` for `nginx.service`
(`nixos/modules/services/web-servers/nginx/default.nix`), so retries are
spaced a fixed ~10s apart, not the 10-30s this file previously claimed. The
shipped 5-per-60s limiter therefore latches after about 41s of failures —
exactly what the recorded incident shows: pre-start failures at :10, :20,
:30 and :41, `start-limit-hit` at 15:04:51. `unitConfig.StartLimitIntervalSec`
is widened to `1800` with `StartLimitBurst = 150` rather than disabled: at
the fixed 10s spacing that is roughly twenty-five minutes of continuous
retrying before the unit gives up, comfortably covering a twelve-minute
resolver outage like this one while still latching eventually.

The limiter is not simply turned off (`StartLimitIntervalSec = 0`) because
with `Restart = always` and no limiter at all, nginx can never reach
`ActiveState=failed` — a start failure just returns it to
`activating (auto-restart)` forever. That would make a genuinely broken
config (bad vhost, missing cert, wrong `proxy_pass`) fail silently: the unit
never shows up in `systemctl --failed`, never trips the
`node_systemd_units{state="failed"}` panel in
`modules/monitoring/dashboards/node-exporter-full.json`, and stops being
covered by the "switch exits 0 with no failed units" contract in
`docs/nix-project-rules.md:47`.

**Rejected alternative:** rewrite the vhosts' `proxy_pass` to a variable plus
a `resolver` directive, which defers hostname resolution to request time
instead of config-test time. That would dodge the boot race, but it changes
how upstream selection and connection reuse behave (variable `proxy_pass`
disables some of nginx's static upstream handling, e.g. keepalive pooling to
a fixed upstream), which is a behavior change beyond fixing the race — out
of scope here.

## The LLM gateway vhost: public API, whitelisted dashboard

Two vhosts are deliberately split: `llm.labile.cc` here and `buer.labile.cc` in
the next section. For the gateway, the API has to answer from anywhere — agents on every host and friends' tools call it over
mobile and foreign networks, and a virtual key is the gate — while the admin
dashboard only has to answer to you. `modules/nginx.nix` therefore builds it
with `llmGateway`: `/` stays public, and four prefixes go behind the same
`ip_whitelist.conf` every `internal = true` vhost uses — `/ui` (the SPA),
`/litellm-asset-prefix/` (its static bundle), `/login` (the credential login
POST the SPA makes) and `/sso/` (the SSO routes). The rest of what the dashboard
itself calls (`/key/list`, `/model/info`, `/spend/logs`, `/model_group/info`)
stays on the public `/` location, which is what keeps the split from breaking
the API from outside the whitelist.

The rejection is a plain 403, not the `@error404` remap the fully internal
vhosts use: `nginx-scan-404` bans 5x404/60s for 5h at the firewall, so hiding
the dashboard behind a 404 would let an outside scanner earn a ban that also
cuts off the public API for its whole address. Hiding the path is worth less
than keeping the gateway reachable.

Measured 2026-10-10 on the deployed server, source address forced with
`--interface` and the hostname pinned with `--resolve`:

| source | `/ui/` | `/v1/models` |
|---|---|---|
| `192.168.100.1` (tap0, not whitelisted) | `403` | `401` — reaches litellm, no key |
| `192.168.1.2` LAN (whitelisted) | `200` | `200` with the master key |

Both rows are in `/var/log/nginx/access.log` as `"GET /ui/ HTTP/2.0" 403` and
`"GET /v1/models HTTP/2.0" 401` from `192.168.100.1`. A first attempt that
connected to `127.0.0.1` while forcing the source proved nothing — nginx sees
the loopback address there, which is whitelisted, and answered `200`; the source
has to be forced against the host's LAN address for the whitelist to be
exercised at all.

## The GigaAM stream location

`/v1/audio/stream` is an exact location (`= /v1/audio/stream`) on the
`llm.labile.cc` vhost, so it wins over the public `/` API location. It proxies
`http://127.0.0.1:8098` with `proxy_http_version 1.1`, the `Upgrade` and
`Connection` headers, and `proxy_buffering off`, because buffering a WebSocket
would hold partial audio until the connection closes. `proxy_read_timeout`
and `proxy_send_timeout` are `1h` instead of the REST API's `300s`/`60s`.
`proxy_read_timeout` bounds the gap between reads from GigaAM, so it measures
silence between deltas; `proxy_send_timeout` bounds the gap between writes and
each client audio frame refreshes it. A `300s` read timeout would cut a
session only after five silent minutes, not an active stream, but an hour
leaves room for a long pause in speech. See the
[WebSocket proxying guide](https://nginx.org/en/docs/http/websocket.html).

`streamLocation`, `apiLocation` and `uiLocation` all set
`recommendedProxySettings = false`; `authLocation` has no `proxyPass` option,
so the recommended include is not emitted for it. The include would add
`Host $host`, `X-Real-IP $remote_addr`, `X-Forwarded-For
$proxy_add_x_forwarded_for` and `X-Forwarded-Proto $scheme`. With it disabled
nginx still sends its default `Host: 127.0.0.1:8098` and forwards the client's
other headers, but GigaAM does not see `Host: llm.labile.cc` or the proxy
metadata the REST locations set explicitly.

`auth_request /_gigaam_auth` runs once per handshake, not per audio frame.
`/_gigaam_auth` is `internal` and proxies `http://127.0.0.1:27015/v1/models`
with `proxy_pass_request_body off`, `Content-Length ""` and the client's
`Authorization` header. A `2xx` from litellm lets the upgrade through; `401`
and `403` propagate to the client, and any other upstream status surfaces as
`500`. An invalid key therefore fails the handshake rather than opening a
stream that only fails later. `Sec-WebSocket-Protocol` is cleared on the
subrequest. The [auth_request module](https://nginx.org/en/docs/http/ngx_http_auth_request_module.html)
defines the status handling.

The main location clears `Authorization` and `Sec-WebSocket-Protocol`
(`proxy_set_header … ""`) before forwarding, so GigaAM never receives the
gateway key. The subrequest is its only consumer.

The ASR port stays firewalled to the docker bridge and loopback; this
authenticated location is the only public path. `modules/gigaam/stream-test.ts`
checks both arms: `EXPECT_AUTH_FAIL=1 STREAM_KEY=invalid` expects `401`, the
public run gets `101` and streams audio.

## The buer vhost: public webhook, whitelisted dashboard

`buer.labile.cc` splits for a different reason: GitHub delivers webhooks from
its own networks, so `/webhook/github` must answer from anywhere, while the
triage dashboard only has to answer to you. `modules/nginx.nix` builds it with
`buer` out of the same `proxyLocation`/`internalLocation` helpers every other
vhost uses: `/` is a 404, `/webhook/github` is a public `proxy_pass`, and the
dashboard lives on `/ui`, `/ui/`, `/static/`, `/api/`, `/events` and `/issues`
behind `ip_whitelist.conf`.

`/ui/` is the one prefix-stripped location (`proxy_pass
http://127.0.0.1:6543/`) because the SPA is served from robomp's root and then
fetches absolute `/static/…` and `/api/…` URLs of its own — mounting `/ui/`
alone would return the HTML and break every asset and poll. `/ui` without the
slash answers 302; the 403 rather than the `@error404` remap is the trade
`sub.labile.cc` already makes, for the same reason: a scanner probing this host
must not feed `nginx-scan-404` a ban that also covers the public webhook.

Measured 2026-10-12 on the deployed server, from inside the `buer` container —
its source address is the container's own `172.x`, which the whitelist does not
cover:

| source | `/ui/` | `/static/assets/index-*.js` | `/api/status` | `/webhook/github` | `/` |
|---|---|---|---|---|---|
| container `172.x`, not whitelisted | `403` | `403` | `403` | `405` — reaches robomp, GET is not allowed | `404` |
| `192.168.1.x` LAN, whitelisted | `200` | `200` | `200` | `405` | `404` |

From the LAN, `/ui` answers `302 → https://buer.labile.cc/ui/`, and the SPA
loads end to end through nginx: the dashboard renders, `/api/status` and
`/api/logs` poll normally, and the controls are live — the page carries the
per-boot token from `buer-replay-token` and drives them through the
whitelisted `/api/*` routes (`POST /api/trigger`, `POST /api/cancel`). The
vhost does not route robomp's own `POST /replay`: a request there is answered
by its `location /` 404 and never reaches robomp, whose `404 replay disabled`
is visible only on the loopback port.

## nginx2root: the edge runs nginx 1.31.9, not Angie

Xint published five nginx vulnerabilities and a separate SCTP kernel flaw on
2026-11-18. CVE-2026-123007 is the critical one: an unauthenticated client can
corrupt HTTP/2 flow-control state and execute code as the worker user. Every
nginx release from 1.9.5 through 1.31.8 carries the bug.

The edge was running Angie 1.12.4, whose core is nginx 1.31.2, released
2026-10-16. Angie 1.12.4 has the vulnerable check in
`ngx_http_v2_state_window_update()`: it tests
`window > NGX_HTTP_V2_MAX_WINDOW - h2c->send_window`, while nginx 1.31.9
subtracts `h2c->send_queued` as well. Angie had no fixed release at the time, and nixpkgs master still packaged
1.12.4. The nixpkgs pin was then updated to `0490633` (2026-11-17) as part of
the full system update, and it still ships Angie 1.12.4 and nginx mainline
1.31.8, so the override stays until Angie or nixpkgs catches up.

`overlays.nix` pins `nginxMainline` to 1.31.9 and `modules/nginx.nix` selects
it through `services.nginx.package`. The generated configuration needed no
change: everything here is plain nginx syntax, HTTP/2 stays enabled, and after
the switch the config test, ALPN `h2`, `labile.cc`, `cache.labile.cc` and the
`llm` gateway were checked against the new binary. nginx 1.31.8 also removes
the KTLS `recv() failed (5: Input/output error)` alert from nginx#651.

Revert to Angie when it ships 1.12.5 or later with the same fixes: drop the
overlay entry and point `services.nginx.package` back at `pkgs.angie`.

Xint chained the nginx flaws with an SCTP use-after-free in the kernel send
path that had no patch at disclosure. `modules/kernel-server.nix` now
blacklists `sctp` and installs `/bin/false` for it, which stops new loads. The
module is already loaded on the running kernel and cannot be unloaded while it
is in use, so that block takes effect at the next reboot.

The mailcow stack is separate: its `nginx-mailcow` container runs 1.30.6 with
`http2 on`, published on `0.0.0.0:10443`, so it stays vulnerable until mailcow
moves to a release with nginx 1.30.7 or later.

