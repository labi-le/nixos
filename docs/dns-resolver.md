# DNS resolver on `server`

`modules/unbound.nix` runs unbound as a validating, recursive resolver with a
local copy of the root zone (RFC 8806, which obsoletes RFC 7706). It is a
second, independent resolver that sits *beside* the existing DNS path instead of
replacing it.

## Listeners

| Address | Purpose |
|---|---|
| `127.0.0.1@5335` | administration and verification from the host |
| `10.8.0.1:53` | Plain DNS is served by dnsmasq, not unbound; AmneziaWG clients are its only consumers and `modules/awg/default.nix` accepts `udp/53` on `wg0` |
| `192.168.1.2@853` | DoT, reached by the LAN and, through a router forward, by the internet |
| `10.8.0.1@853` | DoT for VPN clients |
| `192.168.1.2@8443` | DoH on `https://dns.labile.cc:8443/dns-query`, reached the same two ways |
| `10.8.0.1@8443` | DoH for VPN clients |

Port 53 on loopback stays with dnsmasq. As of 2026-09-07 this resolver is a
**deliberately open DoT resolver**: `access-control` ends in `0.0.0.0/0 allow`,
and the router forwards `tcp/853` from the WAN to `192.168.1.2`. Anyone who
knows the name can resolve through it.

Plain DNS is no longer offered to the LAN, and that is what makes the open
listener defensible. The `192.168.1.2` plain listener was dropped once its
traffic was measured: over the daemon's whole lifetime its only clients were
`192.168.1.1` (the router's stubby, which speaks DoT), `10.8.0.2` (a VPN client)
and six diagnostic queries from the host itself — 92.5 % of all queries arrived
over TLS (`num.query.tls` 1 791 122 of `total.num.queries` 1 936 004). Plain 53
now exists only on `10.8.0.1`, inside the tunnel, and `enp42s0` no longer opens
53 at all. So loosening the ACL cannot turn this host into a UDP amplifier:
there is nothing on a publicly reachable address that speaks plain DNS, and DoT
is TCP, which cannot be spoofed into an amplification vector.

What an open resolver costs is real and unfixable while one cache is shared:
public clients see decremented TTLs, which makes the endpoint a cache-snooping
oracle, and sustained unique-name traffic evicts entries the household depends
on. Separating them means a second unbound instance with its own cache.
Client-facing setup for DoT is in `docs/dns-clients.md`.

Limits that accompany the open listener, all sized against measurements rather
than taste:

- `ip-ratelimit: 1000` queries per second per client address. The floor is the
  router: `stubby` aggregates the whole LAN behind `192.168.1.1` and peaked at
  345 qps in a measured hour, so anything under ~500 would throttle the
  household before it throttled an abuser.
- `incoming-num-tcp: 300`, up from the default 10 per thread. With
  `num-threads: 2` the daemon had **20** TCP slots in total, and every DoT
  client holds one; a single scanner could have starved LAN DoT and left the
  router falling back to Cloudflare.
- `tcp-idle-timeout: 8000` ms, down from 30 s, so idle public TLS sessions
  release their slot. Under TCP buffer pressure unbound scales that number
  down itself, first to 1 % and then to 0.2 % of the configured value with a
  200 ms floor, which is why clients in front of it must reconnect instead of
  assuming a quiet socket is still alive: the router's stubby closes at 4 s
  for exactly that reason.
- `deny-any: yes`, since an open resolver should not answer `ANY`.

## Encrypted transports

DoT is unbound's own, because that needs nothing but `tls-port` and a
certificate. Since 2026-09-07 it is public: the protocol carries no path and no
token, so there is no access control available at any layer and none is
pretended. The exposure is a decision, not an accident — the earlier text here
argued the opposite, and the router forward that contradicted it went unnoticed
for a day because unbound answered every handshake and then dropped the query,
which reads externally as a broken DoT server rather than a denied client.

DoH joined it on 2026-11-08 at `https://dns.labile.cc:8443/dns-query`, listening
on `192.168.1.2@8443` and `10.8.0.1@8443` with `http-endpoint: /dns-query`. The
driver is the household router on the other side of the WAN: its operator
measured `:853` cut for every server on that path while `:443` still passed, so
a DoT upstream is unusable there and DoH is the only encrypted DNS that reaches
this resolver. The port is 8443 and not 443 because Angie owns `0.0.0.0:443` and
the DoH listener cannot sit behind it: unbound requires ALPN `h2`
unconditionally (`util/netevent.c` sets `http_min_version = http_version_2` and
drops any connection that does not negotiate `h2`), while Angie speaks HTTP/1.1
to upstreams. The listener therefore owns its port, published through an
imperative router forward of `tcp/8443` to `192.168.1.2:8443`, the same
arrangement as the `tcp/853` one.

The certificate is the one issued for the apex name `labile.cc`, shared with the
web vhost of the same name through group `dns-tls`, whose members are the nginx
and unbound users; unbound gets it via `SupplementaryGroups` and
`reloadServices = [ "unbound" ]` on the ACME cert sends a HUP after each
renewal. Unbound reads a single `tls-service-key`/`tls-service-pem` pair for
every TLS listener, so the DoH name could not get a certificate of its own:
`extraDomainNames = [ "dns.labile.cc" ]` widens the apex certificate instead,
and a port-80 vhost that answers nothing but the ACME challenge exists so
HTTP-01 can validate that name. Clients on `:853` still authenticate as
`labile.cc`; the SAN list holds those two names and no wildcard.

The default nixpkgs build has no DoH at all: without `libnghttp2` the listener
is absent while `unbound-checkconf` still accepts `https-port` and
`http-endpoint`, so a missing `withDoH` is a silent failure rather than a build
error. `modules/unbound.nix` overrides the package with `withDoH = true` for
that reason.

DoH itself is not new here. It was served by `services.doh-server` behind Angie
on 443, forwarding plain DNS to `127.0.0.1@5335`, and that shape was removed on
2026-08-26 as unused: it cost a daemon, a `limit_req` zone, a fail2ban jail, a
dedicated log format and a cache oracle in front of the resolver. None of it
came back — the listener above is unbound's own, so no reverse proxy, rate-limit
zone or jail sits in front of DoH. `ip-ratelimit` is the inbound guard, the same
one DoT relies on.

`ratelimit: 1000` stays, capping unbound's outbound queries per target zone so a
random-subdomain flood cannot leave this host as the address a victim's
authoritative servers see and blocklist. `ip-ratelimit` is now enabled at the
same figure, guarding the inbound direction, and its sizing constraint is the
one described under Listeners: the router's `stubby` aggregates the LAN behind a
single address and peaked at 345 qps, so the per-client cap has to sit far above
that to avoid a self-inflicted outage.

Query logging is `log-replies` in unbound and nothing else. Not `log-queries` —
the reply line carries the client, qname, type, class, rcode, timing and answer
size, so the query line duplicates it at twice the journal volume. Attribution
is no longer split between two logs: unbound now sees each client's real
address directly, so a single journal line answers who asked what. The Alloy
pipeline still rewrites every `?…` in an nginx line to `?redacted` before it
reaches Loki, but that now protects the ordinary vhosts rather than DNS query
strings, and it stays for that reason. `LogRateLimitBurst = 3000` per 30 s
remains on the unbound unit so per-query logging cannot evict sshd, sudo and
fail2ban history from the 1 GB journal.

One caution for whoever audits this next: `cert.pem` in every ACME directory
shows as `lrwxrwxrwx`, which looks like a world-writable key and is not one. It
is a symlink to `fullchain.pem`, and symlink modes are always 0777 on Linux;
`find -printf %m` reports the link, not the target. The real files are 0640,
owned `acme:dns-tls` for the apex certificate this resolver shares. Do not
"fix" it with a chmod, which would replace the link.

## Filtering

Ads and trackers are filtered through two RPZ zones, and since 2026-09-07 the
filtering applies to *every* client, public ones included:
`access-control-tag` marks `192.168.1.0/24`, `10.8.0.0/24` and `0.0.0.0/0` with
the tag `ads`, and both `rpz:` clauses carry `tags: "ads"`. Strangers therefore
get the household's policy rather than an honest answer, which is the accepted
cost of the open listener: a false positive somewhere in 452 042 rules will look
to them like a site that does not exist, and only the operator of this host can
fix it, through `localAllow` or `rpz_disable`.

Loopback stays honest, and the mechanism deserves stating precisely because the
manual reads more loosely than the implementation behaves. Tags bind to the
`access-control` **element** that matched the client, not to the netblock in
isolation. `127.0.0.0/8` is its own `access-control` element with no
`access-control-tag` line, so loopback ends up untagged even though `0.0.0.0/0`
covers it numerically — verified on a scratch daemon, where a config carrying
only `access-control-tag: 0.0.0.0/0 "ads"` still answered a loopback query with
the real address. Adding an explicit `access-control-tag: 127.0.0.0/8 ""` line
changes nothing and was dropped as redundant. `127.0.0.1@5335` is therefore the
one path that compares a filtered answer against an unfiltered one without
touching the live filter.

Measured after the cutover, four vantages at once, all for `an.yandex.ru`: a LAN
client over DoT gets no records, a VPN client on plain 53 gets no records, an
external source — a network namespace on `203.0.113.5`, matching no
allow-listed netblock — also gets no records, and the admin port returns the real
`93.158.134.90`. The discriminator is the answer count rather than the status
code, since a blocked name answers NOERROR with an empty section.

`respip` must lead `module-config` (`"respip validator iterator"`) or every
`rpz:` clause is silently inert — no error, no filtering. The obvious way to
scope filtering, `interface-tag` on the listeners, does not work here: the
manual states that any `access-control*:` option overrides all
`interface-*:` options for targeted clients, and a test confirmed it — with
`tags:` set, a tagged listener filtered nothing, while removing `tags:`
filtered on every listener. Client-address tagging is the only mechanism that
survives an `access-control` block, and `define-tag` must be parsed before
anything that references a tag.

The zone order matters and is load-bearing. `rpz.local.` comes first: a
hand-maintained zone generated into the store from two Nix lists, an allow list
emitting `CNAME rpz-passthru.` and a block list emitting `CNAME .`, each for
both the name and its wildcard. A `passthru` in the first zone beats a block in
the second, verified, so that list is the exception mechanism for a false
positive as well as the place to add what upstream misses. It blocks
`adfox.ru`, `vk-portal.net`, `smi2.ru`, `adspynet.com` and `carrotquest.io`,
Russian ad and analytics domains that neither Pro nor Pro++ covers, measured
against both tiers rather than assumed. The allow list carries
`conn-service-eu-04.allawnos.com` and `conn-service-eu-05.allawnos.com`:
HaGeZi entries 54244 and 54246 classify them as OPPO telemetry, but they are
the ColorOS connectivity check, and blocking them makes an OPPO phone fall back
to `www.google.eu`, whose single A record is an edge whose TLS this ISP
blackholes. The phone then reports PARTIAL_CONNECTIVITY and every app claims to
be offline while the network is fine. The passthru only restores half of that
probe pair: measured on 2026-09-02, the phone's `PROBE_DNS` and `PROBE_HTTP`
against `conn-service-eu-04` succeed in 8 ms and 18 ms, while `PROBE_HTTPS`
against `conn-service-eu-05` still times out, because the Akamai edges this
network is handed (`23.196.236.0/24`) accept TCP 443 and never finish the
handshake either. The only HTTPS probe that completes is `www.google.eu`, and
only because the router routes that name through WARP, so that route stays
load-bearing for validation. Unbound never rewrites a zonefile that has
no primary or url, so the store path is safe as a zonefile.

`rpz.ads.` is HaGeZi Pro++, 499 200 rules, fetched by `unbound-rpz-update.timer`
rather than by unbound's own `url:` option. The daemon can download and refresh
a zone itself, and the list ships a usable SOA, but then a bad publish is
activated unvalidated and a stuck HTTP fetch lives inside the DNS daemon. The
unit downloads to a temporary file and refuses to activate it unless the header
carries an SOA and the rule count is at least 300 000; only then does it `mv`
into place and call `unbound-control auth_zone_reload rpz.ads.`, which reloads
without a restart. Any failure leaves the previous
zone serving — observed for real when the first run rejected a good list
because `grep -q` exiting early under `pipefail` turned a broken pipe into a
failed SOA check.

No canary gate. One existed until 2026-09-02 — names that had to stay
resolvable, checked along the whole suffix chain, refusing the zone if any was
blocked — removed at the operator's request. Two consequences worth knowing: a
bad publish now activates behind only the SOA and rule-count checks, and the
gate's own failure mode is gone, where a deliberately blocked upstream name
would have failed every refresh silently and frozen the zone.

Do not reintroduce it as a list of work domains. That was tried on 2026-08-27
as an agenix secret and removed the same day: the router's dnsmasq already owns
that list, and a second copy drifts in the dangerous direction — a new portal
announces itself on the router because work breaks without it, while a stale
canary list just stops protecting.

Blocked names answer NODATA, via `rpz-action-override: nodata` on `rpz.ads.`
only — the override hits every trigger in its zone, so on `rpz.local.` it would
destroy the `passthru` that `localAllow` depends on. NXDOMAIN was
indistinguishable from a name that does not exist, which is the ambiguity that
cost an evening on a phone claiming to be offline. Measured, unbound 1.26.0:
blocked answers `NOERROR` with zero records, nonexistent still answers
`NXDOMAIN`, `rpz-log` writes `rpz-nodata`. Rejected: a local-data sinkhole
(`A 127.0.0.7`) hands out a successful answer, so clients open sockets to their
own loopback and local services receive the traffic, and HTTPS degrades to
certificate errors instead of a clean DNS failure.

Wrongly blocked name, no rebuild needed: `unbound-control rpz_disable rpz.ads.`
kills filtering instantly; `localAllow` emits a `rpz-passthru` in `rpz.local.`
that beats any block in `rpz.ads.` — verified.

The cost is 319 MB resident, up from 33 MB, measured with 499 200 rules loaded.
The host has 31 GiB. Parsing adds a perceptible pause to startup during which
the resolver answers nothing; the figure of about two seconds was measured at
452 190 rules and has not been re-measured at this tier, because the restart
that came with the switch still parsed the previous zone — the new one is
fetched by the timer afterwards. `rpz-log` is on and each
block is journalled with the client address (`rpz: applied [ads] mc.yandex.ru.
rpz-nodata 192.168.1.3@54088`); those lines stay in journald, because Alloy
ships nginx, docker and two journal units to Loki but not unbound.

When something breaks, the escape hatch needs no rebuild and no restart:
`unbound-control rpz_disable rpz.ads.` turns the blocklist off, `rpz_enable`
turns it back on, both verified live.

Scope is wider than it first appears, and an earlier version of this document
got it wrong. The whole LAN is filtered, not merely the encrypted clients,
because the router's chain terminates here: a client asks dnsmasq on
`192.168.1.1:53`, dnsmasq forwards everything general to mihomo on
`127.0.0.1:12344`, and mihomo's only upstream is stubby on `127.0.0.1:5453`,
which speaks DoT to this resolver. mihomo runs `enhanced-mode: fake-ip` with
`fake-ip-filter-mode: rule`, and its filter list ends with `MATCH,real-ip`, so
only the `vpn`, `telegram` and `warp` rule-sets are answered with a
`198.18.1.0/24` placeholder; everything else is resolved for real by us. The
router queries as `192.168.1.1`, which is inside the tagged netblock, so LAN
clients receive the same answer a DoT client gets. Measured through all three
layers after the NODATA change: `mc.yandex.ru` answers NOERROR with zero
records at dnsmasq, and so does the query the interceptor catches for an
unroutable destination, while `example.net` resolves and `nx-test-zzz.invalid`
is still NXDOMAIN. The block signal therefore survives mihomo and dnsmasq
intact rather than being flattened into one of them.

mihomo must stay in that path. Its DNS answers are how proxy routing is decided
for the three rule-sets above, so pointing dnsmasq straight at this resolver
would resolve those domains honestly and route them direct instead of through
the proxy. It also caches positive answers, which is why a newly blocked name
can keep resolving for a while: `mc.yandex.ru` kept returning `77.88.21.119`
through the client path after the RPZ went live, and only a mihomo restart
cleared it, while the same name was already NXDOMAIN one layer deeper at stubby.

Coverage against Russian analytics, measured from a tagged client: HaGeZi Light
blocked 19 of 24 tested names, Pro blocked 22, and the two local additions make
it 24. Blocked by both tiers are `mc.yandex.ru`, `an.yandex.ru`,
`ads.adfox.ru`, `yandexadexchange.net`, `top-fwz1.mail.ru`, `rs.mail.ru`,
`ad.mail.ru`, `tns-counter.ru`, `counter.yadro.ru`, the Rambler counters,
`adriver.ru`, `dmg.digitaltarget.ru`, `openstat.net` and `spylog.com`; Pro adds
`appmetrica.yandex.ru`, `mc.admetrica.ru` and `ads.vk.com`. Nothing in
`yandex.ru`, `mail.ru`, `vk.com`, `gosuslugi.ru`, `sberbank.ru`, `ozon.ru`,
`wildberries.ru`, `avito.ru`, the work portals or `labile.cc` is affected.

DoT uses the ZeroSSL certificate of the apex name `labile.cc`, issued by the
existing HTTP-01 flow for the web vhost of that name. Two non-obvious
constraints govern how it is shared:

- `nginx.service` runs as `User=nginx`, not root, so nixpkgs asserts that every
  consumer can read the certificate. Group `unbound` fails that assertion.
  Hence group `dns-tls`, whose members are exactly the `nginx` and `unbound`
  users, plus `SupplementaryGroups` on the unbound unit and
  `reloadServices = [ "unbound" ]` so renewal reaches it through the existing
  `ExecReload=kill -HUP`.
- Borrowing the apex certificate is what keeps `dns.labile.cc` out of a
  certificate of its own. A separate certificate would need its own HTTP-01
  challenge, and that needs an nginx vhost for exactly that name — the 404 stub
  that port 80 carries. The cost is that the transport authentication name is
  tied to the main site's certificate: if that vhost ever moves off this host,
  DoT must be repointed at whatever certificate stays, and every client's SNI
  changes with it.

The root zone is transferred by AXFR, addressed by IP rather than by name,
because resolving a name would be circular for the zone that provides the
names. Only some sources serve those transfers: measured from this host,
`lax`/`iad.xfr.dns.icann.org` (`192.0.32.132`, `192.0.47.132`) and root servers
`b`, `c`, `d`, `f`, `k` each hand over all 24886 records, while `a` refuses and
`g` — listed in RFC 8806 — has since stopped, exactly as the RFC warns
operators eventually will. ICANN's two transfer hosts are tried first because
they are the designated distribution points; the five roots are fallbacks. Note
that RFC 8806's own example still names `b` as `199.9.14.201`, its pre-2023
address; `170.247.170.2` is the current one and both still answer.

`for-downstream = false` keeps unbound a resolver rather than a root server, as
the RFC requires, while `for-upstream = true` makes it answer TLD delegations
from the local copy and DNSSEC-validate that copy first. `fallback-enabled =
true` means a failed transfer degrades to ordinary recursion instead of an
outage.

## What is deliberately not touched

The host keeps resolving through `dnsmasq` on `127.0.0.1:53`, whose upstream is
the router at `192.168.1.1`. That path carries three things unbound cannot
answer:

- `.lan` names — `modules/external-ip.nix` resolves `external.lan` for the nginx
  whitelist and other consumers
- the `labile.cc` split-horizon record, which maps to `192.168.1.2` on the LAN
  and to the public address from outside
- the router's per-domain VPN policy routing (`server=/domain/vpn-dns#5353`)

Repointing `/etc/resolv.conf` or the dnsmasq upstream at unbound would break all
three. Do not do it.

## Router-side prerequisite

Every port-53 packet leaving any LAN host is redirected into the router's own
dnsmasq, regardless of destination. A query sent to `192.0.2.1` (TEST-NET-1,
unroutable) answered in 0 ms with `aa` set, and asking that address for
`external.lan` returned `93.100.194.40`, a record that exists only on the
router. Behind that redirect a recursive resolver cannot work at all: root-zone
AXFR fails, iterative queries never reach the authoritative servers, and the
interceptor answers without an EDNS OPT record and strips RRSIG, so every signed
zone turns bogus and SERVFAILs. The server's own source address is therefore
returned before the redirect can match.

Until 2026-08-26 the redirect belonged to `adblock-fast`, which injected it
through ubus along with a reject rule for port 853. That package has been
removed: it filtered nothing whatsoever — empty `status` output, no blocklist
artifact anywhere on disk, `/tmp/dnsmasq.d` and `/var/run/adblock-fast` both
empty, and ad domains resolving to real addresses whenever the server's RPZ did
not block them — while costing a 90 KB init script and a luci app. Its one
worthwhile effect now lives in a static file,
`/usr/share/nftables.d/chain-pre/dstnat_lan/10-dns-hijack.nft`:

```
ip saddr 192.168.1.2 udp dport 53 counter return comment "server recursion egress"
ip saddr 192.168.1.2 tcp dport 53 counter return comment "server recursion egress"
udp dport 53 counter redirect to :53 comment "hijack lan plain dns"
tcp dport 53 counter redirect to :53 comment "hijack lan plain dns"
```

Order inside the file is load-bearing: the two `return` rules must precede the
redirects, or the server's recursion is hijacked back into the router and DNSSEC
dies silently. Four static rules cost nothing at runtime, and the hijack is
worth keeping because it is what makes filtering unbypassable — a television or
phone hardcoded to `8.8.8.8` is answered by our chain anyway. Verified after the
change: `dig @8.8.8.8 an.yandex.ru` from a LAN host returns NXDOMAIN and
`dig @8.8.8.8 example.com` returns the real address, both by way of the router.

The 853 reject was deliberately not reproduced. It made every third-party DoT
resolver unreachable from the LAN and protected nothing, since a device speaking
to an external encrypted resolver bypasses filtering regardless of port 853.
`1.1.1.1:853` and `9.9.9.9:853` now accept connections from the LAN again, where
both previously refused.

Apply with `fw4 check && fw4 reload`; `fw4 check` renders the ruleset through
nftables' check mode without touching the running system, so never reload
without it passing. The file lives on the overlay, so it survives reboots and
`fw4 restart`, but not a firmware upgrade unless its path is listed in
`/etc/sysupgrade.conf`, which now names this file and no longer the exemption-only
predecessor it replaced.

## Making the LAN use it

What is actually wired, as of 2026-08-26, is the router's `stubby` — not its
general upstream. The router's dnsmasq runs `noresolv=1` with three routes, and
the general one belongs to `mihomo` on `127.0.0.1#12344`, the proxy's own
resolver: it decides what goes through a proxy, so replacing it with honest
local recursion would send blocked destinations direct. A second route sends the
internal work zones to `192.168.1.2#5353`, which is mailcow's bundled unbound
container answering with the work network's internal `10.x` addresses. Neither
may be repointed here.

What did move is the work-portal branch: the eight suffixes that
dnsmasq routes to `stubby` on `127.0.0.1#5453`, whose first upstream is now
`192.168.1.2@853` with `labile.cc` authentication, Cloudflare kept behind
it as an ordered fallback (`round_robin_upstreams=0`, or the "fallback" would
serve half the traffic). Those answers matched Cloudflare's byte for byte
before the switch, apart from which member of a rotation set came first, and
they now carry DNSSEC validation. The uci recipe and the verification are in
`docs/dns-clients.md`.

Pointing dnsmasq's *general* upstream here is still possible in principle —
longest-suffix matching would keep `.lan` and the policy routes winning — but
it would cost the proxy routing above and make the whole network's DNS depend
on this host. It is deliberately not done.

A single client can also be pointed straight at `192.168.1.2` instead. The
`force_dns` redirect does not stand in the way, because same-subnet traffic is
switched rather than routed and `dstnat_lan` never sees it — measured from
`192.168.1.3`, `dig @192.168.1.2 external.lan` returns NXDOMAIN while the router
answers `93.100.194.40` for the same name. That is the whole trade in one
query: a client wired directly to unbound gets an independent, validated,
ECS-free answer and loses `.lan`, the `labile.cc` split-horizon record and the
per-domain VPN routing.

## Verification

```sh
sudo unbound-control -s /run/unbound/unbound.ctl status
sudo unbound-control -s /run/unbound/unbound.ctl list_auth_zones
sudo unbound-control -s /run/unbound/unbound.ctl stats_noreset | grep authzone
ls -lh /var/lib/unbound/root.zone

dig -p 5335 @127.0.0.1 example.com
dig -p 5335 @127.0.0.1 nlnetlabs.nl +dnssec
dig -p 5335 @127.0.0.1 dnssec-failed.org
dig @10.8.0.1 example.com
```

`list_auth_zones` must show `.` with a serial and `root.zone` must be about
2 MB. `num.query.authzone.up` counts the lookups answered from that local copy
instead of from the root servers. The `ad` flag must be present on
`nlnetlabs.nl` and `dnssec-failed.org` must be SERVFAIL; SERVFAIL on *both*
means the router exemption is gone.

Confirming that the exemption stayed surgical: from the server,
`dig @192.0.2.1 example.com` must time out, while the same query from any other
LAN host must still return an answer.

Answering "is this name in the blocklist" from any client, which is the whole
point of the NODATA action:

```sh
dig +noall +comments +answer @192.168.1.1 mc.yandex.ru
```

`NOERROR` with no answer records means the ads zone blocked it. `NXDOMAIN`
means the name genuinely does not resolve, or that `rpz.local.`'s own block
list caught it — that zone carries no action override, so `localBlock` still
answers NXDOMAIN and stays distinguishable from an upstream block. To see
which zone acted, compare against the untagged admin port, where no RPZ
applies: `dig -p 5335 @127.0.0.1 mc.yandex.ru` returns the real addresses.
