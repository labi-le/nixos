# Streaming Dictation Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Live Russian dictation in omp on pc/notebook, with GigaAM v4 RNNT on `server` streaming text into the composer while the user speaks.

**Architecture:** One GigaAM model is wrapped in `GigaAMStreaming` and exposed over an authenticated WebSocket on `llm.labile.cc`. An omp extension captures the microphone with `parec`, streams 16 kHz PCM, accumulates server deltas and updates the composer. The existing buffered dictation and litellm batch endpoint stay unchanged.

**Tech Stack:** Python 3.14, FastAPI WebSocket, PyTorch, GigaAM 1.0.0, Angie/nginx, TypeScript, Bun, omp extensions, Nix.

**Spec:** `docs/superpowers/specs/2026-12-11-streaming-dictation-design.md`

## Global Constraints

- Model: GigaAM `v4_rnnt`, one loaded model shared by batch and streaming. No second model instance and no `local/gigaam-multilingual-v2`.
- Streaming context: `160`, `320` or `640` ms. `GIGAAM_STREAM_CONTEXT_MS` wins when supported, otherwise the smallest supported value. Log the supported list at startup.
- Audio: raw PCM, s16le, 16 kHz, mono. Client packets are 160 ms.
- Public endpoint: `wss://llm.labile.cc/v1/audio/stream`.
- Auth: nginx `auth_request` to `http://127.0.0.1:27015/v1/models` with the existing `llm-labile` bearer. No new secret and no long-lived query token. Clear `Authorization` and `Sec-WebSocket-Protocol` before the GigaAM upstream.
- Server concurrency: one active stream. `transcribe_partial` and `flush` run through `asyncio.to_thread` under the shared `inference_lock`. A second stream gets `{"error":"busy"}` and close code `1013`.
- Extension: command `/stream-dictation` always; shortcut `alt+d` only when `pi.getShortcutConflict("alt+d")` reports no conflict. Composer text is `base + accumulated`, written with `ctx.ui.setEditorText`.
- Stop order: `SIGTERM` capture, drain stdout, send `flush`, wait for `final` for at most five seconds.
- The existing buffered microphone path and `modelRoles.dictation` must keep working.
- No code comments. Commit subjects use the repo style, one line, imperative after the colon.

## Review Focus

1. Stop ordering: the last audio frame must reach the server before `flush`, or the final words are lost. Task 3 tests stop before flush.
2. Concurrent streams: a second WebSocket must not corrupt the first stream's state. Task 1 tests the busy response.
3. Public auth: an invalid or missing bearer must fail before audio reaches GigaAM. Task 2 tests 401 and no upstream connection.
4. Shared model: batch transcription text and the `usage` duration object must stay unchanged while streaming is active. Task 1 tests the batch regression.
5. Bun WebSocket auth: if custom headers are unsupported, the subprotocol fallback must work, with no query token. Task 0 probes the transport; Tasks 2 and 3 test the chosen mode.

## Task 0: Probe Bun WebSocket transport

**Files:**
- Create: `/tmp/nix/stream-ws-probe.ts` (throwaway, not committed)

**Interfaces:**
- Produces: the transport decision `AUTH_MODE` = `header` or `subprotocol`, used by Tasks 2 and 3.

- [ ] **Step 1: Write the probe**

The script starts a `Bun.serve` WebSocket server on a random localhost port. Its `upgrade` prints the `authorization` and `sec-websocket-protocol` headers and accepts the connection. The client opens the socket with `new WebSocket(url, { headers: { Authorization: "Bearer probe" } })` and a two second timeout.

- [ ] **Step 2: Run the header probe**

Run: `bun /tmp/nix/stream-ws-probe.ts`
Expected: the server prints `authorization: Bearer probe`. Record `AUTH_MODE=header`.

- [ ] **Step 3: Run the subprotocol probe if headers failed**

Change the client to `new WebSocket(url, ["probe-token"])`.
Run: `bun /tmp/nix/stream-ws-probe.ts`
Expected: the server prints `sec-websocket-protocol: probe-token`. Record `AUTH_MODE=subprotocol`.

- [ ] **Step 4: Delete the throwaway probe**

No commit in this task.

## Task 1: GigaAM streaming server and headless test

**Files:**
- Modify: `modules/gigaam/server.py`
- Modify: `modules/gigaam/default.nix`
- Create: `modules/gigaam/stream-test.ts`

**Interfaces:**
- Consumes: the existing `model`, `inference_lock`, `DEFAULT_LANGUAGE`, `render`.
- Produces: WebSocket `/v1/audio/stream` with the protocol below; `GIGAAM_STREAM_CONTEXT_MS`; `stream_model`; `resolve_stream_context(stream_model, configured) -> int`; `pick_stream_text(result) -> str`; `stream_infer(payload: bytes) -> str`; `stream_flush() -> str`.
- Test script env: `STREAM_URL` default `ws://127.0.0.1:8098/v1/audio/stream`, `STREAM_WAV` default `/tmp/nix/gigaam/example.wav`, `STREAM_KEY` optional, `EXPECT_AUTH_FAIL` optional.

Protocol:

```text
client binary: raw PCM s16le 16 kHz mono
client text:   {"type":"flush"}
server text:   {"text":"<delta>","final":false}
server text:   {"text":"<delta>","final":true}
server text:   {"error":"<message>"} then close
```

- [ ] **Step 1: Write the failing integration test**

`modules/gigaam/stream-test.ts` uses `Bun.spawnSync` with `ffmpeg -v error -i $STREAM_WAV -f s16le -ac 1 -ar 16000 -` to produce raw PCM. The default `/tmp/nix/gigaam/example.wav` exists from the earlier GigaAM verification; `STREAM_WAV` overrides it. It opens the WebSocket, sends 5120-byte chunks, asserts that at least one partial contains `Ничьих`, sends `{"type":"flush"}`, and asserts the final text contains `Ничьих`.

While the first socket is open, the test opens a second socket and asserts the busy error or close code `1013`. It also calls `http://127.0.0.1:8098/health` with a one second timeout and asserts `200`, proving the event loop is not blocked. It POSTs the original WAV to `http://127.0.0.1:8098/v1/audio/transcriptions` with `model=gigaam-v4`, `language=ru`, `response_format=json`, and asserts the text contains `Ничьих` and `usage.type === "duration"`.

- [ ] **Step 2: Run the test to verify it fails**

Run: `bun modules/gigaam/stream-test.ts`
Expected: the WebSocket handshake fails against the current service. The batch assertion may pass; the script exits non-zero.

- [ ] **Step 3: Wrap the shared model and choose the context**

In `modules/gigaam/server.py`, after the existing `model` load:

```python
stream_model = GigaAMStreaming(model, language=DEFAULT_LANGUAGE)
supported = stream_model.supported_future_context_ms
configured = int(os.environ.get("GIGAAM_STREAM_CONTEXT_MS", "0") or "0")
context = configured if configured in supported else min(supported)
if configured and configured not in supported:
    print(f"gigaam streaming: unsupported context {configured}, using {context}", file=sys.stderr)
stream_model.set_future_context_ms(context)
print(f"gigaam streaming: contexts={list(supported)} using={context}", file=sys.stderr)
```

Import `asyncio`, `sys` and `GigaAMStreaming`. Add `GIGAAM_STREAM_CONTEXT_MS = "160"` to `modules/gigaam/default.nix`.

- [ ] **Step 4: Implement the WebSocket endpoint and locking**

Add `stream_guard = threading.Lock()`. `stream_infer` and `stream_flush` acquire `inference_lock`, call `stream_model.transcribe_partial` or `stream_model.flush`, and return the selected head text. `pick_stream_text` prefers `e2e`, then `raw`, then the single result.

The handler accepts the socket, rejects with busy and code `1013` when `stream_guard.acquire(blocking=False)` fails, resets the streaming state, and loops over `websocket.receive()`. Binary payloads become `torch.frombuffer(bytearray(payload), dtype=torch.int16).float() / 32768` and are processed with `await asyncio.to_thread(stream_infer, payload)`. The `flush` text frame is processed with `await asyncio.to_thread(stream_flush)` and ends the loop. Each non-empty delta is sent as `{"text": delta, "final": false}`; the flush response is `{"text": delta, "final": true}`. The `finally` block resets the state and releases `stream_guard`.

- [ ] **Step 5: Deploy and run the test**

Run: `make switch`
Expected: `gigaam` restarts and loads the model. Then run `bun modules/gigaam/stream-test.ts`.
Expected: partial text, final text, busy response, health `200`, and batch text plus `usage.type === "duration"` all pass.

- [ ] **Step 6: Check the startup log and batch endpoint**

Run: `journalctl -u gigaam -n 50 --no-pager`
Expected: one line naming `contexts` and `using`. Run `curl -s http://127.0.0.1:8098/health`.
Expected: `{"status":"ok","model":"v4_rnnt"}`. Run `systemctl show gigaam -p MemoryCurrent -p MemoryMax`.
Expected: `MemoryCurrent` stays below `MemoryMax` (6G).

- [ ] **Step 7: Commit**

Commit with `commit.draft()` and `d.commit("gigaam: add streaming websocket")`. Include `modules/gigaam/server.py`, `modules/gigaam/default.nix`, and `modules/gigaam/stream-test.ts`.

## Task 2: Public nginx WebSocket and auth

**Files:**
- Modify: `modules/nginx.nix`
- Modify: `modules/gigaam/stream-test.ts`

**Interfaces:**
- Consumes: Task 1's `/v1/audio/stream` and the test script.
- Produces: `wss://llm.labile.cc/v1/audio/stream`, authenticated by litellm `/v1/models`; negative auth mode `EXPECT_AUTH_FAIL=1`.

- [ ] **Step 1: Extend the test with public auth assertions**

When `STREAM_KEY` is unset, read `LLM_LABILE_API_KEY` from `/run/agenix/llm-labile-env`. When `EXPECT_AUTH_FAIL=1`, expect the WebSocket open to fail or close with `401` and exit `0`; a successful open exits non-zero. Use `AUTH_MODE` from Task 0 for the header or subprotocol.

Run: `STREAM_URL=wss://llm.labile.cc/v1/audio/stream bun modules/gigaam/stream-test.ts`
Expected before nginx: handshake failure or `404`, non-zero.

- [ ] **Step 2: Add the stream and auth locations**

In `modules/nginx.nix`, extend `llmGateway` with `streamLocation` and `authLocation` following the existing `apiLocation` and `internalLocation` patterns. The exact required directives:

```nginx
location = /v1/audio/stream {
  proxy_pass http://127.0.0.1:8098;
  proxy_http_version 1.1;
  proxy_set_header Upgrade $http_upgrade;
  proxy_set_header Connection "upgrade";
  proxy_set_header Authorization "";
  proxy_set_header Sec-WebSocket-Protocol "";
  proxy_buffering off;
  proxy_read_timeout 1h;
  proxy_send_timeout 1h;
  auth_request /_gigaam_auth;
}

location = /_gigaam_auth {
  internal;
  proxy_pass http://127.0.0.1:27015/v1/models;
  proxy_pass_request_body off;
  proxy_set_header Content-Length "";
  proxy_set_header Connection "";
  proxy_set_header Authorization $http_authorization;
  proxy_set_header Sec-WebSocket-Protocol "";
}
```

If `AUTH_MODE=subprotocol`, add a `map` that fills the auth header from `$http_sec_websocket_protocol` when `$http_authorization` is empty. Keep the main upstream headers cleared.

- [ ] **Step 3: Deploy and verify the valid path**

Run: `make switch`
Run: `STREAM_URL=wss://llm.labile.cc/v1/audio/stream bun modules/gigaam/stream-test.ts`
Expected: the same partial, final, busy and batch assertions pass through nginx.

- [ ] **Step 4: Verify the negative paths**

Run: `EXPECT_AUTH_FAIL=1 STREAM_KEY=invalid STREAM_URL=wss://llm.labile.cc/v1/audio/stream bun modules/gigaam/stream-test.ts`
Expected: exit `0` after `401`.

Run: `EXPECT_AUTH_FAIL=1 STREAM_KEY="" STREAM_URL=wss://llm.labile.cc/v1/audio/stream bun modules/gigaam/stream-test.ts`
Expected: exit `0` after `401`.

- [ ] **Step 5: Commit**

Commit with `d.commit("nginx: proxy streaming dictation")`. Include `modules/nginx.nix` and `modules/gigaam/stream-test.ts`.

## Task 3: omp extension

**Files:**
- Create: `modules/omp/extensions/stream-dictation.ts`
- Create: `modules/omp/extensions/stream-dictation.test.ts`
- Modify: `modules/omp/install.nix`
- Modify: `modules/omp/packages.nix`

**Interfaces:**
- Consumes: Task 2's public WSS and `AUTH_MODE`.
- Produces: `createStreamDictation(deps: StreamDictationDeps, ui: DictationUI): StreamDictation`; `streamDictation(pi: ExtensionAPI, overrides?: Partial<StreamDictationDeps>): void`.
- `Capture` interface: `start(onData: (chunk: Uint8Array) => void): Promise<void>` and `stop(): Promise<void>`.
- `DictationUI` interface: `supportsEditor`, `getEditorText`, `setEditorText`, `setStatus`, `notify`.
- `StreamDictationDeps.finalTimeoutMs` defaults to `5000`; tests use `50` to exercise the timeout path.

- [ ] **Step 1: Write the failing extension tests**

`modules/omp/extensions/stream-dictation.test.ts` imports `createStreamDictation` and `streamDictation`. A `Bun.serve` WebSocket server records the handshake header or subprotocol, sends `{"text":"привет ","final":false}`, then `{"text":"мир","final":true}`. A fake capture emits two PCM chunks and records when `stop()` resolves. A fake UI starts with `"start: "` and records every `setEditorText`.

Assertions:

- The composer texts are `"start: привет "` and `"start: привет мир"`.
- The fake capture's stop resolves before the server receives the `flush` frame.
- The server handshake carries the key using `AUTH_MODE`.
- A missing editor or rejected handshake produces a notification and no composer change.
- A server that closes before `final`, and a `finalTimeoutMs=50` flush timeout, leave the accumulated text and notify.
- A fake `pi` registers `/stream-dictation`; `alt+d` is registered only when `getShortcutConflict` returns no conflict.

Run: `bun test modules/omp/extensions/stream-dictation.test.ts`
Expected: fail because the module does not exist.

- [ ] **Step 2: Implement the core stream client and composer**

Implement `createStreamDictation` with the capture, WebSocket and UI deps. On start, check `supportsEditor`, read the base text, connect, and send chunks as binary frames. Parse server JSON, accumulate deltas, and call `setEditorText(base + accumulated)`.

- [ ] **Step 3: Implement the stop sequence**

On stop, call `capture.stop()` and wait for it to resolve, send `{"type":"flush"}`, wait for `final` for at most 5000 ms, leave the final text, and close the socket. Every failure path notifies and keeps the accumulated text. Clean up on `session_shutdown`.

- [ ] **Step 4: Implement the production capture and registration**

Use `parec --format=s16le --rate=16000 --channels=1 --raw --latency-msec=50`; fall back to `pw-record` with the same format. Honor `STREAM_DICTATION_AUDIO_CMD` for tests. Read `LLM_LABILE_API_KEY` from `/run/agenix/llm-labile-env`. Register the command always and the shortcut only after the conflict check.

- [ ] **Step 5: Wire Nix and deploy the extension**

Add `L+ ${files.agentDir}/extensions/stream-dictation.ts - - - - ${./extensions/stream-dictation.ts}` to `modules/omp/install.nix`. Add `pkgs.pulseaudio` and `pkgs.pipewire` to `modules/omp/packages.nix`.

Run: `nix eval --raw .#nixosConfigurations.server.config.system.build.toplevel.drvPath`
Expected: a store path.

Run: `nix eval --raw .#nixosConfigurations.pc.config.system.build.toplevel.drvPath`
Expected: a store path.

Run: `nix eval --raw .#nixosConfigurations.notebook.config.system.build.toplevel.drvPath`
Expected: a store path.

Run: `bun test modules/omp/extensions/stream-dictation.test.ts`
Expected: all tests pass.

- [ ] **Step 6: Commit**

Commit with `d.commit("omp: add streaming dictation")`. Include both extension files, `modules/omp/install.nix`, and `modules/omp/packages.nix`.

## Task 4: Deploy, document and accept

**Files:**
- Modify: `docs/routes-notes.md`
- Modify: `docs/nginx.md`

**Interfaces:**
- Consumes: Tasks 1 to 3.
- Produces: documented endpoint, auth, command, shortcut and manual acceptance.

- [ ] **Step 1: Update the service docs**

In `docs/routes-notes.md` § gigaam, document `/v1/audio/stream`, the one active stream, the shared model, `GIGAAM_STREAM_CONTEXT_MS`, and the 160/320/640 contexts. In § omp, document `/stream-dictation`, `alt+d`, the auth through the litellm key, `parec`/`pw-record`, and the unchanged buffered path. In `docs/nginx.md`, document the stream location, `auth_request`, cleared upstream headers and the one hour timeouts.

- [ ] **Step 2: Deploy on server and client hosts**

Run `make switch` on `server`, then on `pc` and `notebook` through the repo's remote flow. Restart omp on the client hosts so the extension is loaded. Do not change `modelRoles.dictation`.

- [ ] **Step 3: Run the automated checks**

Run: `bun modules/gigaam/stream-test.ts`
Expected: local pass.

Run: `STREAM_URL=wss://llm.labile.cc/v1/audio/stream bun modules/gigaam/stream-test.ts`
Expected: public pass.

Run: `EXPECT_AUTH_FAIL=1 STREAM_KEY=invalid STREAM_URL=wss://llm.labile.cc/v1/audio/stream bun modules/gigaam/stream-test.ts`
Expected: exit `0`.

Run: `bun test modules/omp/extensions/stream-dictation.test.ts`
Expected: pass.

Run: `systemctl --failed --no-pager` and `systemctl is-active gigaam`
Expected: no failed units and `active`.

- [ ] **Step 4: Manual microphone acceptance**

On pc/notebook, start `/stream-dictation` or press `alt+d`, speak Russian, and watch the composer fill while speaking. Stop and confirm the final text stays. Confirm the existing buffered microphone button still works. Report the result; this step cannot run headlessly.

- [ ] **Step 5: Commit the docs**

Commit with `d.commit("docs: document streaming dictation")`. Include `docs/routes-notes.md` and `docs/nginx.md`.

## Rollback

Remove the nginx stream location and the omp extension. The GigaAM batch endpoint and the existing buffered dictation remain. Removing the `GigaAMStreaming` wrapper restores the pre-change server.
