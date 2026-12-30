// `cmux app chat perf`: what a chat page draws while its records come in, measured in the
// person's own app (Release and Nightly too), through `window.cmuxAcpmuxBridge.perfCapture`.
// The app's `agent.chat.perf` control method calls it on one chat tab without focusing, showing
// or un-occluding anything (AgentChatPerfControl.swift).
//
// Nothing runs unless a capture does: the event path checks `chatPerfCapture.active` (one
// boolean), and the frame loop, the observers and the visibility listener exist only for the
// capture's window and are removed when it ends, also when it throws.
//
// Per record, arrival-to-paint is the time from when the selected chat's record reached the
// client (before it is applied) to the paint of the frame that drew the transcript's first DOM
// change after it: a frame callback posts a message, which runs as a task once that frame has
// rendered (test/support/paintedFrames.ts says why). A change made in a frame's callbacks is in
// that frame; one made in a task between frames is in the next. It counted the first frame after
// arrival before, drawn or not, so a record the pane drew a frame late read as on time. A record
// that changes no DOM counts as `unpainted`. A page that draws no frames (a hidden or fully covered page) has no such time, so the
// result says it measured nothing instead of returning numbers no person saw.

import { subscribePageVisibilityWake } from "../../ui/pageVisibilityWake";
import { isPageHidden } from "../../ui/visibleInterval";
import { type FrameOwners, startFrameOwners } from "./frameOwners";
import { acpmuxPerf, type AcpmuxPerf, jumpSummary, percentile, round2, summary, typingSummary } from "./perf";
import { browserShiftEnv, type RenderReport, type ShiftReport, ShiftSampler, startRenderCounts } from "./renderCounts";

/** The record kinds the capture reports apart; any other kind is `other`. */
export const CAPTURE_KINDS = ["tool_call", "tool_call_update", "agent_message_chunk", "other"] as const;
export type CaptureKind = (typeof CAPTURE_KINDS)[number];

/** The longest capture the page runs, in seconds (the app's method and the CLI cap it too). */
export const MAX_CAPTURE_SECONDS = 60;

/** `kind` of a record (`EventRecord.kind`, the ACP `sessionUpdate`), as the capture groups it. */
export function captureKind(kind: unknown): CaptureKind {
  return kind === "tool_call" || kind === "tool_call_update" || kind === "agent_message_chunk" ? kind : "other";
}

/** One record of the selected chat: arrival, time spent applying it, and when its first frame painted. */
export type ArrivalSample = { kind: CaptureKind; apply: number; paint: number };

/** Arrival-to-paint and apply time by kind, plus every kind together under `all`. */
export function arrivalSummary(samples: readonly ArrivalSample[]) {
  const allPaint: number[] = [];
  const allApply: number[] = [];
  const buckets: Record<CaptureKind, { paint: number[]; apply: number[] }> = {
    tool_call: { paint: [], apply: [] },
    tool_call_update: { paint: [], apply: [] },
    agent_message_chunk: { paint: [], apply: [] },
    other: { paint: [], apply: [] },
  };
  for (let i = 0; i < samples.length; i += 1) {
    const sample = samples[i]!;
    allPaint.push(sample.paint);
    allApply.push(sample.apply);
    const bucket = buckets[sample.kind];
    if (bucket) {
      bucket.paint.push(sample.paint);
      bucket.apply.push(sample.apply);
    }
  }
  const summarize = (paint: number[], apply: number[]) => ({
    count: paint.length,
    to_paint: summary(paint),
    apply: summary(apply),
  });
  return {
    all: summarize(allPaint, allApply),
    tool_call: summarize(buckets.tool_call.paint, buckets.tool_call.apply),
    tool_call_update: summarize(buckets.tool_call_update.paint, buckets.tool_call_update.apply),
    agent_message_chunk: summarize(buckets.agent_message_chunk.paint, buckets.agent_message_chunk.apply),
    other: summarize(buckets.other.paint, buckets.other.apply),
  };
}

/** Frame intervals from frame-callback timestamps: count, percentiles, and frames past 33 and 50 ms. */
export function frameSummary(timestamps: readonly number[]) {
  const intervals: number[] = [];
  let over33 = 0;
  let over50 = 0;
  for (let index = 1; index < timestamps.length; index += 1) {
    const interval = timestamps[index]! - timestamps[index - 1]!;
    intervals.push(interval);
    if (interval > 33) {
      over33 += 1;
      if (interval > 50) over50 += 1;
    }
  }
  intervals.sort((a, b) => a - b);
  return {
    count: timestamps.length,
    interval_p50_ms: round2(percentile(intervals, 0.5)),
    interval_p95_ms: round2(percentile(intervals, 0.95)),
    interval_p99_ms: round2(percentile(intervals, 0.99)),
    interval_max_ms: round2(intervals.at(-1) ?? 0),
    over_33_ms: over33,
    over_50_ms: over50,
  };
}

/** The parts of a `long-animation-frame` script entry the capture reads (never page text). */
export type LoafScript = { invoker?: string; sourceURL?: string; sourceFunctionName?: string; duration?: number };
/** A `long-animation-frame` or `longtask` entry, as far as the capture reads it. */
export type LongEntry = { duration: number; blockingDuration?: number; scripts?: readonly LoafScript[] };

/** A script URL without its query or fragment, so no parameter a page carries is reported. */
export function scriptSource(url: string | undefined): string {
  if (!url) return "";
  const cut = url.search(/[?#]/);
  return cut < 0 ? url : url.slice(0, cut);
}

/** The part of a long task past the 50 ms budget. A long animation frame reports its own
 * `blockingDuration`; a `longtask` entry has none, so it is what its duration exceeds the budget by. */
const LONG_TASK_BUDGET_MS = 50;
function blockingMs(entry: LongEntry) {
  return entry.blockingDuration ?? Math.max(0, entry.duration - LONG_TASK_BUDGET_MS);
}

/** Long frames or tasks: how many, the longest, and the scripts that blocked longest in them. */
export function longTaskSummary(
  entries: readonly LongEntry[],
  source: "long-animation-frame" | "longtask" | null,
  top = 5,
) {
  let scriptMs = 0;
  let longest = 0;
  let totalMs = 0;
  let totalBlocking = 0;
  const scripts = new Map<
    string,
    { invoker: string; source_url: string; function: string; count: number; total: number; max: number }
  >();
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.duration > longest) longest = entry.duration;
    totalMs += entry.duration;
    totalBlocking += blockingMs(entry);
    const entryScripts = entry.scripts;
    if (!entryScripts) continue;
    for (let s = 0; s < entryScripts.length; s += 1) {
      const script = entryScripts[s]!;
      const invoker = String(script.invoker ?? "");
      const sourceUrl = scriptSource(script.sourceURL);
      const name = String(script.sourceFunctionName ?? "");
      const key = `${invoker}\u0000${sourceUrl}\u0000${name}`;
      const duration = Number(script.duration) || 0;
      scriptMs += duration;
      let seen = scripts.get(key);
      if (!seen) {
        seen = { invoker, source_url: sourceUrl, function: name, count: 0, total: 0, max: 0 };
        scripts.set(key, seen);
      }
      seen.count += 1;
      seen.total += duration;
      if (duration > seen.max) seen.max = duration;
    }
  }
  return {
    source,
    count: entries.length,
    longest_ms: round2(longest),
    total_ms: round2(totalMs),
    blocking_ms: round2(totalBlocking),
    // Every script's time inside the long animation frames (not only the top list). Short frames carry no
    // attribution, so it is a lower bound on the page's script time; null without long-animation-frame.
    script_ms: source === "long-animation-frame" ? round2(scriptMs) : null,
    top_scripts: [...scripts.values()]
      .sort((a, b) => b.total - a.total)
      .slice(0, top)
      .map(({ total, max, ...script }) => ({ ...script, total_ms: round2(total), max_ms: round2(max) })),
  };
}

/** The Event Timing threshold the capture asks for: the smallest the API allows (16 ms), so a key that
 * painted within a frame is not reported and the p95 reads high for a page that mostly keeps up. */
export const KEYDOWN_THRESHOLD_MS = 16;

/** Keydown-to-next-frame from Event Timing entries: a keydown's `duration` runs from the key event to the
 * next paint after its handlers (rounded to 8 ms by the browser). Passive: null when nobody typed. */
export function keydownSummary(entries: readonly { name?: string; duration: number }[]) {
  const durations: number[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.name === "keydown") durations.push(entry.duration);
  }
  durations.sort((a, b) => a - b);
  return {
    count: durations.length,
    threshold_ms: KEYDOWN_THRESHOLD_MS,
    p95_ms: durations.length ? round2(percentile(durations, 0.95)) : null,
    max_ms: durations.length ? round2(durations[durations.length - 1]) : null,
  };
}

/** A keydown's Event Timing entry as far as the phases read it (PerformanceEventTiming). */
export type KeyEntry = {
  name?: string;
  startTime?: number;
  duration: number;
  processingStart?: number;
  processingEnd?: number;
};
/** A long animation frame entry with the timing the key phases read (PerformanceLongAnimationFrameTiming). */
export type FrameEntry = LongEntry & {
  startTime?: number;
  renderStart?: number;
  styleAndLayoutStart?: number;
  scripts?: readonly (LoafScript & { startTime?: number; forcedStyleAndLayoutDuration?: number })[];
};

/** A key at or over this keydown-to-paint is a stalled key: its phases and its frames are listed one by one
 * (ask-1105ee4cc6: a few keys per 100 took 80 to 115 ms in the composer while a reply streamed). */
export const STALLED_KEY_MS = 60;
/** At most this many stalled keys are listed (the worst first). */
const STALLED_KEYS_LISTED = 20;

/** Where a key's time went, from its Event Timing entry:
 *  queued   the key event to its first handler: the renderer's main thread busy with another task (and the
 *           browser-to-renderer hop; on CEF the event's time is taken when the host hands it to Chromium)
 *  handler  the key's own handlers (keydown, beforeinput, input and their microtasks)
 *  present  the handlers' end to the paint that showed it: that frame's script, style, layout and paint, then
 *           compositor, raster, GPU and the swap. Split further by the long animation frame it painted in (if any):
 *           frame_script (callbacks and tasks in that frame before rendering), render (rAF to paint), and
 *           after_frame (past the main thread's frame: compositor, raster, GPU, swap, the host's present). */
export const KEY_PHASES = ["queued", "handler", "frame_script", "render", "after_frame"] as const;
export type KeyPhase = (typeof KEY_PHASES)[number];

const overlaps = (aStart: number, aEnd: number, bStart: number, bEnd: number) => aStart < bEnd && bStart < aEnd;

/** The scripts that ran longest in a long frame: invoker, function, source, ms, and forced style and layout ms. */
function frameScripts(frame: FrameEntry, top = 3) {
  return [...(frame.scripts ?? [])]
    .sort((a, b) => (Number(b.duration) || 0) - (Number(a.duration) || 0))
    .slice(0, top)
    .map((script) => ({
      invoker: String(script.invoker ?? ""),
      function: String(script.sourceFunctionName ?? ""),
      source_url: scriptSource(script.sourceURL),
      ms: round2(Number(script.duration) || 0),
      forced_layout_ms: round2(Number(script.forcedStyleAndLayoutDuration) || 0),
    }));
}

/**
 * Each keydown's time by phase (KEY_PHASES), and for every key at or over STALLED_KEY_MS: which long animation
 * frame it queued behind (its scripts: the task that held the key), the frame it painted in (that frame's script
 * and render split), and the phase that took the most of it. `explains` counts the stalled keys by that phase.
 * Entries without Event Timing's processing times (an engine without them) give counts only.
 */
export function keyPhases(entries: readonly KeyEntry[], frames: readonly FrameEntry[], origin = 0) {
  const keys = entries.filter(
    (entry) =>
      entry.name === "keydown" &&
      typeof entry.startTime === "number" &&
      typeof entry.processingStart === "number" &&
      typeof entry.processingEnd === "number",
  );
  const timed = frames.filter((frame) => typeof frame.startTime === "number");
  const per: Record<KeyPhase, number[]> = {
    queued: [],
    handler: [],
    frame_script: [],
    render: [],
    after_frame: [],
  };
  const stalled: Record<string, unknown>[] = [];
  const explains: Record<KeyPhase, number> = { queued: 0, handler: 0, frame_script: 0, render: 0, after_frame: 0 };
  for (const key of keys) {
    const start = key.startTime!;
    const handlerStart = key.processingStart!;
    const handlerEnd = key.processingEnd!;
    const end = start + key.duration;
    const queued = Math.max(0, handlerStart - start);
    const handler = Math.max(0, handlerEnd - handlerStart);
    const present = Math.max(0, end - handlerEnd);
    // The long frame the key painted in: the first that ends after its handlers and starts before its paint.
    const painted = timed.find(
      (frame) =>
        frame.startTime! + frame.duration > handlerEnd &&
        frame.startTime! < end &&
        (frame.renderStart ?? 0) >= handlerEnd,
    );
    let frameScript = 0;
    let render = 0;
    let afterFrame = present;
    if (painted) {
      const frameEnd = painted.startTime! + painted.duration;
      const renderStart = painted.renderStart || frameEnd;
      frameScript = Math.max(0, renderStart - Math.max(handlerEnd, painted.startTime!));
      render = Math.max(0, frameEnd - renderStart);
      afterFrame = Math.max(0, end - frameEnd);
    }
    const phases: Record<KeyPhase, number> = {
      queued,
      handler,
      frame_script: frameScript,
      render,
      after_frame: afterFrame,
    };
    for (const phase of KEY_PHASES) per[phase].push(phases[phase]);
    if (key.duration < STALLED_KEY_MS) continue;
    const worst = KEY_PHASES.reduce((most, phase) => (phases[phase] > phases[most] ? phase : most), KEY_PHASES[0]);
    explains[worst] += 1;
    // The long frame (task) the key waited behind: one running when the key came in.
    const behind = timed.find((frame) =>
      overlaps(frame.startTime!, frame.startTime! + frame.duration, start, handlerStart),
    );
    stalled.push({
      at_ms: round2(start - origin),
      ms: round2(key.duration),
      worst,
      ...Object.fromEntries(KEY_PHASES.map((phase) => [`${phase}_ms`, round2(phases[phase])])),
      behind: behind
        ? {
            frame_ms: round2(behind.duration),
            blocking_ms: round2(behind.blockingDuration ?? 0),
            scripts: frameScripts(behind),
          }
        : null,
      painted_in: painted
        ? {
            frame_ms: round2(painted.duration),
            render_ms: round2(painted.startTime! + painted.duration - (painted.renderStart || 0)),
            style_layout_ms: painted.styleAndLayoutStart
              ? round2(painted.startTime! + painted.duration - painted.styleAndLayoutStart)
              : null,
            scripts: frameScripts(painted),
          }
        : null,
    });
  }
  const quantiles = (values: number[]) => {
    const sorted = [...values].sort((a, b) => a - b);
    return sorted.length
      ? { p50_ms: round2(percentile(sorted, 0.5)), p95_ms: round2(percentile(sorted, 0.95)) }
      : { p50_ms: null, p95_ms: null };
  };
  return {
    count: keys.length,
    stalled_ms: STALLED_KEY_MS,
    phases: Object.fromEntries(KEY_PHASES.map((phase) => [phase, quantiles(per[phase])])) as Record<
      KeyPhase,
      ReturnType<typeof quantiles>
    >,
    stalled_count: stalled.length,
    explains,
    stalled: stalled.sort((a, b) => (b.ms as number) - (a.ms as number)).slice(0, STALLED_KEYS_LISTED),
  };
}

/** Every script's duration in the entries. */
function scriptTotal(entries: readonly LongEntry[]) {
  let total = 0;
  for (const entry of entries) for (const script of entry.scripts ?? []) total += Number(script.duration) || 0;
  return total;
}

/** Layout shifts not caused by input: their summed score and how many. */
export function layoutShiftSummary(entries: readonly { value: number; hadRecentInput?: boolean }[]) {
  let count = 0;
  let total = 0;
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (entry.hadRecentInput) continue;
    count += 1;
    total += entry.value;
  }
  return {
    count,
    sum: Math.round(total * 10_000) / 10_000,
  };
}

/** The page's visibility over the capture, from its samples (`at` in ms, in order). */
export function visibilitySummary(samples: readonly { at: number; state: string }[], end: number) {
  let hidden = 0;
  let changes = 0;
  for (let index = 0; index < samples.length; index += 1) {
    const until = index + 1 < samples.length ? samples[index + 1].at : end;
    if (samples[index].state !== "visible") hidden += Math.max(0, until - samples[index].at);
    // The capture samples at its start and end too: only a sample that differs from the one before is a change.
    if (index > 0 && samples[index].state !== samples[index - 1].state) changes += 1;
  }
  return {
    start: samples[0]?.state ?? "unknown",
    end: samples.at(-1)?.state ?? "unknown",
    changes,
    hidden_ms: round2(hidden),
  };
}

/**
 * Whether the numbers show what a person saw: `page_hidden` when the page was hidden for more than
 * half the window, `no_frames` when it drew under one frame a second (a covered window, or a page
 * the app stopped drawing); null when they do.
 */
export function unmeasuredReason(
  seconds: number,
  frames: number,
  visibility: { hidden_ms: number },
): "page_hidden" | "no_frames" | null {
  if (visibility.hidden_ms > (seconds * 1000) / 2) return "page_hidden";
  if (frames < Math.max(2, seconds)) return "no_frames";
  return null;
}

/** What a capture needs from the page; tests pass fakes. */
export type CaptureEnv = {
  now(): number;
  requestFrame(callback: (time: number) => void): number;
  cancelFrame(handle: number): void;
  setTimer(callback: () => void, ms: number): unknown;
  clearTimer(handle: unknown): void;
  /** A port pair: a message posted on `post` runs `onMessage` as a task. */
  channel(onMessage: () => void): { post(): void; close(): void };
  visibility(): string;
  onVisibilityChange(listener: () => void): () => void;
  /** Starts an observer of `type`, or returns undefined when the page has none. */
  observe(
    type: string,
    onEntries: (entries: unknown[]) => void,
    options?: { durationThreshold?: number },
  ): { disconnect(): void } | undefined;
  supportedEntryTypes(): readonly string[];
  /** Starts the window's frame-owner tally (frameOwners.ts); a test that does not ask has none. */
  startOwners?(): FrameOwners;
  /** Calls `onDraw` after each change to the transcript's DOM (a MutationObserver); without it a record
   *  counts as drawn by the first frame after it arrived. */
  watchDraws?(onDraw: () => void): { disconnect(): void } | undefined;
  /** The composer's key-to-paint recorder (perf.ts): on for the window, off again after unless it was on. */
  perf?: AcpmuxPerf;
  /** Counts React's commits and rerenders by component for the window (renderCounts.ts). */
  startRenders?(): { stop(): RenderReport };
  /** Samples layout shifts per frame where the page has no `layout-shift` entries (WebKit; renderCounts.ts). */
  startShifts?(): { frame(): void; stop(): ShiftReport };
};

/** The page's own environment. Its frame and timer functions are the page's as they were before
 * the window, so the capture's own loop is never counted among the page's frame owners. */
export function browserEnv(): CaptureEnv {
  const requestFrame = window.requestAnimationFrame.bind(window);
  const setTimer = window.setTimeout.bind(window);
  return {
    now: () => performance.now(),
    requestFrame: (callback) => requestFrame(callback),
    cancelFrame: (handle) => cancelAnimationFrame(handle),
    setTimer: (callback, ms) => setTimer(callback, ms),
    clearTimer: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
    channel(onMessage) {
      const channel = new MessageChannel();
      channel.port1.onmessage = onMessage;
      return {
        post: () => channel.port2.postMessage(0),
        close() {
          channel.port1.onmessage = null;
          channel.port1.close();
          channel.port2.close();
        },
      };
    },
    visibility: () => (isPageHidden(document) ? "hidden" : document.visibilityState),
    onVisibilityChange: (listener) => subscribePageVisibilityWake(listener),
    observe(type, onEntries, options) {
      if (typeof PerformanceObserver === "undefined") return undefined;
      try {
        const observer = new PerformanceObserver((list) => onEntries(list.getEntries()));
        observer.observe({ type, buffered: false, ...options } as PerformanceObserverInit);
        return observer;
      } catch {
        return undefined;
      }
    },
    supportedEntryTypes: () =>
      typeof PerformanceObserver === "undefined" ? [] : (PerformanceObserver.supportedEntryTypes ?? []),
    startOwners: () => startFrameOwners(),
    perf: acpmuxPerf,
    startRenders: () => startRenderCounts(),
    startShifts: () => new ShiftSampler(browserShiftEnv()),
    watchDraws(onDraw) {
      if (typeof MutationObserver === "undefined") return undefined;
      const root = document.querySelector(".acpmux-scroll") ?? document.body;
      const observer = new MutationObserver(onDraw);
      observer.observe(root, { childList: true, subtree: true, characterData: true });
      return observer;
    },
  };
}

/** The window's keys as `typingSummary` says them, without the per-key list (`--json` stays short). */
function typingReport(samples: Parameters<typeof typingSummary>[0]) {
  const { samples: _samples, ...report } = typingSummary(samples);
  return report;
}

type PendingArrival = { kind: CaptureKind; at: number; apply: number };

/**
 * The page's one capture recorder. The chat client calls `arrived` for each record of the selected
 * chat while `active`; `capture` runs one window and returns its report.
 */
export class ChatPerfCapture {
  /** Read on the event path: false whenever no capture runs. */
  active = false;
  private pending: PendingArrival[] = [];

  /** A record of the selected chat arrived at `at` (before it was applied) and was applied by now. */
  arrived(kind: unknown, at: number, now = performance.now()): void {
    if (!this.active) return;
    this.pending.push({ kind: captureKind(kind), at, apply: now - at });
  }

  /** `shown`: the shown chat's size when the window ends (the pane's rows and its log's event seq). */
  async capture(
    options: { seconds?: unknown } = {},
    env: CaptureEnv = browserEnv(),
    shown?: () => { rows: number | null; events: number | null },
  ): Promise<Record<string, unknown>> {
    if (this.active) return { error: "capture_running" };
    const requested = Number(options.seconds);
    const seconds = Number.isFinite(requested) ? Math.min(MAX_CAPTURE_SECONDS, Math.max(1, requested)) : 5;
    this.active = true;
    this.pending = [];
    const frames: number[] = [];
    const arrivals: ArrivalSample[] = [];
    // Records each frame took in, oldest first; the frame's posted message reads them after it paints.
    const painting: (PendingArrival[] | undefined)[] = [];
    let paintingHead = 0;
    const longEntries: FrameEntry[] = [];
    const shifts: { value: number; hadRecentInput?: boolean }[] = [];
    const keys: KeyEntry[] = [];
    const visibility: { at: number; state: string }[] = [];
    const cleanups: (() => void)[] = [];
    const start = env.now();
    visibility.push({ at: start, state: env.visibility() });
    // Keys typed into the composer in the window: keydown to after the frame that drew it (perf.ts).
    const perf = env.perf;
    const typedBefore = perf?.typingPushed ?? 0;
    // Go-to-latest keys (End, Cmd-Down) outside a field in the window: keydown to the frame the latest row shows (perf.ts timeJump).
    const jumpsBefore = perf?.jumpsPushed ?? 0;
    if (perf && !perf.enabled) {
      perf.enable();
      cleanups.push(() => perf.disable());
    }
    try {
      // A frame's batch is open from its frame callback until its paint: a transcript change made in that frame's
      // callbacks (the pane commits a frame's records there, drawInFrame.ts) is in that frame's paint; one made in a
      // task between frames is in the next frame's. With no draw watch, a record counts as drawn on arrival.
      let open: PendingArrival[] | undefined;
      let drawn: PendingArrival[] = [];
      const draws = env.watchDraws?.(() => {
        if (!this.pending.length) return;
        if (open) open.push(...this.pending);
        else drawn.push(...this.pending);
        this.pending = [];
      });
      if (draws) cleanups.push(() => draws.disconnect());
      const channel = env.channel(() => {
        const painted = env.now();
        open = undefined;
        if (paintingHead < painting.length) {
          const batch = painting[paintingHead];
          painting[paintingHead] = undefined;
          paintingHead += 1;
          if (paintingHead === painting.length) {
            painting.length = 0;
            paintingHead = 0;
          } else if (paintingHead >= 64 && paintingHead * 2 >= painting.length) {
            painting.copyWithin(0, paintingHead);
            painting.length -= paintingHead;
            paintingHead = 0;
          }
          if (batch) {
            for (let i = 0; i < batch.length; i += 1) {
              const arrival = batch[i]!;
              arrivals.push({ kind: arrival.kind, apply: arrival.apply, paint: painted - arrival.at });
            }
          }
        }
      });
      cleanups.push(() => channel.close());
      let frame = 0;
      // When the window's first frame callback ran, on the page clock (its rAF timestamp can predate the window).
      let firstFrameAt: number | undefined;
      const owners = env.startOwners?.();
      if (owners) cleanups.push(() => owners.restore());
      const renders = env.startRenders?.();
      let renderReport: RenderReport | null = null;
      const takeRenders = () => (renderReport ??= renders ? renders.stop() : null);
      cleanups.push(takeRenders);
      // Chromium reports layout shifts itself; elsewhere (WebKit) the sampler reads them per frame.
      const sampler = env.supportedEntryTypes().includes("layout-shift") ? undefined : env.startShifts?.();
      let shiftReport: ShiftReport | null = null;
      const takeShifts = () => (shiftReport ??= sampler ? sampler.stop() : null);
      cleanups.push(takeShifts);
      const onFrame = (time: number) => {
        frames.push(time);
        firstFrameAt ??= env.now();
        owners?.frame();
        sampler?.frame();
        if (!draws) {
          drawn = this.pending;
          this.pending = [];
        }
        if (draws || drawn.length) {
          open = drawn;
          drawn = [];
          painting.push(open);
          channel.post();
        }
        frame = env.requestFrame(onFrame);
      };
      frame = env.requestFrame(onFrame);
      cleanups.push(() => env.cancelFrame(frame));
      cleanups.push(env.onVisibilityChange(() => visibility.push({ at: env.now(), state: env.visibility() })));
      const types = env.supportedEntryTypes();
      const longType = types.includes("long-animation-frame")
        ? "long-animation-frame"
        : types.includes("longtask")
          ? "longtask"
          : null;
      if (longType) {
        const observer = env.observe(longType, (entries) => longEntries.push(...(entries as LongEntry[])));
        if (observer) cleanups.push(() => observer.disconnect());
      }
      const shiftObserver = types.includes("layout-shift")
        ? env.observe("layout-shift", (entries) =>
            shifts.push(...(entries as { value: number; hadRecentInput?: boolean }[])),
          )
        : undefined;
      if (shiftObserver) cleanups.push(() => shiftObserver.disconnect());
      const eventObserver = types.includes("event")
        ? env.observe("event", (entries) => keys.push(...(entries as KeyEntry[])), {
            durationThreshold: KEYDOWN_THRESHOLD_MS,
          })
        : undefined;
      if (eventObserver) cleanups.push(() => eventObserver.disconnect());
      await new Promise<void>((resolve) => {
        const timer = env.setTimer(resolve, seconds * 1000);
        cleanups.push(() => env.clearTimer(timer));
      });
      const end = env.now();
      visibility.push({ at: end, state: env.visibility() });
      const visible = visibilitySummary(visibility, end);
      const frameReport = frameSummary(frames);
      const reason = unmeasuredReason(seconds, frames.length, visible);
      // Records still waiting for a frame never painted inside the window.
      let unpainted = this.pending.length + drawn.length;
      for (let i = paintingHead; i < painting.length; i += 1) {
        const batch = painting[i];
        if (batch) unpainted += batch.length;
      }
      // `frames` counts this capture's own loop, so it is the display's rate whatever the page does;
      // `owners` says which page code asked for frames, timers and animations meanwhile.
      const ownerReport = owners ? await owners.report((end - start) / 1000) : null;
      return {
        seconds,
        duration_ms: round2(end - start),
        measured: reason === null,
        unmeasured_reason: reason,
        visibility: visible,
        // `first_ms`: from the window's start to its first frame, null when it drew none.
        frames: { ...frameReport, first_ms: firstFrameAt === undefined ? null : round2(firstFrameAt - start) },
        long_tasks: longTaskSummary(longEntries, longType as "long-animation-frame" | "longtask" | null),
        // `source`: `observer` (Chromium's layout-shift entries, `sum` their score) or `sampled` (renderCounts.ts:
        // rows and still surfaces that moved, no score); null where the page has neither.
        layout_shift: shiftObserver
          ? { source: "observer", ...layoutShiftSummary(shifts) }
          : (takeShifts() ?? { source: null, count: null, sum: null }),
        // Commits and component renders in the window, the most re-rendered components first (renderCounts.ts).
        renders: takeRenders(),
        // Script time inside long animation frames, per second of the window; null without that entry type.
        script_ms_per_s: longType === "long-animation-frame" ? round2(scriptTotal(longEntries) / seconds) : null,
        keydown: eventObserver ? keydownSummary(keys) : null,
        // Each key's phases (keyPhases), its stalled keys one by one with the long frames they waited behind and painted in.
        key_phases: eventObserver
          ? keyPhases(keys, longType === "long-animation-frame" ? longEntries : [], start)
          : null,
        transcript: shown?.() ?? { rows: null, events: null },
        records: { ...arrivalSummary(arrivals), unpainted },
        typing: perf ? typingReport(perf.typingAfter(typedBefore)) : null,
        jump: perf ? jumpSummary(perf.jumpsAfter(jumpsBefore)) : null,
        owners: ownerReport,
      };
    } finally {
      this.active = false;
      this.pending = [];
      for (const cleanup of cleanups.reverse()) cleanup();
    }
  }
}

export const chatPerfCapture = new ChatPerfCapture();
