# tts: Qwen3-TTS 1.7B CustomVoice on 8099

`modules/tts/default.nix` runs `${pkgs.phenex}/bin/phenex` as the systemd unit
`tts` on port `8099`. `pkgs/phenex.nix` builds
[`labi-le/phenex`](https://github.com/labi-le/phenex) at
`8ea8e1c8693faf2862de03cee419a30f77810ef6`, a C++/HIP server around the
vendored `qwentts.cpp` GGML engine, configured for HIP with
`CMAKE_HIP_ARCHITECTURES=gfx1031` and linked with ROCm store rpaths.
`modules/litellm/models/tts.nix` exposes it as the litellm model `qwen3-tts`
(`model_info.mode = audio_speech`, upstream `openai/tts`); `tts` remains a
hidden `model_group_alias`. The module is inert until a host sets
`services.tts.enable`.

## Contract

`POST /v1/audio/speech` with `Authorization: Bearer $TTS_API_KEY` accepts a
JSON object:

- `input` (required, non-empty string)
- `voice` (default `vivian`, case-insensitive; must be one of the model's
  speakers)
- `language` (default `auto`)
- `instructions` (optional string)
- `temperature` (default `0.9`, range `0..2`; `0` selects greedy)
- `top_p` (default `1.0`, range `(0, 1]`)
- `seed` (optional integer)
- `repetition_penalty` (default `1.05`, range `(0, 10]`)
- `max_new_tokens` (optional integer, clamped to `16..4096`; the default is
  `min(4096, max(256, 3 * len(input) + len(instructions) / 2 + 128))`)
- `response_format` (`wav` or `pcm`, default `wav`)

`temperature` and `top_p` apply to talker sampling; the code predictor keeps
its `0.9`/`1.0` defaults. `temperature: 0` also switches the code predictor to
greedy. `model` is ignored. `GET /health` is unauthenticated and returns
`{"status":"ok"}`; `GET /v1/models` and `GET /models` return a single `tts`
model entry; the gateway row is `qwen3-tts`. Errors use the OpenAI error
envelope with `400`, `401`, `404` or `500`.

Voices: `aiden`, `dylan`, `eric`, `ono_anna`, `ryan`, `serena`, `sohee`,
`uncle_fu`, `vivian`. Languages: `auto`, `beijing_dialect`, `chinese`,
`english`, `french`, `german`, `italian`, `japanese`, `korean`, `portuguese`,
`russian`, `sichuan_dialect`, `spanish`. `instructions` is forwarded to the
engine's custom-voice synthesis.

The agenix file `secrets/tts-env.age` carries `TTS_API_KEY`; both the service
and the litellm container mount it. The litellm row is priced at zero.

## Weights and offline load

`Serveurperso/Qwen3-TTS-GGUF` provides the pre-quantized files:

- `qwen-talker-1.7b-customvoice-Q8_0.gguf` (2,042,834,304 B) from
  `https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF/resolve/main/qwen-talker-1.7b-customvoice-Q8_0.gguf`
- `qwen-tokenizer-12hz-Q8_0.gguf` (291,150,624 B) from
  `https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF/resolve/main/qwen-tokenizer-12hz-Q8_0.gguf`

The unit's `ExecStartPre` runs a `writeShellScript` using `curl`: it checks
`/var/lib/tts/models-gguf/<file>` (written through a `.part` temp file), skips
any file that already exists and is non-empty, and otherwise downloads it.
`phenex` scans the directory for `.gguf` files, picks the largest file whose
name contains `talker` as the talker and the largest whose name contains
`tokenizer` or `codec` as the codec, then loads them once before listening.
No HuggingFace Python stack or network access is needed at serving time.
`HSA_TOOLS_DISABLE_REGISTER=1` stays in the unit to avoid the ROCr idle CPU
spin; `TORCH_DISABLE_NATIVE_JIT` and `HSA_OVERRIDE_GFX_VERSION` are gone.

## Gotchas

**GPU only in practice.** The binary is built with `GGML_HIP=ON` targeting
`gfx1031`; on the RX 6700 XT the engine reports `[Load] Talker backend:
ROCm0` and places the talker, code predictor, codec and KV cache on the GPU.
The GGML build still includes the CPU backend as a very slow fallback when no
GPU is visible. The unit sets `DeviceAllow` to the exact nodes `/dev/kfd`,
`/dev/dri/card1` and `/dev/dri/renderD128`; the directory `/dev/dri` and globs
are not enough. The unit joins the `video` and `render` groups.

**Native `gfx1031`, no override.** `pkgs/phenex.nix` passes
`-DCMAKE_HIP_ARCHITECTURES=gfx1031 -DAMDGPU_TARGETS=gfx1031` and uses
`rocmPackages.clr.hipClangPath` as the HIP compiler, so the GPU is addressed
natively without `HSA_OVERRIDE_GFX_VERSION`. Nix's compiler wrapper records
the ROCm store paths in the binary's rpath; no `LD_LIBRARY_PATH` is needed.

**Build shape.** `-DBUILD_SHARED_LIBS=OFF` statically links the GGML/hip
backend libraries into the single `phenex` binary, and
`-DGGML_HIP_GRAPHS=OFF -DGGML_CUDA_GRAPHS=OFF` matches the upstream
`release-hip` preset. The build installs only `bin/phenex`.

**Requests serialize.** One engine handle and one mutex serve every request;
a long phrase delays the next one. Startup loads the ~2.4 GB of GGUF weights,
runs one short warmup synthesis, then listens. `TimeoutStartSec=0` allows the
first load and `ExecStartPre` download. There is no queue limit and no
streaming; `max_new_tokens` is capped at 4096 to bound runaway synthesis.

**No streaming and no MP3.** The server returns a complete WAV or raw s16le
PCM response; litellm and the client buffer the whole body. `response_format`
supports `wav` and `pcm` only. PCM responses carry `X-Audio-Sample-Rate: 24000`,
`X-Audio-Channels: 1` and `X-Audio-Format: s16le`.

**LiteLLM drops extra speech fields.** `litellm.main.speech()` only forwards
`response_format`, `speed` and `instructions`, so `language`, `temperature`,
`top_p`, `seed` and `repetition_penalty` never reach the provider unless the
`tts_sampling` startup hook patches `speech()` and
`OpenAIChatCompletion.audio_speech()` to pass those fields through
`extra_body`.

**Low temperature can stall in silence.** At `temperature <= 0.3` with pauses
or soft/breathy instructions, the talker can loop on silence tokens until
`max_new_tokens` (observed 407 frames / 32.6 s on Russian `ono_anna`,
2026-12-18). Passing `repetition_penalty: 1.15` or using `temperature: 0.7..0.9`
breaks the loop; `phenex` also trims trailing silence longer than `0.5 s`
(50 ms windows with RMS `< 0.003`), keeping a `0.25 s` tail.

**`127.0.0.1:8099` is not reachable from the litellm container.** Litellm uses
`http://host.docker.internal:8099/v1`; the `br-+` rule in the module and the
`--add-host` flag in `modules/litellm/default.nix` are both required.

## Measurements

2026-12-18 spike on the RX 6700 XT (`gfx1031`) with `qwentts.cpp`/phenex in
HIP mode, Q8_0 GGUF weights, `use_fa = true`, native `gfx1031` (no
`HSA_OVERRIDE_GFX_VERSION`):

- Loaded weights: talker 1,765.0 MB + code predictor 177.5 MB, codec
  240.9 MB + 896 MB KV cache (`max_seq_len 4096`).
- English custom-voice phrase (`vivian`, 14 text tokens): 5.44 s of 24 kHz
  mono WAV, 68 frames, total synthesis 1.29 s (RTF 0.237), TTFA 78.0 ms,
  talker decode 6.64 ms/frame, code predictor 8.00 ms/frame, codec decode
  236.2 ms.
- HTTP `/v1/audio/speech` `response_format=wav` returned a 145,964 B WAV in
  about 0.85 s; `/health` returned 200 and `/v1/models` returned the `tts`
  entry.

## Rejected alternatives

- **Python `qwen-tts` / PyTorch ROCm stack**: the old `modules/tts/server.py`
  needed `HSA_OVERRIDE_GFX_VERSION=10.3.0` for `gfx1030` kernels, MIOpen
  disabled and a pinned transformers stack, and ran near 1.0-1.15x realtime;
  the C++/HIP engine runs the same Q8_0 weights natively at ~0.24 RTF with a
  single binary.
- **CPU fallback as the normal path**: the service is built for GPU inference;
  the CPU backend is only an uncovered fallback, not a supported serving mode
  on this host.
- **Pulling weights in the server process**: a restart without network would
  fail; the one-shot `ExecStartPre` keeps downloads out of the serving process.
- **Streaming and MP3**: the phenex/litellm path returns complete WAV/PCM and
  does not encode MP3.

## Verify

- `systemctl status tts` → `active (running)`; the journal shows
  `[Load] Talker backend: ROCm0`, `phenex: loaded /var/lib/tts/models-gguf`,
  `phenex: warmed up in ...s`, then `phenex: listening on 0.0.0.0:8099`.
  `TTS_API_KEY is not set` or a model-directory error is the expected shape of
  a start failure.
- `ls -lh /var/lib/tts/models-gguf` → `qwen-talker-1.7b-customvoice-Q8_0.gguf`
  and `qwen-tokenizer-12hz-Q8_0.gguf`.
- `ss -ltnp | grep ':8099'` → `0.0.0.0:8099` owned by `phenex`. A missing
  listener or `502` through the proxy means the model is still loading or the
  unit failed; `Address already in use` means another process holds `8099`.
- `curl -s http://127.0.0.1:8099/health` → `{"status":"ok"}`; a connection
  refused means the server has not reached `listen`.
- Direct synthesis:
  `curl -s http://127.0.0.1:8099/v1/audio/speech -H "Authorization: Bearer
  $KEY" -H 'Content-Type: application/json' -d
  '{"input":"Привет","voice":"vivian","language":"russian"}' --output x.wav`
  → a non-empty RIFF WAV; `401` is a wrong key, `400` names the rejected
  voice/language/field, `500` includes the synthesis error.
- Through the proxy:
  `curl -s https://llm.labile.cc/v1/audio/speech -H "Authorization: Bearer
  $LLM_KEY" -H 'Content-Type: application/json' -d
  '{"model":"qwen3-tts","input":"Привет","voice":"vivian","instructions":"Говори
  весело"}' --output x.wav` → the same WAV, and `"model":"tts"` answers
  identically through the hidden alias. A `400 Invalid model name` means
  `models/default.nix` lost the `tts.nix` import or `config.nix` lost the
  `tts` alias entry; a connection timeout means the `br-+` rule or
  `host.docker.internal` is missing.
- `journalctl -u tts -f` shows `phenex: synthesized voice=... format=... bytes=...
  in ...s` for each request and `phenex: loaded ...` once at startup.

Upstream: <https://github.com/labi-le/phenex>,
<https://github.com/ServeurpersoCom/qwentts.cpp>,
<https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF>,
<https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice>,
<https://docs.litellm.ai/docs/audio_speech>.
