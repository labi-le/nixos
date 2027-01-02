# litellm proxy on `server`

`modules/litellm/default.nix`. Two containers on one docker network:
`litellm-db` (`postgres:17`) and `litellm`
(`ghcr.io/berriai/litellm@sha256:a9c487ffaaa8f941fde76ddedb7535e258a1b9468190e8fdecf1127e39c455c2`),
published as `127.0.0.1:27015` and proxied by `llm.labile.cc`. Keys, spend and
models live in PostgreSQL, not in the container, so they survive restarts,
rebuilds and image updates.

omp, maki and jcode reach the gateway. omp uses provider `llm-labile`
(`discovery.type = "litellm"` over `https://llm.labile.cc/v1`, declared only
on hosts that receive the scoped key in `llm-labile-env`), so interactive turns
shuffle across the accounts and
its roster, limits and prices come from the proxy's own metadata rather than
from a list here, and an OpenAI-backed group is dispatched over the Responses
route; it also authenticates against `byesu`, `plusvibe`, `closerouter` and
`refuseless` directly. maki reaches the same gateway through
`modules/maki/lua/llm_labile.lua` (`llm-labile-cc`, `LLM_LABILE_API_KEY` from
`/run/agenix/llm-labile-env`). jcode reaches it as provider
`llm-labile-deepseek` in `modules/jcode/providers.nix`
(`https://llm.labile.cc/v1`, `api_key_env = "LLM_LABILE_API_KEY"`,
`env_file = "llm-labile.env"`, `model_catalog = true`, declared only when
`llm-labile-env` exists), with `deepseek-v4.1-flash` as its default route on
hosts that receive the secret;
its metadata rows come from `import ../litellm/models`, one per non-audio chat
group, so a new group appears in jcode's `/model` picker without an edit there.
Hosts outside the secret's recipients (fx516) get no `llm-labile-deepseek` provider and
jcode keeps the direct `opencode-go` default. jcode also declares `byesu`,
`closerouter`, `plusvibe`, `refuseless` and the keyless `inkling` profile
(`http://pc:8195/v1`, `inkling2-mini-ie`, 262144 context, text and image
input).

## Model groups

Groups are data, not code: `modules/litellm/models/<group>.nix` holds one
group's upstream id, costs and capabilities, `models/default.nix` expands each
group into one deployment per account key, `config.nix` is the rest of the
generated `config.yaml`, and `default.nix` keeps the NixOS side (secrets,
containers, units). Adding a model is one new file under `models/`.

One pool group is served from `https://opencode.ai/zen/go/v1` over the seven
account keys; a second, `opencode-go-pool`, was a rename shim deleted on
2026-10-11, and every free row — `beam-free` and `longcat-2.5-preview-free` on
the Go plan, `deepseek-v4.1-flash-free`, `space-bunny-free` and
`muse-spark-1.2-contributor-free` on the Zen tier — was removed on 2026-10-18
together with the client-identity bypass that carried them. `step-5-preview`
was removed the same day, so no group in this catalog has an upstream that
gates on the OpenCode client footprint and every remaining group is priced:

- `deepseek-v4.1-flash` — the seven-account pool of `openai/deepseek-v4.1-flash`
  deployments, renamed from `opencode-go-pool` on 2026-10-10. The old name
  outlived the rename twice and is now gone entirely: first as a
  `router_settings.model_group_alias`, then — after the alias turned out to be
  load-bearing — as a real third group
  (`models/opencode-go-pool.nix`, a one-line import of the canonical record with
  `name` overridden) so that the two client keys scoped to it kept working:
  `vanya` (`omp/18.4.4`) and `anyouh` (`opencode/latest/2.0.25/cli`, sending the
  old name every few seconds). Both were deleted the same day and those keys were
  rescoped to `["deepseek-v4.1-flash"]`, so their clients only have to name the
  canonical model. Until they do they get
  `400 /chat/completions: Invalid model name passed in model=opencode-go-pool`
  with the master key, and `403 The requested model 'opencode-go-pool' is not
  available for this key` with a key scoped to a group.

Every remaining deployment takes the Responses route natively: the pool group
is `openai/deepseek-v4.1-flash`, and the three `chatgpt` groups declare
`mode = "responses"` and answer both routes, the chat one bridged up by
litellm. Transport is therefore a property of the gateway's catalog, not of
each client: omp discovers every `openai/…` group as Responses and needs no
per-model pin, and `modules/omp/default.nix` carries no model names at all. The
one exception is `mimo-v2.6-pro`, a single `xiaomi_mimo/` deployment whose
upstream implements `/v1/chat/completions` only, so that group is chat-native
and carries no `mode`. A manual `GET /health` still marks the three `chatgpt`
groups unhealthy for their own reason (`Input must be a list`); routing is
unaffected as long as `background_health_checks` stays off.

A model name is a contract with every client that sends it, and the alias
mechanism hid how hard it is to withdraw: `model_group_alias` resolved *before*
the key-permission check and appended its target to the candidate names
(`_can_object_call_model`), so a key scoped to `["opencode-go-pool"]` answered
`200` for `opencode-go-pool` and `403` for `deepseek-v4.1-flash` (measured
2026-10-10), while a key scoped to the canonical name could call the group
through either name. Nothing in the config said two live keys depended on the
old name — the evidence lives in `LiteLLM_VerificationToken.models` and in the
spend log's `model_group` column, and `GET /v1/models` answers it per key in one
call. With the alias gone each group name is exclusive: a key scoped to one
group answers `403` for the other and `400` for a name no group carries.

The pool group's deployments carry `model_info.opencode_usage_metered = true`,
and the pool-usage callback benches
*every* metered deployment that shares an exhausted account key
(`metered_deployments_by_key` skips only the ones flagged `false`): one rule for
the accounts, which is what keeps the pool protected. Every group is priced, so
every deployment is metered; the `/v1/usage` snapshot keeps its
`provider: opencode-go-pool` label because it names the account pool, not a
model group.

Error-driven cooldown is off for every deployment, the pool included:
`models/default.nix` gives them all `model_info.cooldown_time = 0` (the
`metadata` default), so no timeout, 429 or 5xx ever takes an account out of
rotation. Silence is answered with a retry instead. The walk is bounded by one
number in `config.nix`: `router_settings.max_fallbacks = 2`. Every pool
deployment declares `num_retries = 0`, so the router's own retry loop never
runs and the attempts are `1 + max_fallbacks` — three per client request, each
one capped by the stream gate below. `router_settings.num_retries` does not
enter that count: a deployment-level value wins over it, and all ten catalog
deployments set one, so the field is absent rather than left to mislead.
Measured 2026-11-10 on an isolated router carrying the deployed shape against
stall-only upstreams: three attempts on three distinct account keys, 45.8 s for
a 2-token prompt and 90.1 s for a 50k-token one, with the *next* request getting
its own three attempts instead of a `RouterRateLimitError`. The bound is the
pool's: the `chatgpt` groups are single-deployment, where weighted failover has
nothing to re-pick, and their own `num_retries = 2` plus the SDK's
`aresponses_with_retries` layer measured nine POSTs for one stalled
`/v1/responses` request — pre-existing, and the retries are the only protection
a one-upstream group has.

Before that bound the same shape walked one attempt per account key — five
measured against a 408-only upstream with the previous `num_retries = 30` and
no `max_fallbacks`, because the repeat comes from weighted failover, not from
the router's retry loop. 408 is retryable, so
`_deployment_ids_to_skip_on_retry` excludes nothing and the failover keeps
re-picking. The recorded pool timeouts fit that shape: single attempts dominate
(the 60.3 s rows under the 60 s `stream_timeout`), 122.8 and 123.2 s are two,
and the 2026-11-05 19:0x `aresponses` records ran against `stream_timeout = 180`
— their own message reads `Timeout passed=180.0` — at 182.2, 362.9, 542.4 and
862.4 s, one to about five attempts. The 901.9 s record is a non-streaming
request that sat out the 900 s `timeout` instead.

A 600-second cooldown over every exception was an amplifier, not a protection.
On 2026-10-11 zen/go answered `429 … Upstream request failed: Endpoint is
unavailable.` (the string is zen's; it appears nowhere in the litellm image) for
all four account keys at once, a *single* client request walked all four and
benched all four, and the group then answered `RouterRateLimitError ... All
deployments for selected model are in cooldown` for the rest of the window even
after zen recovered: 4 137 such records that day against 262 real upstream
failures (161 `RateLimitError`, 66 connection errors, 23 `APIError`, 7
`BadRequestError`, 4 5xx, 1 access denied), in bursts of up to 1 588 an hour.
Two things were wrong there, not the idea. The window:
`CooldownCache.get_min_cooldown` returns the *configured* value, not the time
left, so `Try again in 600 seconds` read 600 with one second remaining. And the
trigger: a bench keyed on exceptions turns an upstream wobble into a proxy
outage. Shrinking the window to 120 s and keying it on timeouts alone was tried
on 2026-11-07…10 and produced exactly that at the smaller scale: at 15:34 UTC on
11-10 one request with an 11 841-token prompt was abandoned by the gate three
times (55.8 s), each timeout benched its account, the next two requests finished
off the remaining keys, and `anyouh` and `labile` got `429 all_deployments_in
cooldown` with `retry-after: 120 s` while the upstream was answering other
requests in the same minute. That is why nothing benches on errors now.

Silence is the failure worth reacting to. zen/go withholds response headers
until the first token, so litellm's streaming timeout is really a
time-to-first-token budget — and its only knob, `litellm_params.stream_timeout`,
also governs the gap between chunks. Measured 2026-11-07 against zen/go with one
pool key: 1.85 s to first byte at 2k prompt tokens, 10.3 s at 40k, 26.0 s at
160k, and the largest gap inside a 14-second stream was 1.47 s. A flat 60 s got
both ends wrong: a stalled account held a request for a full minute per attempt,
while 200k-token prompts were killed mid-prefill.

`modules/litellm/stream-gate.py` gates each pool attempt at a fixed silence
budget: 15 s for the first and second attempts, 20 s for the third and fourth,
then 25 s for every later attempt. An expired attempt moves to the next healthy
account; when a round has no healthy account left, the wrapper starts another
round and repeats until the request succeeds or the client disconnects. Budgets
do not scale with the prompt: a typical first byte sits far inside them
(10.3 s at 40k), and the slow tail in production is usually a stalled
connection. A cold 160k prompt measured 26.0 s, past the 25 s cap, so it is
retried; if every account stays that slow the request never finishes, as noted
below. Fatal upstream errors (4xx except `408` and `429`, context window, auth)
stop the request instead of starting another round.

Two resolution points need patching, and missing either one leaves most traffic
ungated: the chat route goes through `Router._get_stream_timeout`, while
`/v1/responses` (10 264 of the pool's 13 809 requests over 2026-11-04…07,
measured in `LiteLLM_SpendLogs.call_type`) resolves through
`litellm.passthrough.timeout_utils.resolve_llm_passthrough_timeout`, which the
router imports by name inside the call, so patching the module attribute is
enough. A client that sets its own `stream_timeout` (body field or
`x-litellm-stream-timeout` header) is left alone, and so is every deployment
without the `x-opencode-session` header, which keeps the gate scoped to the
pool. A deployment that declares no `stream_timeout` is capped by the gate alone
instead of falling through to the 900 s `timeout`; a non-numeric value is
treated the same way.

The wrapper repeats `Router.async_function_with_fallbacks` for the pool group:
each round resets the failed-account exclusions and sets `max_fallbacks` in the
request kwargs to 32, so litellm can walk every healthy account in one round.
Accounts benched by the poller stay out because they live in litellm's cooldown
cache, which the wrapper never clears; `router_settings.max_fallbacks: 2` stays
as the setting for other model groups.

`general_settings.cancel_on_disconnect` belongs with the gate. Litellm only
notices a dropped streaming client when it writes a chunk, which never happens
while every attempt is waiting for headers, so without the flag an abandoned
request kept cycling accounts.

Mid-stream silence is not replayed: after the first chunk, a gap over the
budget ends the response with an SSE `error` event and the partial answer is
lost. Litellm's streaming failover does not cover a response already open.

A cold prompt that needs more than 25 s on every account does not finish; it
starts rounds until the client gives up. That trade is deliberate: the budgets
are short because the observed tail is stalled connections, and the retry is
cheaper than holding one account for a minute.

Measured on an isolated proxy carrying the deployed config shape, four pool
accounts against stall-only upstreams: four stalled accounts and then a fast one
answer at 71.2 s (15+15+20+20 plus the fast reply); four upstreams answering
after 18 s answer at 48.2 s (two 15 s attempts, then the 20 s attempt finishes
at 18 s); five immediate `429 overloaded` replies and a fast sixth finish in
0.42 s across two rounds; cancelling the client during a stalled request stops
further attempts. The `/v1/responses` route took 70.3 s on the four-stall
scenario.

Quota protection is the poller's, and it survives: `exhausted_window()` benches
a key whose window is `rate-limited` or at `OPENCODE_USAGE_LIMIT_PERCENT`
(100, set in `modules/litellm/default.nix`) by calling
`cooldown_cache.add_deployment_to_cooldown` directly, with
`OPENCODE_USAGE_COOLDOWN_SECONDS` (600) as its window rather than the
deployment's `cooldown_time` — verified with `cooldown_time = 0` on every
deployment, where a bench added by hand kept that account out of 40 consecutive
requests (0 served) while the other three took 14, 15 and 11.

The threshold sits at full quota on purpose. A 95 % bench left a reserve that
looked free but was paid for in real allowance: the percentage is an integer and
the poller only sees it every 120 s, so 95 % meant ~5 % of a monthly window
burned unused until the reset, which on this pool is days. What that reserve
bought was the absence of provider 429s; the router already absorbs them —
`enable_weighted_failover` walks the other keys and with exactly one account
exhausted all 40 measured requests still succeeded. The remaining exposure is a
request that lands on the exhausted key paying one extra attempt, and the
provider's own `rate-limited` status benches the account on the next poll.

The allowance itself belongs to the account key, not to the proxy and not to the
group: the four keys report their own percentages and their own reset instants —
2026-10-11, `rolling` 4/9/12/9 %, `weekly` 51/50/51/50 %, `monthly` 36/73/73/75 %
resetting `2026-11-02T20:30` for the first key against `2026-10-28T23:15`…`23:51`
for the rest — so each key is its own bucket and the pool multiplies the
allowance by five. `https://opencode.ai/docs/go/` sets the metered models'
limits as a monthly dollar amount per model, spent as 5-hour 20 %, weekly 50 %,
monthly 100 % of it. Every remaining group carries such a plan quota — the free
rows and `step-5-preview` are gone, and `metered = false` no longer appears in
the catalog — so one rule covers them all. Exactly two
429 flavours came back from zen/go for the group, and they differ in scope. `Upstream request failed: Rate
limit exceeded. Please try again later.` — 10 records, all on one account key
(`08d8ea64…`, 2026-10-11 06:03:03…06:03:19) while the other three kept
answering — is a per-key throttle. `Upstream request failed: Endpoint is
unavailable.` — 87 records across all four keys (44/18/13/12) — is zen's own
upstream failing, which no extra key can route around. The paid group took no
limit 429 at all: its upstream failures were two 5xx, seven connection errors
and seven `BadRequestError`s, and every client-visible 429 it produced was the
cooldown record described above.

Capabilities live in the group files and are declared from measurements rather
than from a catalog: `maxInputTokens`, `maxOutputTokens`, `supportsVision`,
`supportsFunctionCalling` and `reasoningEffortLevels` become the group's
`model_info`, and litellm republishes them on `GET /model_group/info`
(`/v1/models` stays OpenAI-shaped and carries ids only) with `max_*_tokens`
taken as the maximum across the group's deployments. Measured 2026-10-10
against `zen/go` with a pool key: both models answer a 300k-token prompt
(300 036 / 300 017 prompt tokens), both describe an image sent as a data URI or
an https URL, both return `tool_calls` for a tools request, and every declared
level is accepted — except `none` on `step-5-preview`, which answers `400
Reasoning is mandatory for this endpoint and cannot be disabled`, so that group
declares six levels. `none` on `deepseek-v4.1-flash` really does switch
reasoning off (0 reasoning tokens, against 73–234 for the other six levels), and
the proxy forwards `reasoning_effort` untouched — `drop_params` does not cover
it, so a rejected level reaches the client as `litellm.BadRequestError` instead
of being silently dropped. `max_output_tokens` (384 000 / 65 536) is the one
number taken from models.dev and not probed here.

Prompt caching is the upstream's, not the proxy's: litellm only forwards the
request and prices the result from `cache_read_input_token_cost` (6.0e-9 against
3.0e-7 fresh input). Measured 2026-10-10 through this proxy with a 20 043-token
prompt: the first call reports `cached_tokens: 0` and costs $0.0060609, the next
ones report `cached_tokens: 19968` and cost $0.000190308 (32x less). The cache
is per deployment and account. Measured 2026-12-30 across 68 525
`deepseek-v4.1-flash` requests from 2026-12-18 to 2026-12-30: consecutive
turns on the same pool deployment within 10 minutes hit 97.88% cache (4 204
average uncached tokens), while switching to a cold account dropped to 48.92%
(22 840 average uncached tokens); same-account idle gaps past 5 minutes
dropped from 96.7% (2 to 5 min) to 84.8% (5 to 10 min).

Rejected: LiteLLM 1.108.33 built-in `model_group_affinity_config`
(`DeploymentAffinityCheck`) runs before `_excluded_deployment_ids` in
`router.py`, so a 15 s `stream-gate.py` timeout on the pinned account empties
the candidate list and aborts failover. `modules/litellm/pool-affinity.py`
patches `Router.async_get_healthy_deployments` and
`Router._async_get_available_deployment` after cooldown and exclusion
filtering, pinning `(model_group, caller, session_id)` for 600 s and rebinding
on failover. On a miss or rebind it narrows candidates to the lowest-load band
from per-deployment window percents published by `opencode-usage.py` plus
active pin counts, while hits stay on the pinned deployment.

The proxy's own response cache is deliberately off: `GET /cache/ping` answers
`503 Cache not initialized. litellm.cache is None`, because an agent's prompts
are unique enough that an exact-match cache would only add staleness.

## ChatGPT subscription groups

Three groups — `gpt-6-astra`, `gpt-6-luna` and `gpt-6.1-sol` — are served from a
ChatGPT subscription of one account (`d74f3468-…`), not from the six-account
OpenCode Go pool: each is a single deployment of litellm's own `chatgpt/`
provider, which speaks to `https://chatgpt.com/backend-api/codex` with the
Codex-CLI client id and Codex headers. The catalog names the provider per group
(`provider = "chatgpt"` against `"opencode-go"`), and `models/default.nix`
expands only the pool groups into `poolSize` deployments: these have one
deployment each, no `api_base` and no `api_key` — the provider owns both — and
`model_info.mode = "responses"`, which is the surface the backend really
implements. `/v1/chat/completions` is bridged to it by litellm, and that bridge
is what our chat-completions-only clients call.

Auth is a device-code flow litellm runs by itself, lazily, on the first request
that needs the provider, so a `chatgpt/` model is uncallable until somebody
signs in:

1. `docker logs -f litellm` shows `Sign in with ChatGPT using device code:
   1) Visit https://auth.openai.com/codex/device 2) Enter code: XXXX-XXXXX`.
2. Open that URL, sign in, enter the code.
3. The request that was waiting completes, and litellm writes `auth.json`
   (`access_token`, `refresh_token`, `id_token`, `account_id`) to
   `~/.config/litellm/chatgpt`, mounted from `/var/lib/litellm-chatgpt`
   (root-only, `tmpfiles` `0700`). It then refreshes the access token with the
   stored refresh token; only a dead refresh chain asks for a code again, and
   that again needs a human.

The request path never touches the network for auth. `chatgpt-guard.py` is
installed as a worker startup hook and replaces
`Authenticator.get_access_token` with a read of `auth.json`: a stored token
whose `expires_at` lies in the future is returned as is, anything else raises
`GetAccessTokenError` and the call answers `401`. Stock litellm instead
refreshes inside `validate_environment`, which runs synchronously on the event
loop, and on a dead refresh chain it falls through to the device-code login,
whose poll sleeps in five-second steps for up to fifteen minutes. Measured
2026-11-06: one such login froze the whole proxy from 16:02 to 16:20 - every
model group answered nothing, Angie logged `499` for the clients that gave up,
and a 122k-token deepseek call that was already in flight waited 1117 seconds
for its first token.

`litellm-chatgpt-token.service` (every 5 minutes, `chatgpt-token.py`) owns the
token now. It refreshes against `auth.openai.com/oauth/token` once
`expires_at` is within an hour, and otherwise probes `wham/usage` with the
stored access token: `200` publishes `litellm_codex_token_valid 1`, `401`
refreshes and re-probes, `403` is the region block described below and is left
alone. A refresh the provider rejects (`400 invalid_refresh_token…`,
`401 refresh_token_reused`) leaves the file untouched, publishes
`litellm_codex_token_valid 0` and exits non-zero; that is the case a person
signs in again:

    systemctl start litellm-chatgpt-login
    journalctl -fu litellm-chatgpt-login

The unit runs `chatgpt-token.py --login`: it asks for a device code, prints
the URL and the code to the journal, polls in its own process, and writes
`auth.json` when the code is answered. Nothing blocks the proxy while it
waits, so ChatGPT groups answer `401` and every other group keeps serving.

Refresh tokens rotate on every exchange but the old ones stay valid, measured
2026-10-27: a token superseded three exchanges earlier still answered `200`.

The router health-checks the new deployments as it loads them, so the first
rebuild that adds these groups asks for a code at startup and **blocks the
whole proxy** until the code is answered — `/health/readiness` and every other
route wait with it, and `llm.labile.cc` answers `502` meanwhile. Do the login
right after that rebuild. Afterwards the token lives in the volume and survives
`make switch` (measured 2026-10-11: the container was recreated, kept the same
`auth.json`, and answered without a second sign-in).

Which models the subscription serves is not what litellm's cost map lists, and
the map is what the first pass over this catalog was built from: it declares 14
`chatgpt/` models, the newest of them the `gpt-5.6-*` three, so enumerating the
map finds those and misses everything newer. The authority is the provider's own
catalog — omp reads the same backend and prints it with
`omp models openai-codex --json` — and under prolite it listed exactly seven
ids:

| group | max input | max output | effort levels | price per 1M in/out |
| --- | --- | --- | --- | --- |
| `gpt-6-astra` | 922 000 | 128 000 | `low`…`max` | $10 / $50 |
| `gpt-6-luna` | 872 000 | 128 000 | `low`…`max` | $0.10 / $0.50 |
| `gpt-6.1-sol` | 922 000 | 128 000 | `low`…`max` | $2 / $10 |

Plan state, measured 2026-10-27: the prolite subscription lapsed at 11:59:34
UTC and the refreshed token reports plan `free`. Only `gpt-6-luna` still
answers `200`; `gpt-6-astra` and `gpt-6.1-sol` return the `400 … not supported
when using Codex with a ChatGPT account` below, the same answer as an id the
plan does not carry. On that plan `gpt-5.6-luna` and `gpt-5.6-terra` answer
`200` as well, and the Codex window is 30 days
(`x-codex-primary-window-minutes: 43200`) instead of the weekly one. The
catalog follows the plan too: `/backend-api/codex/models` answers
`{"models":[]}`, so ids have to be probed one by one. `omp models
openai-codex --json` is empty for a second, unrelated reason: omp's own login
for this account expired 2026-10-13 and has not been renewed.

The five the catalog does not carry are deliberate: `gpt-6-sol` (872 000) is the
6.0 tier `gpt-6.1-sol` already covers, and `gpt-5.6-luna`, `gpt-5.6-sol`,
`gpt-5.6-terra` and `gpt-5.5` were never exposed under the prolite plan
(measured 2026-10-11; the free plan serves the two 5.6 models again, per the
plan note above). Any id outside those seven is
refused with `400 The '<model>' model is not supported when using Codex with a
ChatGPT account` — `gpt-5.3-codex` and `gpt-5.4` that the cost map does know,
and names that look newer but do not exist such as `gpt-6-terra` and
`gpt-6.1-luna`.

All three answered non-streamed and streamed `/v1/chat/completions` under
prolite (measured `pong` from each, 2026-10-11), returned `tool_calls` with
`finish_reason: tool_calls`, and take `low`, `medium`, `high`, `xhigh` and
`max`; the backend also tolerated
`none` and `minimal` on the 5.6 tier, but the provider's catalog declares those
five, so the groups declare those five. `usage` carries `reasoning_tokens` and
cached prompt tokens, and the prompt overhead is the Codex system instructions —
~1.6k tokens for a one-word answer, most of them cacheable.

Pricing comes from the provider's catalog, not from litellm's cost map, which
has no entries for these models at all; the three fields per group are
`inputCostPerToken`, `outputCostPerToken` and `cacheReadInputTokenCost`, taken
from the rates the subscription reports as `fixed` with `cacheWrite` at zero
(`gpt-6-astra` 1.0e-5 / 5.0e-5 / 1.0e-6, `gpt-6-luna` 1.0e-7 / 5.0e-7 / 1.0e-8,
`gpt-6.1-sol` 2.0e-6 / 1.0e-5 / 1.0e-7). Before those fields were set every call
was priced at zero and the spend log recorded `$0`; now the same one-word call
lands in `LiteLLM_SpendLogs` at `0.003324` on a cold prompt and `0.0006488` on a
cached one, and the response headers break it down — `x-litellm-response-cost
-input: 0.000458` (229 fresh tokens at 2e-6), `-cache-read: 0.0001408` (1 408
cached at 1e-7) and `-output: 5e-05` (5 tokens at 1e-5) — which is the
arithmetic above exactly. That cost is what consumes a key's budget, and it is
what makes the subscription's usage visible at all: the flat plan itself bills
nothing per call.

The provider mirrors every Codex response header back as `llm_provider-*`,
including the quota windows (`x-codex-primary-used-percent`,
`x-codex-primary-window-minutes`, `x-codex-turn-state`) and a `set-cookie` that
is ~900 bytes on its own; nginx's default header buffer is 4k and too small for
that set, so the vhost's `/` location sets `proxy_buffer_size 16k` with
`proxy_buffers 8 16k`. Without it every non-streamed call answers `502 Bad
Gateway` from Angie while litellm's own log says `200 OK` — the proxy never sees
the reason because the error is raised while reading response headers.

Two traps outside the repo's own state:

- Container DNS. `auth.openai.com` has to resolve through the router
  (`--dns=192.168.1.1` in the container's `extraOptions`): the host resolves
  through the local resolver, which answers a `198.18.1.0/24` fake-IP for the
  `vpn` rule-set (see `docs/dns-resolver.md`) and routes the connection through
  the router's tunnel, while Docker's generated `8.8.8.8` fallback answers the
  real Cloudflare address, the request leaves from the household address, and
  OpenAI refuses it with `403 {"error":{"code":
  "unsupported_country_region_territory"}}`. Measured from one container:
  `1.1.1.1` → `104.18.41.241` → `403`, `192.168.1.1` → `198.18.1.210` → `200`.
  `10.8.0.1` does not answer a container at all.
- The responses→chat bridge drops what it cannot parse:
  `litellm.APIConnectionError: ChatgptException - Unknown items in responses API
  response: []`, roughly one call in three when the backend answers with
  reasoning but no visible output item (seen at `low` and `medium` on `gpt-5.5`
  and `gpt-5.6-sol`, absent on retry). `retries = 2` in the three group files
  exists for it — a retry hits the same single deployment, which is why these
  groups carry a retry count while the pool groups deliberately carry none.

## Xiaomi MiMo group

`mimo-v2.6-pro` is one deployment of litellm's own `xiaomi_mimo` provider
(`modules/litellm/models/mimo-v2.6-pro.nix`), not an OpenAI-compatible client of
someone else's gateway. The provider's default base is
`https://api.xiaomimimo.com/v1`; this group overrides it to
`https://token-plan-sgp.xiaomimimo.com/v1`, the Singapore Token Plan endpoint
the key was issued against, and authenticates with `XIAOMI_MIMO_API_KEY` from
`secrets/xiaomi-mimo-env.age` (server-only, mounted as an environment file next
to the pool keys). The two credentials are unrelated: the MiMo key is a Token
Plan seat and does not answer for `opencode.ai`.

Measured 2026-10-20 against that endpoint with the plan key:

- `POST /v1/chat/completions` answers non-streamed and streamed, returns
  `tool_calls` with `finish_reason: tool_calls`, and describes an image sent as
  a data URI, so the group declares vision and function calling.
- reasoning arrives in a separate `reasoning_content` field and is counted as
  `completion_tokens_details.reasoning_tokens`; `reasoning_effort` accepts
  `none`, `low`, `medium` and `high` (`minimal` and `xhigh` answer `400
  Param Incorrect … must be one of 'none', 'low', 'medium' or 'high'`), and
  `none` really switches it off (0 reasoning tokens, no `reasoning_content`).
  The group declares exactly those four levels.
- `max_tokens` above 131 072 answers `400 … This model supports at most 131072
  completion tokens`, and a 300 013-token prompt was accepted, matching the
  vendor's 1M context.
- prompt caching is upstream: a repeated 50k prompt reported
  `cached_tokens: 49920` and a 300k one `cached_tokens: 149888`.

Prices and the two token limits come from litellm's cost map, whose
`xiaomi_mimo/mimo-v2.6-pro` entry cites the vendor's pay-as-you-go page:
4.35e-7 input, 8.7e-7 output and 3.6e-9 cached input per token, 1 048 576 input
and 131 072 output. The deployment carries `cooldown_time = 0` and no retries,
because one deployment per group means a retry only repeats the same upstream
call and a bench would empty the group.

A key scoped to the five OpenCode/ChatGPT names answers `403` for
`mimo-v2.6-pro` until its scope is extended with `POST /key/update`; the master
key reaches it immediately.

## The client session header

OpenCode Go asks every client for a stable per-conversation
`x-opencode-session` ("so we can optimize routing and prompt caching"). The
deployments send a deterministic per-account UUID in `extra_headers`, so the
header is never missing, but it is the same value for every conversation that
account serves. `modules/litellm/opencode-session.py` (mounted at
`/app/opencode_session.py` and registered as the second
`LITELLM_WORKER_STARTUP_HOOKS` entry) covers `/v1/responses` (`aresponses`) as
well as chat completions. It reuses a `litellm_session_id` that was not
generated by litellm and the session headers `x-litellm-session-id`,
`x-session-id`, `session-id` and `x-claude-code-session-id`, and it replaces
`x-opencode-session` with the client's own value when the client sends one.
When a multi-turn client sends no session header (`maki`, `maksut`), it derives
a caller-scoped UUID from the first system and user messages and stamps
`litellm_session_id`, so SpendLogs and `pool-affinity.py` share it. With none of
those present, the per-account UUID stays.

Two mechanisms were tried and only one works, measured 2026-10-11 on an isolated
litellm instance of the same image with an echo upstream, the same config shape
and the same plugin file:

- `general_settings.forward_client_headers_to_llm_api = true`, the documented
  way to pass client `x-*` headers upstream, changed nothing here: with it on
  and no plugin, the echo still received the deployment's `extra_headers` value
  for a request that carried `x-opencode-session`. It would also forward *every*
  client `x-*` header, not just the session.
- Setting `data["extra_headers"]` from a `CustomLogger.async_pre_call_hook`
  does reach the provider and wins over the deployment's `extra_headers` for
  that request. `data["headers"]`, the key the forwarding path writes, is inert:
  a first version of the plugin used it and the echo never saw the value.

On the probe, a request carrying `x-opencode-session:
REAL-CLIENT-SESSION-XYZ` arrived upstream as exactly that, and a request without
it arrived as `DEPLOYMENT-FALLBACK-UUID`. Live, `GET /v1/usage` reports
`sessions` (`client`, `derived`, `fallback`) and `affinity` (`hit`, `miss`,
`rebind`), which is how to tell whether a given client sends the header and
whether pool pins hit.

## Why containers instead of `services.litellm`

The nixpkgs package cannot talk to a database at all, in three separate ways:

- prisma-client-py needs a generated client, which the package never ships:
  `prisma.Prisma()` →
  `RuntimeError: The Client hasn't been generated yet, you must run 'prisma generate'`;
- engines have no NixOS build: `prisma --version` →
  `Precompiled engine files are not available for nixos … linux-nixos/schema-engine.sha256 - 404`;
- the versions are locked together: prisma-client-py 0.15.0 pins CLI `5.17.0`
  and engine `393aa359c9ad4a4bb28630fb5613f9c281cde053`, while nixpkgs ships
  only `prisma-engines_6` and `prisma-engines_7` (7.8.0).

The upstream image carries the prisma CLI at
`/opt/prisma/binaries/node_modules/.bin/prisma` and applies migrations during
startup, so the DB path works unmodified.

Rejected: fetching 5.17 engine binaries as fixed-output derivations and
running `prisma generate` ourselves (client/engine version match is a coin
flip); an nginx-level static token with no database (no expiry, budget or
revocation).

Measured 2026-10-01: the `main-stable` tag contained LiteLLM 1.103.2, while
the native nixpkgs package it replaced was 1.89.0.

The image is pinned by digest, not by tag. On 2026-10-21 the `main-stable`,
`main-latest`, `latest` and `v1.107.0` tags briefly resolved to a malicious
1.107.0 build (`sha256:1bbcb144…`, credential stealer with a `cook.pth`
startup hook); a digest pin makes retagging irrelevant. The pinned digest is
the amd64 manifest of `v1.108.33`, the 1.108 LTS patch line (2026-12-18
build, image env `LITELLM_RELEASE_TAG=v1.108.33`), carrying the 2026-12-18
advisory fixes `GHSA-6g5v-v6mm-qqfv`, `GHSA-w3rf-r5cc-8jcg`,
`GHSA-9wxp-g93x-vmcv` and `GHSA-p8hg-wgxh-3m7x`. The 1.114.0 image is not
used: its Rust `Router` no longer defines `_get_stream_timeout`,
`async_function_with_fallbacks` or `set_model_list`, which
`modules/litellm/stream-gate.py` and `modules/litellm/reasoning-params.py`
patch at worker startup. To bump, resolve the new amd64 digest
(`docker manifest inspect`), check the version it reports, then update the
`image` line and `make switch`.

The 1.108 LTS line lacks
[#48953](https://github.com/BerriAI/litellm/pull/48953), so streamed chat
completions from an OpenCode deployment (upstream `usage.cost: 0`) were logged
at $0. `modules/litellm/stream-cost.py` runs as a worker startup hook and
recomputes the stream cost from the deployment's custom rates before the spend
log is written.

## Key lifecycle

The admin key is `LITELLM_MASTER_KEY` in `secrets/litellm-env.age`, deployed
as `/run/agenix/litellm-env`. Everything below was verified against the
deployed proxy on 2026-10-01, LiteLLM 1.103.2.

Create — the response contains the key exactly once and the API will never
show it again, so capture it before the shell prints anything else:

```
curl -sX POST https://llm.labile.cc/key/generate \
  -H "Authorization: Bearer $MASTER" -H 'Content-Type: application/json' \
  -d '{"key_alias":"friend","duration":"365d","models":["deepseek-v4.1-flash","step-5-preview","gpt-6-astra","gpt-6-luna","gpt-6.1-sol"]}'
```

`models` is the whole scope: a key can call exactly the groups listed, and an
unlisted group answers `403 key_model_access_denied`. Both live client keys
(`anyouh`, `vanya`) carry the five names that existed on 2026-10-11, when
`step-5-preview` was added to them with `POST /key/update` — same shape as
above, with the key hash from `GET /key/list?return_full_object=true` instead of
a plaintext key, which is the only identifier left once the key itself has been
handed out. A scope is frozen at the names it lists: the two free rows added on
2026-10-16 answer `403` for those keys until somebody extends their scope the
same way.

Extend or shorten — `duration` sets the expiry to *now + duration*; it does
not add to the existing expiry. Measured: a key created with `duration: 1d`
and updated with `duration: 30d` moved from `now+1d` to `now+30d`.

```
curl -sX POST https://llm.labile.cc/key/update \
  -H "Authorization: Bearer $MASTER" -H 'Content-Type: application/json' \
  -d '{"key":"sk-…","duration":"365d"}'
```

Revoke — the row is deleted from `LiteLLM_VerificationToken`:

```
curl -sX POST https://llm.labile.cc/key/delete \
  -H "Authorization: Bearer $MASTER" -H 'Content-Type: application/json' \
  -d '{"keys":["sk-…"]}'
# {"deleted_keys":["sk-…"]}
```

Rotate — the rotation endpoints exist and are enterprise-only: `/key/regenerate`
and `/key/{key}/regenerate` are in the 1.103.2 spec, but calling them answers
`500 Regenerating Virtual Keys is an Enterprise feature` without a
`LITELLM_LICENSE` (measured 2026-10-15 against this proxy with a throwaway key,
whose row the failed call left untouched). Rotation is therefore `/key/delete`
followed by `/key/generate` with the old row's parameters, and the alias can be
reused as soon as the old row is gone (verified). `key_alias` is unique —
creating a second key under a live alias answers `400` — so a rotation that must
not leave a client without a working key stages the new key under a temporary
alias, verifies it, deletes the old row and renames with `/key/update`
(`key_alias` is a settable field, and a rename carrying nothing else left
`expires` exactly where it was; measured 2026-10-15 on `anyouh`). `spend` is
writable on both
`/key/generate` and `/key/update` (verified `1.25` → `2.5`, and the DB agrees),
so a rebuilt key can carry the spend already burned in its budget window. What
does not survive is `total_spend`, which `/key/list` aggregates from
`LiteLLM_SpendLogs` under the old `token`, and `expires` only ever moves as
`now + duration` — no endpoint takes an absolute expiry.

`/key/generate` also accepts an explicit `key` without a license: passing
`"key":"sk-…"` makes the response echo that exact string and stores its sha256 as
`token`. That is how a value gets chosen instead of drawn; it cannot bring back
the old one, which was never readable.

A live client key (`anyouh`, measured 2026-10-15):

```
litellm-key revoke anyouh
curl -sX POST https://llm.labile.cc/key/generate \
  -H "Authorization: Bearer $MASTER" -H 'Content-Type: application/json' \
  -d '{"key_alias":"anyouh","duration":"365d","max_budget":5,"budget_duration":"1d"}'
```

Omitting `models` gives the key every model group, including groups added later:
`GET /v1/models` then returns the full roster. An explicit `"*"` is not the same
thing — auth accepts it and lets calls through, but `/v1/models` expands a
wildcard only into provider-prefixed patterns, so a key carrying `["*"]`
answers an empty roster and a discovery-based client sees no models (measured on
1.103.2 with throwaway keys). To rescope an existing key in place, send
`models: []` to `/key/update`; `/key/info` then reports `[]` and `/v1/models`
lists every group. `LITELLM_MODELS` still restricts a new key when set.

`litellm-key create` is not enough on its own for a key that had a budget — it
takes `ALIAS [DAYS]`, so the cap has to follow as `litellm-key budget anyouh 5
1d`, or come from the curl above.

To preserve an existing deadline instead of renewing, send the remaining time as
whole seconds — `duration` accepts `<int>s` and lands within a second of the
target (`20415s` came back `+0.226s` off the old `expires`), while `45.5s`
answers `500 Unsupported duration unit`.

Inspect: `GET /key/info?key=sk-…` returns `expires`, `models`, `spend`,
`max_budget`.

Permissions, measured with a model-scoped virtual key against the same
endpoints it may call: `/key/info` on itself `200`, `/key/update` on itself
`401`, `/key/delete` on itself `401`, `/key/list` `403`. So a handed-out key
can see its own spend and expiry but cannot extend or revoke anything, and
cannot enumerate other keys.

Creating, extending and revoking keys needs no rebuild — the master key and
the running container are enough. Changing curated models, router settings or
the pool-usage callback does need one: those are rendered by Nix and mounted
read-only at `/app/config.yaml` and `/app/opencode_go_usage.py`; live rates and
free model groups are layered on that base from `/tmp/litellm` by
`runtime-config.py` at container start.

### What a client key can see

Measured 2026-10-11 with a throwaway key scoped to four groups: `/v1/models`
returned exactly those four ids, while `/model/info`, `/v1/model/info` and
`/v2/model/info` returned every deployment, including `step-5-preview`, which
that key answers `403 key_model_access_denied`. `/model_group/info`, the route a
LiteLLM-aware client reads first, is scope-filtered like `/v1/models`. A client
must therefore discover its roster rather than pin one — a hand-written list is
how you ship a model the proxy advertises and the key refuses.

The same measurement, from an omp client (`~/.omp/agent/models.yml`):

```yaml
providers:
  llm-labile:
    baseUrl: https://llm.labile.cc/v1
    api: openai-completions
    apiKey: sk-… # an env var name, a literal, or !command
    discovery:
      type: litellm
```

`api` is required by the schema for every discovery but `proxy` and acts only as
a fallback: verified on this proxy, `deepseek-v4.1-flash` leaves as
`POST /v1/responses`, so reasoning summaries survive. Management routes answer a
plain client key, so a scoped key still gets prices, limits and vision flags;
the roster is cached for two hours, and `omp models refresh llm-labile` re-reads
it after a rescope or a new group.

The effort ladder has to come from the gateway, and it now does:
`modules/litellm/reasoning-params.py` is a startup hook
(`LITELLM_WORKER_STARTUP_HOOKS`) that appends `reasoning_effort` to
`supported_openai_params` for every deployment whose
`model_info.reasoning_effort_levels` is non-empty — on the deployment route and
on `Router.get_model_group_info` alike. Both are needed: a client gates the
ladder on `supported_openai_params`, and omp reads that gate from the
*deployment* metadata (`/model/info`, `/v2/model/info`), while ignoring
`supported_reasoning_efforts` completely — that field is not in omp's bundle at
all. Measured 2026-10-11 with the hook in place: `deepseek-v4.1-flash` gets
`['low','high','max']`, empty before it. LiteLLM itself never publishes
`reasoning_effort` for the group, because it resolves
`openai/deepseek-v4.1-flash` to a generic OpenAI chat parameter list; the
`chatgpt/gpt-6-*` groups carry it because LiteLLM knows them as Responses
models.

Verify: `omp models llm-labile --json` lists exactly the key's groups with
`pricingStatus: fixed`, and a group the key lacks is absent from it. A
`403 key_model_access_denied` on first use means the client pinned its roster
instead of discovering it.

jcode discovers too, through `model_catalog`, which reads the same live
`GET /v1/models` (`jcode provider add --model-catalog` writes the profile that
way, `/refresh-model-list` re-reads it inside a session). Measured 2026-10-11 in
an isolated `JCODE_HOME` with a profile carrying nothing but `base_url`,
`api_key_env` and `model_catalog`:
`jcode model list --provider-profile llm-labile-probe` returned the five groups
that existed then as `available`, and `jcode run` on `deepseek-v4.1-flash`
answered. Two things the catalog does not carry. Ids arrive bare (LiteLLM
publishes `id/object/created/owned_by`), so reasoning, context and effort still
come from the declared `models` entries, the same reason `space-bunny-free` is
pinned by hand in `modules/jcode/space-bunny.nix`. And a bare
`openai-compatible` profile without `default_model` selects a synthetic
`anthropic/claude-sonnet-4`, which this proxy rejects with `400 Invalid model
name … Call /v1/models`. Minimal profile in `~/.jcode/config.toml`:

```toml
[providers.llm-labile-deepseek]
type = "openai-compatible"
base_url = "https://llm.labile.cc/v1"
api_key_env = "LLM_LABILE_API_KEY"
env_file = "llm-labile.env"
default_model = "deepseek-v4.1-flash"
model_catalog = true
supports_reasoning_effort = true

[[providers.llm-labile-deepseek.models]]
id = "deepseek-v4.1-flash"
reasoning = true
context_window = 1000000
input = ["text", "image"]
```

A named profile is not a `-p` value; select it with
`--provider-profile <name>`, or choose it from `/model` in a session. The
declared profile exists only when `llm-labile-env` exists; its `api_key_env`
must be the secret's own variable name because `writeProviderEnv` writes
`<variable>=<value>` to `~/.config/jcode/llm-labile.env`.

The interactive TUI runs as a remote client and derives the effort ladder from
the provider and model names through `inferred_reasoning_efforts` instead of
asking the server. `llm-labile` paired with `subq-savant-1.4-free` matches none
of its name rules, so `/effort` answers `Reasoning effort not available for
this provider` and the effort hotkeys do nothing. The profile is therefore
named `llm-labile-deepseek`: its `deepseek` substring selects the DeepSeek
`none/low/medium/high/max` ladder, which is the ladder the server-side
provider publishes through `supports_reasoning_effort = true`. The `llm-labile`
alias stays in `providers.nix` without `models` or `default_model` so sessions
saved with the old `provider_key` still resolve while the alias contributes no
picker route; the default route uses `llm-labile-deepseek`.

An inactive named profile contributes only its declared `models` to the picker
(`named_provider_profile_routes` in jcode 1.9.0); its live `/v1/models` catalog
is read only while the profile is active. The runtime free rows
`beam-contributor`, `iceman-contributor-free` and `subq-savant-1.4-free` are
therefore declared in `modules/jcode/providers.nix` `freeModels` with metadata
from `/tmp/litellm/free-models.json`, so they appear in `/model` before any
session activates the profile. A free row added to the gateway catalog needs
the same manual entry here until jcode merges the disk catalog into inactive
named-profile routes.

Measured against the deployed profiles on 2026-10-11, `jcode model list
--provider-profile <p> --json` returns the live rosters (30 ids for `byesu`,
98 for `closerouter`, 5 for `llm-labile`), so the static `models` blocks in
`modules/jcode/providers.nix` are metadata overlays, not rosters: the
`llm-labile-deepseek` rows are generated from `import ../litellm/models`, one per
non-audio group, while `byesu` (seven rows), `closerouter` (four), `plusvibe`
(nine) and `refuseless` (nine) keep explicit capability rows. Deleting them
costs capability rather than staleness, and the reason is a key mismatch rather
than missing data: LiteLLM's `/v1/models` answers `id/object/created/owned_by`
plus `max_input_tokens`/`max_output_tokens`, and byesu's answers
`supported_endpoint_types`, none of them the `context_length` /
`max_model_len` / `architecture.input_modalities` keys jcode's catalog parser
reads, so the parsed cache (`$JCODE_HOME/cache/<profile>_models.json`) records
`context_length: null` and `input: []` even though the proxy does answer
`max_input_tokens: 1000000`. jcode asks only `/v1/models`: in the
`docker-litellm` journal the `/model_group/info`, `/model/info` and
`/v2/model/info` requests come from omp, never from jcode. jcode's models.dev
integration is a *pricing* catalog (`models_dev_pricing.json`, "models.dev
pricing catalog"), not a capability one, so context, modalities and the
reasoning flag have no other source, and these declarations only become
unnecessary once one side learns the other's keys: the jcode parser accepting
LiteLLM's names, or a gateway-side `/v1/models` shim emitting the OpenRouter-style
ones. `closerouter` is the exception: its payload carries `context_length`,
`pricing` and `architecture.input_modalities`, which the same cache shows
parsed, and that is why its catalog also advertises image and video ids
(`black-forest-labs/*`, `bytedance/seedream-*`, `bytedance/seedance-*`)
alongside chat models.

### Access to byesu models

The whole byesu roster is one Model Access Group, `byesu`, with no hand-kept
list behind it. `modules/litellm/byesu-rosters.py` reads
`https://ru.byesu.com/v1/models` with the `BYESU_API_KEY` from
`secrets/byesu-env.age`, writes the live ids to
`/tmp/litellm/byesu-models.json`, and `runtime-config.py` renders one deployment
per id with
`model_info.access_groups = ["byesu"]` at container start. The unit
`litellm-byesu-rosters` runs before `docker-litellm` and repeats every 15
minutes on `litellm-byesu-rosters.timer`; a roster change needs no rebuild,
only the restart the script performs after rewriting the snapshot. The
quarter-hour cadence exists because byesu changed its roster several times on
2026-12-30 (100, 91, 82 and 97 ids), and a daily refresh left removed ids
answering upstream `503 No available channel` until the next run.

Two things the roster forces. Four ids already name a group served by another
provider (`deepseek-v4.1-flash`, `gpt-6-astra`, `gpt-6-luna`,
`gpt-6.1-sol`), and litellm merges deployments that share `model_name`, so the
byesu rows are published as `byesu-<id>` while their `litellm_params.model`
keeps the upstream id; deduplication is keyed on that upstream id under
`api_base = https://ru.byesu.com/v1`, which is what makes a second render a
no-op. The roster also carries image and video rows (`gpt-image-*`,
`seedream-5.5`, `muse-video`, `gemini-nano-banana-*`): they advertise
`supported_endpoint_types: ["openai"]`, so they are chat-incompatible in
practice but are published all the same, and a client that sends chat to them
gets the upstream's error rather than a routing one.

Every byesu row is priced at zero because byesu exposes no machine-readable
price; the metadata is the same for all of them (`1048576` input, `65536`
output, reasoning `low`/`medium`/`high`, vision and tools). The previous
hand-written `gemini-4-argon`, `gemini-4-carbon-medium`,
`gemini-4-hydrogen-medium` and `gemini-4-neon-medium` groups and the
`gemini-access.py` alias gate are gone: a key reaches gemini through membership
in `byesu`, so a key restricted to `["voice","opencode-go"]` answers `403
key_model_access_denied` for those ids without a hook.

## Keys and usage from the command line

`litellm-key` (`modules/litellm/litellm-key.nix`, installed by the litellm
module, so it exists only on `server`) talks to the proxy with the master key
from `/run/agenix/litellm-env`; override with `LITELLM_URL`,
`LITELLM_KEY_FILE` and `LITELLM_MODELS`:

```
litellm-key                 # alias, expiry, spend, budget, models, blocked
litellm-key logs 50         # last 50 request rows
litellm-key logs -f         # keep printing new rows, Ctrl-C to stop
litellm-key totals 7        # spend, tokens, requests per alias, last 7 days
litellm-key create vanya    # new key, 365 days, all proxy models
litellm-key create guest 30 # 30 days instead of a year
LITELLM_MODELS=deepseek-v4.1-flash litellm-key create probe 1 # restricted key
litellm-key extend vanya 30d
litellm-key extend vanya -30d # 30 days off the current expiry
litellm-key budget vanya 5 1d # cap vanya at $5 per day
litellm-key budget vanya off  # remove the cap
litellm-key revoke vanya
```

The stored timestamps are UTC; the `time` column and the `totals` window line
are converted to the host zone (MSK), so `logs` reads like `date`.

The proxy and the DB follow the host zone through `TZ=:/etc/localtime-host`,
with the host file mounted read-only at that path. Mounting it at
`/etc/localtime` is not equivalent: the postgres and robomp images ship that
path as a symlink to `/usr/share/zoneinfo/Etc/UTC`, a bind mount follows the
destination symlink, and the host file then replaces the `Etc/UTC` zone file
inside the container. Postgres resolves its `timezone` GUC (`Etc/UTC`, written
by initdb) through that directory, so the hijack put every DB session three
hours ahead while the columns hold naive UTC — measured `now()` at `+03` against
`startTime` values that were correct UTC. With the separate path the zone
database stays intact: `date` and Python's naive `datetime.now()` print MSK,
while Postgres sessions, its logs and the stored timestamps stay UTC. The path
form also avoids needing tzdata in the image. One naive-time call does read the
shift: the team-key list filters `expires=datetime.now()`, comparing MSK against
UTC rows, so keys expiring within three hours fall out of that list early.
Budget resets are unaffected — they are computed from
`datetime.now(timezone.utc)` and follow `litellm_settings.timezone`, still
midnight UTC.

`logs -f` polls `/spend/logs` every 5 seconds
(`LITELLM_FOLLOW_SECONDS`) and prints only request ids it has not shown yet,
which means a row appears roughly when litellm flushes it, not when the
request returns.

`create` prints the key exactly once, so it is the only moment that value can
be captured. `extend` and `revoke` accept either the alias or the full `sk-…`
value, and the proxy stores a key as `sha256(key)`, which is why an alias has
to be unique for them to work — the tool refuses and asks for the explicit
`sk-…` when two keys share one.

`extend` sets the expiry to now + DURATION for a positive duration, while a
negative one moves the *current* expiry back by that much: `extend vanya -30d`
takes 30 days off a key's remaining life and `extend vanya -400d` expires it
immediately, because the computed target is clamped at now and sent as a
non-negative duration. That translation is client-side by necessity — litellm's
parser is `(\d+)(mo|[smhdw]?)` and answers `400 Invalid duration format` for any
sign, and `UpdateKeyRequest` has no absolute `expires` field (a request that
carries one is silently ignored), so the only way to move an expiry backwards is
to restate the target as a duration from now. A key that never expires has
nothing to reduce, and the tool says so instead of guessing. This also takes
`-1` away from litellm, where `duration = "-1"` is a special case meaning "never
expires" — the opposite of what a minus sign suggests, and how a key silently
becomes permanent; a negative duration never reaches the proxy. DURATION is a
litellm duration (`30d`, `12h`, `2mo`), a bare number of days, or a negative
one; a negative `mo` counts 30 days.

`budget` rides litellm's `max_budget`/`budget_duration` pair through
`/key/update`, so an existing key can be capped without touching the running
container. Measured 2026-10-11 against the deployed 1.103.2, key capped at
`max_budget: 1e-09, budget_duration: 1d`: the first call answered `200`, the
second `429 Budget has been exceeded! Key=… Current cost: 3.58e-05, Max budget:
1e-09`. `_virtual_key_max_budget_check` compares the key's spend counter before
the current request's own cost lands, so a capped key overshoots its cap by
exactly one request, and the refusal is hard — the cap is a wall, not a warning.
`soft_budget` is the alert-only variant and `throttle_on_budget_exceeded` the
throttle one; neither is set here.

`budget_reset_at` is the next boundary, not the window's start: a key created at
23:39 UTC with `budget_duration: 1d` carried `2026-10-11 00:00:00`. One day
means the next `reset_time_of_day` in `litellm_settings.timezone` — both unset
here, so midnight UTC; `7d` means the next Monday and `30d` the 1st of the next
month, at the same time of day. It is a calendar boundary, not 24 hours from
creation and not a rolling window. The proxy's `reset_budget_job` zeroes the
key's `spend` and advances the timestamp, but only on its own tick —
`PROXY_BUDGET_RESCHEDULER_MIN_TIME` and `PROXY_BUDGET_RESCHEDULER_MAX_TIME` are
597 and 605 seconds, so the zeroing lands up to ten minutes *after* the
boundary and a capped key stays refused across that gap. Measured 2026-10-11 on
`vanya`: `spend 55.3917` with `budget_reset_at 2026-10-11 00:00:00` at 00:02:02
UTC, then `spend 0` with `budget_reset_at 2026-10-12 00:00:00` and `updated_at
00:02:59` — 2 m 59 s late. `spend` is the window counter, `total_spend` the
lifetime one: that reset left `total_spend` at 55.3917, which is what the
`total` column in `keys` shows while `spend` reads 0. Spend writes are batched
as well (`PROXY_BATCH_WRITE_AT`, 10 s), so the row trails the live counter by a
few seconds. The boundary is configurable —
`litellm_settings.timezone = "Europe/Moscow"` in `modules/litellm/config.nix`
puts it at MSK midnight — and that is a config change, so it needs the rebuild
that key administration otherwise does not.

zsh completion ships in the same package as
`share/zsh/site-functions/_litellm-key`, which the system zsh already has on
`fpath`, so it needs no shell configuration. Completing `extend`, `budget` or
`revoke` queries `/key/list` for the alias list on every tab press.

Revoking deletes the row; nothing keeps the key value, so a revoked key cannot
be restored, only replaced.

### Pricing

`spend` does not come from litellm's cost map — `openai/deepseek-v4.1-flash`
has no entry there, which is why every figure read `0.0000` until
2026-10-04. The deployments carry explicit costs, taken from the OpenCode Go
price list ([Go plans](https://opencode.ai/docs/go), read 2026-10-10), which
bills DeepSeek V4.1 Flash in two tariffs: **peak** — $0.30 per 1M input, $1.20
output, $0.006 cached read — and **off-peak**, exactly half: $0.15, $0.60,
$0.003. Peak hours are 01:00–04:00 and 06:00–10:00 UTC, Monday to Friday; every
other hour, weekends included, is off-peak.

The declared standard rates are the peak ones (`3.0e-7`, `1.2e-6`, `6.0e-9` per
token) and the half rates sit in `model_info.off_peak_pricing`, litellm's own
time-windowed pricing: `hours_utc` carries the three daily off-peak windows
(`00:00-01:00`, `04:00-06:00`, `10:00-00:00` — a window that ends at midnight
wraps, so it means 10:00–24:00) and `windows` adds the weekend, where the whole
day is off-peak, as `weekdays = [ "sat" "sun" ]` with an equal-ended
`00:00-00:00` window. An off-peak rate *replaces* the standard rate while a
window is open rather than discounting it, and any rate left unset falls back to
the standard one.

Nothing recomputes this by hand: `spend` is already the tariff that applied when
the request was logged. Verified 2026-10-10 on the deployed proxy — rows logged
before the change read exactly the peak figure (`191730`/`632` tokens →
`0.001942296`), rows after read exactly half (`205278`/`1622` →
`0.001640484`), and a 39/32-token request logged `2.505e-05`, which is
`39×1.5e-7 + 32×6e-7`. The window logic was also checked against the deployed
block at twelve timestamps: Mon 01:30, 02:00, 07:00 and 09:59 peak; Mon 00:30,
05:00, 10:00, 23:59, Fri 23:00, Sat 02:00, Sat 09:00 and Sun 23:00 off-peak.

The number is a billing equivalent, not money the pool actually charges: the
six accounts are a flat subscription, and Zen reports consumption only as a
percentage of the rolling, weekly and monthly windows
(`https://opencode.ai/zen/go/v1/usage`).

Rows written before 2026-10-04 stay at `0` — cost is computed when the request
is logged and never rewritten. Verified on a fresh request: 32 prompt and 3
completion tokens produced `1.32e-05`, exactly `32×3.0e-7 + 3×1.2e-6`. The CLI
prints anything below `0.0001` in scientific notation, so a live row reads
`1.32e-05` rather than `0.0000`.

Traffic authenticated with the master key (the admin key from
`litellm-env`, also used for `closerouter`) is logged under the
alias `master`; omp, maki and jcode authenticate to `llm-labile` with scoped
keys from `llm-labile-env`, which log under their own alias. The pull-request
reviewer authenticates with its own `pr-reviewer` key (`opencode-go` models)
from `pr-review-llm-env` and logs under alias `pr-reviewer`. A key hash that
matches no key in the DB shows as `other`; neither is a virtual key.

Prices are sourced per provider and never copied across: the Zen groups take
their figures from OpenCode's own tables — [Go plans](https://opencode.ai/docs/console/go/),
the subscription this pool uses, which also carries the per-model monthly limits
and the `5 h / week / month = 20 % / 50 % / 100 %` rule the `/v1/usage` hook
mirrors, plus [Console models](https://opencode.ai/docs/console/models/) for
pay-as-you-go — while the chatgpt groups keep the rates the subscription itself
reports (see ChatGPT subscription groups above; OpenAI's model cards,
`developers.openai.com/api/docs/models/<id>`, publish the same figures). The same
id appears in both OpenCode tables at identical base rates, so the numbers alone
never say which credential paid — the owning provider does. The chatgpt groups
model the flat card only: the `> 272K` input tier (2× input and cache, 1.5×
output for the whole request) and the cache-write rate are not applied, so their
`spend` is the untiered figure.

The Zen rates are a runtime overlay. `modules/litellm/models/prices.json` is the
checked-in fallback snapshot that `models/default.nix` injects into every
`provider = "opencode-go"` group at build time. The live rates and the free
model list live in `/tmp/litellm/prices.json` and `/tmp/litellm/free-models.json`.
`modules/litellm/runtime-config.py` runs from the container entrypoint
(`runtimeEntrypoint` in `modules/litellm/default.nix`, mounted over the image's
`/app/docker/prod_entrypoint.sh`) and, before `litellm` starts, overlays those
files onto the Nix base config: matching pool deployments get the snapshot
rates and their off-peak costs, and free models are appended as pool groups.
The container mounts `/tmp/litellm` read-only and writes its generated config to
`/tmp/litellm-config.yaml` inside the container. A missing or unreadable state
file is ignored with a stderr warning and the Nix base config is used.

`modules/litellm/sync-prices.py` keeps both snapshots current. The
`litellm-price-sync` oneshot is started at every boot (`wantedBy =
multi-user.target`) and behind the daily `litellm-price-sync.timer`
(`Persistent = true`, 30-minute jitter). It fetches the Go model catalog
(`Accept: application/json`) from `https://opencode.ai/inference/go/v1/models`,
reads `cost.text` and `cost.multipliers` for the groups `models/default.nix`
exports as `zenGroupNames`, and then:

- writes nothing when prices and the free list already match; it refreshes the
  two files' mtimes so tmpfiles aging does not remove them, exits 0;
- without `--apply` prints the drift and exits 1;
- with `--apply` atomically writes both files in `/tmp/litellm`, runs
  `docker restart litellm`, then polls `GET /model/info` for up to 180 s and
  asserts that every named group serves the snapshot rates, every free model is
  served at zero cost, and removed free models are gone. If verification fails
  it restores the previous snapshots, restarts the container again and exits 1.
  Nothing is committed, pushed or rebuilt with nixos-rebuild;
- refuses on a named group that disappeared from the catalog, an unknown cost
  shape, a rate moving more than 5×, or an off-peak tariff appearing or
  disappearing: nothing is written and the run exits 1.

A free model is any catalog entry with `type = "chat"` whose whole `cost` tree
carries only zero `price` values (text input, output and cache read included).
Each becomes a model group named by its catalog id, upstream `openai/<id>`, with
one deployment per `LITELLM_OPENCODE_GO_KEY_<n>` variable, the same
`x-opencode-session` hash as the paid pool, zero costs and
`opencode_usage_metered = false` (`go.monthly_usage` is null on them). Metadata
comes from the catalog: `limit.context` / `limit.output`, `capabilities.tools`,
`capabilities.reasoning`, and `image/*` input modalities for vision. A model
that becomes paid drops out of `free-models.json` on the next run and the
verification confirms it is no longer served. Today the catalog lists three:
`subq-savant-1.4-free`, `iceman-contributor-free` and `beam-contributor`. Direct
calls from this host showed `subq-savant-1.4-free` and `beam-contributor`
answering `403 RegionError: not available in your country`, and
`iceman-contributor-free` answering `400` because providers serving it train on
request data; the sync still adds all three because the catalog marks them
free, so they appear in `/v1/models` even while the upstream refuses them.

Keys with an empty `models` list or the `all-proxy-models` sentinel see the new
groups; a key scoped to explicit model names answers `403 key_model_access_denied`
until its scope is extended with `POST /key/update`.

A key reaches a Model Access Group by carrying the group name in its own
`models` list, so the group is a scope a key can widen to, never a permission
it inherits. Two groups exist, and both are declared in code rather than through
`/access_group/new`, which only manages models added to the database:

- `voice` on `gigaam-v4` and `qwen3-tts` (`modules/litellm/models/{stt,tts}.nix`).
- `opencode-go` on every OpenCode deployment: the paid pool gets it from
  `poolDeployment` in `models/default.nix`, and the free models the price sync
  layers on at container start get it from `model_info_of` in
  `runtime-config.py`. A free model the sync discovers later therefore lands in
  the group without an edit here.

`all-proxy-models` and an empty list both mean "no restriction at this layer",
which makes any access group redundant beside them: a key carrying
`["all-proxy-models","voice"]` already reaches `gigaam-v4` and `qwen3-tts`. A key restricted
to `["voice","opencode-go"]` reaches only those two groups, so the ChatGPT,
Gemini and Mimo groups answer `403 key_model_access_denied` for it.
`POST /key/update` replaces the whole list, so a rescope that omits
`all-proxy-models` narrows the key.

The source moved on 2026-11-18: the Go docs page dropped its inline
`<div slot="go">` table and now links token prices to the client-rendered console
page, so a run exited 1 with `refusing to apply: the Go plan table is not where
the docs page used to keep it`. The catalog endpoint carries the same numbers:
`cost.text.input.price` and `cost.text.output.price` per 1M tokens, with
`cost.multipliers` holding the peak factor over the off-peak base (DeepSeek V4.1
Flash: base `0.15 / 0.6 / 0.003`, factor `2` over the weekday peak windows the
group file declares). The fallback `prices.json` in the repo still carries the
values from the last time it was written; the runtime snapshot in `/tmp` starts
from it when absent.

The exit code is the alarm: a failed run leaves the unit in `failed` state, which
`modules/monitoring/failures.nix` already pages on, and
`modules/monitoring/litellm.nix` adds the specific rules — `litellm_price_sync_anomaly > 0`
(refused or errored), a price or free-model change (routed to
`telegram-admin-events`, so no RESOLVED message), and three days without a
successful run. Those series live in the textfile-collector file the script
writes next to `docker-container-state.prom`, and the last outcome is kept in
`/var/lib/litellm-price-sync/state.json`.

Manual use: `python3 modules/litellm/sync-prices.py --repo /home/labile/nix`
prints the drift against the live catalog and exits 1 when there is any, writing
nothing without `--apply`; `--catalog <file>` reads a saved models response
instead of the network, and `--state-dir <dir>` points the snapshots at a scratch
directory.

## Pool quota API

`GET /v1/usage` is served by the proxy itself (`modules/litellm/opencode-usage.py`,
installed through `LITELLM_WORKER_STARTUP_HOOKS`), not by any upstream. It
reports the seven OpenCode Go accounts as one shared pool, because the quota
belongs to the accounts and every key spends the same seven:

```json
{
  "provider": "opencode-go-pool",
  "plan": "OpenCode Go",
  "fetched_at": "2026-10-04T20:41:27Z",
  "usage": {
    "rolling": {"percent": 68, "status": "ok", "resetsAt": "2026-10-04T21:00:00Z"},
    "weekly": {"percent": 75, "status": "ok", "resetsAt": null},
    "monthly": {"percent": 25, "status": "ok", "resetsAt": null}
  },
  "key": {"alias": "friend", "spend_usd": 1.23, "max_budget_usd": null, "expires_at": null}
}
```

`rolling` is the 5-hour window, `weekly` the 7-day one, `monthly` anchors on the
subscription anniversary. `percent` is the mean across accounts that answered, so
it reaches 100 only when the whole pool is spent; `status` becomes `rate-limited`
only then, and `resetsAt` is the earliest reset among the throttled accounts.
`key` is that key's own litellm spend, separate from the shared pool quota.

Any key works: a `/key/info` lookup against the proxy authenticates the bearer,
so a model-scoped virtual key sees the pool quota plus its own spend, and the
master key sees the quota with an empty `key` block. The route 503s with
`Retry-After: 30` until the first poll (at most one interval after start).

The same poller drives the cooldown that keeps a spent account out of rotation,
and refreshes at most every `OPENCODE_USAGE_SYNC_SECONDS` (120s). The poller has
exactly one entry point, the startup hook: an earlier revision also registered
it as a config `callbacks` entry, which litellm loads by path under the module
name `/app/opencode_go_usage`, not importable, so the callback loader crashed
the proxy. Keep the module a plain module with `install_usage_route` and no
`CustomLogger` subclass.

Verify cooldown against a real router rather than the live log: with
`cooldown_time = 0` on every deployment, `_should_run_cooldown_logic` returns
early on `time_to_cooldown ≈ 0`, so an upstream 429 benches nothing and the
poller is the only source of a bench — which fires only when a window is really
spent, once a month. The snippet therefore adds the bench by hand, the same
`add_deployment_to_cooldown` call the poller makes, and reads it back:

```sh
docker exec litellm python3 -c '
from litellm.router import Router
import yaml
model_list = [d for d in yaml.safe_load(open("/tmp/litellm-config.yaml"))["model_list"]
              if d["litellm_params"]["model"].startswith("openai/")]
r = Router(model_list=model_list, cooldown_time=600)
r.cooldown_cache.add_deployment_to_cooldown(
    model_id=r.model_list[0]["model_info"]["id"],
    original_exception=Exception("probe"), exception_status=429, cooldown_time=600)
print(r.cooldown_cache.get_active_cooldowns(
    model_ids=[d["model_info"]["id"] for d in r.model_list], parent_otel_span=None))'
```

The filter is load-bearing: the catalog now carries 92 `byesu/*` deployments,
and a bare `python3 -c` has none of the proxy's startup hooks, so a Router over
the whole `model_list` dies with `LLM Provider NOT provided` before it can bench
anything. A pool deployment is enough — the poller benches through the same
call. Expected output is one tuple: the deployment id plus
`{'exception_received': 'probe', 'status_code': '429', 'timestamp':
<epoch float>, 'cooldown_time': 600}`.

`totals` reads the whole request log and filters locally. Do not swap it for
`/spend/logs?start_date=…&end_date=…`: with dates that endpoint switches shape
and returns a per-day aggregate, including days with no traffic, so counting
requests from it silently under-reports.

## Provider limits in Prometheus and Grafana

`GET /v1/usage` shows the pool as one aggregate, which hides what each of the
seven accounts has left and says nothing about the ChatGPT subscription.
`modules/litellm/limits-exporter.py` fills both gaps: it runs as
`litellm-limits-exporter` (oneshot, `wantedBy = multi-user.target`, every five
minutes through `litellm-limits-exporter.timer`) as root, reads the pool keys
from `/run/agenix/opencode-go-pool-env` and the ChatGPT OAuth token from
`/var/lib/litellm-chatgpt/auth.json`, and writes
`/var/lib/prometheus-node-textfile-collector/litellm-provider-limits.prom` for
node_exporter's textfile collector.

Two upstreams, both pull-based, so the series stay fresh without traffic:

- `GET https://opencode.ai/zen/go/v1/usage` once per pool account — the endpoint
  the in-container poller already uses — labelled by the key's index in the
  secret and by its email: `litellm_opencode_go_used_percent{account,email,window}`,
  `litellm_opencode_go_window_status` (1 when the provider reports the window as
  `rate-limited`, which is what benches the account in the router),
  `litellm_opencode_go_reset_at` and `litellm_opencode_go_fetch_ok`. The email
  comes from `LITELLM_OPENCODE_GO_EMAIL_<index>` in the pool secret
  `secrets/opencode-go-pool-env.age`; the usage API exposes no account identity,
  so the mapping is explicit and an account without one keeps its index as the
  label. Add a line per account with
  `EDITOR=nvim agenix -e secrets/opencode-go-pool-env.age -i ~/.ssh/age_pq_identity`;
  the exporter reads the
  decrypted file on its next five-minute run and the dashboard legends follow.
- `GET https://chatgpt.com/backend-api/wham/usage` — the endpoint the Codex CLI
  itself polls — with the stored access token and `chatgpt-account-id`:
  `litellm_codex_used_percent{account,plan,window}`,
  `litellm_codex_window_present` (0 for a window the plan does not have; only
  `primary` exists, and its length follows the plan — 604 800 s under prolite,
  2 592 000 s under `free`, measured 2026-10-27),
  `litellm_codex_window_seconds`,
  `litellm_codex_reset_at`, `litellm_codex_limit_reached`,
  `litellm_codex_model_available` and `litellm_codex_token_expires_at`. The
  account label is the first eight characters of the account id; the plan's
  email is deliberately not exported.

The same numbers arrive as `llm_provider-x-codex-*` response headers on every
Codex call (`x-codex-primary-used-percent`, `x-codex-primary-reset-at`, …), but
those exist only while traffic flows, while `wham/usage` answers the same
question without a request — measured 2026-10-11, the header on a live call and
the endpoint both reported 48 percent. The exporter only *reads* `auth.json`:
the access token lasts ten days and litellm refreshes it on the next request, so
the token-expiry panel is what shows that refresh has stopped happening. It
cannot show a revoked token, though: on 2026-10-27 the panel still counted
down four days while every call failed with `401 … token has expired`, because
a revocation does not move `expires_at`.

Three rules keep the series honest, because each upstream fails on its own:

- `litellm_limits_source_up{source}` is 1 when that upstream answered this run,
  so a transient failure that empties one half of the dashboard (a TLS handshake
  failure through the tunnel was observed on 2026-10-11) is distinguishable from
  an empty catalog. A pool account that failed gets `fetch_ok 0` under its index
  instead of silently disappearing.
- `litellm_limits_exporter_success` is 0 whenever any source failed. A run in
  which nothing at all answered does not fail the unit by itself: it increments
  `empty_runs` in `/var/lib/litellm-limits-exporter/state.json`, and only the
  third consecutive one exits non-zero and reaches the generic failed-unit
  alert. Such a run is usually the router's proxy rather than the provider: it
  pulls `/stable.txt` from the local sub-preprocessor every hour at `:00:09`,
  the exporter's `:00` run starts between `:00:09` and `:00:34`, and when that
  reload lands on a dead node every fake-IP destination fails TLS for the rest
  of the run — 2026-10-12 12:00: all four pool accounts and codex
  `SSL: UNEXPECTED_EOF_WHILE_READING` for 22 s, the next run green, and the
  12:02 page was the tail of that noise, the only one in two weeks. A run that
  cannot write the metric file — or the counter — exits non-zero at once, so a
  full disk or a lost secret cannot silently stop the metrics.
- A window whose payload carries no reset time gets no `..._reset_at` sample at
  all, rather than a zero the panels would render as a countdown to 1970.

`modules/litellm/pool-tokens-exporter.py` adds the pool's token totals, which
the provider usage API does not report: it runs as
`litellm-pool-tokens-exporter` (oneshot, `wantedBy = multi-user.target`, every
five minutes through `litellm-pool-tokens-exporter.timer`), queries
`LiteLLM_SpendLogs` through `docker exec litellm-db psql` for every group in
`zenGroupsJson` and `tokenharborGroupsJson`, and writes
`litellm_opencode_go_tokens{model_group,window}` and
`litellm_pool_tokens{pool,model_group,window}` with `window="day"` and
`window="month"` to
`/var/lib/prometheus-node-textfile-collector/litellm-pool-tokens.prom`. Both
windows are calendar windows in `Europe/Moscow` and count processed tokens:
`prompt_tokens` minus the `cached_tokens` from
`metadata.usage_object.prompt_tokens_details`, plus `completion_tokens`.
`total_tokens` is not used because it includes cached prompt reads, which on
the pool's workloads are most of the traffic: for `th/deepseek-v4.1-flash`
over 2027-01-01…02, 19.85M `total_tokens` against 1.05M processed, 94.7 %
cached (measured 2027-01-02). Groups with no traffic in the month are
published as 0. The exporter is separate from `limits-exporter.py` because it
reads the database rather than the providers' usage APIs, and a database
failure leaves the previous file untouched while the failed unit alerts.

The dashboard is `LiteLLM provider limits` (uid `litellm-limits`,
`modules/monitoring/dashboards/litellm-limits.json`, provisioned like the other
system dashboards — into the `litellm` Grafana folder, while the disk dashboards
live in `storage` and node-exporter stays in `system`): accounts still in
rotation, windows that bench them (provider-reported `rate-limited`, or 100
percent of a window spent — the poller's own `LIMIT_PERCENT`), worst weekly and
monthly headroom stats (the monthly pool is the whole subscription budget, so
it answers whether a dry week is within budget or the subscription itself is
running out), pool tokens today and this month, a per-account table with
rotation status, used shares for the rolling, weekly and monthly windows, reset
countdowns and per-account fetch health, a trend of each account's tightest
window, the Codex primary-window headroom and reset, token expiry,
and a pipeline health table for the exporter, the price sync and the provider
sources.
`100 - used_percent` is the headroom in the stats and the trend, because both
providers report what is *spent*; the pool table shows used percent because the
poller's bench threshold is on used. `count(…) or vector(0)` keeps a "nothing
benched" panel at 0 instead of `No data`, since `count()` over an empty vector
returns nothing.

## Request and response logging

`config.nix` sets `store_model_in_db` and `store_prompts_in_spend_logs` in
`general_settings`, the same pair the admin UI's Logging Settings toggle
writes. The UI at `https://llm.labile.cc/ui` (nginx `ip_whitelist.conf`, then
login with the master key) shows the request and response under Logs; only
requests made after the container restarted with this config are stored. Full
prompts and responses land in `LiteLLM_SpendLogs` in the Postgres volume.
The daily `litellm-db-retention` timer deletes rows older than 31 days and
strips `proxy_server_request`, `messages` and `response` to `{}` on rows older
than 7 days while keeping the spend and token columns for 31 days, one more
than the longest calendar month so the dashboard's month total stays complete.
Measured 2026-12-30: the table was 21 GB, with `proxy_server_request` averaging
187 KB across 221k rows.
The daily `litellm-db-backup` timer writes a compressed `pg_dump` to
`/hdd4tb/backups/litellm` and keeps seven days; that is a separate local disk,
not an off-host copy.

`store_model_in_db` also lets the UI write model rows into the database. Those
rows are not in the repo: they survive switches and are invisible in
`modules/litellm/models/`. Add models in nix, not in the UI.

## Gotchas

`LITELLM_SALT_KEY` must never change: it encrypts provider credentials stored
in the database, upstream documents no rotation, and a new value produces
`Error decrypting value, Did your master_key/salt key change recently?`
([deploy docs](https://docs.litellm.ai/docs/proxy/deploy)). It is generated
once, in the same secret as `DATABASE_URL`.

The API location `/` carries no IP restriction since commit `93392bf`, so a
key is the only gate; `/ui`, `/login`, `/sso/` and `/litellm-asset-prefix/`
still sit behind `ip_whitelist.conf`. Every key spends the same seven
`deepseek-v4.1-flash` accounts.

The data directory `/var/lib/litellm-db` is `999:999` mode `700`. On the host
uid 999 is a dynamic user named `nm-iodine` — identical number, unrelated
name, no effect on the bind mount.

The container gets its secrets as environment variables, so anything running
inside it can read them; that is why the master key never needs to enter the
container's own config.

The ChatGPT groups bill the same subscription the agent's own `openai-codex`
login uses, so their calls compete with it for the plan's Codex windows: the
provider reports the state on every response
(`x-codex-primary-used-percent`, `x-codex-primary-window-minutes`), and the
proxy copies those headers to the client as `llm_provider-x-codex-*`.

Every key may call the three groups. A key created without a `models` list is
unrestricted and needs nothing; the two scoped client keys carry
`["deepseek-v4.1-flash", "gpt-6-astra", "gpt-6-luna", "gpt-6.1-sol"]` since
2026-10-11 (`vanya`, `anyouh`; verified with a throwaway key scoped to one GPT
group, which answers 200 for it and 403 for `deepseek-v4.1-flash`). Because the
groups now carry real rates, their calls consume a key's budget — `anyouh` sat at
$1.88 of $5 — and `gpt-6-astra` is the expensive one at $10/$50 per million
against `gpt-6-luna`'s $0.10/$0.50, so a runaway key is bounded only by its
`max_budget`.

`/var/lib/litellm-chatgpt/auth.json` is a live OAuth refresh token for that
account, root-owned inside a `0700` directory. It is deliberately not in
agenix: litellm rewrites it whenever it refreshes, so a secret managed by the
repo would be overwritten in place. Deleting the volume means one more device
login.

## Audio models

The two audio groups carry model-specific names, with `stt` and `tts` kept as
hidden aliases. `router_settings.model_group_alias` in `config.nix` maps each
old name to its group with `hidden: true`, which suppresses it in `/v1/models`
and `/model_group/info` while leaving calls by that name working. An alias
resolves *before* litellm's key-permission check and appends its target to the
candidate names, so a key scoped to `["voice"]` reaches the group through
either name; the reverse direction is what makes the alias worth keeping,
because clients pinned the short names while the groups were named after the
generic capability rather than the model inside.

`gigaam-v4` (`models/stt.nix`) declares `provider = "local"`,
`model_info.mode = "audio_transcription"`, and the upstream `openai/naberius`
at `http://host.docker.internal:8098/v1`, priced at zero, with
`api_key = os.environ/NABERIUS_API_KEY` from the stt module's agenix
secret. Provider groups name an environment variable instead of a literal
`apiKey`. The host-side service is in `modules/stt`; contract and
measurements are in `docs/stt.md`.
The endpoint routes by `model` like chat, so
`client.audio.transcriptions.create(model="gigaam-v4", file=...)` works
through `https://llm.labile.cc/v1`.

omp uses the same row for dictation: `modules/omp/settings/providers.nix`
declares `gigaam-v4` as a custom `openai-transcriptions` model on the
`llm-labile` provider, because litellm rich discovery drops every row whose
mode is `audio_transcription`, and, on hosts that carry `llm-labile-env`,
`modelRoles.dictation` selects `llm-labile/gigaam-v4`. The native
`app.stt.toggle` keybinding is removed; the live `alt+s` is the WebSocket
extension `modules/omp/extensions/stream-dictation.ts`. The JSON and verbose
responses carry `usage: {type: "duration", seconds: ...}` because omp's STT
schema rejects the null usage litellm emits when the upstream omits it.

`qwen3-tts` (`models/tts.nix`) declares `provider = "local"`,
`model_info.mode = "audio_speech"`, and the upstream `openai/tts` at
`http://host.docker.internal:8099/v1`, priced at zero, with
`api_key = os.environ/TTS_API_KEY` from the tts module's agenix secret. The
host-side service is in `modules/tts`; contract and measurements are in
`docs/tts.md`. `POST /v1/audio/speech` accepts `model`, `input`, `voice`,
`instructions`, `language`, `temperature`, `top_p`, `seed`,
`repetition_penalty` and `response_format` (`wav` or `pcm`). LiteLLM's OpenAI
TTS validation requires `voice` as a string; the deployed Base model accepts
the aliases `ono_anna` and `vivian` (direct `phenex` defaults it to
`ono_anna`).
Both audio rows are priced at zero, so their calls do not consume a key's
budget. The transcription service runs on CPU; model choice, accuracy figures
and host timings for it live in `docs/routes-notes.md` § gigaam.

## Verify

- Containers up: `docker ps --filter name=litellm --format '{{.Names}} {{.Status}}'`
  → both `litellm-db` and `litellm` `Up`. Only `litellm-db` means the proxy
  died; read `journalctl -u docker-litellm -n 50`.
- Migrations ran: `journalctl -u docker-litellm | grep 'All migrations have
  been successfully applied'`. Missing, together with `prisma` errors, means
  the DB was unreachable; confirm with
  `docker exec litellm-db pg_isready -U litellm`.
- A key actually works:
  `curl -s -o /dev/null -w '%{http_code}\n' -H "Authorization: Bearer $KEY"
  https://llm.labile.cc/v1/models` → `200`; `401` revoked, expired or typo'd;
- `502` the container is down; `404` would mean the IP whitelist is back on
  the vhost.
- The ChatGPT groups answer:
  `curl -s -X POST https://llm.labile.cc/v1/chat/completions -H "Authorization:
  Bearer $MASTER" -H 'Content-Type: application/json' -d '{"model":"gpt-6-luna",
  "messages":[{"role":"user","content":"say pong"}]}'` → `"content":"pong"` with
  `llm_provider-x-codex-*` headers on the response. Use `gpt-6-luna`: the other
  two groups need a plan that carries them, and on `free` they answer `400 … not
  supported when using Codex with a ChatGPT account`, which is also the message
  for an id the plan never had. `502` from Angie with litellm logging `200 OK`
  means the header buffers above are missing; a `chatgpt_exception` about a
  missing token means the device login has not been done (watch
  `docker logs -f litellm` while calling it). A `401 … token has expired` goes
  away after the access token is dropped, per the refresh note above.
- Keys are in the DB, not in process memory:
  `docker exec litellm-db psql -U litellm -d litellm -c 'select key_alias,
  expires, models, spend from "LiteLLM_VerificationToken";'`
- The stream gate is installed: `docker logs litellm 2>&1 | grep 'stream
  gate'` → `stream gate: pool streams switch account after silent upstream for
  15s, 15s, 20s, 20s, 25s (last value repeats), retrying until success`. Both
  parts are load-bearing: the hooks print to stderr, so a `2>/dev/null` pipeline
  shows nothing, and `--since 5m` only sees a container that started in the last
  five minutes. No line for a running container means
  `LITELLM_WORKER_STARTUP_HOOKS` lost the entry or `stream-gate.py` is not
  mounted; both live in `modules/litellm/default.nix`, and the request path is
  then back to the flat deployment timeout without any error.
- Pool affinity is installed: `docker logs litellm 2>&1 | grep 'pool affinity'`
  → `pool affinity: pinning pool sessions for 600s with failover rebind`. No
  line for a running container means the hook entry or `pool-affinity.py`
  volume mount was dropped, and pool requests fall back to `simple-shuffle`.
  `curl -s https://llm.labile.cc/v1/usage -H "Authorization: Bearer $MASTER" | jq '{affinity, sessions}'`
  → an `affinity` object with `hit`, `miss` and `rebind`, and
  `sessions.derived` alongside `client` and `fallback`. Missing keys mean the
  usage hook is stale; `derived` stays 0 until a headerless multi-turn client
  (`maki`, `maksut`) makes a request.
- Cancellation is on: `docker exec litellm grep -A10 general_settings
  /app/config.yaml` → includes `cancel_on_disconnect: true`. Without it an
  abandoned streaming request keeps retrying on other accounts.
- Nothing benches on errors: `curl -s https://llm.labile.cc/model/info -H
  "Authorization: Bearer $MASTER" | jq '.data[0].model_info |
  {cooldown_time, allowed_fails_policy}'` → `{"cooldown_time":0,
  "allowed_fails_policy":null}`. A non-zero value or a policy means the account
  can be taken out of rotation by a timeout, and the group can answer
  `429 all_deployments_in_cooldown` — the 2026-11-10 regression. The retry bound
  is separate: `curl -s https://llm.labile.cc/model/info -H "Authorization:
  Bearer $MASTER" | jq '.router_settings | {num_retries, max_fallbacks}'` is not
  exposed there; read the mounted config instead:
  `docker exec litellm grep -A5 router_settings /app/config.yaml` →
  `max_fallbacks: 2` with no `num_retries` for non-pool groups. Pool requests
  override it to 32 per round inside `stream-gate.py`, so a stalled pool
  upstream shows account switches at 15, 15, 20, 20 and 25 s intervals and keeps
  going instead of returning `408`. A `429 all_deployments_in_cooldown` still
  means a bench crept back in.
- The byesu roster is rendered: `docker exec litellm python3 -c 'import
  yaml,collections; ml=yaml.safe_load(open("/tmp/litellm-config.yaml"))["model_list"];
  print(len({d["model_name"] for d in ml if (d["model_info"] or {}).get("access_groups")==["byesu"]}))'`
  → the id count in `/tmp/litellm/byesu-models.json` (97 on 2026-12-30). Zero
  means `runtime-config.py` did not find the snapshot, and a count below the
  snapshot's means the name-collision prefix (`byesu-<id>`) is no longer unique.
  `systemctl status litellm-byesu-rosters` names the last run; a failed unit
  means byesu answered nothing or the verification restart did not come up.
  `systemctl list-timers litellm-byesu-rosters.timer` → a next run within 15
  minutes; a daily schedule or hours away means the cadence reverted.
  `docker exec litellm python3 -c 'import yaml; ml=yaml.safe_load(open("/tmp/litellm-config.yaml"))["model_list"];
  print(sum(1 for d in ml if (d["litellm_params"] or {}).get("api_base")=="https://ru.byesu.com/v1"))'`
  → the same count, and a second render adds none, because deduplication keys
  on the upstream id under that `api_base`.
- Provider limits are published:
  `cat /var/lib/prometheus-node-textfile-collector/litellm-provider-limits.prom`
  → seven pool accounts with three windows each, then the Codex block;
  `systemctl status litellm-limits-exporter` for the last run and
  `curl -s 'http://127.0.0.1:3020/api/v1/query?query=litellm_opencode_go_used_percent'`
  for what Prometheus kept; `cat
  /var/lib/litellm-limits-exporter/state.json` for the empty-run count the unit
  itself fails on.
- Pool token totals are published:
  `cat /var/lib/prometheus-node-textfile-collector/litellm-pool-tokens.prom`
  → `litellm_pool_tokens{pool="opencode-go"|"tokenharbor",model_group=…}`
  with `window="day"` and `window="month"`, values counting uncached prompt
  plus completion. A missing file or a failed `systemctl status
  litellm-pool-tokens-exporter` means the psql query failed, and values frozen
  to an earlier timestamp mean the timer stopped.
- The ChatGPT token is alive: `cat
  /var/lib/prometheus-node-textfile-collector/litellm-chatgpt-token.prom` →
  `litellm_codex_token_valid{account="d74f3468"} 1`. A `0` there, or
  `systemctl status litellm-chatgpt-token` failed, means a device login is
  needed; `journalctl -u litellm-chatgpt-token -n 20` names the reason, and a
  `refresh rejected with` line is the dead-refresh case that
  `litellm-chatgpt-login` repairs.
- Transcription through the proxy:
  `curl -s https://llm.labile.cc/v1/audio/transcriptions -H "Authorization:
  Bearer $KEY" -F file=@x.wav -F model=gigaam-v4` → `{"text":"…"}`. The
  alias still answers: `-F model=stt` behaves identically; a `400 Invalid
  model name` means `model_group_alias` lost its `stt` entry. A
  connection timeout means the `br-+` firewall rule or
  `host.docker.internal` is missing; `502` means `systemctl status stt` is
  not active.
- Speech synthesis through the proxy:
  `curl -s https://llm.labile.cc/v1/audio/speech -H "Authorization: Bearer
  $KEY" -H 'Content-Type: application/json' -d
  '{"model":"qwen3-tts","input":"привет","voice":"vivian"}' --output speech.wav` →
  a valid WAV. A connection timeout means the `br-+` firewall rule or
  `host.docker.internal` is missing; `502` means `systemctl status tts` is not
  active; `400` naming the voice means the speaker is not one of the model's
  aliases (`ono_anna`, `vivian`); omitting `voice` is a litellm-side `400`
  (`'voice' is required to be passed as a string for OpenAI TTS`) even
  though direct `phenex` defaults it.
- Trap: `systemctl cat docker-litellm` prints the unit, not the `docker run`
  line — the arguments are in the `ExecStart` script it points at. Use that
  script path, or `docker inspect litellm` for the effective mounts and
  network.
