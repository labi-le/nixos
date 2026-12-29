# stt: GigaAM v4 ASR on 8098

`modules/stt/default.nix` runs the Rust `naberius` binary as the systemd unit
`stt` on port `8098`; `modules/litellm/models/stt.nix` proxies to it as model
`gigaam-v4` (the short name `stt` is a hidden `model_group_alias` in
`modules/litellm/config.nix`). The module is inert until a host sets
`services.stt.enable`; importing it only declares the options and the secret.

## Contract

| Route | Auth | Answer |
| --- | --- | --- |
| `POST /v1/audio/transcriptions` | `Authorization: Bearer $NABERIUS_API_KEY` | `{"text":"..."}` |
| `WS /v1/audio/stream` | nginx `auth_request` only (see below) | JSON text frame per binary frame, then one on `flush` |

The unit passes `NABERIUS_MODEL_DIR`, `NABERIUS_BIND_ADDR` (`0.0.0.0:8098`
unless the option is changed) and `NABERIUS_EXECUTION_PROVIDER`; agenix adds
`NABERIUS_API_KEY`.

The public batch path is capped at `services.nginx.clientMaxBodySize = "10G"`
([`client_max_body_size`](https://nginx.org/en/docs/http/ngx_http_core_module.html#client_max_body_size))
in `modules/nginx.nix`; the `llmGateway` vhost sets no smaller value. Files up
to that limit reach litellm and the service. Long audio also goes through the
WebSocket or straight to `127.0.0.1:8098`.

`POST /v1/audio/transcriptions` reads multipart `file`, a RIFF/WAVE file that
must already be mono, 16-bit, 16 kHz PCM; `decode_wav` rejects other formats
and does not resample. The route ignores `model`, `language` and
`response_format` and answers `{"text":"..."}` with no `usage` or other
metadata, so direct callers get the same JSON for every `response_format`.

LiteLLM accepts the
[OpenAI audio API](https://platform.openai.com/docs/api-reference/audio)
multipart request and wraps the upstream `{"text":"..."}` in
`TranscriptionResponse`, whose OpenAI transport asks upstream for `verbose_json`
when the request omits `response_format`. Unset optional fields serialize as
`null`: `usage` for `json`, plus `language`, `duration`, `words` and `segments`
for `verbose_json`. omp's STT schema rejects null optional fields, so the
worker startup hook in `modules/litellm/stt-response.py` strips null fields
from `TranscriptionResponse` serialization. Non-JSON bodies and error
responses are left alone.

Streaming keeps the GigaAM contract.
`modules/omp/extensions/stream-dictation.ts` records s16le, 16 kHz, mono PCM
and sends 5120-byte (160 ms) binary frames plus the remaining bytes on stop,
then a plain text frame `flush` (not `{"type":"flush"}`), waiting up to 5 s for
`final: true`. Each valid binary frame is answered with
`{"delta":"<new>","text":"<accumulated>"}`; `flush` gets
`{"final":true,"text":"<final>"}` and the socket closes. A connection owns its
streaming state; weights and one inference mutex are shared, and
`NABERIUS_QUEUE` is unset, so the default of two permits applies. A batch holds
one permit and the mutex, so a long batch delays stream packets. With no free
permit, batch gets `429`
`{"error":{"message":"inference queue is full","type":"rate_limit_error"}}`
and a stream socket gets `{"error":"inference queue is full"}`.

The litellm deployment is `model_name = gigaam-v4`,
`model = openai/naberius`, `api_base = http://host.docker.internal:8098/v1`,
`model_info.mode = audio_transcription`, priced at zero. That is the
documented shape for a custom OpenAI-compatible transcription endpoint
(<https://docs.litellm.ai/docs/audio_transcription>).

## Model directory

`NABERIUS_MODEL_DIR` points at the pinned `pkgs/stt-model.nix` fixed-output
derivation, which restores the ONNX export from the binary cache and has
output hash `sha256-ZLuTteCJ+Do+37U93QXeM1CtONqy3IrQyB0QAFFKHOE=`. The
directory holds the `v4_rnnt_dynamic_*` graphs and `*_tokenizer.model` files
produced by `tools/export_onnx.py` in the naberius repository. The service
does not download anything at start.

## Gotchas

**Port 8098 is exclusive.** A second listener fails with
`Address already in use` and restarts; litellm talks to whichever process won.

**`127.0.0.1:8098` is the container's own loopback, not the host's.** The
litellm container reaches the service as `host.docker.internal`; the
`--add-host` flag in `modules/litellm/default.nix` and the `br-+` firewall rule
in the stt module are both load-bearing. Without them the proxy reports a
connection timeout, not an error from the service.

**The WebSocket arrives without the bearer key.** `modules/nginx.nix` clears
`Authorization` on `= /v1/audio/stream` and gates the handshake with
`auth_request /_gigaam_auth` against litellm's `/v1/models`; the service's
stream route does not check auth itself. Only the batch route sees
`NABERIUS_API_KEY`. Anything that reaches `8098` directly skips the nginx
gate; the firewall (loopback plus the docker bridges) is what bounds that.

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
  `Address already in use` means another listener holds `8098`; a unit stuck
  `activating` means the model directory is incomplete.
- `services.stt.package` defaults to `pkgs.naberius` from
  `pkgs/naberius.nix`; its source is the locked `naberius` flake input
  (`git+ssh://git@github.com/labi-le/naberius` at
  `0851d8e1dd1b3cf0fe4fb7435444ac2105474706`), not a local checkout.
- `ss -ltnp | grep ':8098'` → `0.0.0.0:8098` owned by `naberius`. A
  `127.0.0.1:8098` listener means litellm will time out on
  `host.docker.internal`.
- `age -d -i ~/.ssh/age_pq_identity secrets/naberius-env.age` from the repo
  root on `server` → `NABERIUS_API_KEY=…`. The secret is encrypted to the
  server post-quantum key only, so on another host `age -d` fails with
  `no identity matched` and looks like a corrupt file.
- Direct batch:
  `curl -s http://127.0.0.1:8098/v1/audio/transcriptions -H "Authorization:
  Bearer $KEY" -F file=@x.wav -F model=naberius` → `{"text":"…"}`. `401` is a
  missing or wrong key, an empty reply is a listener that is not up, `404` a
  route the binary has not implemented.
- Through the proxy:
  `curl -s https://llm.labile.cc/v1/audio/transcriptions -H "Authorization:
  Bearer $KEY" -F file=@x.wav -F model=gigaam-v4` → `{"text":"…"}` without
  `null` fields; `model=stt` answers identically. A `"usage":null` or another
  null key means `stt_response:install_stt_response` did not run; a missing
  `/app/stt_response.py` mount fails litellm worker startup instead
  (`ModuleNotFoundError` in the litellm log, `502` from nginx). A connection
  timeout means the `br-+` rule or `host.docker.internal` is missing;
  `400 Invalid model name` means `models/default.nix` lost the import or
  `config.nix` lost the `stt` alias entry; `502` means the unit is down.
- Streaming through the public path: hold `alt+s` and speak; text appears in
  the editor and stays after release. A `401` in the nginx log is litellm
  rejecting the gateway key. `journalctl -u stt` logs only the startup
  `naberius listening` line; `inference queue is full` on the stream means
  both permits are held.

Upstream: <https://github.com/salute-developers/GigaAM>,
<https://huggingface.co/ai-sage/GigaAM-v4>,
<https://onnxruntime.ai/docs/execution-providers/ROCm-ExecutionProvider.html>.
