/** @jsxImportSource @oh-my-pi/pi-tui */
import { batch, signal } from "@oh-my-pi/pi-tui";

export interface NativeVisualizer {
  update(levels: readonly number[], text: string): void;
  onMute(handler: () => boolean): void;
  close(): void;
}

type NativeVisualizerUI = {
  custom(
    factory: () => unknown,
    options: { overlay: true; fullscreen: true; onHandle?(handle: { close(): void }): void },
  ): Promise<unknown>;
};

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
      () => (
        <card
          role="omp.app.live"
          tone="success"
          term={() => ({
            phase: muted() ? "muted" : "listening",
            frame: frame(),
            energy: energy(),
          })}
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
          <meter
            role="omp.app.live.wave"
            value={energy}
            style="wave"
            size="lg"
            tone="success"
          />
          <text
            role="omp.app.live.transcript"
            spans={() => [{ s: "accent", t: transcript() }]}
            wrap="word"
            truncate="start"
            hidden={() => transcript() === ""}
          />
        </card>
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
