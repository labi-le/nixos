/** @jsxImportSource @oh-my-pi/pi-tui */
import { batch, signal } from "@oh-my-pi/pi-tui";

export interface NativeVisualizer {
  update(levels: readonly number[], text: string): void;
  onMute(handler: () => boolean): void;
  close(): void;
}

type NativeVisualizerUI = {
  custom(
    factory: (
      ui: { size(): { columns: number; rows: number }; requestRender(): void },
      theme: { fg(tone: string, text: string): string },
    ) => unknown,
    options: { overlay: true; fullscreen: true; onHandle?(handle: { close(): void }): void },
  ): Promise<unknown>;
};

const BLOCKS = [" ", "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"];

function spectrum(frame: number, energy: number, width: number, heightRows: number): string[] {
  const steps = BLOCKS.length - 1;
  const rows = Array.from({ length: heightRows }, () => "");
  for (let column = 0; column < width; column++) {
    const carrier = 0.5 + 0.5 * Math.sin(frame * 0.43 + column * 0.71);
    const shimmer = 0.5 + 0.5 * Math.sin(frame * 0.19 - column * 1.17);
    const height = Math.round(
      energy * (0.3 + carrier * 0.5 + shimmer * 0.2) * heightRows * steps,
    );
    for (let row = 0; row < heightRows; row++) {
      const above = (heightRows - row - 1) * steps;
      rows[row] += BLOCKS[Math.max(0, Math.min(steps, height - above))];
    }
  }
  return rows;
}

function colorize(row: string, frame: number, muted: boolean): string {
  if (muted) return `\x1b[38;5;245m${row}\x1b[39m`;
  let output = "";
  for (let column = 0; column < row.length; column++) {
    const glyph = row[column];
    if (glyph === " ") {
      output += glyph;
      continue;
    }
    const position = column / Math.max(1, row.length - 1);
    const hue = (185 + position * 125 + frame * 0.35) % 360;
    const light = 58 + 8 * Math.sin(frame * 0.17 + column * 0.3);
    output += `${Bun.color(`hsl(${hue}, 100%, ${light}%)`, "ansi-16m") ?? ""}${glyph}`;
  }
  return `${output}\x1b[39m`;
}

export function createNativeVisualizer(
  ui: NativeVisualizerUI,
  onStop: () => void,
  onError: (error: unknown) => void,
): NativeVisualizer {
  const input = signal(0);
  const level = signal(0);
  const frame = signal(0);
  const transcript = signal("");
  const muted = signal(false);
  let closed = false;
  let handle: { close(): void } | undefined;
  let muteHandler: (() => boolean) | undefined;
  const energy = () =>
    muted() ? 0 : Math.round(Math.min(1, Math.sqrt(level() * 5)) * 20) / 20;
  const timer = setInterval(() => {
    if (closed) return;
    batch(() => {
      frame.update((value) => value + 1);
      level.set(Math.max(input.peek(), level.peek() * 0.84));
    });
  }, 80);

  void ui
    .custom(
      (view, theme) => (
        <row
          onKey={(key: { id: string }) => {
            if (closed) return false;
            if (key.id === "space" && muteHandler) {
              muted.set(muteHandler());
              return true;
            }
            if (!["escape", "ctrl+c", "alt+s"].includes(key.id)) return false;
            onStop();
            return true;
          }}
        >
          <spacer grow={1} />
          <card basis={Math.max(20, Math.floor(view.size().columns * 0.6))} tone="accent">
            <canvas
              paint={(width: number) => {
                const text = transcript();
                const clipped =
                  Bun.stringWidth(text) <= width ? text : `…${text.slice(-Math.max(0, width - 1))}`;
                return [
                  ...spectrum(
                    frame(),
                    energy(),
                    width,
                    Math.max(2, Math.floor(view.size().rows * 0.4)),
                  ).map((row) =>
                    colorize(row, frame(), muted()),
                  ),
                  `${theme.fg("accent", clipped)}`,
                ];
              }}
            />
            <text
              spans={() => [
                {
                  s: muted() ? "warning" : "success",
                  t: muted() ? "× muted" : "● listening",
                },
                { s: "dim", t: " · ␣ mute · ⎋ end" },
              ]}
            />
          </card>
          <spacer grow={1} />
        </row>
      ),
      {
        overlay: true,
        fullscreen: true,
        onHandle(current) {
          handle = current;
          if (closed) current.close();
        },
      },
    )
    .catch((error) => {
      if (closed) return;
      closed = true;
      clearInterval(timer);
      onError(error);
    });

  return {
    update(levels, text) {
      if (closed) return;
      const value = Math.min(1, Math.max(0, levels.at(-1) ?? 0));
      batch(() => {
        input.set(value);
        if (value > level.peek()) level.set(value);
        transcript.set(text.replace(/\s+/g, " ").trim());
      });
    },
    close() {
      if (closed) return;
      closed = true;
      clearInterval(timer);
      handle?.close();
      handle = undefined;
    },
    onMute(handler) {
      muteHandler = handler;
    },
  };
}
