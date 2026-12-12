import { expect, test } from "bun:test";
import { existsSync, unlinkSync } from "node:fs";
import {
  createNeonVisualizer,
  createStreamDictation,
  renderNeonVisualizer,
  streamDictation,
  type Capture,
  type DictationSocket,
  type DictationUI,
} from "./stream-dictation";

type ServerSocket = { send(data: string): void; close(): void };

type ServerBehavior = {
  open?: (ws: ServerSocket) => void;
  flush?: (ws: ServerSocket) => void;
};

function startServer(behavior: ServerBehavior = {}) {
  const state = { auth: null as string | null, flushes: 0 };
  const server = Bun.serve({
    port: 0,
    fetch(request, srv) {
      state.auth = request.headers.get("authorization");
      if (new URL(request.url).pathname === "/reject") {
        return new Response("unauthorized", { status: 401 });
      }
      if (srv.upgrade(request, { data: null })) return undefined as unknown as Response;
      return new Response("upgrade failed", { status: 500 });
    },
    websocket: {
      open(ws) {
        behavior.open?.(ws);
      },
      message(ws, message) {
        if (typeof message !== "string") return;
        if (message !== "flush") return;
        state.flushes += 1;
        behavior.flush?.(ws);
      },
    },
  });
  return {
    state,
    url: `ws://127.0.0.1:${server.port}/stream`,
    stop: () => server.stop(true),
  };
}

class FakeCapture implements Capture {
  stopped = false;
  started = false;
  startCount = 0;
  stopCount = 0;
  private stopGate = Promise.withResolvers<void>();
  private stopCalled = Promise.withResolvers<void>();
  constructor(private readonly chunks: Uint8Array[] = []) {}
  async start(onData: (chunk: Uint8Array) => void) {
    this.started = true;
    this.startCount += 1;
    for (const chunk of this.chunks) {
      onData(chunk);
      await Promise.resolve();
    }
  }
  async stop() {
    this.stopCount += 1;
    this.stopCalled.resolve();
    await this.stopGate.promise;
    this.stopped = true;
  }
  release() {
    this.stopGate.resolve();
  }
  async waitUntilStopCalled() {
    await this.stopCalled.promise;
  }
}

function fakeUi(options: { text?: string; supportsEditor?: boolean } = {}) {
  const texts: string[] = [];
  const notifications: Array<{ message: string; level?: string }> = [];
  const statuses: Array<string | undefined> = [];
  let editor = options.text ?? "start: ";
  const ui: DictationUI = {
    supportsEditor: options.supportsEditor ?? true,
    getEditorText: () => editor,
    setEditorText: (text) => {
      editor = text;
      texts.push(text);
    },
    setStatus: (status) => {
      statuses.push(status);
    },
    notify: (message, level) => {
      notifications.push({ message, level });
    },
  };
  return { ui, texts, notifications, statuses };
}

const connect = (url: string, headers: Record<string, string>) =>
  new WebSocket(url, { headers } as never) as unknown as DictationSocket;

function extensionCtx(ui: DictationUI) {
  return {
    ui: {
      supportsEditor: ui.supportsEditor,
      getEditorText: () => ui.getEditorText(),
      setEditorText: (text: string) => ui.setEditorText(text),
      setStatus: (_key: string, status?: string) => ui.setStatus(status),
      notify: (message: string, level?: "info" | "warning" | "error") =>
        ui.notify(message, level),
    },
  };
}

function dictationFor(options: {
  url: string;
  ui: DictationUI;
  capture?: Capture;
  key?: string | null;
  finalTimeoutMs?: number;
  meterTickMs?: number;
}) {
  return createStreamDictation(
    {
      capture: options.capture ?? new FakeCapture(),
      url: options.url,
      key: options.key === undefined ? "secret" : options.key,
      finalTimeoutMs: options.finalTimeoutMs ?? 500,
      meterTickMs: options.meterTickMs ?? 10,
      createSocket: connect,
    },
    options.ui,
  );
}

async function until(predicate: () => boolean, attempts = 2000) {
  for (let attempt = 0; attempt < attempts; attempt += 1) {
    if (predicate()) return;
    const yieldTurn = Promise.withResolvers<void>();
    setTimeout(yieldTurn.resolve, 0);
    await yieldTurn.promise;
  }
  throw new Error("condition not met in time");
}

test("streams transcripts into the composer and flushes after the capture stops", async () => {
  const capture = new FakeCapture([new Uint8Array([1, 2]), new Uint8Array([3, 4])]);
  const seen = { stoppedAtFlush: null as boolean | null };
  const { state, url, stop } = startServer({
    open: (ws) => ws.send(JSON.stringify({ text: "привет ", final: false })),
    flush: (ws) => {
      seen.stoppedAtFlush = capture.stopped;
      ws.send(JSON.stringify({ text: "привет мир", final: true }));
    },
  });
  const { ui, texts, notifications, statuses } = fakeUi();
  const dictation = dictationFor({ url, capture, ui });

  await dictation.start();
  await until(() => texts.length >= 1);
  expect(texts).toEqual(["start: привет "]);
  expect(statuses[0]).toBe("🎙 Starting…");
  expect(statuses[1]).toMatch(/^🎙 [▁▂▃▄▅▆▇█]{8} · Stop$/);

  const stopping = dictation.stop();
  await capture.waitUntilStopCalled();
  expect(state.flushes).toBe(0);
  expect(seen.stoppedAtFlush).toBeNull();
  capture.release();
  await stopping;

  expect(texts.at(-1)).toBe("start: привет мир");
  expect(seen.stoppedAtFlush).toBe(true);
  expect(state.flushes).toBe(1);
  expect(state.auth).toBe("Bearer secret");
  expect(notifications).toEqual([]);

  stop();
});

test("notifies without touching the composer when the editor is missing", async () => {
  const { url, stop } = startServer();
  const { ui, texts, notifications } = fakeUi({ supportsEditor: false });
  const dictation = dictationFor({ url, ui });

  await dictation.start();
  expect(texts).toEqual([]);
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.message).toContain("editor");

  stop();
});

test("notifies without touching the composer when the handshake is rejected", async () => {
  const { url, stop } = startServer();
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url: url.replace("/stream", "/reject"), ui });

  await dictation.start();
  expect(texts).toEqual([]);
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.level).toBe("error");

  stop();
});

test("notifies when the key is missing", async () => {
  const { url, stop } = startServer();
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url, ui, key: null });

  await dictation.start();
  expect(texts).toEqual([]);
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.message).toContain("LLM_LABILE_API_KEY");

  stop();
});

test("keeps accumulated text when the server closes before final", async () => {
  const { url, stop } = startServer({
    open: (ws) => ws.send(JSON.stringify({ text: "привет ", final: false })),
    flush: (ws) => ws.close(),
  });
  const capture = new FakeCapture();
  capture.release();
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url, ui, capture });

  await dictation.start();
  await until(() => texts.length >= 1);
  await dictation.stop();

  expect(texts.at(-1)).toBe("start: привет ");
  expect(notifications.length).toBe(1);
  expect(dictation.isActive()).toBe(false);

  stop();
});

test("stops the capture when the server closes while recording", async () => {
  const { url, stop } = startServer({
    open: (ws) => {
      ws.send(JSON.stringify({ text: "привет ", final: false }));
      ws.close();
    },
  });
  const capture = new FakeCapture();
  capture.release();
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url, ui, capture });

  await dictation.start();
  await until(() => texts.length >= 1);
  await until(() => capture.stopped && !dictation.isActive());

  expect(capture.stopCount).toBeGreaterThanOrEqual(1);
  expect(dictation.isActive()).toBe(false);
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.message).toContain("closed before final");
  expect(texts.at(-1)).toBe("start: привет ");

  await dictation.dispose();
  stop();
});

test("times out waiting for final and keeps accumulated text", async () => {
  const { url, stop } = startServer({
    open: (ws) => ws.send(JSON.stringify({ text: "привет ", final: false })),
  });
  const capture = new FakeCapture();
  capture.release();
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url, ui, capture, finalTimeoutMs: 50 });

  await dictation.start();
  await until(() => texts.length >= 1);
  const started = Date.now();
  await dictation.stop();
  const elapsed = Date.now() - started;

  expect(elapsed).toBeGreaterThanOrEqual(40);
  expect(texts.at(-1)).toBe("start: привет ");
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.message).toContain("timed out");

  stop();
});

test("notifies, keeps text and stops the capture on a server error frame", async () => {
  const { url, stop } = startServer({
    open: (ws) => {
      ws.send(JSON.stringify({ text: "привет ", final: false }));
      ws.send(JSON.stringify({ error: "boom" }));
    },
  });
  const capture = new FakeCapture();
  capture.release();
  const { ui, texts, notifications } = fakeUi();
  const pi = fakePi();
  streamDictation(pi as never, { capture, url, key: "secret", finalTimeoutMs: 50 });
  const handler = pi.commands.get("stream-dictation")?.handler;
  if (!handler) throw new Error("command not registered");
  const ctx = extensionCtx(ui);

  await handler("", ctx);
  await until(() => notifications.length >= 1);
  await until(() => capture.stopped);

  expect(texts.at(-1)).toBe("start: привет ");
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.message).toContain("boom");
  expect(capture.stopCount).toBeGreaterThanOrEqual(1);

  const stops = capture.stopCount;
  await handler("", ctx);
  await until(() => notifications.length >= 2);
  expect(capture.stopCount).toBeGreaterThan(stops);

  const shutdown = pi.events.get("session_shutdown") as () => Promise<void>;
  await shutdown();
  stop();
});

test("ignores a second toggle while the handshake is pending", async () => {
  let connects = 0;
  let closed = false;
  const createSocket = (): DictationSocket => {
    connects += 1;
    return {
      send() {},
      close() {
        closed = true;
      },
      onopen: null,
      onmessage: null,
      onclose: null,
      onerror: null,
    };
  };
  const capture = new FakeCapture();
  capture.release();
  const { ui, notifications } = fakeUi();
  const pi = fakePi();
  streamDictation(pi as never, {
    capture,
    url: "wss://example.invalid/v1/audio/stream",
    key: "secret",
    createSocket,
  });
  const handler = pi.commands.get("stream-dictation")?.handler;
  if (!handler) throw new Error("command not registered");
  const ctx = extensionCtx(ui);

  const first = handler("", ctx);
  await handler("", ctx);
  expect(connects).toBe(1);
  expect(capture.startCount).toBe(0);
  expect(closed).toBe(false);

  const shutdown = pi.events.get("session_shutdown") as () => Promise<void>;
  await shutdown();
  await first;

  expect(closed).toBe(true);
  expect(capture.startCount).toBe(0);
  expect(notifications).toEqual([]);
});

test("ignores a second toggle while waiting for final", async () => {
  let connects = 0;
  const counting = (url: string, headers: Record<string, string>) => {
    connects += 1;
    return connect(url, headers);
  };
  const { url, stop } = startServer({
    open: (ws) => ws.send(JSON.stringify({ text: "привет ", final: false })),
  });
  const capture = new FakeCapture();
  capture.release();
  const { ui, texts } = fakeUi();
  const pi = fakePi();
  streamDictation(pi as never, {
    capture,
    url,
    key: "secret",
    finalTimeoutMs: 50,
    createSocket: counting,
  });
  const handler = pi.commands.get("stream-dictation")?.handler;
  if (!handler) throw new Error("command not registered");
  const ctx = extensionCtx(ui);

  await handler("", ctx);
  await until(() => texts.length >= 1);

  const stopping = handler("", ctx);
  await handler("", ctx);
  expect(connects).toBe(1);

  await stopping;
  expect(texts.at(-1)).toBe("start: привет ");
  stop();
});

test("notifies when the recorder exits on its own", async () => {
  const previous = process.env.STREAM_DICTATION_AUDIO_CMD;
  process.env.STREAM_DICTATION_AUDIO_CMD = "exit 3";
  const { url, stop } = startServer();
  const { ui, notifications } = fakeUi();
  const pi = fakePi();
  streamDictation(pi as never, { url, key: "secret", finalTimeoutMs: 50 });
  const handler = pi.commands.get("stream-dictation")?.handler;
  if (!handler) throw new Error("command not registered");
  const ctx = extensionCtx(ui);

  try {
    await handler("", ctx);
    await until(() => notifications.some((entry) => entry.message.includes("code 3")));
    expect(
      notifications.filter((entry) => entry.message.includes("code 3")).length,
    ).toBe(1);
  } finally {
    if (previous === undefined) delete process.env.STREAM_DICTATION_AUDIO_CMD;
    else process.env.STREAM_DICTATION_AUDIO_CMD = previous;
    const shutdown = pi.events.get("session_shutdown") as () => Promise<void>;
    await shutdown();
    stop();
  }
});

test("rebuffers captured audio into 5120-byte frames before the flush", async () => {
  const marker = `/tmp/stream-dictation-framing-${process.pid}-${Date.now()}`;
  const previous = process.env.STREAM_DICTATION_AUDIO_CMD;
  process.env.STREAM_DICTATION_AUDIO_CMD =
    `head -c 7000 /dev/zero; touch ${marker}; exec sleep 5`;
  const sent: Array<number | "flush"> = [];
  const createSocket = (): DictationSocket => {
    const socket: DictationSocket = {
      send(data) {
        if (typeof data === "string") {
          if (data === "flush") sent.push("flush");
          return;
        }
        sent.push(data.length);
      },
      close() {},
      onopen: null,
      onmessage: null,
      onclose: null,
      onerror: null,
    };
    queueMicrotask(() => socket.onopen?.());
    return socket;
  };
  const { ui } = fakeUi();
  const pi = fakePi();
  streamDictation(pi as never, {
    url: "wss://example.invalid/v1/audio/stream",
    key: "secret",
    finalTimeoutMs: 50,
    createSocket,
  });
  const handler = pi.commands.get("stream-dictation")?.handler;
  if (!handler) throw new Error("command not registered");
  const ctx = extensionCtx(ui);

  try {
    await handler("", ctx);
    await until(() => existsSync(marker));
    await handler("", ctx);
    expect(sent).toEqual([5120, 1880, "flush"]);
  } finally {
    if (previous === undefined) delete process.env.STREAM_DICTATION_AUDIO_CMD;
    else process.env.STREAM_DICTATION_AUDIO_CMD = previous;
    if (existsSync(marker)) unlinkSync(marker);
    const shutdown = pi.events.get("session_shutdown") as () => Promise<void>;
    await shutdown();
  }
});

test("drives the level meter from the microphone amplitude", async () => {
  const loud = new Uint8Array(5120);
  for (let index = 0; index < loud.length; index += 2) {
    loud[index] = 0xff;
    loud[index + 1] = 0x7f;
  }
  const capture = new FakeCapture([loud]);
  const { url, stop } = startServer();
  const { ui, statuses } = fakeUi();
  const dictation = dictationFor({ url, ui, capture });

  await dictation.start();
  await until(() => statuses.some((status) => /[▄▅▆▇█]/.test(status ?? "")));
  capture.release();
  await dictation.stop();

  const meterPattern = /^🎙 [▁▂▃▄▅▆▇█]{8} · Stop$/;
  const transcribingAt = statuses.indexOf("🎙 Transcribing…");
  expect(transcribingAt).toBeGreaterThanOrEqual(0);
  expect(statuses.slice(transcribingAt).some((status) => meterPattern.test(status ?? ""))).toBe(
    false,
  );
  expect(statuses.at(-1)).toBeUndefined();
  stop();
});

test("uses the neon visualizer instead of the footer meter", async () => {
  const capture = new FakeCapture([new Uint8Array([1, 2])]);
  const { url, stop } = startServer({
    open: (ws) => ws.send(JSON.stringify({ text: "привет ", final: false })),
    flush: (ws) => ws.send(JSON.stringify({ text: "привет мир", final: true })),
  });
  const { ui: fallbackUi, statuses, texts } = fakeUi();
  const updates: Array<{ levels: readonly number[]; text: string }> = [];
  let opens = 0;
  let closes = 0;
  const ui = {
    ...fallbackUi,
    openVisualizer: (_onStop: () => void) => {
      opens += 1;
      return {
        update: (levels: readonly number[], text: string) => {
          updates.push({ levels, text });
        },
        close: () => {
          closes += 1;
        },
      };
    },
  };
  const dictation = dictationFor({ url, ui, capture });

  await dictation.start();
  await until(() => updates.some((update) => update.text === "привет "));
  expect(opens).toBe(1);
  expect(texts).toEqual(["start: привет "]);
  expect(statuses.some((status) => /^🎙 [▁▂▃▄▅▆▇█]{8} · Stop$/.test(status ?? ""))).toBe(false);

  capture.release();
  await dictation.stop();
  expect(closes).toBe(1);
  expect(texts.at(-1)).toBe("start: привет мир");
  stop();
});

test("centers a neon panel with the waveform and live transcript", () => {
  const levels = Array.from({ length: 24 }, (_, index) => index / 23);
  const rows = renderNeonVisualizer(levels, "привет из naberius", 100, 30);
  const plain = rows.map((row) => row.replace(/\x1b\[[0-9;]*m/g, ""));

  expect(rows).toHaveLength(30);
  const top = plain.findIndex((row) => row.includes("╭"));
  const bottom = plain.findIndex((row) => row.includes("╰"));
  expect(top).toBeGreaterThan(0);
  expect(bottom).toBeGreaterThan(top);
  expect(top + 1).toBeLessThanOrEqual(15);
  expect(bottom + 1).toBeGreaterThanOrEqual(15);
  expect(plain.some((row) => row.includes("● REC"))).toBe(true);
  expect(plain.some((row) => row.includes("GigaAM v4"))).toBe(true);
  expect(plain.some((row) => row.includes("привет из naberius"))).toBe(true);
  expect(plain.some((row) => row.includes("alt+s / esc — стоп"))).toBe(true);
  expect(plain.some((row) => row.includes("██"))).toBe(true);
  expect(rows.some((row) => row.includes("\x1b[38;2;0;240;255m"))).toBe(true);
  expect(rows.some((row) => row.includes("\x1b[38;2;255;0;229m"))).toBe(true);
  expect(rows.every((row) => row.replace(/\x1b\[[0-9;]*m/g, "").length <= 100)).toBe(true);
});

test("routes overlay stop keys, repaints updates, and closes once", () => {
  type View = {
    size(): { columns: number; rows: number };
    requestRender(): void;
  };
  type Rows = {
    render(width: number): string[];
    handleInput(data: string): void;
  };
  type Handle = { close(): void; closed: boolean };
  let factory: ((view: View) => Rows) | undefined;
  let options:
    | { overlay: true; fullscreen: true; onHandle(handle: Handle): void }
    | undefined;
  let renders = 0;
  let closes = 0;
  let resolveCustom: (() => void) | undefined;
  const customPromise = new Promise<void>((resolve) => {
    resolveCustom = resolve;
  });
  const ui = {
    custom(nextFactory: NonNullable<typeof factory>, nextOptions: NonNullable<typeof options>) {
      factory = nextFactory;
      options = nextOptions;
      return customPromise;
    },
  };
  let stops = 0;
  const visualizer = createNeonVisualizer(
    ui,
    () => {
      stops += 1;
    },
    () => {},
  );
  expect(factory).toBeDefined();
  expect(options?.overlay).toBe(true);
  expect(options?.fullscreen).toBe(true);

  const view: View = {
    size: () => ({ columns: 100, rows: 30 }),
    requestRender: () => {
      renders += 1;
    },
  };
  const rows = factory?.(view);
  const handle: Handle = {
    closed: false,
    close: () => {
      if (handle.closed) return;
      handle.closed = true;
      closes += 1;
      resolveCustom?.();
    },
  };
  options?.onHandle(handle);

  visualizer.update([0, 0.5, 1], "текст");
  expect(renders).toBe(1);
  expect(rows?.render(100).join("\n")).toContain("текст");
  rows?.handleInput("\x1bs");
  expect(stops).toBe(1);
  rows?.handleInput("\x1b");
  expect(stops).toBe(2);
  rows?.handleInput("\x1b[27u");
  expect(stops).toBe(3);
  rows?.handleInput("\x1b[115;3u");
  expect(stops).toBe(4);
  visualizer.close();
  visualizer.close();
  expect(closes).toBe(1);
  expect(handle.closed).toBe(true);
});

test("reports overlay mount failures and keeps the controller inert", async () => {
  const failure = new Error("overlay mount failed");
  const errors: unknown[] = [];
  let stops = 0;
  const visualizer = createNeonVisualizer(
    { custom: () => Promise.reject(failure) },
    () => {
      stops += 1;
    },
    (error) => errors.push(error),
  );

  await Promise.resolve();
  await Promise.resolve();
  expect(errors).toEqual([failure]);
  visualizer.update([1], "текст");
  visualizer.close();
  expect(stops).toBe(0);
});

type Registration = {
  description?: string;
  handler?: (...args: unknown[]) => Promise<void>;
};

function fakePi() {
  const commands = new Map<string, Registration>();
  const shortcuts = new Map<string, Registration>();
  const events = new Map<string, unknown>();
  return {
    commands,
    shortcuts,
    events,
    registerCommand(name: string, options: Registration) {
      commands.set(name, options);
    },
    registerShortcut(shortcut: string, options: Registration) {
      shortcuts.set(shortcut, options);
    },
    on(event: string, handler: unknown) {
      events.set(event, handler);
    },
  };
}

test("registers the command, the shortcut and the shutdown handler", () => {
  const pi = fakePi();
  streamDictation(pi as never, {});
  expect(pi.commands.has("stream-dictation")).toBe(true);
  expect(typeof pi.commands.get("stream-dictation")?.handler).toBe("function");
  expect(pi.shortcuts.has("alt+s")).toBe(true);
  expect(typeof pi.shortcuts.get("alt+s")?.handler).toBe("function");
  expect(pi.events.has("session_shutdown")).toBe(true);
});
