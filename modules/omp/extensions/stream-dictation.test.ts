import { expect, test } from "bun:test";
import {
  createStreamDictation,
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
        const frame = JSON.parse(message) as { type?: string };
        if (frame.type !== "flush") return;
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
  private stopGate = Promise.withResolvers<void>();
  private stopCalled = Promise.withResolvers<void>();
  constructor(private readonly chunks: Uint8Array[] = []) {}
  async start(onData: (chunk: Uint8Array) => void) {
    for (const chunk of this.chunks) {
      onData(chunk);
      await Promise.resolve();
    }
  }
  async stop() {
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

function dictationFor(options: {
  url: string;
  ui: DictationUI;
  capture?: Capture;
  key?: string | null;
  finalTimeoutMs?: number;
}) {
  return createStreamDictation(
    {
      capture: options.capture ?? new FakeCapture(),
      url: options.url,
      key: options.key === undefined ? "secret" : options.key,
      finalTimeoutMs: options.finalTimeoutMs ?? 500,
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

test("streams deltas into the composer and flushes after the capture stops", async () => {
  const capture = new FakeCapture([new Uint8Array([1, 2]), new Uint8Array([3, 4])]);
  const seen = { stoppedAtFlush: null as boolean | null };
  const { state, url, stop } = startServer({
    open: (ws) => ws.send(JSON.stringify({ text: "привет ", final: false })),
    flush: (ws) => {
      seen.stoppedAtFlush = capture.stopped;
      ws.send(JSON.stringify({ text: "мир", final: true }));
    },
  });
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url, capture, ui });

  await dictation.start();
  await until(() => texts.length >= 1);
  expect(texts).toEqual(["start: привет "]);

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

test("notifies and keeps accumulated text on a server error frame", async () => {
  const { url, stop } = startServer({
    open: (ws) => {
      ws.send(JSON.stringify({ text: "привет ", final: false }));
      ws.send(JSON.stringify({ error: "boom" }));
    },
  });
  const capture = new FakeCapture();
  capture.release();
  const { ui, texts, notifications } = fakeUi();
  const dictation = dictationFor({ url, ui, capture });

  await dictation.start();
  await until(() => notifications.length >= 1);

  expect(texts.at(-1)).toBe("start: привет ");
  expect(notifications.length).toBe(1);
  expect(notifications[0]?.message).toContain("boom");

  await dictation.dispose();
  stop();
});

type Registration = {
  description?: string;
  handler?: (...args: unknown[]) => unknown;
};

function fakePi(conflict?: { kind: string }) {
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
    getShortcutConflict() {
      return conflict;
    },
    on(event: string, handler: unknown) {
      events.set(event, handler);
    },
  };
}

test("registers the command and the shortcut without a conflict", () => {
  const pi = fakePi();
  streamDictation(pi as never, {});
  expect(pi.commands.has("stream-dictation")).toBe(true);
  expect(typeof pi.commands.get("stream-dictation")?.handler).toBe("function");
  expect(pi.shortcuts.has("alt+d")).toBe(true);
  expect(typeof pi.shortcuts.get("alt+d")?.handler).toBe("function");
  expect(pi.events.has("session_shutdown")).toBe(true);
});

test("skips the shortcut when it conflicts", () => {
  const pi = fakePi({ kind: "keybinding" });
  streamDictation(pi as never, {});
  expect(pi.commands.has("stream-dictation")).toBe(true);
  expect(pi.shortcuts.has("alt+d")).toBe(false);
});
