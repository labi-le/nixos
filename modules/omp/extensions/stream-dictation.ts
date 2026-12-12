import { readFileSync } from "node:fs";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

export const STREAM_URL = "wss://llm.labile.cc/v1/audio/stream";
const KEY_FILE = "/run/agenix/llm-labile-env";
const KEY_NAME = "LLM_LABILE_API_KEY";
const DEFAULT_FINAL_TIMEOUT_MS = 5000;
const FRAME_BYTES = 5120;
const METER_BARS = 24;
const METER_TICK_MS = 90;
const METER_DECAY = 0.55;
const METER_GLYPHS = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"] as const;
const STATUS_KEY = "stream-dictation";

export interface Capture {
  start(onData: (chunk: Uint8Array) => void): Promise<void>;
  stop(): Promise<void>;
  onExit?: (code: number) => void;
}

export interface DictationVisualizer {
  update(levels: readonly number[], text: string): void;
  close(): void;
}

export interface DictationUI {
  supportsEditor: boolean;
  getEditorText(): string;
  setEditorText(text: string): void;
  setStatus(status: string | undefined): void;
  notify(message: string, level?: "info" | "warning" | "error"): void;
  openVisualizer?(onStop: () => void): DictationVisualizer | undefined;
}

type NeonVisualizerView = {
  size(): { columns: number; rows: number };
  requestRender(): void;
};

type NeonVisualizerHandle = {
  closed: boolean;
  close(): void;
};

type NeonVisualizerUI = {
  custom(
    factory: (view: NeonVisualizerView) => {
      render(width: number): string[];
      handleInput(data: string): void;
      dispose(): void;
    },
    options: {
      overlay: true;
      fullscreen: true;
      onHandle(handle: NeonVisualizerHandle): void;
    },
  ): Promise<unknown>;
};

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
  meterTickMs?: number;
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

function chunkLevel(chunk: Uint8Array): number {
  const samples = Math.floor(chunk.length / 2);
  if (samples === 0) return 0;
  let sum = 0;
  for (let index = 0; index < samples; index += 1) {
    const low = chunk[2 * index] ?? 0;
    const high = chunk[2 * index + 1] ?? 0;
    const value = ((low | (high << 8)) << 16) >> 16;
    sum += value * value;
  }
  const rms = Math.sqrt(sum / samples) / 32768;
  return Math.min(1, rms * 4);
}

function meterText(levels: readonly number[]): string {
  const bars = levels
    .slice(-8)
    .map((level) => {
      const glyphIndex = Math.min(
        METER_GLYPHS.length - 1,
        Math.max(0, Math.floor(level * METER_GLYPHS.length)),
      );
      return METER_GLYPHS[glyphIndex] ?? "▁";
    })
    .join("");
  return `🎙 ${bars} · Stop`;
}

const NEON_RESET = "\x1b[0m";
const NEON_CYAN = "\x1b[38;2;0;240;255m";
const NEON_PINK = "\x1b[38;2;255;0;229m";
const NEON_TEXT = "\x1b[38;2;220;245;255m";
const NEON_MUTED = "\x1b[38;2;125;145;180m";
const NEON_PANEL_WIDTH = 78;
const NEON_PANEL_HEIGHT = 16;

function neonColor(position: number): string {
  const clamped = Math.max(0, Math.min(1, position));
  const from = clamped <= 0.5 ? [0, 240, 255] : [124, 70, 255];
  const to = clamped <= 0.5 ? [124, 70, 255] : [255, 0, 229];
  const amount = clamped <= 0.5 ? clamped * 2 : (clamped - 0.5) * 2;
  const channels = from.map((channel, index) =>
    Math.round(channel + ((to[index] ?? channel) - channel) * amount),
  );
  return `\x1b[38;2;${channels[0]};${channels[1]};${channels[2]}m`;
}

function wrapTranscript(text: string, width: number): [string, string] {
  const words = text.trim().split(/\s+/).filter(Boolean);
  if (words.length === 0) return ["говорите — текст появляется здесь", ""];
  const lines = ["", ""];
  let lineIndex = 0;
  for (const word of words) {
    const current = lines[lineIndex] ?? "";
    const candidate = current ? `${current} ${word}` : word;
    if (candidate.length <= width) {
      lines[lineIndex] = candidate;
      continue;
    }
    if (lineIndex === 0) {
      lineIndex = 1;
      lines[lineIndex] = word;
      continue;
    }
    lines[1] = `${(lines[1] ?? "").slice(0, Math.max(0, width - 1))}…`;
    break;
  }
  return [lines[0] ?? "", lines[1] ?? ""];
}

export function renderNeonVisualizer(
  levels: readonly number[],
  text: string,
  columns: number,
  rows: number,
): string[] {
  const panelWidth = Math.max(24, Math.min(NEON_PANEL_WIDTH, columns - 4));
  const innerWidth = panelWidth - 2;
  const left = Math.max(0, Math.floor((columns - panelWidth) / 2));
  const prefix = " ".repeat(left);
  const top = Math.max(0, Math.floor((rows - NEON_PANEL_HEIGHT) / 2));
  const border = (glyph: string, color = NEON_CYAN) => `${color}${glyph}${NEON_RESET}`;
  const panelLine = (content: string, visibleLength: number) =>
    `${prefix}${border("│")}${content}${" ".repeat(Math.max(0, innerWidth - visibleLength))}${border("│")}`;
  const titleLeft = " ● REC";
  const titleRight = "GigaAM v4 ";
  const titleGap = Math.max(1, innerWidth - titleLeft.length - titleRight.length);
  const transcriptWidth = innerWidth - 4;
  const transcript = wrapTranscript(text, transcriptWidth);
  const hint = "alt+s / esc — стоп";
  const hintLeft = Math.max(0, Math.floor((innerWidth - hint.length) / 2));
  const barCount = Math.min(24, Math.max(1, Math.floor((innerWidth - 2) / 3)));
  const waveWidth = barCount * 3;
  const waveLeft = Math.max(0, Math.floor((innerWidth - waveWidth) / 2));
  const content: string[] = [
    `${prefix}${border("╭")}${border("─".repeat(innerWidth))}${border("╮")}`,
    `${prefix}${border("│")}${NEON_PINK}${titleLeft}${NEON_RESET}${" ".repeat(titleGap)}${NEON_MUTED}${titleRight}${NEON_RESET}${border("│")}`,
    panelLine("", 0),
  ];

  for (let row = 0; row < 7; row += 1) {
    const distance = Math.abs(3 - row);
    let wave = "";
    for (let bar = 0; bar < barCount; bar += 1) {
      const level = levels[levels.length - barCount + bar] ?? 0;
      const height = Math.max(0, Math.min(1, level)) * 3;
      let glyph = "  ";
      if (distance === 0) glyph = "──";
      else if (height >= distance) glyph = "██";
      else if (height >= distance - 0.5) glyph = row < 3 ? "▀▀" : "▄▄";
      wave += glyph.trim() ? `${neonColor(bar / Math.max(1, barCount - 1))}${glyph}${NEON_RESET}` : glyph;
      wave += " ";
    }
    content.push(
      `${prefix}${border("│")}${" ".repeat(waveLeft)}${wave}${" ".repeat(Math.max(0, innerWidth - waveLeft - waveWidth))}${border("│")}`,
    );
  }

  content.push(panelLine("", 0));
  for (const line of transcript) {
    const value = ` › ${line}`;
    content.push(
      `${prefix}${border("│")}${NEON_TEXT}${value}${NEON_RESET}${" ".repeat(Math.max(0, innerWidth - value.length))}${border("│")}`,
    );
  }
  content.push(panelLine("", 0));
  content.push(
    `${prefix}${border("│")}${" ".repeat(hintLeft)}${NEON_MUTED}${hint}${NEON_RESET}${" ".repeat(Math.max(0, innerWidth - hintLeft - hint.length))}${border("│")}`,
  );
  content.push(
    `${prefix}${border("╰", NEON_PINK)}${border("─".repeat(innerWidth), NEON_PINK)}${border("╯", NEON_PINK)}`,
  );

  return [
    ...new Array<string>(top).fill(""),
    ...content,
    ...new Array<string>(Math.max(0, rows - top - content.length)).fill(""),
  ].slice(0, rows);
}

const NEON_STOP_INPUT = /^(?:\x1b|\x1bs|\x1b\[27u|\x1b\[115;3u)$/;

export function createNeonVisualizer(
  ui: NeonVisualizerUI,
  onStop: () => void,
  onError: (error: unknown) => void,
): DictationVisualizer {
  let levels: readonly number[] = [];
  let text = "";
  let view: NeonVisualizerView | undefined;
  let handle: NeonVisualizerHandle | undefined;
  let closed = false;

  void ui.custom(
    (currentView) => {
      view = currentView;
      return {
        render(width) {
          const size = currentView.size();
          return renderNeonVisualizer(levels, text, size.columns || width, size.rows);
        },
        handleInput(data) {
          if (!closed && NEON_STOP_INPUT.test(data)) onStop();
        },
        dispose() {
          view = undefined;
        },
      };
    },
    {
      overlay: true,
      fullscreen: true,
      onHandle(current) {
        handle = current;
        if (closed) current.close();
      },
    },
  ).catch((error) => {
    if (closed) return;
    closed = true;
    view = undefined;
    handle?.close();
    onError(error);
  });

  return {
    update(nextLevels, nextText) {
      if (closed) return;
      levels = nextLevels;
      text = nextText;
      view?.requestRender();
    },
    close() {
      if (closed) return;
      closed = true;
      handle?.close();
      view = undefined;
    },
  };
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
  let starting = false;
  let stopping = false;
  let disposed = false;
  let levels: number[] = new Array<number>(METER_BARS).fill(0);
  let meterTimer: Timer | null = null;
  let visualizer: DictationVisualizer | null = null;
  let cancelHandshake: (() => void) | null = null;
  let finalWaiters: Array<() => void> = [];

  function warn(message: string) {
    ui.notify(message, "warning");
  }

  function stopFeedback() {
    if (meterTimer !== null) {
      clearInterval(meterTimer);
      meterTimer = null;
    }
    const current = visualizer;
    visualizer = null;
    current?.close();
  }

  function paintFeedback() {
    if (visualizer) visualizer.update(levels, accumulated);
    else ui.setStatus(meterText(levels));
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

  async function fail(message: string) {
    if (failed || disposed) return;
    failed = true;
    active = false;
    connected = false;
    warn(message);
    stopFeedback();
    ui.setStatus(undefined);
    closeSocket();
    settleFinal();
    try {
      await deps.capture.stop();
    } catch {}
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
      void fail(`Streaming dictation error: ${frame.error}. Transcribed text is kept.`);
      return;
    }
    if (typeof frame.text === "string" && frame.text.length > 0) {
      accumulated = frame.text;
      ui.setEditorText(base + accumulated);
      visualizer?.update(levels, accumulated);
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
    if (finalSeen) {
      settleFinal();
      return;
    }
    void fail(
      "Streaming dictation stream closed before final text. Transcribed text is kept.",
    );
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
    let opened = false;
    const claim = () => {
      if (settled) return false;
      settled = true;
      return true;
    };
    ws.onopen = () => {
      if (!claim()) return;
      opened = true;
      pending.resolve(ws);
    };
    ws.onmessage = (event) => handleMessage(event.data);
    ws.onclose = () => {
      if (opened) {
        handleClose();
        return;
      }
      if (!claim()) return;
      try {
        ws.close();
      } catch {}
      pending.reject(new Error("WebSocket handshake rejected"));
    };
    ws.onerror = () => {
      if (!claim()) return;
      pending.reject(new Error("WebSocket handshake rejected"));
    };
    cancelHandshake = () => {
      if (!claim()) return;
      ws.onopen = null;
      ws.onmessage = null;
      ws.onclose = null;
      ws.onerror = null;
      try {
        ws.close();
      } catch {}
      pending.reject(new Error("WebSocket handshake aborted"));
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
    if (disposed || active || starting || stopping) return;
    starting = true;
    try {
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
        if (!disposed) {
          ui.notify(`Streaming dictation could not connect to ${deps.url}.`, "error");
        }
        return;
      }
      if (disposed) {
        try {
          ws.close();
        } catch {}
        return;
      }

      socket = ws;
      active = true;
      connected = true;
      ui.setStatus("🎙 Starting…");
      deps.capture.onExit = (code) => {
        if (disposed || failed) return;
        void fail(
          `Streaming dictation recorder exited with code ${code}. Transcribed text is kept.`,
        );
      };

      levels = new Array<number>(METER_BARS).fill(0);
      visualizer =
        ui.openVisualizer?.(() => {
          void stop();
        }) ?? null;
      if (visualizer) ui.setStatus(undefined);
      paintFeedback();
      meterTimer = setInterval(() => {
        levels = levels.map((level) => level * METER_DECAY);
        paintFeedback();
      }, deps.meterTickMs ?? METER_TICK_MS);

      try {
        await deps.capture.start((chunk) => {
          if (!connected || failed) return;
          levels = [...levels.slice(1), chunkLevel(chunk)];
          try {
            ws.send(chunk);
          } catch {}
        });
      } catch (error) {
        await fail(`Streaming dictation could not start the microphone: ${errorMessage(error)}`);
      }

      if (disposed) {
        active = false;
        connected = false;
        stopFeedback();
        closeSocket();
        deps.capture.onExit = undefined;
        try {
          await deps.capture.stop();
        } catch {}
        ui.setStatus(undefined);
      }
    } finally {
      starting = false;
      cancelHandshake = null;
    }
  }

  async function stop() {
    if (!active || stopping) return;
    stopping = true;
    try {
      active = false;
      stopFeedback();
      ui.setStatus("🎙 Transcribing…");

      try {
        await deps.capture.stop();
      } catch {}

      const ws = socket;
      if (ws && connected && !finalSeen && !failed) {
        try {
          ws.send("flush");
        } catch {}
        await waitForFinal(deps.finalTimeoutMs);
        if (!finalSeen && !failed && connected) {
          warn("Streaming dictation timed out waiting for final text. Transcribed text is kept.");
        }
      }

      connected = false;
      closeSocket();
      deps.capture.onExit = undefined;
      ui.setStatus(undefined);
    } finally {
      stopping = false;
    }
  }

  async function dispose() {
    if (disposed) return;
    disposed = true;
    active = false;
    connected = false;
    stopFeedback();
    const cancel = cancelHandshake;
    cancelHandshake = null;
    cancel?.();
    closeSocket();
    deps.capture.onExit = undefined;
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
      "--format=s16",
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
  let emit: ((chunk: Uint8Array) => void) | null = null;
  let queued: Uint8Array[] = [];
  let queuedBytes = 0;

  function push(chunk: Uint8Array) {
    if (!emit || chunk.length === 0) return;
    queued.push(chunk);
    queuedBytes += chunk.length;
    while (queuedBytes >= FRAME_BYTES) {
      const frame = new Uint8Array(FRAME_BYTES);
      let filled = 0;
      while (filled < FRAME_BYTES) {
        const head = queued[0];
        if (!head) break;
        const take = Math.min(head.length, FRAME_BYTES - filled);
        frame.set(head.subarray(0, take), filled);
        filled += take;
        if (take === head.length) queued.shift();
        else queued[0] = head.subarray(take);
      }
      queuedBytes -= FRAME_BYTES;
      emit(frame);
    }
  }

  function pushRemainder() {
    if (!emit || queuedBytes === 0) {
      queued = [];
      queuedBytes = 0;
      return;
    }
    const frame = new Uint8Array(queuedBytes);
    let filled = 0;
    for (const chunk of queued) {
      frame.set(chunk, filled);
      filled += chunk.length;
    }
    queued = [];
    queuedBytes = 0;
    emit(frame);
  }

  const capture: Capture = {
    async start(onData) {
      const command = recorderCommand(env);
      emit = onData;
      queued = [];
      queuedBytes = 0;
      const spawned = Bun.spawn(command, {
        stdin: "ignore",
        stdout: "pipe",
        stderr: "ignore",
      }) as unknown as ChildProcess;
      child = spawned;
      pump = drain(spawned.stdout, push);
      void spawned.exited.then((code) => {
        if (child !== spawned) return;
        capture.onExit?.(code);
      });
    },
    async stop() {
      const current = child;
      child = null;
      if (current) {
        try {
          current.kill();
        } catch {}
        try {
          await current.exited;
        } catch {}
      }
      if (pump) {
        try {
          await pump;
        } catch {}
        pump = null;
      }
      pushRemainder();
      emit = null;
    },
  };
  return capture;
}

type ExtensionContextUI = {
  supportsEditor?: boolean;
  getEditorText(): string;
  setEditorText(text: string): void;
  setStatus(key: string, status?: string): void;
  notify(message: string, level?: string): void;
  custom?: NeonVisualizerUI["custom"];
};

type ExtensionContext = { ui: ExtensionContextUI };

function uiFrom(ctx: ExtensionContext): DictationUI {
  const custom = ctx.ui.custom?.bind(ctx.ui);
  return {
    supportsEditor: ctx.ui.supportsEditor === true,
    getEditorText: () => ctx.ui.getEditorText(),
    setEditorText: (text) => ctx.ui.setEditorText(text),
    setStatus: (status) => ctx.ui.setStatus(STATUS_KEY, status),
    notify: (message, level = "info") => ctx.ui.notify(message, level),
    openVisualizer: custom
      ? (onStop) =>
          createNeonVisualizer({ custom }, onStop, (error) =>
            ctx.ui.notify(
              `Streaming dictation overlay failed: ${errorMessage(error)}. Recording continues without the overlay.`,
              "warning",
            ),
          )
      : undefined,
  };
}

export function streamDictation(
  pi: ExtensionAPI,
  overrides: Partial<StreamDictationDeps> = {},
): void {
  let current: StreamDictation | null = null;
  let pending: Promise<void> | null = null;
  let shutdown = false;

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
    if (pending || shutdown) return;
    const run = async () => {
      const running = current;
      if (running?.isActive()) {
        await running.stop();
        return;
      }
      if (running) {
        current = null;
        await running.dispose();
      }
      if (shutdown) return;
      const dictation = createStreamDictation(resolveDeps(), uiFrom(ctx));
      current = dictation;
      await dictation.start();
    };
    pending = run();
    try {
      await pending;
    } finally {
      pending = null;
    }
  }

  pi.registerCommand("stream-dictation", {
    description: "Toggle live Russian dictation into the composer",
    handler: async (_args: string, ctx: ExtensionContext) => {
      await toggle(ctx);
    },
  });

  pi.registerShortcut("alt+s", {
    description: "Toggle live Russian dictation",
    handler: async (ctx: ExtensionContext) => {
      await toggle(ctx);
    },
  });

  pi.on("session_shutdown", async () => {
    shutdown = true;
    const dictation = current;
    current = null;
    if (dictation) await dictation.dispose();
  });
}

export default function streamDictationExtension(pi: ExtensionAPI): void {
  streamDictation(pi);
}
