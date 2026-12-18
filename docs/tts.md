# tts: Qwen3-TTS 1.7B CustomVoice on 8099

`modules/tts/default.nix` runs `modules/tts/server.py` as the systemd unit
`tts` on port `8099`. `modules/litellm/models/tts.nix` exposes it as the
litellm model `qwen3-tts` (`model_info.mode = audio_speech`, upstream
`openai/tts`); `tts` remains a hidden `model_group_alias`.
The module is inert until a host sets `services.tts.enable`.

## Contract

`POST /v1/audio/speech` with `Authorization: Bearer $TTS_API_KEY` accepts a
JSON object: `input`, optional `voice` (default `vivian`, case-insensitive),
`language` (default `auto`), `instructions`, `temperature` (default `0.9`,
range `0..2`; `0` selects greedy), `top_p` (default `1.0`, range `(0, 1]`),
`seed` (integer; resets torch/ROCm RNG), `response_format` (`wav` or `pcm`,
default `wav`). `temperature` and `top_p` apply to talker sampling; the code
predictor keeps its `0.9`/`1.0` defaults. `temperature: 0` switches both to
greedy. `model` is ignored. `GET /health` is unauthenticated;
`GET /v1/models` returns a single model entry for litellm health checks; the
gateway row is `qwen3-tts`.
Errors use the OpenAI error envelope with `400`, `401`, `404` or `500`.

Voices: `aiden`, `dylan`, `eric`, `ono_anna`, `ryan`, `serena`, `sohee`,
`uncle_fu`, `vivian`. Languages: `auto`, `chinese`, `english`, `french`,
`german`, `italian`, `japanese`, `korean`, `portuguese`, `russian`, `spanish`.
`instructions` is forwarded to `generate_custom_voice(instruct=...)`.

The agenix file `secrets/tts-env.age` carries `TTS_API_KEY`; both the service
and the litellm container mount it. The litellm row is priced at zero.

## Weights and offline load

`Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice` is 4.5 GB. The unit's `ExecStartPre`
runs `modules/tts/download_model.py`, which checks the required files under
`/var/lib/tts/model` and returns without touching the network when they are
present; otherwise it calls `huggingface_hub.snapshot_download`. `server.py`
sets `HF_HUB_OFFLINE=1` and `TRANSFORMERS_OFFLINE=1` before importing
`transformers`, so a missing file fails the start instead of downloading during
inference.

## Gotchas

**GPU only.** `server.py` exits when `torch.cuda.is_available()` is false;
there is no CPU path. PyTorch sees the RX 6700 XT through ROCm, not CUDA, so
the device is still addressed as `cuda:0`. The unit sets
`HSA_OVERRIDE_GFX_VERSION=10.3.0` because the card is `gfx1031` while the
ROCm kernels present in the build target `gfx1030`; without it the GPU is not
usable. `DeviceAllow` must name the exact nodes `/dev/kfd`,
`/dev/dri/card1` and `/dev/dri/renderD128`; the directory `/dev/dri` and globs
did not admit the DRM nodes, leaving only `/dev/kfd` open and
`torch.cuda.is_available()` false (`open /dev/dri/renderD128 failed:
Operation not permitted`). The unit joins the `video` group.

**Idle CPU spin in ROCr.** With `librocprofiler-register` active, the ROCm
7.2.4 HSA runtime leaves `rocr::core::Runtime::AsyncEventsLoop` busy-spinning
one core at 100% after the first GPU op (duplicate async handlers on one KFD
event). `HSA_TOOLS_DISABLE_REGISTER=1` skips that tool registration and idle
thread CPU is 0%; the service sets it in the unit and `server.py` defaults it
before importing torch. Verified with `torch.ones(16, device="cuda")`: 100%
spin without the variable, 0% with it. Side effect: ROCm profiler tools do not
auto-attach to this process.

**Native Triton kernels fail on gfx1030.** PyTorch 2.15 routes
`bmm_outer_product` through a Triton kernel that refuses this target with
`unsupported target: 'gfx1030'`; `TORCH_DISABLE_NATIVE_JIT=1` in the unit
makes it use the ATen fallback.

**MIOpen conv search is very slow here.** The speech tokenizer decoder's conv
stack took 15.9 s on the first decode of a shape and 0.48 s warm with MIOpen;
`torch.backends.cudnn.enabled = False` in `server.py` takes the ATen path and
decodes the same 2.48 s clip in 0.05 s. The output differs by at most 0.004
peak.

**float16, not bfloat16.** On this gfx1031 card the talker took 18.2 s in
bfloat16 against 4.25 s in float16 for the same phrase; `server.py` pins
float16.

**Batch-1 kernel count dominates.** Eager PyTorch on gfx1030 issued about
6500 GPU kernels per 12 Hz audio frame. `server.py` swaps
`Qwen3TTSRMSNorm.forward` for `torch.nn.functional.rms_norm`, fuses each
attention's `q_proj`/`k_proj`/`v_proj` and each MLP's `gate_proj`/`up_proj`
into single transposed-contiguous weights (`x @ weight`), keeps the
`(6144, 2048)` talker `down_proj` in its original layout, and replaces the
code predictor's nested 15-step HF `generate()` loop with a direct 15-step
loop over `code_predictor` that skips the unused `output_hidden_states`
return. At startup it runs one short warmup synthesis before listening, moving
the ~10 s first-call overhead from the first client into start.

**Top-k sampling is a threshold, not a top-k scatter.** HF
`TopKLogitsWarper` masks `scores < kth_value`, keeping ties. Scattering exactly
k indices matched greedy output but changed a seeded sampled request (410924
bytes legacy vs 668204 custom, 2026-12-18). `sample_codec_token` uses HF's
threshold top-k and ascending top-p masks (verified byte-identical to legacy
before QKV/MLP fusion).

**numba needs a writable cache.** `NUMBA_CACHE_DIR` points into the
StateDirectory; without it librosa's import of numba fails on the read-only
store. The qwen-tts build sets a writable build-time numba cache for
`pythonImportsCheck`.

**The dependency stack is pinned.** The package builds against
`transformers` 4.57.6 with `huggingface-hub_0` (0.36.2), `tokenizers` 0.23.3
after relaxing its `<=0.23.0` import guard, and a rebuilt `accelerate` 1.14.0
with checks disabled. Transformers 5.22.1 breaks qwen_tts at import with
`check_model_inputs() missing 1 required positional argument: 'func'`.

**Requests serialize.** One model instance and one `GENERATE_LOCK` serve every
request; a long phrase delays the next one. There is no queue limit.

**Sampling can run to `max_new_tokens`.** The model `generation_config.json`
sets `max_new_tokens: 8192`, and `_merge_generate_kwargs` prefers it over the
2048 fallback. When the talker misses EOS it generates 8192 frames (655 s of
audio, over 13 min at ~1.25x realtime) while holding `GENERATE_LOCK` and
keeping the GPU and one CPU thread near 100% (observed 2026-12-18). The server
passes an explicit cap of `min(4096, max(256, 3 * len(text) +
len(instructions) // 2 + 128))`.

**No streaming and no MP3.** `server.py` returns the complete waveform; litellm
and the client buffer the whole WAV. This is the CustomVoice 1.7B non-streaming
API; the upstream streaming mode is not wired.

**LiteLLM drops extra speech fields.** `litellm.main.speech()` only forwards
`response_format`, `speed` and `instructions`, so `language`, `temperature`,
`top_p` and `seed` never reach the provider. Through the gateway `language`
silently became `auto`: on a long Russian prompt with `temperature=0.3`,
`top_p=0.7` and `seed=42` that produced 57 s of audio against 8.56 s direct
(2026-12-18). The `tts_sampling` startup hook patches `speech()` and
`OpenAIChatCompletion.audio_speech()` to pass those fields through `extra_body`.

**`127.0.0.1:8099` is not reachable from the litellm container.** Litellm uses
`http://host.docker.internal:8099/v1`; the `br-+` rule in the module and the
`--add-host` flag in `modules/litellm/default.nix` are both required.

## Measurements

2026-12-18 on the RX 6700 XT (`gfx1031`) with `HSA_OVERRIDE_GFX_VERSION=10.3.0`,
`TORCH_DISABLE_NATIVE_JIT=1`, float16, MIOpen disabled, fused QKV/gate+up
projections and direct code-predictor loop enabled, weights in
`/var/lib/tts/model`. Startup: `Started` to `loaded` ~12 s, then
`warmed up in 10.19 s`, then `listening` (~22 s total). Warm requests after
`listening` (~1.09-1.15x realtime, ~88 ms/frame vs ~90 ms/frame pre-fusion):

| Input | Audio | Warm request |
| --- | --- | --- |
| Russian, vivian, `Привет` | 0.56 s | 0.68 s |
| Russian, vivian, `Привет, как дела?`, temperature 0.3, top_p 0.7, seed 42 | 1.60 s | 1.79-2.10 s (3 runs) |
| long Russian ono_anna with instructions, same seed | 14.08 s | 15.35-15.53 s (2 runs, 1.09-1.10x RT) |

Fusing QKV and gate+up changes fp16 matmul reduction order, so same-seed WAV
bytes differ from the pre-fusion build while remaining deterministic per seed.

## Rejected alternatives

- **CPU fallback**: the wishlist requires GPU only; a silent fallback would
  hide a broken ROCm build behind minutes-long synthesis.
- **FlashAttention 2**: no ROCm wheel in nixpkgs; SDPA attention is used.
- **bfloat16**: supported by torch, but 4x slower on the talker here.
- **MIOpen conv path**: works, but algorithm search per shape costs seconds.
- **HIP graph capture of the code predictor**: a random-weight synthetic
  24-frame run improved from 2.83 s to 1.78 s, but in the service it sampled
  codec tokens that never reached EOS and filled `max_new_tokens`; one startup
  also aborted with a gfxhub page fault on ROCm 7.2.4/gfx1030. Rejected as
  unstable.
- **Pulling weights in `server.py`**: a restart without network would fail;
  the one-shot `ExecStartPre` keeps downloads out of the serving process.
- **Rust + ONNX Runtime port**: ORT's ROCm provider returned NaN encoder
  output on this gfx1031 card (see `docs/stt.md`), and CPU EP loses GPU
  synthesis; not wired.
- **Per-step HIP Graph capture of `code_predictor` (sampling outside graph)**:
  isolated benchmark sped up 15 steps from 53.88 ms to 39.58 ms (1.36x), but
  in-service replay during startup warmup aborted the ROCm hardware queue with
  `HSA_STATUS_ERROR_EXCEPTION` (`_assert_async_cuda_kernel`, 2026-12-18).

## Verify

- `systemctl status tts` → `active (running)` and the journal has
  `tts: loaded /var/lib/tts/model on ... hip=...`, then `tts: warmed up in
  ...s`, then `tts: listening on 0.0.0.0:8099`. Active alone can still be
  loading or warming (~22 s from `Started`). `no ROCm GPU` or `TTS_API_KEY is
  not set` is the expected shape of a start failure.
- `ss -ltnp | grep ':8099'` → `0.0.0.0:8099` owned by the env's `python`.
  A missing listener or `502` through the proxy means the model is still
  loading or the unit failed; `Address already in use` means another process
  holds `8099`.
- `curl -s http://127.0.0.1:8099/health` → JSON with `device`,
  `voices` and `languages`; a connection refused means the server has not
  reached `serve_forever`.
- Direct synthesis:
  `curl -s http://127.0.0.1:8099/v1/audio/speech -H "Authorization: Bearer
  $KEY" -H 'Content-Type: application/json' -d
  '{"input":"Привет","voice":"vivian","language":"russian"}' --output x.wav`
  → a non-empty RIFF WAV; `401` is a wrong key, `400` names the rejected
  voice/language/field, `500` includes the synthesis error in the reply and
  traceback in the journal.
- Through the proxy:
  `curl -s https://llm.labile.cc/v1/audio/speech -H "Authorization: Bearer
  $LLM_KEY" -H 'Content-Type: application/json' -d
  '{"model":"qwen3-tts","input":"Привет","voice":"vivian","instructions":"Говори
  весело"}' --output x.wav` → the same WAV, and `"model":"tts"` answers
  identically through the hidden alias. A `400 Invalid model name` means
  `models/default.nix` lost the `tts.nix` import or `config.nix` lost the
  `tts` alias entry; a connection timeout means the `br-+` rule or
  `host.docker.internal` is missing.
- `journalctl -u tts -f` shows `tts: synthesized ...` with elapsed seconds
  for each request and `tts: loaded ...` once at startup.

Upstream: <https://github.com/QwenLM/Qwen3-TTS>,
<https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-CustomVoice>,
<https://docs.litellm.ai/docs/audio_speech>.
