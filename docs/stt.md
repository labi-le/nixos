# stt: GigaAM v4 ASR on 8098

`modules/stt/default.nix` runs the Rust `naberius` binary as the systemd unit
`stt` on port `8098`; `modules/litellm/models/stt.nix` is the litellm row that
proxies to it as the model `gigaam-v4` (the short name `stt` survives as a
hidden `model_group_alias`). It is the replacement for the Python `modules/gigaam` service
and shares its port and nginx location. The module is inert until a host sets
`services.stt.enable`; importing it only declares the options and the secret.

## Contract

| Route | Auth | Answer |
| --- | --- | --- |
| `POST /v1/audio/transcriptions` | `Authorization: Bearer $NABERIUS_API_KEY` | OpenAI transcription JSON |
| `WS /v1/audio/stream` | nginx `auth_request` only (see below) | one JSON object per delta |

The unit passes `NABERIUS_MODEL_DIR`, `NABERIUS_BIND_ADDR` (`0.0.0.0:8098`
unless the option is changed) and `NABERIUS_EXECUTION_PROVIDER`; the agenix
environment file adds `NABERIUS_API_KEY`.

The public batch path is capped at nginx's default 1 MB body
([`client_max_body_size`](https://nginx.org/en/docs/http/ngx_http_core_module.html#client_max_body_size)),
because the `llmGateway` vhost sets no larger value — about 32 s of 16 kHz
s16le mono. A longer file answers `413` before litellm or the service sees it;
the Python service's own limit was 512 MiB on the direct port. Long audio goes
through the WebSocket or straight to `127.0.0.1:8098`.

Batch follows the
[OpenAI audio API](https://platform.openai.com/docs/api-reference/audio):
multipart with `file`, `model=naberius`, optional `language` and
`response_format`. `json` and `verbose_json` carry
`usage: {"type": "duration", "seconds": …}`; omp's STT schema rejects a null
usage, so a response without it is not interchangeable with the old service.

Streaming keeps the GigaAM contract: binary frames of s16le, 16 kHz, mono PCM,
160 ms of audio per packet, plus one `{"type":"flush"}` text frame; the server
answers `{"text":"<delta>","final":false}` per frame that produced text and the
last delta with `"final":true`. A connection owns its streaming state; weights
and the inference lock are shared, and a bounded queue admits sessions instead
of rejecting the second one with `busy`; a long batch therefore delays the
next stream packet.

The litellm deployment is `model_name = stt`,
`model = openai/naberius`, `api_base = http://host.docker.internal:8098/v1`,
`model_info.mode = audio_transcription`, priced at zero. That is the documented
shape for a custom OpenAI-compatible transcription endpoint
(<https://docs.litellm.ai/docs/audio_transcription>).

## Model directory

`/var/lib/stt` is a `DynamicUser` StateDirectory, passed as
`NABERIUS_MODEL_DIR`. It must already contain the ONNX export and its
tokenizers when the unit starts: the `v4_rnnt_dynamic_*` graphs and
`*_tokenizer.model` files produced by `tools/export_onnx.py` in the naberius
repository. The service does not download anything — unlike the Python
service, which fetches a 464 MB checkpoint on first start. An empty or partial
directory fails the load on every start (`Restart=always` turns that into a
restart loop); `TimeoutStartSec=0` only removes systemd's cap on how long a
correct directory may take to load.

## Gotchas

**The port is exclusive.** `modules/gigaam` binds the same `8098`, so enabling
stt while the gigaam import is still in the host leaves one of them in a
restart loop with `Address already in use`, and litellm talks to whichever won.

**`127.0.0.1:8098` is the container's own loopback, not the host's.** The
litellm container reaches the service as `host.docker.internal`; the
`--add-host` flag in `modules/litellm/default.nix` and the `br-+` firewall rule
in the stt module are both load-bearing. Without them the proxy reports a
connection timeout, not an error from the service.

**The WebSocket arrives without the bearer key.** `modules/nginx.nix` clears
`Authorization` on `= /v1/audio/stream` and gates the handshake with
`auth_request /_gigaam_auth` against litellm's `/v1/models`, so the service
must treat an upgraded connection from that proxy as authenticated. Only the
batch route sees `NABERIUS_API_KEY`. Anything that reaches `8098` directly
skips the nginx gate; the firewall (loopback plus the docker bridges) is what
bounds that.

**ROCm is not the default.** ONNX Runtime's ROCm provider produced NaN encoder
output on this RX 6700 XT (`gfx1031`) during the spike, so
`services.stt.executionProvider` defaults to `cpu`. The option still
selects `rocm`, adding `video` and the `/dev/kfd` and `/dev/dri` device rules;
selecting it today reproduces the NaN, not the warm GPU timings below.

Measured on the same 11.29 s WAV, 160 ms streaming context, CPU on this host;
the Rust row is a single cold spike run, the Python rows are the reference
baseline:

| Runtime | first delta | stream total |
| --- | --- | --- |
| Rust `ort`, CPU, cold, 2026-12-12 | 0.2416 s | 3.9957 s |
| Python torch, CPU, 8 threads | 0.230 s | 4.466 s |
| Python torch, ROCm, warm | 0.101 s | 1.841 s |

Batch is unmeasured on the Rust path. The Python service it replaces did 11 s
in 0.379 s and 71 s in 3.10 s on CPU, and the warm ROCm batch did 0.162 s and
0.451 s; the output above is the streaming gate, not a batch promise.

## Rejected alternatives

- **ROCm as the default**: warm GPU streaming was 1.841 s against 4.466 s on
  CPU for the same file, but the provider answers NaN on `gfx1031`, so the
  faster path is the broken one.
- **Binding `127.0.0.1` only**: the litellm container cannot reach the host's
  loopback, and publishing the ASR port on a container network would move the
  auth boundary into Docker; `host.docker.internal` plus the bridge rule is the
  pattern the existing audio group already uses.
- **Host networking for the litellm container**: a larger blast-radius change
  than the `--add-host` the container already carries, for one loopback hop.
- **One model instance per connection**: the 238M-parameter graph is loaded
  and warmed once; per-session copies would multiply resident memory and still
  need a lock for the shared decoder state.

## Verify

- `systemctl status stt` → `active (running)`. A restart loop with
  `Address already in use` means the gigaam import is still present; a unit
  stuck `activating` means the model directory is incomplete;
  `services.stt.package` unset fails evaluation, not the unit.
- `ss -ltnp | grep ':8098'` → `0.0.0.0:8098` owned by `naberius`. A
  `127.0.0.1:8098` listener means litellm will time out on
  `host.docker.internal`.
- `sudo age -d -i /etc/ssh/ssh_host_ed25519_key secrets/naberius-env.age` from
  the repo root → `NABERIUS_API_KEY=…`. Running `age -d` with a user key fails
  with `no identity matched` and looks like a corrupt file; the secret is
  encrypted to the server host key only.
- Direct batch:
  `curl -s http://127.0.0.1:8098/v1/audio/transcriptions -H "Authorization:
  Bearer $KEY" -F file=@x.wav -F model=naberius` → `{"text":"…"}`. `401` is a
  missing or wrong key, an empty reply is a listener that is not up, `404` a
  route the binary has not implemented.
- Through the proxy:
  `curl -s https://llm.labile.cc/v1/audio/transcriptions -H "Authorization:
  Bearer $KEY" -F file=@x.wav -F model=gigaam-v4` → the same text, and
  `model=stt` answers identically through the hidden alias. A
  connection timeout means the `br-+` rule or `host.docker.internal` is
  missing; `400 Invalid model name` means `models/default.nix` lost the
  import or `config.nix` lost the `stt` alias entry; `502` means the unit is
  down.
- Streaming through the public path: hold `alt+s` (the omp extension opens
  `wss://llm.labile.cc/v1/audio/stream`) with `journalctl -u stt -f`
  open. A `401` in the nginx log is litellm rejecting the gateway key; a
  handshake that returns `101` with no session in the journal never reached
  the service.

Upstream: <https://github.com/salute-developers/GigaAM>,
<https://huggingface.co/ai-sage/GigaAM-v4>,
<https://onnxruntime.ai/docs/execution-providers/ROCm-ExecutionProvider.html>.
