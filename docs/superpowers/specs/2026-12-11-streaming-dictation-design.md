# Streaming dictation for omp with GigaAM v4

Date: 2026-12-11
Status: draft for review

## Goal

Live Russian dictation inside omp on pc/notebook. Speech appears in the composer while the user speaks, backed by GigaAM v4 RNNT on `server`. The existing buffered dictation through litellm stays available.

## Non-goals

- No `local/gigaam-multilingual-v2` fallback. The user chose the best model with streaming.
- No system-wide dictation daemon with keyboard injection.
- No public GigaAM port. The only public entry is nginx.
- No change to litellm's `/v1/audio/transcriptions` contract.

## Decisions

| Topic | Decision |
|---|---|
| ASR model | GigaAM `v4_rnnt`, one loaded model shared by batch and streaming |
| Streaming API | `gigaam.GigaAMStreaming`, future context `160`, `320` or `640` ms |
| Context choice | `GIGAAM_STREAM_CONTEXT_MS`, default the smallest supported value |
| Client | omp extension with a slash command and a checked shortcut |
| Transport | WSS to `llm.labile.cc/v1/audio/stream` |
| Auth | nginx `auth_request` to litellm `/v1/models` with the existing `llm-labile` key |
| Audio | s16le, 16 kHz, mono, 160 ms packets |
| Composer | `getEditorText` at start, `setEditorText(base + accumulated)` |
| Deployment | ASR and nginx on `server`, extension and audio tools on pc/notebook |

## Architecture

```mermaid
flowchart LR
  Mic["Микрофон pc/notebook"] --> Ext["omp extension"]
  Ext -->|"PCM s16le 16 kHz + Bearer"| Nginx["llm.labile.cc"]
  Nginx -->|"auth_request"| LiteLLM["litellm /v1/models"]
  Nginx -->|"WebSocket"| ASR["GigaAM /v1/audio/stream"]
  ASR -->|"delta text"| Ext
  Ext -->|"setEditorText"| Composer["композер omp"]
```

The extension owns microphone capture, streaming and composer updates. The server owns ASR and never sees the litellm key. nginx terminates TLS and validates the key.

## GigaAM streaming service

`modules/gigaam/server.py` keeps the existing `model = gigaam.load_model("v4_rnnt", ...)` and wraps the same object once at startup:

```text
stream = GigaAMStreaming(model, future_context_ms=context, language="ru")
```

The wrapper is safe to share with the batch endpoint because `GigaAM.transcribe()` calls `forward()` without `state` and without `future_context_ms`. `GigaAMStreaming` sets `model.encoder.chunk_size`, which only the streaming encoder branch reads. `inference_lock` serializes every batch and streaming inference call.

At startup the service logs `stream.supported_future_context_ms`. If `GIGAAM_STREAM_CONTEXT_MS` is set and supported, it wins. If it is unset, the service uses the smallest supported value. An unsupported value logs a warning and falls back to the smallest supported value. The upstream [GigaAM README](https://github.com/salute-developers/GigaAM/blob/main/README_ru.md) documents `160`, `320` and `640` ms for `v4_rnnt`; the installed package is 1.0.0.

### WebSocket interface

Endpoint: `/v1/audio/stream`.

Client to server:

- binary frames: raw PCM, s16le, 16 kHz, mono
- one text frame `{"type":"flush"}` at the end

Server to client:

- `{"text":"<delta>","final":false}` for new text
- `{"text":"<delta>","final":true}` after `flush`
- `{"error":"<message>"}` before close

The server decodes binary frames with `torch.frombuffer(data, dtype=torch.int16).float() / 32768`. `transcribe_partial` returns a dict for the dual-head v4 model. The server uses the `e2e` head, falling back to `raw` or the single result. `text` is the delta since the previous call.

### Concurrency and lifecycle

One active stream at a time. A connection that arrives while another stream is active is closed with `{"error":"busy"}` and code `1013`.

`transcribe_partial` and `flush` run through `asyncio.to_thread` under `inference_lock`, so the FastAPI event loop stays responsive while PyTorch runs. The connection resets the streaming state at start, calls `flush` on the stop frame, sends the final text and releases the guard. A dropped connection also resets the state and releases the guard.

`inference_lock` is shared with the existing batch endpoint. A long batch request can delay the first streaming packets; the extension shows `waiting` until the first delta arrives.

Memory stays close to the current service because no second model is loaded. `MemoryHigh=4G` and `MemoryMax=6G` stay unless the RSS measurement shows the streaming buffers need more.

## nginx and auth

`modules/nginx.nix` adds an exact location `/v1/audio/stream` to the `llm.labile.cc` vhost.

- `proxy_pass` to `http://127.0.0.1:8098`
- HTTP/1.1 with `Upgrade` and `Connection` headers
- `proxy_buffering off`
- `proxy_read_timeout` and `proxy_send_timeout` of one hour
- `auth_request` to an internal location that proxies `http://127.0.0.1:27015/v1/models` with the original `Authorization` header, no request body and no upgrade headers
- `200` from the subrequest allows the handshake, any other status returns `401` or `403`
- the main proxy clears `Authorization` and `Sec-WebSocket-Protocol` before forwarding to GigaAM, so the ASR service never receives the key

The subrequest runs once per WebSocket handshake, not per audio packet. The extension sends `Authorization: Bearer <LLM_LABILE_API_KEY>`. No new secret is introduced.

The GigaAM service keeps listening on port 8098. The firewall still admits only the docker bridge for litellm and loopback for nginx. No LAN or public rule is added, so the public path is the authenticated nginx location.

## omp extension

New file: `modules/omp/extensions/stream-dictation.ts`. Install it with the same tmpfiles pattern as the existing commit gate extensions in `modules/omp/install.nix`. No config entry is needed.

### Triggers

- Slash command `/stream-dictation`, always registered.
- Shortcut `alt+d` via `pi.registerShortcut`, registered only when `pi.getShortcutConflict("alt+d")` reports no conflict. If the key is taken, the extension logs a notice and leaves the command as the trigger.

### Start

1. Check `ctx.ui.supportsEditor`. Without a composer, notify and stop.
2. Read `LLM_LABILE_API_KEY` from `/run/agenix/llm-labile-env`. Missing key means a notify and no stream.
3. Save `base = ctx.ui.getEditorText()`.
4. Start capture with `parec --format=s16le --rate=16000 --channels=1 --raw --latency-msec=50`. If `parec` is unavailable, try `pw-record` with the same format. If neither exists, notify and stop.
5. Open `wss://llm.labile.cc/v1/audio/stream` with the bearer header. A rejected handshake produces a notify and kills the capture process.
6. Send binary chunks of 160 ms. Accumulate server deltas and call `ctx.ui.setEditorText(base + accumulated)` after each one. Set a `recording` status.

Bun's WebSocket `headers` option is the primary auth path. Verify it before building the composer flow. If the runtime rejects custom headers, pass the key as one `Sec-WebSocket-Protocol` token and have nginx map that token to the `Authorization` header for `auth_request`; clear the subprotocol before the upstream. Do not put a long-lived token in the query string.

### Stop and errors

Stop is a second invocation of the command or shortcut:

1. Send `SIGTERM` to the capture process and wait for it to exit.
2. Drain the remaining stdout so the last audio frame is sent.
3. Send `{"type":"flush"}` and wait up to five seconds for `final`.
4. Leave the final `base + accumulated` text in the composer and close the WebSocket.

A dropped WebSocket, a capture process that exits early, a server `error` frame, or a flush timeout leaves the accumulated text in the composer and shows a warning. The stream is cleaned up in every path, including `session_shutdown` and process exit.

Only one stream runs at a time. Manual editing during dictation is overwritten by the next delta; the status warns about this. The existing buffered microphone button and `modelRoles.dictation` stay unchanged.

### Test seam

`STREAM_DICTATION_AUDIO_CMD` overrides the capture command. Tests point it at a command that emits a known WAV as s16le. The production default is the `parec` or `pw-record` chain above.

## Nix wiring

- `modules/gigaam/server.py`: streaming model wrapper, WebSocket endpoint, context logging, shared lock.
- `modules/gigaam/default.nix`: `GIGAAM_STREAM_CONTEXT_MS` environment variable, no model duplication.
- `modules/nginx.nix`: stream location, upgrade, `auth_request`, timeouts.
- `modules/omp/extensions/stream-dictation.ts`: command, shortcut, capture, WebSocket client, composer updates.
- `modules/omp/install.nix`: tmpfiles link for the new extension.
- `modules/omp/packages.nix`: add `pkgs.pulseaudio` for `parec` and `pkgs.pipewire` for `pw-record`.
- `docs/routes-notes.md`: gigaam and omp notes for the stream endpoint, auth, command and shortcut.
- `docs/nginx.md`: the public stream location and its auth subrequest.

No new agenix secret, no new `.nix` module route.

## Testing and acceptance

1. Server WebSocket: convert `example.wav` to 16 kHz mono s16le, send 160 ms chunks to `ws://127.0.0.1:8098/v1/audio/stream`, assert non-empty partial text and the expected final `e2e` text.
2. Batch regression: after wrapping the shared model, call `/v1/audio/transcriptions` directly and through litellm. The text and the `usage` duration object must match the pre-change result.
3. Context gate: the service logs `supported_future_context_ms`; an unsupported `GIGAAM_STREAM_CONTEXT_MS` falls back to the smallest supported value.
4. nginx auth: a valid `llm-labile` key returns `101`, a missing or invalid key returns `401`, and the subrequest reaches litellm `/v1/models`.
5. Extension: with `STREAM_DICTATION_AUDIO_CMD` replaying a WAV, run omp in a PTY, invoke `/stream-dictation`, and assert that the composer fills while the stream is active and keeps the final text after stop. Test the shortcut conflict path.
6. Failure paths: no key, missing capture binary, rejected handshake, server `busy`, dropped WebSocket, and flush timeout. Each leaves the composer text intact and clears the stream guard.
7. Resource check: measure the service RSS with batch and streaming active; keep `MemoryMax=6G` unless measured otherwise. `systemctl --failed` must be empty.
8. Manual acceptance: on pc/notebook with a real microphone, speak Russian, confirm text appears during speech, and confirm the existing buffered dictation still works.

## Rejected alternatives

- `local/gigaam-multilingual-v2`: not v4, about 800 MB locally, and only a VAD preview, not true streaming.
- System dictation daemon: needs input-injection permissions and is less reliable in a TUI.
- Separate streaming server process: duplicates the 464 MB model and the 6 GB memory cap.
- litellm `/v1/audio/transcriptions` for streaming: the wire is request and response, not incremental.
- Direct public GigaAM port: no authentication and a second public surface.
- Long-lived query token: leaks in logs and proxy history.
- Cursor-relative composer insertion: unpredictable with concurrent edits; base plus accumulated text is deterministic.
- `text`, `srt` and `vtt` response formats: omp dictation uses JSON; litellm still emits `usage:null` for those formats.

## Risks and open questions

- `GigaAMStreaming` contexts on the downloaded `v4_rnnt` checkpoint are verified by the startup log and the server WebSocket test. The README documents 160, 320 and 640 ms.
- Bun WebSocket header support is the first implementation probe. The fallback is the subprotocol mapping, not a query token.
- nginx `auth_request` with a WebSocket upgrade is verified before the extension is wired.
- Shared-model batch behavior is covered by the batch regression test. If it fails, the fallback is a second model instance or a lock that restores `encoder.chunk_size`.
- `parec` and `pw-record` availability on pc/notebook is handled by the omp package list and a clear error.
- The stream is single-user and single-stream. It is not a general multiuser ASR service.
- Manual editing during dictation is overwritten; the status warns. A cursor-relative mode is out of scope.
- A 160 ms context favors latency. If Russian accuracy suffers, `GIGAAM_STREAM_CONTEXT_MS` can move to 320 or 640 without code changes.

## Implementation order

0. Probe Bun WebSocket header support and nginx `auth_request` with a minimal upgrade request.
1. Server model wrapper, context logging, WebSocket endpoint and headless stream test.
2. Batch regression on the shared model.
3. nginx stream location, auth subrequest and handshake tests.
4. Extension capture, WebSocket client, composer updates, shortcut and test seam.
5. Nix wiring, package additions, docs and `switch`.
6. Manual microphone acceptance on pc/notebook.

## Rollback

Remove the nginx stream location and the omp extension. The GigaAM batch endpoint and litellm contract remain unchanged. Removing the streaming wrapper restores the exact pre-change server. The buffered dictation path is never modified.
