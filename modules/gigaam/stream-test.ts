import { spawnSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { connect as netConnect } from "node:net";
import { connect as tlsConnect } from "node:tls";

const STREAM_URL = process.env.STREAM_URL ?? "ws://127.0.0.1:8098/v1/audio/stream";
const STREAM_WAV = process.env.STREAM_WAV ?? "/tmp/nix/gigaam/example.wav";
const STREAM_KEY_ENV = process.env.STREAM_KEY;
const EXPECT_AUTH_FAIL = process.env.EXPECT_AUTH_FAIL === "1";
const HEALTH_URL = "http://127.0.0.1:8098";
const SECRET_PATH = "/run/agenix/llm-labile-env";
const SECRET_NAME = "LLM_LABILE_API_KEY";
const CHUNK_BYTES = 5120;

type Frame = { text?: string; final?: boolean; error?: string };

type Store = {
  frames: Frame[];
  closed: boolean;
  code: number;
  reason: string;
};

function streamKey() {
  if (STREAM_KEY_ENV === "") {
    return "";
  }
  if (STREAM_KEY_ENV !== undefined) {
    return STREAM_KEY_ENV;
  }
  const line = readFileSync(SECRET_PATH, "utf8")
    .split("\n")
    .find((entry) => entry.startsWith(`${SECRET_NAME}=`));
  if (!line) {
    throw new Error(`${SECRET_NAME} missing from ${SECRET_PATH}`);
  }
  return line.slice(SECRET_NAME.length + 1).trim();
}

function authHeaders(key: string) {
  return key ? { Authorization: `Bearer ${key}` } : undefined;
}

function httpBase(url: string) {
  const parsed = new URL(url);
  parsed.protocol = parsed.protocol === "wss:" ? "https:" : "http:";
  parsed.pathname = "";
  parsed.search = "";
  return parsed.origin;
}

const BASE_URL = httpBase(STREAM_URL);

function connect(url: string, key: string, openTimeoutMs = 10000) {
  const store: Store = { frames: [], closed: false, code: 0, reason: "" };
  const headers = authHeaders(key);
  const ws = new WebSocket(url, headers ? { headers } : undefined);
  const { promise: opened, resolve: onOpen, reject: onClose } = Promise.withResolvers<void>();
  const timer = setTimeout(() => {
    onClose(new Error(`open timeout: ${url}`));
  }, openTimeoutMs);
  ws.onopen = () => {
    clearTimeout(timer);
    onOpen();
  };
  ws.onmessage = (event) => {
    store.frames.push(JSON.parse(String(event.data)) as Frame);
  };
  ws.onclose = (event) => {
    clearTimeout(timer);
    store.closed = true;
    store.code = event.code;
    store.reason = event.reason;
    onClose(new Error(`socket closed before open: ${event.code} ${event.reason}`));
  };
  ws.onerror = () => {};
  return { ws, store, opened };
}

function handshakeStatus(url: string, key: string) {
  const target = new URL(url);
  const secure = target.protocol === "wss:";
  const port = Number(target.port || (secure ? 443 : 80));
  const handshake = Promise.withResolvers<number>();
  const socket = secure
    ? tlsConnect({ host: target.hostname, port, servername: target.hostname })
    : netConnect({ host: target.hostname, port });
  let buffer = Buffer.alloc(0);
  socket.setTimeout(10000, () => {
    socket.destroy(new Error(`handshake timeout: ${url}`));
  });
  socket.on(secure ? "secureConnect" : "connect", () => {
    const request = [
      `GET ${target.pathname}${target.search} HTTP/1.1`,
      `Host: ${target.host}`,
      "Upgrade: websocket",
      "Connection: Upgrade",
      `Sec-WebSocket-Key: ${randomBytes(16).toString("base64")}`,
      "Sec-WebSocket-Version: 13",
      ...(key ? [`Authorization: Bearer ${key}`] : []),
      "",
      "",
    ];
    socket.write(request.join("\r\n"));
  });
  socket.on("data", (chunk) => {
    buffer = Buffer.concat([buffer, chunk]);
    const end = buffer.indexOf("\r\n");
    if (end === -1) {
      return;
    }
    const statusLine = buffer.toString("utf8", 0, end);
    socket.destroy();
    const match = /^HTTP\/\d\.\d (\d{3})/.exec(statusLine);
    if (match) {
      handshake.resolve(Number(match[1]));
    } else {
      handshake.reject(new Error(`unexpected handshake response: ${statusLine}`));
    }
  });
  socket.on("error", handshake.reject);
  socket.on("close", () => {
    handshake.reject(new Error(`handshake closed before response: ${url}`));
  });
  return handshake.promise;
}

function textOf(frames: Frame[], final?: boolean) {
  return frames
    .filter((frame) => frame.text !== undefined && (final === undefined || frame.final === final))
    .map((frame) => frame.text)
    .join("");
}

function assertNoError(store: Store, label: string) {
  const failure = store.frames.find((frame) => frame.error !== undefined);
  if (failure) {
    throw new Error(`${label}: server error: ${failure.error}`);
  }
  if (store.closed && !store.frames.some((frame) => frame.final === true)) {
    throw new Error(`${label}: socket closed without final: ${store.code} ${store.reason}`);
  }
}

function delay(ms: number) {
  const { promise, resolve } = Promise.withResolvers<void>();
  setTimeout(resolve, ms);
  return promise;
}

async function waitFor(label: string, predicate: () => boolean, timeoutMs = 60000) {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() > deadline) {
      throw new Error(`timeout waiting for ${label}`);
    }
    await delay(20);
  }
}

async function main() {
  const key = streamKey();

  if (EXPECT_AUTH_FAIL) {
    const status = await handshakeStatus(STREAM_URL, key);
    if (status !== 401) {
      throw new Error(`expected the stream handshake to be rejected with 401, got ${status}`);
    }
    console.log("auth: rejected 401");
    return;
  }

  const ffmpeg = spawnSync(
    "ffmpeg",
    ["-v", "error", "-i", STREAM_WAV, "-f", "s16le", "-ac", "1", "-ar", "16000", "-"],
    { maxBuffer: 64 * 1024 * 1024 },
  );
  if (ffmpeg.error) {
    throw ffmpeg.error;
  }
  if (ffmpeg.status !== 0) {
    throw new Error(`ffmpeg failed: ${String(ffmpeg.stderr)}`);
  }
  const pcm = new Uint8Array(ffmpeg.stdout);
  if (pcm.length === 0) {
    throw new Error(`no PCM produced from ${STREAM_WAV}`);
  }
  console.log(`audio: ${pcm.length} bytes from ${STREAM_WAV}`);

  const first = connect(STREAM_URL, key);
  await first.opened;
  for (let offset = 0; offset < pcm.length; offset += CHUNK_BYTES) {
    first.ws.send(pcm.subarray(offset, Math.min(offset + CHUNK_BYTES, pcm.length)));
    if (first.store.closed) {
      throw new Error(`socket closed while sending: ${first.store.code} ${first.store.reason}`);
    }
  }
  await waitFor("partial text", () => {
    assertNoError(first.store, "partial");
    return textOf(first.store.frames, false).includes("Ничьих");
  });
  const partial = textOf(first.store.frames, false);
  console.log(`partial: ${JSON.stringify(partial)}`);

  const second = connect(STREAM_URL, key, 5000);
  second.opened.catch(() => {});
  await waitFor("busy response", () => second.store.frames.length > 0 || second.store.closed, 5000);
  const busyFrame = second.store.frames.find((frame) => frame.error !== undefined);
  const busy = busyFrame?.error?.includes("busy") || second.store.code === 1013;
  if (!busy) {
    throw new Error(
      `expected busy error or close 1013, got frames=${JSON.stringify(second.store.frames)} code=${second.store.code}`,
    );
  }
  console.log(`busy: ${busyFrame ? busyFrame.error : `close ${second.store.code}`}`);
  second.ws.close();

  const health = await fetch(`${HEALTH_URL}/health`, { signal: AbortSignal.timeout(1000) });
  if (health.status !== 200) {
    throw new Error(`health: ${health.status}`);
  }
  console.log(`health: ${health.status} ${JSON.stringify(await health.json())}`);

  const batchHeaders = BASE_URL === HEALTH_URL ? undefined : authHeaders(key);
  const wav = await Bun.file(STREAM_WAV).arrayBuffer();
  const form = new FormData();
  form.set("file", new Blob([wav], { type: "audio/wav" }), "example.wav");
  form.set("model", "gigaam-v4");
  form.set("language", "ru");
  form.set("response_format", "json");
  const response = await fetch(`${BASE_URL}/v1/audio/transcriptions`, {
    method: "POST",
    body: form,
    headers: batchHeaders,
    signal: AbortSignal.timeout(120000),
  });
  if (!response.ok) {
    throw new Error(`batch: ${response.status} ${await response.text()}`);
  }
  const batch = (await response.json()) as { text?: string; usage?: { type?: string } };
  if (!batch.text?.includes("Ничьих")) {
    throw new Error(`batch text missing Ничьих: ${JSON.stringify(batch.text)}`);
  }
  if (batch.usage?.type !== "duration") {
    throw new Error(`batch usage missing duration: ${JSON.stringify(batch.usage)}`);
  }
  console.log(`batch: ${JSON.stringify(batch.text)} usage=${batch.usage.type}`);

  first.ws.send(JSON.stringify({ type: "flush" }));
  await waitFor("final text", () => {
    assertNoError(first.store, "final");
    return first.store.frames.some((frame) => frame.final === true);
  });
  const finalFrame = first.store.frames.find((frame) => frame.final === true);
  const finalText = textOf(first.store.frames);
  if (!finalText.includes("Ничьих")) {
    throw new Error(`final text missing Ничьих: ${JSON.stringify(finalText)}`);
  }
  console.log(`final delta: ${JSON.stringify(finalFrame?.text ?? "")}`);
  console.log(`final text: ${JSON.stringify(finalText)}`);
  first.ws.close();
}

main()
  .then(() => {
    console.log("PASS");
    process.exit(0);
  })
  .catch((error: Error) => {
    console.error(`FAIL: ${error.message}`);
    process.exit(1);
  });
