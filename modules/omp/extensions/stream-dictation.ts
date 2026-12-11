import { readFileSync } from "node:fs";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

export const STREAM_URL = "wss://llm.labile.cc/v1/audio/stream";
const KEY_FILE = "/run/agenix/llm-labile-env";
const KEY_NAME = "LLM_LABILE_API_KEY";
const DEFAULT_FINAL_TIMEOUT_MS = 5000;
const STATUS_KEY = "stream-dictation";

export interface Capture {
  start(onData: (chunk: Uint8Array) => void): Promise<void>;
  stop(): Promise<void>;
}

export interface DictationUI {
  supportsEditor: boolean;
  getEditorText(): string;
  setEditorText(text: string): void;
  setStatus(status: string | undefined): void;
  notify(message: string, level?: "info" | "warning" | "error"): void;
}

export interface DictationSocket {
  send(data: string | Uint8Array): void;
  close(): void;
  onopen: (() => void) | null;
  onmessage: ((event: { data: unknown }) => void) | null;
  onclose: (() => void) | null;
  onerror: (() => void) | null;
}

export interface StreamDictationDeps {
  capture: Capture;
  url: string;
  key: string | null;
  finalTimeoutMs: number;
  createSocket: (url: string, headers: Record<string, string>) => DictationSocket;
}

export interface StreamDictation {
  isActive(): boolean;
  start(): Promise<void>;
  stop(): Promise<void>;
  dispose(): Promise<void>;
}

type ServerFrame = {
  text?: unknown;
  final?: unknown;
  error?: unknown;
};

function errorMessage(error: unknown): string {
  return error instanceof Error ? error.message : String(error);
}

function createWebSocket(url: string, headers: Record<string, string>): DictationSocket {
  return new WebSocket(url, { headers } as never) as unknown as DictationSocket;
}

export function createStreamDictation(
  deps: StreamDictationDeps,
  ui: DictationUI,
): StreamDictation {
  let socket: DictationSocket | null = null;
  let base = "";
  let accumulated = "";
  let active = false;
  let connected = false;
  let finalSeen = false;
  let failed = false;
  let finalWaiters: Array<() => void> = [];

  function warn(message: string) {
    ui.notify(message, "warning");
  }

  function settleFinal() {
    const waiters = finalWaiters;
    finalWaiters = [];
    for (const settle of waiters) settle();
  }

  function closeSocket() {
    const current = socket;
    socket = null;
    if (!current) return;
    current.onopen = null;
    current.onmessage = null;
    current.onclose = null;
    current.onerror = null;
    try {
      current.close();
    } catch {}
  }

  function fail(message: string) {
    if (failed) return;
    failed = true;
    active = false;
    connected = false;
    warn(message);
    ui.setStatus(undefined);
    closeSocket();
    settleFinal();
  }

  function handleMessage(raw: unknown) {
    if (failed) return;
    let frame: ServerFrame;
    try {
      const text =
        typeof raw === "string" ? raw : new TextDecoder().decode(raw as ArrayBuffer);
      frame = JSON.parse(text) as ServerFrame;
    } catch {
      return;
    }
    if (typeof frame.error === "string") {
      fail(`Streaming dictation error: ${frame.error}. Transcribed text is kept.`);
      return;
    }
    if (typeof frame.text === "string" && frame.text.length > 0) {
      accumulated += frame.text;
      ui.setEditorText(base + accumulated);
    }
    if (frame.final === true) {
      finalSeen = true;
      settleFinal();
    }
  }

  function handleClose() {
    if (!connected) return;
    connected = false;
    socket = null;
    if (!finalSeen) {
      warn("Streaming dictation stream closed before final text. Transcribed text is kept.");
    }
    settleFinal();
  }

  function openSocket(): Promise<DictationSocket> {
    const pending = Promise.withResolvers<DictationSocket>();
    let ws: DictationSocket;
    try {
      ws = deps.createSocket(deps.url, { Authorization: `Bearer ${deps.key ?? ""}` });
    } catch (error) {
      pending.reject(error);
      return pending.promise;
    }
    let settled = false;
    ws.onopen = () => {
      if (settled) return;
      settled = true;
      pending.resolve(ws);
    };
    ws.onmessage = (event) => handleMessage(event.data);
    ws.onclose = () => {
      if (!settled) {
        settled = true;
        try {
          ws.close();
        } catch {}
        pending.reject(new Error("WebSocket handshake rejected"));
        return;
      }
      handleClose();
    };
    ws.onerror = () => {
      if (settled) return;
      settled = true;
      pending.reject(new Error("WebSocket handshake rejected"));
    };
    return pending.promise;
  }

  function waitForFinal(timeoutMs: number): Promise<void> {
    if (finalSeen) return Promise.resolve();
    const pending = Promise.withResolvers<void>();
    const timer = setTimeout(() => {
      const waiters = finalWaiters;
      finalWaiters = [];
      for (const settle of waiters) settle();
      pending.resolve();
    }, timeoutMs);
    finalWaiters.push(() => {
      clearTimeout(timer);
      pending.resolve();
    });
    return pending.promise;
  }

  async function start() {
    if (active) return;
    if (!ui.supportsEditor) {
      ui.notify("Streaming dictation needs the TUI editor to write text.", "warning");
      return;
    }
    if (!deps.key) {
      ui.notify(
        `Streaming dictation is missing ${KEY_NAME} in ${KEY_FILE}.`,
        "error",
      );
      return;
    }
    base = ui.getEditorText();
    accumulated = "";
    finalSeen = false;
    failed = false;

    let ws: DictationSocket;
    try {
      ws = await openSocket();
    } catch {
      ui.notify(`Streaming dictation could not connect to ${deps.url}.`, "error");
      return;
    }

    socket = ws;
    active = true;
    connected = true;
    ui.setStatus("recording");

    try {
      await deps.capture.start((chunk) => {
        if (!connected || failed) return;
        try {
          ws.send(chunk);
        } catch {}
      });
    } catch (error) {
      fail(`Streaming dictation could not start the microphone: ${errorMessage(error)}`);
    }
  }

  async function stop() {
    if (!active) return;
    active = false;
    ui.setStatus("transcribing");

    try {
      await deps.capture.stop();
    } catch {}

    const ws = socket;
    if (ws && connected && !finalSeen && !failed) {
      try {
        ws.send(JSON.stringify({ type: "flush" }));
      } catch {}
      await waitForFinal(deps.finalTimeoutMs);
      if (!finalSeen && !failed && connected) {
        warn("Streaming dictation timed out waiting for final text. Transcribed text is kept.");
      }
    }

    connected = false;
    closeSocket();
    ui.setStatus(undefined);
  }

  async function dispose() {
    active = false;
    connected = false;
    closeSocket();
    try {
      await deps.capture.stop();
    } catch {}
    ui.setStatus(undefined);
    settleFinal();
  }

  return {
    isActive: () => active,
    start,
    stop,
    dispose,
  };
}

function readKey(): string | null {
  let contents: string;
  try {
    contents = readFileSync(KEY_FILE, "utf8");
  } catch {
    return null;
  }
  for (const line of contents.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    const separator = trimmed.indexOf("=");
    if (separator < 0) continue;
    if (trimmed.slice(0, separator).trim() !== KEY_NAME) continue;
    let value = trimmed.slice(separator + 1).trim();
    if (
      (value.startsWith('"') && value.endsWith('"')) ||
      (value.startsWith("'") && value.endsWith("'"))
    ) {
      value = value.slice(1, -1);
    }
    return value.length > 0 ? value : null;
  }
  return null;
}

type ChildProcess = {
  kill(): void;
  exited: Promise<number>;
  stdout: ReadableStream<Uint8Array>;
};

async function drain(
  stream: ReadableStream<Uint8Array>,
  onData: (chunk: Uint8Array) => void,
): Promise<void> {
  const reader = stream.getReader();
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return;
      if (value) onData(value);
    }
  } catch {
    return;
  }
}

function recorderCommand(env: Record<string, string | undefined>): string[] {
  const override = env.STREAM_DICTATION_AUDIO_CMD?.trim();
  if (override) return ["sh", "-c", override];
  if (Bun.which("parec")) {
    return [
      "parec",
      "--format=s16le",
      "--rate=16000",
      "--channels=1",
      "--raw",
      "--latency-msec=50",
    ];
  }
  if (Bun.which("pw-record")) {
    return [
      "pw-record",
      "--format=s16le",
      "--rate=16000",
      "--channels=1",
      "--raw",
    ];
  }
  throw new Error("neither parec nor pw-record is installed");
}

function createAudioCapture(env: Record<string, string | undefined>): Capture {
  let child: ChildProcess | null = null;
  let pump: Promise<void> | null = null;
  return {
    async start(onData) {
      const command = recorderCommand(env);
      child = Bun.spawn(command, {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "ignore",
      }) as unknown as ChildProcess;
      pump = drain(child.stdout, onData);
    },
    async stop() {
      const current = child;
      if (!current) return;
      child = null;
      try {
        current.kill();
      } catch {}
      try {
        await current.exited;
      } catch {}
      if (pump) {
        try {
          await pump;
        } catch {}
        pump = null;
      }
    },
  };
}

type ExtensionContextUI = {
  supportsEditor?: boolean;
  getEditorText(): string;
  setEditorText(text: string): void;
  setStatus(key: string, status?: string): void;
  notify(message: string, level?: string): void;
};

type ExtensionContext = { ui: ExtensionContextUI };

function uiFrom(ctx: ExtensionContext): DictationUI {
  return {
    supportsEditor: ctx.ui.supportsEditor === true,
    getEditorText: () => ctx.ui.getEditorText(),
    setEditorText: (text) => ctx.ui.setEditorText(text),
    setStatus: (status) => ctx.ui.setStatus(STATUS_KEY, status),
    notify: (message, level = "info") => ctx.ui.notify(message, level),
  };
}

export function streamDictation(
  pi: ExtensionAPI,
  overrides: Partial<StreamDictationDeps> = {},
): void {
  let current: StreamDictation | null = null;

  function resolveDeps(): StreamDictationDeps {
    return {
      capture: overrides.capture ?? createAudioCapture(process.env),
      url: overrides.url ?? STREAM_URL,
      key: "key" in overrides ? (overrides.key ?? null) : readKey(),
      finalTimeoutMs: overrides.finalTimeoutMs ?? DEFAULT_FINAL_TIMEOUT_MS,
      createSocket: overrides.createSocket ?? createWebSocket,
    };
  }

  async function toggle(ctx: ExtensionContext) {
    if (current?.isActive()) {
      await current.stop();
      return;
    }
    const dictation = createStreamDictation(resolveDeps(), uiFrom(ctx));
    current = dictation;
    await dictation.start();
  }

  pi.registerCommand("stream-dictation", {
    description: "Toggle live Russian dictation into the composer",
    handler: async (_args: string, ctx: ExtensionContext) => {
      await toggle(ctx);
    },
  });

  if (!pi.getShortcutConflict("alt+d")) {
    pi.registerShortcut("alt+d", {
      description: "Toggle live Russian dictation",
      handler: async (ctx: ExtensionContext) => {
        await toggle(ctx);
      },
    });
  }

  pi.on("session_shutdown", async () => {
    const dictation = current;
    current = null;
    if (dictation) await dictation.dispose();
  });
}

export default function streamDictationExtension(pi: ExtensionAPI): void {
  streamDictation(pi);
}
