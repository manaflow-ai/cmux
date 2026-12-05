// What the composer's real use costs, read back by agents without driving the app (Leo: agents
// can't read composer behavior from his NIGHTLY: the chat is a web page with no accessibility
// elements, and a covered page paints nothing to measure). The page only emits the paint mark;
// the host keeps the ring and the CLI reads it (`cmux app chat perf --recent`).
//
// Two marks, always on, one report each, `pane.composerMark`:
// - `send`: the typed composer send's start (its Enter keydown within SEND_KEY_WINDOW_MS, else the
//   send call) to the frame that first draws the sent user bubble (`.acpmux-row[data-row-id]`).
// - `attach`: a file dropped, pasted or picked into the composer to the frame that first draws its
//   chip or preview (`.acpmux-attachment`), and whether Send was enabled in that same frame.
//
// Only counts, sizes and timings leave the page: never message text, file names or paths.

import { cssEscape } from "../../cssEscape";

type Report = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/** An Enter this recent starts the send (perf.ts SEND_KEY_WINDOW_MS is the same window). */
export const SEND_KEY_WINDOW_MS = 5_000;
/** A mark whose thing never drew in this long is reported undrawn rather than held. */
export const UNDRAWN_AFTER_MS = 5_000;
/** Sends and drops timed at once, at most. */
const HELD_CAP = 32;

export type ComposerReadbackEnv = {
  now: () => number;
  frame: (run: () => void) => void;
  /** Runs `run` after the frame's paint (frame callback, then a task). */
  afterPaint: (run: () => void) => void;
  /** Whether the sent bubble `rowId` is in the transcript now. */
  bubbleDrawn: (rowId: string) => boolean;
  chipCount: () => number;
  sendEnabled: () => boolean;
};

function browserEnv(): ComposerReadbackEnv {
  return {
    now: () => performance.now(),
    frame: (run) => void requestAnimationFrame(run),
    afterPaint: (run) => {
      const channel = new MessageChannel();
      channel.port1.onmessage = () => {
        channel.port1.close();
        run();
      };
      channel.port2.postMessage(0);
    },
    bubbleDrawn: (rowId) => document.querySelector(`.acpmux-row[data-row-id="${cssEscape(rowId)}"]`) !== null,
    chipCount: () => document.querySelectorAll(".acpmux-attachment").length,
    sendEnabled: () => {
      const send = document.querySelector<HTMLButtonElement>(".acpmux-send:not(.acpmux-cancel):not(.acpmux-resume)");
      return send !== null && !send.disabled && send.classList.contains("acpmux-send-ready");
    },
  };
}

export class ComposerReadback {
  private report: Report | undefined;
  private lastEnterAt: number | undefined;
  private readonly sends = new Map<string, number>();
  private readonly env: ComposerReadbackEnv;

  constructor(env: ComposerReadbackEnv = browserEnv()) {
    this.env = env;
  }

  /** The page's way to the host (callNative); until it is set, marks are dropped. */
  connect(report: Report): void {
    this.report = report;
  }

  /** The composer's Enter, from its keydown (`event.timeStamp` is on `performance.now()`'s clock). */
  enter(at: number): void {
    this.lastEnterAt = at;
  }

  /** A prompt goes: the first call per prompt starts its clock (the ahead-drawn bubble and the send both call). */
  sendBegan(promptId: string): void {
    if (this.sends.has(promptId)) return;
    const now = this.env.now();
    const key = this.lastEnterAt;
    this.lastEnterAt = undefined;
    const keyed = key !== undefined && key <= now && now - key <= SEND_KEY_WINDOW_MS;
    this.sends.set(promptId, keyed ? key : now);
    if (this.sends.size > HELD_CAP) this.sends.delete(this.sends.keys().next().value as string);
  }

  /** The sent bubble is in the rows: its first drawn frame ends the span (once per prompt). */
  sendShown(promptId: string, rowId = `local-${promptId}`): void {
    const start = this.sends.get(promptId);
    if (start === undefined) return;
    this.sends.delete(promptId);
    this.untilDrawn(
      start,
      () => this.env.bubbleDrawn(rowId),
      (ms, drawn) => this.emit({ kind: "send", ms, drawn }),
    );
  }

  /** Files came into the composer (drop, paste or pick): `count` files of `bytes` in all, at `start`. */
  attached(start: number, count: number, bytes: number, kind: string | undefined, chipsBefore: number): void {
    this.untilDrawn(
      start,
      () => this.env.chipCount() > chipsBefore,
      (ms, drawn) =>
        this.emit({
          kind: "attach",
          ms,
          drawn,
          count,
          bytes,
          via: kind ?? "other",
          sendEnabled: drawn ? this.env.sendEnabled() : false,
        }),
    );
  }

  chips(): number {
    return this.env.chipCount();
  }

  now(): number {
    return this.env.now();
  }

  private untilDrawn(start: number, drawn: () => boolean, done: (ms: number, drawn: boolean) => void): void {
    const step = () => {
      if (drawn()) {
        this.env.afterPaint(() => done(round(this.env.now() - start), true));
        return;
      }
      if (this.env.now() - start > UNDRAWN_AFTER_MS) {
        done(round(this.env.now() - start), false);
        return;
      }
      this.env.frame(step);
    };
    // The frame that draws it is the next one: check inside it, after React's commit.
    this.env.frame(step);
  }

  private emit(params: Record<string, unknown>): void {
    void this.report?.("pane.composerMark", params)?.catch?.(() => undefined);
  }
}

const round = (ms: number) => Math.max(0, Math.round(ms * 10) / 10);

export const composerReadback = new ComposerReadback();

/** Watches the composers' Enter in capture, before any handler (the send's start). */
export function watchComposerEnter(target: Pick<Document, "addEventListener"> = document): void {
  target.addEventListener(
    "keydown",
    ((event: KeyboardEvent) => {
      if (event.key !== "Enter" || event.shiftKey || event.isComposing) return;
      if (!(event.target as Element | null)?.closest?.(".acpmux-composer, .nt-composer")) return;
      composerReadback.enter(event.timeStamp);
    }) as EventListener,
    { capture: true, passive: true },
  );
}
