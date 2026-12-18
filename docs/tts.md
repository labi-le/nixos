# tts: Qwen3-TTS 1.7B Base + ru-stress ICL on 8099

`modules/tts/default.nix` runs `${pkgs.phenex}/bin/phenex` as `tts` on 8099.
`pkgs/phenex.nix` fetches GitHub Release `v0.1.0`
(`phenex-linux-x86_64-gfx1031.tar.gz`, SRI
`sha256-M4gd/2IjhXKgZyLkoCr2BsaTybI1LpnwwEHyMhWlQ04=`,
`labi-le/phenex@a825087a` with `7c2d42af`) and patches the prebuilt binary with
`autoPatchelfHook` over `stdenv.cc.cc.lib` and ROCm `clr`, `hipblas`, `rocblas`
instead of compiling C++ locally. `modules/litellm/models/tts.nix` exposes it
as litellm model `qwen3-tts` (`mode = audio_speech`, upstream `openai/tts`);
`tts` is a hidden `model_group_alias`. Inert until a host sets
`services.tts.enable`.

## Contract

`POST /v1/audio/speech` (Bearer `$TTS_API_KEY` direct, litellm key via proxy)
takes `input` (required non-empty UTF-8; `U+0301` after a stressed vowel marks
stress), `voice` (`ono_anna` or `vivian`, case-insensitive aliases for the one
ICL reference; direct `phenex` defaults to `ono_anna`, litellm rejects a
missing `voice` with `400`), `language` (default `auto`), `instructions`
(accepted and ignored on Base), `temperature` (`0.9`, `0..2`, `0` greedy),
`top_p` (`1.0`, `(0, 1]`), `seed`, `repetition_penalty` (`1.05`, `(0, 10]`),
`max_new_tokens` (`16..4096`) and `response_format` (`wav` or `pcm`, default
`wav`). `temperature`/`top_p` apply to talker sampling; `temperature=0` is
greedy. `model` is ignored; `/health` returns `{"status":"ok"}`, `/v1/models`
and `/models` return one `tts` entry, errors use the OpenAI envelope with
`400`, `401`, `404` or `500`. `secrets/tts-env.age` carries `TTS_API_KEY`;
service and litellm mount it; the litellm row is priced at zero.

## Weights, reference and offline load

`ExecStartPre` verifies sha256 in `/var/lib/tts/models-gguf` and only fetches
or converts missing files: codec `qwen-tokenizer-12hz-Q8_0.gguf` from
`Serveurperso/Qwen3-TTS-GGUF@b7ee2e8c`; talker
`qwen-talker-1.7b-base-ru-stress-Q8_0.gguf` (2,079,448,256 B) converted once
by `convert-ru-stress-q8.py` from
`siriusfreak/qwen3-tts-12hz-1.7b-ru-stress-cf@c16b3af3` `model.safetensors`,
streamed by HTTP Range and quantized Q8_0 (legacy
`qwen-talker-1.7b-customvoice-Q8_0.gguf` removed); and `ref.wav` from
`modules/tts/ref-ono-anna-ru.wav` (199,724 B) with `ref.txt` =
`Спокойный вечер опустился на тихий город.`. `phenex` picks the largest
`*talker*` and `*tokenizer*`/`*codec*` `.gguf`, extracts the speaker embedding
and ICL codes once, warms up with `ref.txt`, then listens;
`HSA_TOOLS_DISABLE_REGISTER=1` avoids the ROCr idle CPU spin.

## Stress, normalization and chunking

`U+0301` after the stressed vowel is the ru-stress notation; chunking never
splits a combining mark from its base. `normalize_cyrillic_mixed_case`
lowercases later uppercase letters in mixed-case Cyrillic words (`ПредстАвь` ->
`Представь`) but leaves all-uppercase words (`СССР`) unchanged, so
uppercase-stress notation is not read as stress yet no longer causes the 167 s
runaway. `instructions` is ignored on Base (`N_instruct=0`,
`params.instruct = nullptr`). `split_text_chunks` packs sentences (`.!?…` +
whitespace) to 220 UTF-8 codepoints, splits overlong sentences on clause
separators/whitespace without breaking combining marks, and synthesizes chunks
with `seed + chunk_index`, a 4800-sample (200 ms) gap and silence trim; 701
marked chars -> 5 chunks, 631 uppercase -> 4.

## Gotchas

**GPU only.** `phenex` logs `[Load] Talker backend: ROCm0`; the binary targets
`gfx1031`. `DeviceAllow` lists exact `/dev/kfd`, `/dev/dri/card1`,
`/dev/dri/renderD128` (globs are not enough) and the unit joins `video` and
`render`; the CPU backend is a slow fallback. `autoPatchelfHook` over
`stdenv.cc.cc.lib`, ROCm `clr`, `hipblas`, `rocblas` is required, or exec fails
on missing shared libraries.

**Serialized; WAV/PCM only.** One engine handle and mutex serve every request;
a long phrase delays the next (`TimeoutStartSec=0` allows the first
download/conversion). There is no streaming or MP3; PCM carries
`X-Audio-Sample-Rate: 24000`, `X-Audio-Channels: 1`, `X-Audio-Format: s16le`.

**LiteLLM drops extra speech fields.** The `tts_sampling` startup hook passes
`language`, `temperature`, `top_p`, `seed` and `repetition_penalty` through
`extra_body`; `litellm.main.speech()` alone forwards only `response_format`,
`speed` and `instructions`.

**Low temperature stalls in silence.** At `temperature <= 0.3` with pauses or
soft instructions the talker can loop on silence until `max_new_tokens` (407
frames / 32.6 s, Russian `ono_anna`, 2026-12-18); `repetition_penalty: 1.15`
or `0.7..0.9` breaks it. `phenex` trims trailing silence over `0.5 s` (50 ms
windows, RMS `< 0.003`), keeping `0.25 s`.

**`127.0.0.1:8099` is unreachable from litellm.** Litellm uses
`http://host.docker.internal:8099/v1`; the `br-+` rule and `--add-host` in
`modules/litellm/default.nix` are both required.

## Measurements

Live 2026-12-19 via `https://llm.labile.cc/v1/audio/speech` (`model=qwen3-tts`,
`voice=ono_anna`, `language=russian`, `seed=42`, `temperature=0.7`,
`top_p=0.7`, RX 6700 XT `gfx1031`, `phenex` v0.1.0); STT via
`/v1/audio/transcriptions` `model=stt` on 16 kHz resamples split under the
1 MB nginx cap:

| case | HTTP | latency | WAV | engine RTF | RMS | chunks | STT CER |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| short marks (59 chars, 7 U+0301) | 200 | 1.085 s | 4.16 s | 0.251 | -33.95 dB | 1 | 0.0000 |
| short marks repeat | 200 | 0.968 s | 4.16 s | 0.229 | -33.95 dB | 1 | identical |
| short plain (52 chars) | 200 | 1.003 s | 4.24 s | 0.233 | -35.56 dB | 1 | 0.0000 |
| long marks (701 chars, 70 marks, instructions) | 200 | 11.422 s | 52.08 s | 0.222 | -32.83 dB | 5 | 0.0078 |
| long uppercase (631 chars, instructions) | 200 | 10.917 s | 50.76 s | 0.217 | -33.06 dB | 4 | 0.0039 |
| greedy temp 0, repetition_penalty 1.15 | 200 | 0.982 s | 4.24 s | 0.228 | -32.41 dB | 1 | 0.0000 |

Both long cases reached EOS with STT ending `с морем.`; uppercase took 50.76 s,
not 167 s. Repeat determinism sha256
`1b5e28928eb71d7791865ec4e94f1c3ad3959da9b203daf9561d93f240515ee5`
(199,724 B). Edge: `temperature=3` -> 400; direct without Bearer -> 401;
`voice` omitted via proxy -> litellm 400, direct `phenex` -> 200 (`ono_anna`).

## Rejected alternatives

- **Variant 2a cross-merge**: merging the Base-trained ru-stress LoRA into
  CustomVoice matched BPE and produced valid Q8_0 GGUF, but early EOS and
  silence trimmed phrases and collapsed long text with instructions to
  0.9–2.4 s (2026-12-19 spike, RX 6700 XT); rejected.
- **CustomVoice path**: ignored `U+0301` and misread uppercase-stress notation.
- **Python `qwen-tts` / PyTorch ROCm stack**: needed `HSA_OVERRIDE_GFX_VERSION`
  and transformers pins, ran 1.0–1.15x realtime; C++/HIP runs at ~0.22–0.26.
- **CPU fallback, in-server pulls, streaming/MP3**: not serving modes.

## Verify

- `systemctl status tts` -> `active (running)`, `NRestarts=0`; journal shows
  `[Load] Talker backend: ROCm0`, `phenex: loaded /var/lib/tts/models-gguf`,
  `phenex: warmed up in ...s`, `phenex: listening on 0.0.0.0:8099`. Missing
  `ref.wav`/model errors or a restart loop mean weights/reference failed;
  `TTS_API_KEY is not set` means the agenix env file is absent.
- `sudo ls -lh /var/lib/tts/models-gguf` -> base ru-stress talker
  (2,079,448,256 B), tokenizer, `ref.wav`, `ref.txt`; a legacy `customvoice`
  talker means `ExecStartPre` did not run.
- `ss -ltnp | grep ':8099'` -> `0.0.0.0:8099` owned by `phenex`; no listener
  means loading/failed; `curl -s http://127.0.0.1:8099/health` ->
  `{"status":"ok"}`, refused means not listening.
- Direct: `curl -s http://127.0.0.1:8099/v1/audio/speech -H "Authorization:
  Bearer $TTS_API_KEY" -H 'Content-Type: application/json' -d
  '{"input":"Привет","voice":"vivian","language":"russian"}' --output x.wav`
  -> RIFF WAV; `401` wrong key, `400` rejected field/voice, `500` synth error.
- Proxy: same URL `https://llm.labile.cc/v1/audio/speech` with
  `"model":"qwen3-tts"` -> WAV; `"model":"tts"` answers identically. Missing
  `voice` is litellm `400`; a voice error lists `ono_anna, vivian`; `400
  Invalid model name` means missing `tts.nix` import/alias; timeout means
  `br-+` or `host.docker.internal` is missing.
- `journalctl -u tts -f` shows `phenex: synthesized voice=... format=...
  bytes=... in ...s` per request and `[Prompt] Built: ... N_instruct=0`.

Upstream: <https://github.com/labi-le/phenex>,
<https://github.com/ServeurpersoCom/qwentts.cpp>,
<https://huggingface.co/siriusfreak/qwen3-tts-12hz-1.7b-ru-stress-cf>,
<https://huggingface.co/Serveurperso/Qwen3-TTS-GGUF>,
<https://huggingface.co/Qwen/Qwen3-TTS-12Hz-1.7B-Base>,
<https://docs.litellm.ai/docs/audio_speech>.
