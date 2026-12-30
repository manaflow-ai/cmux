// The page's half of the always-on flicker detector (Swift AgentPageFlickerLog writes the ring file under the app's
// state root), so a flash Leo reports can be matched to its time (Leo, 2026-11-04: "it's because of an entire
// re-render of the thing ... a flicker across nearly the full screen"). Events carry wall-clock time:
//
// - `page-load`: document loaded (`type`: navigate, reload, back_forward).
// - `visibility`: document hidden or visible (WebKit follows window occlusion).
// - `transcript-mount`: transcript root mounted; `n` over 1 is a remount on this page.
// - `transcript-replace`: after a reset (direct.ts `noteReplace`) the chat drew a frame with none of its earlier rows:
//   `cause` names the reset, `blank` an empty frame, `n` the chat's count on this page.
// - `long-frame`: a frame over 100 ms while visible, from a `long-animation-frame` observer where the engine has
//   one, else from the frame watch.
// - `frames`: at most once a second, how smoothly the page drew while it changed: `n` frames after a DOM change,
//   their intervals' `p50`, `p95`, `max` (ms), `miss120`, `miss60` (intervals missing a 120 or 60 Hz frame),
//   `over50`, `ms` span (Leo, 2026-11-07: "find, like, where we're dropping frames"). `cmux perf record` reads them.
// - `remount`: a transcript row or tool call's row unmounted and mounted in one commit (`what`: row or tool, `kind`):
//   it redraws from nothing, a flash where nothing changed.
// - `reply-unpainted`: a turn ended with a reply the chat holds, but once settled the followed view did not paint it
//   (conversation/replyPainted.ts): `why`, row height `h`.
// - `focus-lost`: a text input lost the keyboard with no key or click in the last 0.5 s (focusLossWatch.ts): `cause`,
//   `what`, `to`; the app also writes its focus log.
// - `layout-undeclared`: dev builds, a box moved on no event the layout-motion contract declares for its surface
//   (layout/motionAudit.ts): `surface`, `px` (largest change), `during` (what was open).
// - `host-line`: a host line (HostError.tsx: Restoring sessions… chip, or a failure with its action) appeared or went:
//   `line`, `state` (shown, cleared), `ms` shown.
// - `first-load`: how a chat page loaded, judged frame by frame like the first-load bench (firstLoadWatch.ts): `copy`
//   (a drawn copy showed first), `first` and `settled` (ms from navigation), `shifts` (frames that moved the composer
//   or bottom row), `blank`, `why`.
//
// Frames are timed only while the page changes: a DOM mutation arms a watch that stops 1 s after the last one, never a
// loop on a still page. That watch (document-wide MutationObserver and its frames: `frames`, and `long-frame` where
// the engine lacks `long-animation-frame`) runs only while its flag is on: `localStorage["cmux.diag.frameWatch"] =
// "on"` in any page of the origin, or `setFrameWatch(true)`. Off, a page requests no frame (CMUX-672: a chat renderer
// at 96 to 157% CPU while mostly still, each minute label or presence change arming frames). Other events record
// things that happened, no loop, always on. Pages follow the flag (`storage` event) and reread it when shown.
//
// No chat text goes out: kinds, numbers, short words. Batches go out at most once a second, fire and forget: on the
// shared page host as the `cmux.agent.diag.flicker` op (AgentPageProvider), else via the app's WebKit handler. The
// gallery's stand-in handler, and tests with no sender, send nothing.

import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { writeStorageIfChanged } from "../../ui/runtimeCache";
import { isPageHidden } from "../../ui/visibleInterval";
import { watchFirstLoad } from "./firstLoadWatch";
import { watchFocusLoss } from "./focusLossWatch";
import { postNative } from "./native";
import { acpmuxPerf } from "./perf";
import { perfReporter } from "./perfReporter";

export type FlickerEvent = { kind: string; at: number } & Record<string, string | number | boolean>;
/// Hands one batch to the app; may return the host's (ignored) answer.
export type FlickerSend = (events: FlickerEvent[]) => unknown;
type Send = (events: FlickerEvent[]) => void;

export const LONG_FRAME_MS = 100;
/// How long after the last DOM change frames are timed.
const WATCH_MS = 1000;
/// Most events held between flushes; older ones are dropped and counted.
const MAX_HELD = 64;

export class FlickerLog {
  private held: (FlickerEvent | undefined)[] = [];
  private heldHead = 0;
  private heldCount = 0;
  private dropped = 0;
  /// A flush waits for the end of the recording task (`soon`).
  private queued = false;
  private mounts = 0;

  constructor(
    private readonly send: Send,
    private readonly now: () => number = Date.now,
    private readonly soon: (run: () => void) => void = (run) => queueMicrotask(run),
  ) {}

  record(kind: string, fields: Record<string, string | number | boolean> = {}): void {
    if (this.heldCount >= MAX_HELD) this.dropped += 1;
    const at = this.now();
    this.held[this.heldHead] = { ...fields, kind, at };
    this.heldHead = (this.heldHead + 1) % MAX_HELD;
    if (this.heldCount < MAX_HELD) this.heldCount += 1;
    if (this.queued) return;
    // The batch goes out at the end of the recording task, already awake: no timer. A throttle timer woke a chat at rest
    // after a switch (the long frame reached the PerformanceObserver ~280 ms later and armed one;
    // bench/chat-switch.bench.ts idle_wakeups, read-ahead arm 1 -> 0). Records are a few a second at most, so one post
    // per task costs no more.
    this.queued = true;
    this.soon(() => {
      this.queued = false;
      this.flush();
    });
  }

  /// Transcript root mounted: the first is the page's own, later ones are remounts.
  transcriptMounted(): void {
    this.mounts += 1;
    this.record("transcript-mount", { n: this.mounts });
  }

  flush(): void {
    if (this.heldCount === 0) return;
    const events = new Array<FlickerEvent>(this.heldCount);
    const start = (this.heldHead - this.heldCount + MAX_HELD) % MAX_HELD;
    for (let i = 0; i < this.heldCount; i += 1) {
      const idx = (start + i) % MAX_HELD;
      events[i] = this.held[idx]!;
      this.held[idx] = undefined;
    }
    this.heldHead = 0;
    this.heldCount = 0;
    if (this.dropped) events[0] = { ...events[0]!, dropped: this.dropped };
    this.dropped = 0;
    this.send(events);
  }
}

/// Interval bounds of `frames`: 120 Hz is 8.3 ms, 60 Hz 16.7 ms; past 1.5x either is a missed frame.
const MISS_120_MS = 12.5;
const MISS_60_MS = 25;
const OVER_MS = 50;
/// The longest span one `frames` event covers.
const WINDOW_MS = 1000;

export type FrameStats = {
  n: number;
  p50: number;
  p95: number;
  max: number;
  miss120: number;
  miss60: number;
  over50: number;
  ms: number;
};

/// The `frames` fields for one window's intervals (ms, any order); nothing if empty.
export function frameStats(intervals: readonly number[], span: number): FrameStats | undefined {
  if (!intervals.length) return undefined;
  const sorted = [...intervals].sort((a, b) => a - b);
  const at = (share: number) => sorted[Math.min(sorted.length - 1, Math.floor(share * sorted.length))]!;
  const round = (ms: number) => Math.round(ms * 10) / 10;
  return {
    n: sorted.length,
    p50: round(at(0.5)),
    p95: round(at(0.95)),
    max: round(sorted.at(-1)!),
    miss120: sorted.filter((ms) => ms > MISS_120_MS).length,
    miss60: sorted.filter((ms) => ms > MISS_60_MS).length,
    over50: sorted.filter((ms) => ms > OVER_MS).length,
    ms: Math.round(span),
  };
}

/// Times frames while `arm` keeps being called; reports frames over LONG_FRAME_MS while visible, and intervals of
/// frames that drew a change as one `frames` summary a second at most.
export class FrameWatch {
  private last: number | undefined;
  private until = 0;
  private running = false;
  /// A change came since the last frame: the next frame draws it.
  private pending = false;
  /// The last frame drew a change: the interval after it is that change's cost.
  private drew = false;
  private intervals: number[] = [];
  /// Span of counted intervals: first one's start to newest one's end.
  private windowStart: number | undefined;
  private windowEnd = 0;

  /// `stopWhenStill`: the engine reports long frames itself (`long-animation-frame`), so a frame that drew no change
  /// has nothing to time and the watch stops there, not WATCH_MS later. A page at rest asks for no frame; before, each
  /// change at rest cost a second of frames, 43 to 60 wakeups (bench chat_switch.*.idle_wakeups).
  constructor(
    private readonly report: (ms: number) => void,
    private readonly visible: () => boolean,
    private readonly frame: (run: (time: number) => void) => void,
    private readonly now: () => number,
    private readonly summary: (stats: FrameStats) => void = () => undefined,
    private readonly stopWhenStill = false,
  ) {}

  arm(): void {
    this.until = this.now() + WATCH_MS;
    this.pending = true;
    if (this.running) return;
    if (this.windowStart !== undefined && this.now() - this.windowStart >= WINDOW_MS) this.endWindow();
    this.running = true;
    // From the change itself: a frame that the change made long is the first one timed.
    this.last = this.visible() ? this.now() : undefined;
    this.drew = false;
    this.frame((time) => this.tick(time));
  }

  /// Page hidden: the next gap spans hidden time, so it is not a frame.
  reset(): void {
    this.last = undefined;
    this.drew = false;
    this.endWindow();
  }

  private tick(time: number): void {
    const visible = this.visible();
    if (visible && this.last !== undefined) {
      const ms = time - this.last;
      if (ms > LONG_FRAME_MS) this.report(Math.round(ms));
      // A change draws in the next frame, so its cost is the interval starting there: one per frame that drew a change.
      // The first interval runs from the change, not a frame, so it is no frame's length.
      if (this.drew) {
        this.windowStart ??= this.last;
        this.windowEnd = time;
        this.intervals.push(ms);
        if (time - this.windowStart >= WINDOW_MS) this.endWindow();
      }
    }
    this.drew = visible && this.pending;
    this.pending = false;
    this.last = visible ? time : undefined;
    if (this.stopWhenStill && !this.drew && this.now() < this.until) {
      // Still: no frame until the next change. The window stays open so changes a few frames apart make one summary a
      // second; the next change closes a window a second old (`arm`).
      this.running = false;
      return;
    }
    if (this.now() >= this.until) {
      this.running = false;
      this.endWindow();
      return;
    }
    this.frame((next) => this.tick(next));
  }

  private endWindow(): void {
    const stats = frameStats(this.intervals, this.windowEnd - (this.windowStart ?? this.windowEnd));
    this.intervals = [];
    this.windowStart = undefined;
    if (stats) this.summary(stats);
  }
}

let log: FlickerLog | undefined;

/// Debug flag that turns the frame watch on (see file top); any other value is off.
export const FRAME_WATCH_KEY = "cmux.diag.frameWatch";

/// Whether the frame watch flag is on in `win`'s storage (off if storage is missing or refused).
export function frameWatchFlag(win: Window = window): boolean {
  try {
    return win.localStorage?.getItem(FRAME_WATCH_KEY) === "on";
  } catch {
    return false;
  }
}

/// The installed detector's frame-watch switch; none before startFlickerLog.
let applyFrameWatch: ((on: boolean) => void) | undefined;

/// Turns the frame watch on or off: here at once, in the origin's other pages via `storage`, and in later pages.
export function setFrameWatch(on: boolean, win: Window = window): void {
  try {
    writeStorageIfChanged(win.localStorage, FRAME_WATCH_KEY, on ? "on" : null);
  } catch {
    // No storage: this page still follows the call.
  }
  applyFrameWatch?.(on);
}

/// Transcript root mounted (App.tsx VirtualTranscript); no-op before startFlickerLog.
export function noteTranscriptMount(): void {
  log?.transcriptMounted();
  // Perf watch's page-load span (perfReporter.ts): first mount, once per page.
  acpmuxPerf.markLaunch("transcriptMount");
}

/// The chat on screen was replaced whole (direct.ts `noteReplace`); no-op before startFlickerLog.
export function noteTranscriptReplace(cause: string, blank: boolean, n: number): void {
  log?.record("transcript-replace", { cause, blank, n });
  perfReporter.transcriptReplaced();
}

/// A host line (HostError.tsx) appeared (`state: shown`) or went (`state: cleared`, with `ms` shown): `line` is
/// `reconnecting`, `restoring`, `waiting` ("Waiting for the agent service") or `unavailable`. Counts the line Leo sees,
/// not the link state behind it (Leo, 2026-11-22: "you guys shouldn't be showing that message/shouldn't have that
/// issue in the first place"); no-op before startFlickerLog.
export function noteHostLine(line: string, state: "shown" | "cleared", ms?: number): void {
  log?.record("host-line", ms === undefined ? { line, state } : { line, state, ms });
}

/// The ended turn's final reply is not painted where the reader follows (conversation/replyPainted.ts): `why` names
/// what hides it, `h` the row's height; no-op before startFlickerLog.
export function noteReplyUnpainted(why: string, h: number): void {
  log?.record("reply-unpainted", { why, h });
}

/// The transcript removed fold copies no playing fold owned (conversation/turnFold.ts `sweepFoldCopies`): `n`
/// copies, `fold` the turn-end fold's state (`running`, `settled`, `none`). Each is a leftover copy drawn over the
/// rows (CMUX-896).
export function noteFoldCopyOrphan(n: number, fold: string): void {
  log?.record("fold-copy-orphan", { n, fold });
}

/// Ids of drawn things (`row:<id>`, `tool:<call id>`) unmounted in the commit now running: one that
/// mounts again in the same commit was remounted in place (its key, its type or a parent's changed),
/// which draws it again from nothing and replays its entrance: the flicker Leo sees on a settled tool
/// call (2026-11-14: "im also seeing more flickers/rerenders of tool calls recently").
const unmountedNow = new Set<string>();

/// A transcript row or a tool call's row unmounted; `noteMounted` in the same commit is a remount.
export function noteUnmounted(id: string): void {
  if (!log) return;
  if (unmountedNow.size === 0) queueMicrotask(() => unmountedNow.clear());
  unmountedNow.add(id);
}

/// A row or tool call's row mounted: if unmounted in the same commit, a `remount` (`what`: row or tool, `kind`:
/// row's or call's kind). No-op before startFlickerLog.
export function noteMounted(id: string, what: "row" | "tool", kind: string | undefined): void {
  if (!log || !unmountedNow.has(id)) return;
  unmountedNow.delete(id);
  log.record("remount", { what, kind: kind ?? "" });
}

/// Long frames from `long-animation-frame` entries; false if the engine lacks it or refuses the observer (the
/// frame watch takes over).
function observeLongFrames(
  types: readonly string[] | undefined,
  doc: Document,
  longFrame: (ms: number) => void,
): boolean {
  if (!types?.includes("long-animation-frame")) return false;
  try {
    new PerformanceObserver((list) => {
      if (isPageHidden(doc)) return;
      for (const entry of list.getEntries()) if (entry.duration > LONG_FRAME_MS) longFrame(Math.round(entry.duration));
    }).observe({ type: "long-animation-frame", buffered: false });
    return true;
  } catch {
    return false;
  }
}

/// Shared page host's sender: each batch is the `cmux.agent.diag.flicker` op, which the app writes to the ring file
/// and answers at once (AgentPageProvider, before the pane's model).
export function pageHostFlickerSend(post: typeof postNative = postNative): FlickerSend {
  return (events) => post("diag.flicker", { events });
}

/// Starts the detector once, through `send` (page host's, pageHostFlickerSend) if given, else the app's WebKit
/// handler. A detector that cannot start never stops the pane mounting.
export function startFlickerLog(win: Window = window, send?: FlickerSend): void {
  try {
    install(win, send);
  } catch {
    // The pane matters more than its flicker record.
  }
}

/// Tests: the page starts again with no detector.
export function resetFlickerLogForTests(): void {
  applyFrameWatch?.(false);
  applyFrameWatch = undefined;
  log?.flush();
  log = undefined;
}

/// `send` that never throws or waits: a batch the app refuses or loses is dropped.
function quiet(send: FlickerSend): Send {
  return (events) => {
    try {
      void Promise.resolve(send(events)).catch(() => undefined);
    } catch {
      // A page that lost its host has nobody to tell.
    }
  };
}

/// The old host's sender: the app's `agentSession` handler; none for the gallery's stand-in
/// (gallery/frame/agentPane.ts) or a page without it.
function webKitSend(win: Window): Send | undefined {
  const handler = win.webkit?.messageHandlers?.agentSession;
  if (!handler || (handler as { standIn?: boolean }).standIn) return undefined;
  return quiet((events) =>
    handler.postMessage({ id: crypto.randomUUID(), method: "diag.flicker", params: { events } }),
  );
}

function install(win: Window, pageHostSend: FlickerSend | undefined): void {
  if (log) return;
  const send = pageHostSend ? quiet(pageHostSend) : webKitSend(win);
  if (!send) return;
  const flicker = new FlickerLog(send);
  log = flicker;
  const doc = win.document;
  const navigation = win.performance?.getEntriesByType?.("navigation")[0] as PerformanceNavigationTiming | undefined;
  flicker.record("page-load", { type: navigation?.type ?? "unknown" });
  watchFirstLoad(win, (fields) => flicker.record("first-load", fields));
  // GRACEFUL-SWAP: what a web swap brought back (pages/shared/swapHandoff.ts), for graceful-swap.py.
  win.addEventListener("cmux-swap-probe", (event) => {
    const detail = (event as CustomEvent<Record<string, unknown>>).detail ?? {};
    const fields: Record<string, string | number | boolean> = {};
    for (const [key, value] of Object.entries(detail)) {
      if (key === "kind" || key === "at") continue;
      if (typeof value === "string" || typeof value === "number" || typeof value === "boolean") fields[key] = value;
    }
    flicker.record("swap", fields);
  });

  const longFrame = (ms: number) => {
    flicker.record("long-frame", { ms });
    perfReporter.longFrame(ms);
  };
  const types = (globalThis as { PerformanceObserver?: typeof PerformanceObserver }).PerformanceObserver
    ?.supportedEntryTypes;
  // With the engine's long frames, the watch's own would duplicate them.
  const engineLongFrames = observeLongFrames(types, doc, longFrame);
  const watch = new FrameWatch(
    engineLongFrames ? () => undefined : longFrame,
    () => !isPageHidden(doc),
    (run) => win.requestAnimationFrame(run),
    () => win.performance.now(),
    (stats) => flicker.record("frames", stats),
    engineLongFrames,
  );
  // The frame watch's DOM observer, only while the flag is on. Flag off disconnects it; a running watch stops by
  // itself WATCH_MS after the last change.
  let observer: MutationObserver | undefined;
  const follow = (on: boolean) => {
    if (on === (observer !== undefined)) return;
    if (!on) {
      observer!.disconnect();
      observer = undefined;
      watch.reset();
      return;
    }
    observer = new (win as Window & typeof globalThis).MutationObserver(() => watch.arm());
    observer.observe(doc.documentElement, { childList: true, subtree: true, characterData: true });
  };
  applyFrameWatch = follow;
  follow(frameWatchFlag(win));
  win.addEventListener("storage", (event) => {
    if (event.key === FRAME_WATCH_KEY || event.key === null) follow(frameWatchFlag(win));
  });
  subscribePageVisibilityWake(() => {
    const visible = !isPageHidden(doc);
    flicker.record("visibility", { state: visible ? doc.visibilityState : "hidden" });
    perfReporter.visibilityChanged(visible);
    watch.reset();
    if (!visible) return;
    follow(frameWatchFlag(win));
    if (observer) watch.arm();
  }, doc);
  win.addEventListener("pagehide", () => flicker.flush());
  // A text input losing the keyboard with no key or click: the app's focus log (focusLossWatch.ts).
  watchFocusLoss(win, (fields) => flicker.record("focus-lost", fields));
}

/// A layout move the layout-motion contract does not declare (layout/motionAudit.ts, dev builds): surface, `px`
/// (largest change) and the events open then. No chat text or row id.
export function noteUndeclaredMove(surface: string, px: number, during: string): void {
  log?.record("layout-undeclared", { surface, px, during });
}
