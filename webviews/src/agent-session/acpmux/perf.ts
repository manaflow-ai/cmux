// Debug-only perf measurement for the agent pane, driven by the DEBUG `debug.agent_pane` socket method via `window.cmuxAcpmuxDebug`.
// Inert until the first debug call sets `acpmuxPerf.enabled`; the render path pays one boolean check.

import { type KeyPresentation, KeyPresentationMarks } from "./keyPresentation";

/** Rounds to hundredths, as the native pane's stats do. */
export function round2(value: number): number {
  return Math.round(value * 100) / 100;
}

/** Value at fraction `p` of ascending `sorted`, index round((n-1)*p); 0 if empty. */
export function percentile(sorted: ArrayLike<number>, p: number): number {
  if (sorted.length === 0) return 0;
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.round((sorted.length - 1) * p)))];
}

/** The median of `values` (unsorted); 0 when empty. */
export function median(values: number[]): number {
  return percentile(
    [...values].sort((a, b) => a - b),
    0.5,
  );
}

/** Intervals between consecutive timestamps. */
export function intervalsOf(timestamps: number[]): number[] {
  const intervals: number[] = [];
  for (let index = 1; index < timestamps.length; index += 1) intervals.push(timestamps[index] - timestamps[index - 1]);
  return intervals;
}

/** Frames missed against `nominal`: Σ max(0, round(interval / nominal) − 1). */
export function droppedFrames(intervals: number[], nominal: number): number {
  if (!(nominal > 0)) return 0;
  let dropped = 0;
  for (const interval of intervals) dropped += Math.max(0, Math.round(interval / nominal) - 1);
  return dropped;
}

export type FrameStats = {
  frames: number;
  nominal_ms: number;
  p50_ms: number;
  p95_ms: number;
  p99_ms: number;
  max_ms: number;
  dropped_frames: number;
};

/** Frame timing from display-frame timestamps, shaped like the native pane's `fling_stats`. */
export function frameStats(timestamps: number[], nominal: number): FrameStats {
  const intervals = intervalsOf(timestamps).sort((a, b) => a - b);
  return {
    frames: timestamps.length,
    nominal_ms: round2(nominal),
    p50_ms: round2(percentile(intervals, 0.5)),
    p95_ms: round2(percentile(intervals, 0.95)),
    p99_ms: round2(percentile(intervals, 0.99)),
    max_ms: round2(intervals.at(-1) ?? 0),
    dropped_frames: droppedFrames(intervals, nominal),
  };
}

function summaryInPlace(values: number[]): { p50_ms: number; p95_ms: number; p99_ms: number; max_ms: number } {
  if (values.length > 1) values.sort((a, b) => a - b);
  return {
    p50_ms: round2(percentile(values, 0.5)),
    p95_ms: round2(percentile(values, 0.95)),
    // The tail the under-load harnesses report beside p95 (cmuxterm-hq docs/design/chat-instant-under-load.md, "The bench": "key to frame p50, p95, p99 and max").
    p99_ms: round2(percentile(values, 0.99)),
    max_ms: round2(values.length > 0 ? values[values.length - 1]! : 0),
  };
}

/** p50/p95/max of `values` (unsorted), rounded. */
export function summary(values: number[]): { p50_ms: number; p95_ms: number; p99_ms: number; max_ms: number } {
  return summaryInPlace(values.slice());
}

/** Pixel extent [top, bottom) of one run of mounted rows. */
export type MountedSpan = readonly [top: number, bottom: number];

/** True when the mounted runs (as a fast scroll mounts them) leave part of the viewport empty. */
export function isBlank(
  mounted: readonly MountedSpan[],
  scrollTop: number,
  viewportHeight: number,
  contentHeight: number,
): boolean {
  const viewTop = Math.max(0, scrollTop);
  const viewBottom = Math.min(contentHeight, scrollTop + viewportHeight);
  if (viewBottom <= viewTop) return false;
  // Runs are split by unmounted rows, so one run must cover the whole view.
  return !mounted.some(([top, bottom]) => top <= viewTop + 0.5 && bottom >= viewBottom - 0.5);
}

/** Fixed-capacity ring of per-frame samples; the oldest is overwritten. */
export class FrameRing {
  readonly capacity: number;
  private readonly interval: Float64Array;
  private readonly layout: Float64Array;
  private readonly react: Float64Array;
  private readonly blank: Uint8Array;
  private next = 0;
  private count = 0;

  constructor(capacity = 2048) {
    this.capacity = capacity;
    this.interval = new Float64Array(capacity);
    this.layout = new Float64Array(capacity);
    this.react = new Float64Array(capacity);
    this.blank = new Uint8Array(capacity);
  }

  get size(): number {
    return this.count;
  }

  clear(): void {
    this.next = 0;
    this.count = 0;
  }

  push(interval: number, layout: number, react: number, blank: boolean): void {
    this.interval[this.next] = interval;
    this.layout[this.next] = layout;
    this.react[this.next] = react;
    this.blank[this.next] = blank ? 1 : 0;
    this.next = (this.next + 1) % this.capacity;
    this.count = Math.min(this.capacity, this.count + 1);
  }

  /** Samples oldest first. `other` is interval time not in layout or React. */
  samples(): { interval: number; layout: number; react: number; other: number; blank: boolean }[] {
    const out: {
      interval: number;
      layout: number;
      react: number;
      other: number;
      blank: boolean;
    }[] = [];
    const start = (this.next - this.count + this.capacity) % this.capacity;
    for (let offset = 0; offset < this.count; offset += 1) {
      const index = (start + offset) % this.capacity;
      out.push({
        interval: this.interval[index],
        layout: this.layout[index],
        react: this.react[index],
        other: Math.max(0, this.interval[index] - this.layout[index] - this.react[index]),
        blank: this.blank[index] === 1,
      });
    }
    return out;
  }
}

/// One key, ms from its keydown event time: `listener` when the page's first keydown listener ran, `work` when
/// its edit and render finished (task queued from `input`, after ProseMirror/React microtasks), `frame` the next
/// frame's start, `paint` after it, `submitted` when Chromium presented the frame drawing it, `submittedFloor`
/// the earliest that can be under Chromium's 4 ms rounding (keyPresentation.ts).
export type TypingSample = {
  frame: number;
  paint: number;
  listener?: number;
  /** The key's `beforeinput` reached the window (capture): its keydown and keypress handlers are done. */
  before_input?: number;
  /** Its `input` reached the window (capture): the engine's DOM edit is done, the editor's flush not yet. */
  edited?: number;
  work?: number;
  key?: string;
  /** Same-host epoch clock, to join the native bench's dispatch to this after-frame callback. */
  paint_epoch_ms?: number;
  /** Shared rAF timestamp: keys delivered in the same frame callback batch. */
  frame_timestamp_ms?: number;
  /** Prompt length in characters once the key painted (a key into a 5,000-character draft is its own row). */
  chars?: number;
  /** The key's frame to the next frame: a long one means the key's work dropped a frame. */
  next_frame_ms?: number;
  /** Key to the start of the frame that draws it (the rAF's frame time): the wait for the display's tick. */
  tick?: number;
  /** That frame's start to the key's own rAF callback: the frame callbacks that ran ahead of it. */
  ahead?: number;
} & Partial<KeyPresentation>;

/// The display's frame interval as the keys show it: the fastest tenth of `next_frame_ms`, capped at a 60 Hz frame
/// (under CPU load even the fastest tenth stretches, and a stretched interval would hide dropped frames).
export function typingFrameInterval(samples: readonly TypingSample[]): number {
  const intervals: number[] = [];
  for (let i = 0; i < samples.length; i += 1) {
    const next = samples[i]!.next_frame_ms;
    if (next !== undefined && next > 1) intervals.push(next);
  }
  if (intervals.length === 0) return 1000 / 60;
  if (intervals.length > 1) intervals.sort((a, b) => a - b);
  return Math.min(1000 / 60, percentile(intervals, 0.1));
}

/// Frames one key dropped against `nominal`: vsyncs between keydown and the frame drawing it (`frame`), plus those its own frame ran over (`next_frame_ms`).
export function keyDroppedFrames(sample: TypingSample, nominal: number): number {
  if (!(nominal > 0)) return 0;
  const waited = Math.max(0, Math.floor(sample.frame / nominal));
  const ranOver = sample.next_frame_ms === undefined ? 0 : Math.max(0, Math.round(sample.next_frame_ms / nominal) - 1);
  return waited + ranOver;
}
/// Where a chat runs: this Mac, Cloud, or another machine (peer, remote acpmux).
export type PerfTransport = "local" | "cloud" | "remote";
/// One send as direct.ts starts it (its optimistic row), for the perf watch's per-send span (perfReporter.ts).
export type PerfSendMark = {
  /** `performance.now()` of the send: its composer Enter keydown if within SEND_KEY_WINDOW_MS, else the send call. */
  start: number;
  /** Whether `start` is the Enter keydown's event time. */
  fromKey: boolean;
  /** The optimistic row's id (`local-<promptId>`), its `data-row-id`. */
  rowId: string;
  transport: PerfTransport;
  freshChat: boolean;
  rows: number;
};
/// A composer Enter this recent, with no key after it, starts a send: a new chat's row draws only once its session exists, and that wait counts too.
export const SEND_KEY_WINDOW_MS = 30_000;
/// `promptSent`: the first prompt sent since the handshake (direct.ts, as `session/prompt` goes out).
export type AgentMark =
  | "handshakeStart"
  | "handshakeReady"
  | "composerReady"
  | "snapshotPaint"
  | "promptSent"
  | "firstToken";
/**
 * Connect-path marks on the wall clock (`Date.now()`), first of each per page load; the relaunch-reconnect bench
 * (scripts/cmux-next/bench_relaunch_reconnect.py) lines them up with the app's launch marks.
 * `handshakeStart` is the first ask (retries keep it); `connectStart`/`connected` bracket the client connect
 * (transport open, `initialize`, first read); `firstEvent` is the shown chat's first event; `liveEvent` the first
 * within LIVE_EVENT_LAG_MS of acpmux recording it (live, past backlog); `painted` is the first `pane.painted`;
 * `transcriptMount` the transcript root's first mount (perf watch page-load span, perfReporter.ts).
 */
export type LaunchMark =
  | "handshakeStart"
  | "handshakeReady"
  | "connectStart"
  | "connected"
  | "firstEvent"
  | "liveEvent"
  | "painted"
  | "transcriptMount"
  /// The page's first paint report of a chat (App.tsx `pane.painted`): its rows are on screen.
  | "rowsDrawn"
  /// The frame that drew acpmux's settled view of the chat was reported (`pane.painted` `settled`).
  | "settledDrawn"
  // The connect's steps, for where a restart's time goes (bench/first-load-after-restart.bench.ts WIRE_TRACE=1): the
  // socket open, `initialize` answered and taken, the open's attach sent and answered, the kept tail drawn.
  | "socketOpen"
  | "initialized"
  | "attachSent"
  | "attachAnswered"
  | "restoredTailDrawn"
  | "tailWhileConnecting";
/** An event arriving this soon after acpmux recorded it is live, not backlog. */
export const LIVE_EVENT_LAG_MS = 1000;
/// How many of the newest start states `startStateTrail` keeps.
const START_TRAIL = 8;

/// One go-to-latest key (End or Cmd-Down, not in a field), timed by the page (goal jump-to-bottom-instant, p95 <= 100 ms):
/// `to_visible` the key's `timeStamp` to after the first painted frame that shows the chat's latest row in the
/// scroller's viewport, `to_settled` to after the frame that rests at the end. A key whose latest row never showed in
/// JUMP_TIMEOUT_MS is `timed_out`, never a fast jump.
export type JumpSample = { to_visible?: number; to_settled?: number; timed_out?: boolean; frames: number };
export const JUMP_TIMEOUT_MS = 5000;
/// The chat's view as a jump timer reads it after each painted frame (VirtualTranscript sets it while mounted).
export type LatestProbe = () => { visible: boolean; settled: boolean };

/// The go-to-latest keys, as VirtualTranscript's `toLatestKey`: End or Cmd-Down without Shift.
export function isToLatestKey(event: Pick<KeyboardEvent, "key" | "metaKey" | "shiftKey">): boolean {
  return !event.shiftKey && (event.key === "End" || (event.metaKey && event.key === "ArrowDown"));
}

/** Jump timings: the key to its latest row shown and to rest. Unshown keys count as timed out, not in the times. */
export function jumpSummary(samples: readonly JumpSample[]) {
  const stage = (values: number[]) => (values.length ? summary(values) : null);
  const shown = samples.flatMap((sample) => (sample.to_visible === undefined ? [] : [sample.to_visible]));
  return {
    jumps: samples.length,
    shown: shown.length,
    timed_out: samples.filter((sample) => sample.timed_out).length,
    to_visible: stage(shown),
    to_settled: stage(samples.flatMap((sample) => (sample.to_settled === undefined ? [] : [sample.to_settled]))),
    samples: samples.map((sample) => ({ ...sample })),
  };
}

/** Typing latency: keydown time to the next frame and to after it paints. */
export function typingSummary(samples: TypingSample[]) {
  const nominal = typingFrameInterval(samples);
  const frames: number[] = [];
  const paints: number[] = [];
  const submitted: number[] = [];
  const submittedFloor: number[] = [];
  const listener: number[] = [];
  const work: number[] = [];
  const beforeInput: number[] = [];
  const edited: number[] = [];
  const tick: number[] = [];
  const ahead: number[] = [];
  const copies: TypingSample[] = [];
  let droppedTotal = 0;
  let keysWithDrops = 0;
  let maxChars = 0;
  for (let i = 0; i < samples.length; i += 1) {
    const sample = samples[i]!;
    frames.push(sample.frame);
    paints.push(sample.paint);
    if (sample.submitted !== undefined) submitted.push(sample.submitted);
    if (sample.submittedFloor !== undefined) submittedFloor.push(sample.submittedFloor);
    if (sample.listener !== undefined) listener.push(sample.listener);
    if (sample.work !== undefined) work.push(sample.work);
    if (sample.before_input !== undefined) beforeInput.push(sample.before_input);
    if (sample.edited !== undefined) edited.push(sample.edited);
    if (sample.tick !== undefined) tick.push(sample.tick);
    if (sample.ahead !== undefined) ahead.push(sample.ahead);
    const drops = keyDroppedFrames(sample, nominal);
    droppedTotal += drops;
    if (drops > 0) keysWithDrops += 1;
    const chars = sample.chars ?? 0;
    if (chars > maxChars) maxChars = chars;
    copies.push({ ...sample });
  }
  return {
    keys: samples.length,
    to_frame: summaryInPlace(frames),
    to_paint: summaryInPlace(paints),
    to_submitted: summaryInPlace(submitted),
    to_submitted_floor: summaryInPlace(submittedFloor),
    submitted_keys: submitted.length,
    to_listener: summaryInPlace(listener),
    to_work: summaryInPlace(work),
    to_before_input: summaryInPlace(beforeInput),
    to_edited: summaryInPlace(edited),
    to_tick: summaryInPlace(tick),
    tick_to_callback: summaryInPlace(ahead),
    frame_interval_ms: round2(nominal),
    dropped_frames: droppedTotal,
    keys_with_drops: keysWithDrops,
    max_chars: maxChars,
    samples: copies,
  };
}

/// The first task after the frame a key's rAF ran in (style, layout, paint done): `scheduler.postTask` at
/// user-blocking priority where available. A posted message is default priority: under a stream it ran 35 ms (p50)
/// to 133 ms (p95) after its key on composer-typing L1, behind ~100 tasks, while the rAF ran at 17 ms (p95).
/// WebKit lacks `scheduler.postTask` and keeps the posted message.
export function afterFrame(done: () => void): void {
  const scheduler = (
    globalThis as { scheduler?: { postTask?: (task: () => void, options: { priority: string }) => unknown } }
  ).scheduler;
  if (typeof scheduler?.postTask === "function") {
    void scheduler.postTask(done, { priority: "user-blocking" });
    return;
  }
  const channel = new MessageChannel();
  channel.port1.onmessage = () => {
    channel.port1.close();
    done();
  };
  channel.port2.postMessage(0);
}

/**
 * Process-wide recorder. VirtualTranscript reports layout, render time and mounted range; the fling marks each frame.
 */
const EMPTY_SPAN_MAP: ReadonlyMap<string, number> = new Map();

export class AcpmuxPerf {
  enabled = false;
  readonly ring = new FrameRing();
  /** Layout and React time since the last frame mark. */
  private layoutSinceMark = 0;
  private reactSinceMark = 0;
  /** Named spans since the last frame mark (`span`), and each recorded frame's, oldest first. */
  private spansSinceMark = new Map<string, number>();
  private spanFrames: (ReadonlyMap<string, number> | undefined)[] = [];
  private spanHead = 0;
  private spanCount = 0;
  private lastMark: number | undefined;
  /** Pixel extent of each mounted run at the last commit. */
  mounted: MountedSpan[] = [];
  private commitWaiters: ((now: number) => void)[] = [];
  readonly typing: TypingSample[] = [];
  /** Typing samples pushed since page load (`typing` keeps the newest 4,096); the perf watch reads past its last count. */
  typingPushed = 0;
  private agentMarks: Partial<Record<AgentMark, number>> = {};
  /// A new chat's start state as frames show it (New Tab chip folder, hero project, its Do not work in a project check): first one drawn, and when it last changed.
  private startState: { shown: string; first: number; final: number; changes: number; trail: string[] } | undefined;
  private launchMarks: Partial<Record<LaunchMark, number>> = {};
  private handshakeAttempts = 0;
  private keyListener: ((event: KeyboardEvent) => void) | undefined;
  private keyTarget: Pick<Document, "addEventListener" | "removeEventListener"> | undefined;
  /// Told each agent mark as kept (perf watch new-chat span, perfReporter.ts); unset while off.
  markListener: ((stage: AgentMark, at: number) => void) | undefined;
  /// Told each launch mark as kept (ms since 1970; action trace, actionTrace.ts); unset while off.
  launchListener: ((stage: LaunchMark, at: number) => void) | undefined;
  /// Perf watch per-send, token and chat-switch hooks (perfReporter.ts); unset while off.
  sendListener: ((send: PerfSendMark) => void) | undefined;
  tokenListener: ((at: number) => void) | undefined;
  switchListener: ((sessionId: string, at: number, transport: () => PerfTransport) => void) | undefined;
  /// Last composer Enter keydown time (`event.timeStamp`), while measuring.
  private lastEnterAt: number | undefined;
  /// Go-to-latest keys timed while measuring (`timeJump`), newest 256, and how many were pushed since load.
  readonly jumps: JumpSample[] = [];
  jumpsPushed = 0;
  /// The mounted chat's view after a frame (VirtualTranscript); unset with no chat.
  latestProbe: LatestProbe | undefined;

  /** Jump samples pushed after the first `count` (`jumpsPushed`) that `jumps` still holds, oldest first. */
  jumpsAfter(count: number): JumpSample[] {
    const fresh = Math.min(this.jumps.length, Math.max(0, this.jumpsPushed - count));
    return fresh ? this.jumps.slice(this.jumps.length - fresh) : [];
  }

  /**
   * Times one go-to-latest key from `start` (its `timeStamp`): after each painted frame (`afterFrame`, the state that
   * frame drew) it reads `latestProbe` until the latest row shows, then until the view rests at the end, or
   * JUMP_TIMEOUT_MS. One rAF and one probe read per frame for at most that long; nothing while not measuring.
   */
  timeJump(start: number): void {
    const sample: JumpSample = { frames: 0 };
    const push = () => {
      this.jumps.push(sample);
      this.jumpsPushed += 1;
      if (this.jumps.length > 256) this.jumps.shift();
    };
    const tick = () =>
      requestAnimationFrame(() =>
        afterFrame(() => {
          const now = performance.now();
          sample.frames += 1;
          const view = this.latestProbe?.();
          if (view?.visible && sample.to_visible === undefined) sample.to_visible = round2(now - start);
          if (view?.visible && view.settled) {
            sample.to_settled = round2(now - start);
            return push();
          }
          if (now - start > JUMP_TIMEOUT_MS) {
            if (sample.to_visible === undefined) sample.timed_out = true;
            return push();
          }
          tick();
        }),
      );
    tick();
  }

  /** Typing samples pushed after the first `count` (`typingPushed`) that `typing` still holds, oldest first. */
  typingAfter(count: number): TypingSample[] {
    const fresh = Math.min(this.typing.length, Math.max(0, this.typingPushed - count));
    return fresh ? this.typing.slice(this.typing.length - fresh) : [];
  }

  /** Turns measurement on; installs the composer key listener once (chat and New Tab). */
  enable(
    target: Pick<Document, "addEventListener" | "removeEventListener"> | undefined = typeof document === "undefined"
      ? undefined
      : document,
  ): void {
    this.enabled = true;
    if (this.keyListener || !target) return;
    const page = target;
    // The frame-presented mark needs a real document (tests pass a bare target).
    const presented =
      typeof Document !== "undefined" && target instanceof Document ? new KeyPresentationMarks(target) : undefined;
    this.keyListener = (event) => {
      const element = event.target as Element | null;
      // A go-to-latest key outside a field (the transcript's End, rowKeyDown and the page's endKey) is a jump to time.
      if (isToLatestKey(event) && !element?.closest?.('[contenteditable="true"], textarea, input'))
        this.timeJump(event.timeStamp);
      // Chat composer and New Tab omnibar keys (Lawrence 2026-11-13).
      if (!element?.closest?.(".acpmux-composer, .nt-composer")) return;
      const start = event.timeStamp;
      // Any other composer key clears it: Enter starts a send only if nothing was typed after.
      this.lastEnterAt = event.key === "Enter" && !event.shiftKey && !event.isComposing ? start : undefined;
      const sample: TypingSample = {
        frame: 0,
        paint: 0,
        listener: performance.now() - start,
        key: event.key,
      };
      presented?.mark(start, (presentation) => Object.assign(sample, presentation));
      // The key's edit finishes in its own task: `input` reaches the document last (bubbling), after the field's and React's handlers and their microtasks (editor flush, React sync render/commit). A microtask from here ends the key's work. A later point (posted message) also counted earlier work: on Mac WebKit the next frame ran first on nearly every key, so `to_work` read the frame wait (goal typing-latency). `to_frame` keeps the frame.
      const input = () => queueMicrotask(() => (sample.work ??= performance.now() - start));
      page.addEventListener("input", input, { once: true });
      // For `to_work` (goal typing-latency): window capture listeners run first, so `before_input` ends the keydown/keypress handlers and `edited` the engine's edit (WebKit insert, style, layout), before the editor's flush after the first `input` handler.
      const view = (page as Partial<Document>).defaultView;
      const beforeInput = () => (sample.before_input ??= performance.now() - start);
      const edited = () => (sample.edited ??= performance.now() - start);
      view?.addEventListener("beforeinput", beforeInput, { once: true, capture: true });
      view?.addEventListener("input", edited, { once: true, capture: true });
      requestAnimationFrame((timestamp) => {
        const frame = performance.now();
        // Handle for traces on the key's frame callback and paint (bench/keyFrameTrace.ts).
        performance.mark?.("acpmux:key-frame");
        sample.frame_timestamp_ms = timestamp;
        sample.tick = timestamp - start;
        sample.ahead = frame - timestamp;
        page.removeEventListener("input", input);
        view?.removeEventListener("beforeinput", beforeInput, true);
        view?.removeEventListener("input", edited, true);
        afterFrame(() => {
          performance.mark?.("acpmux:key-paint");
          sample.frame = frame - start;
          const painted = performance.now();
          sample.paint = painted - start;
          sample.paint_epoch_ms = performance.timeOrigin + painted;
          // Read after the paint mark, so it is not in the key's time.
          const field = element.closest?.('[contenteditable="true"], textarea, input') ?? element;
          const value = (field as { value?: unknown }).value;
          sample.chars = typeof value === "string" ? value.length : (field.textContent?.length ?? 0);
          this.typing.push(sample);
          this.typingPushed += 1;
          if (this.typing.length > 4096) this.typing.shift();
          // One more frame, then none: did the key's own frame run long.
          requestAnimationFrame((next) => {
            sample.next_frame_ms = next - timestamp;
          });
        });
      });
    };
    this.keyTarget = target;
    target.addEventListener("keydown", this.keyListener as EventListener, true);
  }

  /** Turns measurement off and removes the composer key listener. */
  disable(): void {
    this.enabled = false;
    if (this.keyListener && this.keyTarget)
      this.keyTarget.removeEventListener("keydown", this.keyListener as EventListener, true);
    this.keyListener = undefined;
    this.keyTarget = undefined;
  }

  /** Lifecycle marks for the warm-chat before/after capture. */
  markAgent(stage: AgentMark): void {
    if (stage === "handshakeStart") {
      delete this.agentMarks.handshakeReady;
      delete this.agentMarks.composerReady;
      delete this.agentMarks.promptSent;
      delete this.agentMarks.firstToken;
    }
    if ((stage === "firstToken" || stage === "promptSent") && this.agentMarks[stage] !== undefined) return;
    const at = performance.now();
    this.agentMarks[stage] = at;
    this.markListener?.(stage, at);
  }

  /** The start state a frame shows (`shown`, any stable text); recorded always, a string compare per change. */
  noteStartState(shown: string, now = performance.now()): void {
    const state = this.startState;
    if (!state) {
      this.startState = { shown, first: now, final: now, changes: 0, trail: [shown] };
      return;
    }
    if (state.shown === shown) return;
    state.shown = shown;
    state.final = now;
    state.changes += 1;
    if (state.trail.length < START_TRAIL) state.trail.push(shown);
    else {
      for (let i = 1; i < START_TRAIL; i += 1) state.trail[i - 1] = state.trail[i]!;
      state.trail[START_TRAIL - 1] = shown;
    }
  }

  /** The start the frames show now (`noteStartState`), for a bench to compare runs. */
  startStateShown(): string | undefined {
    return this.startState?.shown;
  }

  /** Starts shown, first to now (last few), so a bench can see a flash between. */
  startStateTrail(): string[] {
    return this.startState ? [...this.startState.trail] : [];
  }

  /** A New Tab page adopted again (Cmd-T on a spare): start state is measured from here. */
  resetStartState(): void {
    this.startState = undefined;
  }

  /** Records `stage` on the wall clock once per page (`LaunchMark`). */
  markLaunch(stage: LaunchMark, now = Date.now()): void {
    if (stage === "handshakeStart") this.handshakeAttempts += 1;
    if (this.launchMarks[stage] !== undefined) return;
    this.launchMarks[stage] = now;
    this.launchListener?.(stage, now);
    // Also a user-timing mark, so traces (DevTools, bench/chat-floor.bench.ts) show it.
    if (typeof performance !== "undefined" && typeof performance.mark === "function")
      performance.mark(`acpmux:${stage}`);
  }

  /** An event of the shown chat arrived; `at` is when acpmux recorded it (ms since 1970). */
  markEvent(at: unknown, now = Date.now()): void {
    if (this.launchMarks.liveEvent !== undefined) return;
    this.markLaunch("firstEvent", now);
    if (typeof at === "number" && Number.isFinite(at) && at > 0 && now - at <= LIVE_EVENT_LAG_MS)
      this.launchMarks.liveEvent = now;
  }

  /** Launch marks (ms since 1970) and the number of handshakes asked. */
  launchTimeline(): Record<string, number> {
    const value: Record<string, number> = { handshake_attempts: this.handshakeAttempts };
    if (typeof performance !== "undefined" && Number.isFinite(performance.timeOrigin))
      value.page_origin_epoch_ms = Math.round(performance.timeOrigin);
    for (const [name, at] of Object.entries(this.launchMarks)) if (at !== undefined) value[`${name}_epoch_ms`] = at;
    // Last layout shift (Layout Instability API, Chromium), count and sum: the relaunch bench checks whether the chat moved after its settled frame.
    if (layoutShifts.count > 0) {
      value.lastShift_epoch_ms = Math.round(performance.timeOrigin + layoutShifts.last);
      value.layout_shift_count = layoutShifts.count;
      value.layout_shift_sum = Math.round(layoutShifts.sum * 10_000) / 10_000;
    }
    return value;
  }

  /**
   * A send started (direct.ts, as its optimistic row draws): the perf watch's per-send span. One boolean check while off; `info` is only called while measuring.
   */
  markSend(info: () => Omit<PerfSendMark, "start" | "fromKey">): void {
    if (!this.enabled || !this.sendListener) return;
    const now = performance.now();
    const key = this.lastEnterAt;
    this.lastEnterAt = undefined;
    const fromKey = key !== undefined && key <= now && now - key <= SEND_KEY_WINDOW_MS;
    this.sendListener({ ...info(), start: fromKey ? key : now, fromKey });
  }

  /** Agent text arrived (every chunk; direct.ts): the per-send span's first token. */
  markToken(): void {
    if (!this.enabled || !this.tokenListener) return;
    this.tokenListener(performance.now());
  }

  /** Another chat was selected (direct.ts `selectOnce`): the chat-switch span. */
  markChatSwitch(sessionId: string, transport: () => PerfTransport): void {
    if (!this.enabled || !this.switchListener) return;
    this.switchListener(sessionId, performance.now(), transport);
  }

  /** Agent marks since the last handshake, on `performance.now()`'s clock. */
  agentMarkTimes(): Partial<Record<AgentMark, number>> {
    return { ...this.agentMarks };
  }

  agentLatency(): Record<string, number> {
    const start = this.agentMarks.handshakeStart;
    const value: Record<string, number> = {};
    // First frame to the frame whose start state stayed (0: first was final).
    if (this.startState) {
      value.start_state_final_ms = round2(this.startState.final - this.startState.first);
      value.start_state_changes = this.startState.changes;
      // Wall-clock time of the final one, so a same-Mac bench can time it from its key press.
      value.start_state_final_epoch_ms = round2(performance.timeOrigin + this.startState.final);
    }
    for (const [name, at] of Object.entries(this.agentMarks)) {
      if (at === undefined) continue;
      value[`${name}_ms`] = round2(start === undefined ? at : at - start);
    }
    if (start !== undefined && this.agentMarks.composerReady !== undefined)
      value.composer_ready_ms = round2(this.agentMarks.composerReady - start);
    if (start !== undefined && this.agentMarks.firstToken !== undefined)
      value.first_token_ms = round2(this.agentMarks.firstToken - start);
    return value;
  }

  /** Adds `ms` to the current frame's named span; also renders per component since `resetRenders` (tests). */
  readonly renders = new Map<string, number>();

  /** Counts one render of `name` while measuring. */
  render(name: string): void {
    if (!this.enabled) return;
    this.renders.set(name, (this.renders.get(name) ?? 0) + 1);
  }

  resetRenders(): void {
    this.renders.clear();
  }

  /** Records the direct client took while measuring: live ones reduced (`apply`), gap-read ones merged (`fetchMissedEvents`), and the newest seq (session-scale-scroll.bench.ts: what a hidden page works on, and that it caught up once shown). */
  readonly records = { applied: 0, read: 0, newest: 0 };

  recordsTaken(kind: "applied" | "read", count: number, seq: number): void {
    if (!this.enabled) return;
    this.records[kind] += count;
    if (seq > this.records.newest) this.records.newest = seq;
  }

  /// Rows unmounted in the running commit: one mounted again in the same commit was remounted in place (key or type changed), redrawing from nothing.
  private unmountedNow = new Set<string>();

  /** A row mounted (`mount:<id>`); one unmounted in this same commit counts `remount:<id>`. */
  rowMounted(id: string): void {
    if (!this.enabled) return;
    this.render(`mount:${id}`);
    if (this.unmountedNow.has(id)) this.render(`remount:${id}`);
  }

  /** A row unmounted; the set clears when the commit's synchronous work ends. */
  rowUnmounted(id: string): void {
    if (!this.enabled) return;
    if (this.unmountedNow.size === 0) queueMicrotask(() => this.unmountedNow.clear());
    this.unmountedNow.add(id);
  }

  span(name: string, ms: number): void {
    if (!this.enabled) return;
    this.spansSinceMark.set(name, (this.spansSinceMark.get(name) ?? 0) + ms);
  }

  /** Runs `body`, adding its time to the named span when measuring. */
  timed<T>(name: string, body: () => T): T {
    if (!this.enabled) return body();
    const start = performance.now();
    try {
      return body();
    } finally {
      this.span(name, performance.now() - start);
    }
  }

  addLayout(ms: number): void {
    this.layoutSinceMark += ms;
  }

  /** A VirtualTranscript commit: render-start to commit took `ms`, `layoutMs` of it geometry. */
  commit(ms: number, layoutMs: number, mounted: MountedSpan[], now: number): void {
    this.reactSinceMark += Math.max(0, ms - layoutMs);
    this.mounted = mounted;
    const waiters = this.commitWaiters;
    this.commitWaiters = [];
    for (const resolve of waiters) resolve(now);
  }

  /** Resolves with the next VirtualTranscript commit time, or undefined after `timeoutMs`. */
  nextCommit(timeoutMs = 10_000): Promise<number | undefined> {
    return new Promise((resolve) => {
      const timer = setTimeout(() => {
        this.commitWaiters = this.commitWaiters.filter((waiter) => waiter !== done);
        resolve(undefined);
      }, timeoutMs);
      const done = (now: number) => {
        clearTimeout(timer);
        resolve(now);
      };
      this.commitWaiters.push(done);
    });
  }

  /** Starts a new frame recording. */
  resetFrames(): void {
    this.ring.clear();
    this.lastMark = undefined;
    this.layoutSinceMark = 0;
    this.reactSinceMark = 0;
    if (this.spansSinceMark.size > 0) this.spansSinceMark = new Map();
    this.spanFrames.length = 0;
    this.spanHead = 0;
    this.spanCount = 0;
  }

  /** One display frame at `now`; `blank` means the viewport shows past the mounted rows. */
  markFrame(now: number, blank: boolean): void {
    if (this.lastMark !== undefined) {
      this.ring.push(now - this.lastMark, this.layoutSinceMark, this.reactSinceMark, blank);
      const cap = Math.max(1, this.ring.capacity);
      const frameSpans = this.spansSinceMark.size > 0 ? this.spansSinceMark : EMPTY_SPAN_MAP;
      this.spanFrames[this.spanHead] = frameSpans;
      this.spanHead = (this.spanHead + 1) % cap;
      if (this.spanCount < cap) this.spanCount += 1;
    }
    this.lastMark = now;
    this.layoutSinceMark = 0;
    this.reactSinceMark = 0;
    if (this.spansSinceMark.size > 0) this.spansSinceMark = new Map();
  }

  /** The per-frame breakdown of the last recording. */
  stats(raw = false): Record<string, unknown> {
    const samples = this.ring.samples();
    const intervals: number[] = [];
    const layouts: number[] = [];
    const reacts: number[] = [];
    const others: number[] = [];
    let blankFrames = 0;
    for (let i = 0; i < samples.length; i += 1) {
      const sample = samples[i]!;
      if (sample.blank) blankFrames += 1;
      intervals.push(sample.interval);
      layouts.push(sample.layout);
      reacts.push(sample.react);
      others.push(sample.other);
    }
    const result: Record<string, unknown> = {
      frames: samples.length,
      blank_frames: blankFrames,
      interval: summaryInPlace(intervals),
      layout: summaryInPlace(layouts),
      react: summaryInPlace(reacts),
      other: summaryInPlace(others),
    };
    const cap = Math.max(1, this.ring.capacity);
    const take = Math.min(samples.length, this.spanCount);
    const start = (this.spanHead - take + cap) % cap;
    const spanFrames: ReadonlyMap<string, number>[] = [];
    const names = new Set<string>();
    for (let i = 0; i < take; i += 1) {
      const frame = this.spanFrames[(start + i) % cap] ?? EMPTY_SPAN_MAP;
      spanFrames.push(frame);
      for (const name of frame.keys()) names.add(name);
    }
    const spansSummary: Record<string, ReturnType<typeof summary>> = {};
    const scratch: number[] = [];
    for (const name of names) {
      scratch.length = 0;
      for (let i = 0; i < take; i += 1) scratch.push(spanFrames[i]!.get(name) ?? 0);
      spansSummary[name] = summaryInPlace(scratch);
    }
    result.spans = spansSummary;
    if (raw) {
      const rawSamples: Record<string, unknown>[] = [];
      for (let index = 0; index < samples.length; index += 1) {
        const sample = samples[index]!;
        const frameSpans: Record<string, number> = {};
        const frameMap = spanFrames[index];
        if (frameMap) {
          for (const [name, ms] of frameMap) frameSpans[name] = round2(ms);
        }
        rawSamples.push({
          spans: frameSpans,
          interval_ms: round2(sample.interval),
          layout_ms: round2(sample.layout),
          react_ms: round2(sample.react),
          other_ms: round2(sample.other),
          blank: sample.blank,
        });
      }
      result.samples = rawSamples;
    }
    return result;
  }
}

export const acpmuxPerf = new AcpmuxPerf();

/// Every layout shift with no recent input, from page start: one buffered observer, so shifts before this module ran count. Engines without the API (WebKit) record none.
const layoutShifts = { count: 0, sum: 0, last: 0 };
if (
  typeof PerformanceObserver !== "undefined" &&
  (PerformanceObserver.supportedEntryTypes ?? []).includes("layout-shift")
) {
  new PerformanceObserver((list) => {
    for (const entry of list.getEntries() as (PerformanceEntry & { value?: number; hadRecentInput?: boolean })[]) {
      if (entry.hadRecentInput) continue;
      layoutShifts.count += 1;
      layoutShifts.sum += entry.value ?? 0;
      layoutShifts.last = Math.max(layoutShifts.last, entry.startTime);
    }
  }).observe({ type: "layout-shift", buffered: true });
}
