// The chat page's half of the live perf commentator (acpmux perf_watch.rs; Leo, 2026-11-18: "just
// some sort of watcher that doesn't really affect anything, but it's just like, okay, it's timing
// this, it's timing that"). The daemon judges numbers against budgets and writes the notes; the
// page reports only what it alone sees, once a second, as `_acpmux/perf {op:"report"}`:
//
// - renders per component since the last report (perf.ts `renders`, perfRender.ts),
// - long frames (>= 50 ms) from `long-animation-frame` or `longtask`, else flickerLog.ts's frame
//   watch (frames past 100 ms),
// - layout shifts (`layout-shift`), flagged as after first paint or not,
// - bytes per method on the page's socket (wire.ts), excluding the watch's own requests,
// - spans: new chat (handshake to first token), page load (navigation to first paint), workspace
//   switch (page shown to settled transcript), each send (Enter to the frame painting the sent row
//   and the reserved agent turn, to first token, plus shifts over it) and chat switch (pick to
//   the frame painting the new chat's rows). Leo, 2026-11-25: "when you press enter, the stuff
//   should just start playing. we dont need to wait/get blocked by anything on rendering."
//
// Off by default and free when off: no observer, timer or listener exists until the daemon says
// the watch is on (one `status` read on first connect, the Inspector's Perf tab, or a report's
// answer); all go when it says off.

import {
  acpmuxPerf,
  keyDroppedFrames,
  percentile,
  typingFrameInterval,
  type AcpmuxPerf,
  type AgentMark,
  type TypingSample,
  type PerfSendMark,
  type PerfTransport,
} from "./perf";
import { acpWire, type AcpWireLog, type WireEntry } from "./wire";
import { cssEscape } from "../../cssEscape";

export type PerfSend = (params: Record<string, unknown>) => Promise<unknown>;

export type PerfPart = { name: string; startMs: number; ms: number };
/** A span as `report` takes it (perf_watch.rs `report`). */
export type PerfSpan = {
  name: string;
  budget?: string;
  ms: number;
  parts: PerfPart[];
  detail?: Record<string, unknown>;
};
export type LayoutShiftReport = { score: number; afterPaint: boolean; what: string };
export type PerfReport = {
  op: "report";
  page: string;
  windowMs: number;
  spans: PerfSpan[];
  renders: Record<string, number>;
  frames: number[];
  layoutShifts: LayoutShiftReport[];
  bytes: { label: string; bytes: number }[];
};

/** How often a report goes while the watch is on. */
export const REPORT_EVERY_MS = 1_000;
/** While on, an empty report goes at least this often, so a quiet page still hears `off` from another client. */
export const HEARTBEAT_EVERY_MS = 5_000;
/** While off, a page shown again checks at most this often whether the watch was turned on elsewhere (one status read, no timer). */
export const RECHECK_EVERY_MS = 10_000;
/** A frame at least this long is reported (the daemon's `frame` budget is 50 ms). */
export const LONG_FRAME_REPORT_MS = 50;
/** Cap per list between reports; oldest go first. */
const HELD_CAP = 256;
/** A send's rows unpainted this long after its start are reported unpainted. */
export const SEND_PAINT_MAX_MS = 5_000;
/** A send with no first token this long after its start goes out without one. */
export const SEND_TOKEN_MAX_MS = 120_000;
/** Shifts count until this long after the first token, and at least SEND_SHIFT_MIN_MS from the start. */
export const SEND_SHIFT_AFTER_TOKEN_MS = 1_000; // motion-allow: a measurement window, not an animation
export const SEND_SHIFT_MIN_MS = 5_000; // motion-allow: a measurement window, not an animation
/** Sends timed at once, at most (the oldest goes out as it is). */
const SENDS_CAP = 8;
/** A chat switch unpainted this long after the pick is reported unpainted. */
export const CHAT_SWITCH_MAX_MS = 5_000;
/** Consecutive failed reports before the reporter stops (daemon lost for good). */
const FAILURES_TO_STOP = 30;
/** Frames a workspace switch waits for a settled transcript before it is reported unsettled. */
const SWITCH_MAX_FRAMES = 300;
/** Quiet frames in a row that make a transcript settled. */
const SETTLED_FRAMES = 2;
/** The page-load span goes once all marks are in, or this long after first paint. */
const PAGE_LOAD_WAIT_MS = 2_000;
/** A page load older than this when the watch turns on is not reported. */
const PAGE_LOAD_MAX_AGE_MS = 60_000;
const OWN_METHOD = "_acpmux/perf";

const round = (ms: number) => Math.round(ms * 10) / 10;

/// Consecutive marks as parts: each runs from the previous mark to its own, named by it.
function partsOf(marks: readonly (readonly [name: string, at: number])[], start: number): PerfPart[] {
  const parts: PerfPart[] = [];
  let previous = start;
  for (const [name, at] of marks) {
    parts.push({ name, startMs: round(previous - start), ms: round(Math.max(0, at - previous)) });
    previous = Math.max(previous, at);
  }
  return parts;
}

/**
 * The new-chat span from agent marks (perf.ts, `performance.now()`): handshake, composer ready,
 * first prompt sent, first token. Only a first token after the first prompt counts (a chat opened
 * with a reply in history marks it while drawing). The person's time between composer ready and
 * send is not the app's: left out of the total, reported as `waitedMs`.
 */
export function newChatSpan(marks: Partial<Record<AgentMark, number>>): PerfSpan | undefined {
  const { handshakeStart, handshakeReady, composerReady, promptSent, firstToken } = marks;
  if (handshakeStart === undefined || promptSent === undefined || firstToken === undefined) return undefined;
  if (firstToken < promptSent) return undefined;
  const before: [string, number][] = [];
  if (handshakeReady !== undefined && handshakeReady <= promptSent) before.push(["handshake", handshakeReady]);
  if (composerReady !== undefined && composerReady <= promptSent) before.push(["composer ready", composerReady]);
  before.sort((left, right) => left[1] - right[1]);
  const ready = before.at(-1)?.[1] ?? handshakeStart;
  // A prompt sent before the page was ready (queued) waited on the app, not the person.
  const waited = before.length ? Math.max(0, promptSent - ready) : 0;
  const parts = partsOf(before, handshakeStart);
  const readyMs = Math.max(0, ready - handshakeStart);
  const sendToToken = Math.max(0, firstToken - promptSent);
  if (!before.length) {
    // No ready marks: span runs from handshake to first token.
    // l10n-allow: perf-report span names, a developer metric
    parts.push({ name: "prompt sent", startMs: 0, ms: round(Math.max(0, promptSent - handshakeStart)) });
    // l10n-allow: perf-report span names, a developer metric
    parts.push({ name: "first token", startMs: round(promptSent - handshakeStart), ms: round(sendToToken) });
    // l10n-allow: perf-report span names, a developer metric
    return { name: "new chat", budget: "chat.first_token", ms: round(firstToken - handshakeStart), parts };
  }
  // l10n-allow: perf-report span names, a developer metric
  parts.push({ name: "first token", startMs: round(readyMs), ms: round(sendToToken) });
  return {
    // l10n-allow: perf-report span names, a developer metric
    name: "new chat",
    budget: "chat.first_token",
    ms: round(readyMs + sendToToken),
    parts,
    detail: { waitedMs: round(waited) },
  };
}

/// Page-load marks in order, with the span's names.
const PAGE_LOAD_MARKS: readonly (readonly [key: string, name: string])[] = [
  ["connectStart", "connect start"],
  ["connected", "connected"],
  ["firstEvent", "first event"],
  ["transcriptMount", "transcript mount"],
  ["painted", "first paint"],
];

/**
 * The page-load span from the launch timeline (perf.ts `launchTimeline`, wall clock): navigation
 * (`page_origin_epoch_ms`) to first paint, each launch mark a part. Undefined until painted.
 * Marks after the paint still count as parts; the total is the paint.
 */
export function pageLoadSpan(timeline: Record<string, number>): PerfSpan | undefined {
  const origin = timeline.page_origin_epoch_ms;
  const painted = timeline.painted_epoch_ms;
  if (origin === undefined || painted === undefined) return undefined;
  const marks: [string, number][] = [];
  for (let i = 0; i < PAGE_LOAD_MARKS.length; i += 1) {
    const [key, name] = PAGE_LOAD_MARKS[i]!;
    const at = timeline[`${key}_epoch_ms`];
    if (at !== undefined) marks.push([name, at]);
  }
  marks.sort((left, right) => left[1] - right[1]);
  return {
    // l10n-allow: perf-report span names, a developer metric
    name: "page load",
    budget: "page.load",
    ms: round(Math.max(0, painted - origin)),
    parts: partsOf(marks, origin),
  };
}

/** Whether all page-load marks are in. */
export function pageLoadComplete(timeline: Record<string, number>): boolean {
  return PAGE_LOAD_MARKS.every(([key]) => timeline[`${key}_epoch_ms`] !== undefined);
}

/** Workspace-switch span: shown at `visible`, first frame, transcript settled. */
export function workspaceSwitchSpan(
  visible: number,
  firstFrame: number,
  settled: number,
  isSettled: boolean,
): PerfSpan {
  const span: PerfSpan = {
    // l10n-allow: perf-report span names, a developer metric
    name: "workspace switch",
    budget: "workspace.switch",
    ms: round(Math.max(0, settled - visible)),
    parts: partsOf(
      [
        ["first frame", firstFrame],
        ["settled", settled],
      ],
      visible,
    ),
  };
  if (!isSettled) span.detail = { settled: false };
  return span;
}

/** Max keys a key-to-paint span carries times for (a second of fast typing is ~10). */
const KEY_PAINT_KEYS = 64;
/** A key whose frame-after mark has not come this long after its paint is reported without it (a hidden page). */
const KEY_NEXT_FRAME_WAIT_MS = 1_000;

/**
 * Typing since the last report as one span (Leo: "we need typing in the gui to be fast too and
 * smootha nd stuff"): each key from keydown to after its frame (perf.ts composer key listener:
 * one rAF, then a post-paint task). Total is the slowest key, judged against `composer.key_paint`;
 * parts are its stages. `detail` has every key's paint time (for p50/p95/p99 across reports),
 * dropped frames (`keyDroppedFrames`) and prompt length. Undefined with no keys.
 */
export function keyPaintSpan(
  samples: readonly TypingSample[],
  nominal = typingFrameInterval(samples),
): PerfSpan | undefined {
  if (!samples.length) return undefined;
  let slowest = samples[0]!;
  let droppedFrames = 0;
  let chars = 0;
  const sorted: number[] = [];
  for (let i = 0; i < samples.length; i += 1) {
    const sample = samples[i]!;
    if (sample.paint > slowest.paint) slowest = sample;
    sorted.push(sample.paint);
    droppedFrames += keyDroppedFrames(sample, nominal);
    const sampleChars = sample.chars ?? 0;
    if (sampleChars > chars) chars = sampleChars;
  }
  sorted.sort((a, b) => a - b);
  const stages: [string, number][] = [];
  if (slowest.listener !== undefined) stages.push(["listener", slowest.listener]);
  if (slowest.work !== undefined) stages.push(["edit", slowest.work]);
  stages.push(["frame", slowest.frame], ["paint", slowest.paint]);
  const tailStart = Math.max(0, samples.length - KEY_PAINT_KEYS);
  const paintMs: number[] = [];
  for (let i = tailStart; i < samples.length; i += 1) paintMs.push(round(samples[i]!.paint));
  return {
    // l10n-allow: perf-report span names, a developer metric
    name: "key to paint",
    budget: "composer.key_paint",
    ms: round(slowest.paint),
    parts: partsOf(stages, 0),
    detail: {
      keys: samples.length,
      p50Ms: round(percentile(sorted, 0.5)),
      p95Ms: round(percentile(sorted, 0.95)),
      p99Ms: round(percentile(sorted, 0.99)),
      droppedFrames,
      frameIntervalMs: round(nominal),
      chars,
      paintMs,
    },
  };
}

/** One send as timed by `PerfReporter.sendStarted`, on `performance.now()`. */
export type SendTiming = PerfSendMark & {
  /** After the paint of the first frame drawing the sent row; that frame's number. */
  userAt?: number;
  userFrame?: number;
  /** After the paint of the first frame drawing a row after it (the agent's reserved turn). */
  reservedAt?: number;
  reservedFrame?: number;
  /** After the paint of the first frame after the first agent text. */
  tokenAt?: number;
  /** The first agent text came (frame not yet painted). */
  tokenSeen?: boolean;
  shifts: number;
  inputShifts: number;
  shiftScore: number;
  shiftWhat: string[];
  /** Whether the engine reports layout shifts (WebKit does not: `shifts` is then null). */
  shiftsObserved: boolean;
};

/**
 * The per-send span: Enter to the frame painting both the sent row and the reserved agent turn
 * (budget `chat.send_paint`), first token as a part and in `detail.firstTokenMs`, plus layout
 * shifts from Enter to 1 s after the first token (at least 5 s). Reserved turn never painted: timed
 * to the row; row never painted: SEND_PAINT_MAX_MS.
 */
export function sendSpan(send: SendTiming): PerfSpan {
  const marks: [string, number][] = [];
  if (send.userAt !== undefined) marks.push(["user row painted", send.userAt]);
  if (send.reservedAt !== undefined) marks.push(["reserved turn painted", send.reservedAt]);
  if (send.tokenAt !== undefined) marks.push(["first token", send.tokenAt]);
  marks.sort((left, right) => left[1] - right[1]);
  const painted =
    send.userAt === undefined
      ? send.start + SEND_PAINT_MAX_MS
      : send.reservedAt === undefined
        ? send.userAt
        : Math.max(send.userAt, send.reservedAt);
  return {
    name: "send",
    budget: "chat.send_paint",
    ms: round(Math.max(0, painted - send.start)),
    parts: partsOf(marks, send.start),
    detail: {
      firstTokenMs: send.tokenAt === undefined ? null : round(Math.max(0, send.tokenAt - send.start)),
      shifts: send.shiftsObserved ? send.shifts : null,
      inputShifts: send.shiftsObserved ? send.inputShifts : null,
      shiftScore: send.shiftsObserved ? Math.round(send.shiftScore * 10_000) / 10_000 : null,
      shiftWhat: send.shiftWhat,
      reserved:
        send.userFrame !== undefined && send.reservedFrame !== undefined && send.reservedFrame <= send.userFrame,
      painted: send.userAt !== undefined,
      transport: send.transport,
      freshChat: send.freshChat,
      rows: send.rows,
      fromKey: send.fromKey,
    },
  };
}

/** One in-page chat switch (`PerfReporter.chatSwitched`). */
export type ChatSwitchTiming = {
  start: number;
  sessionId: string;
  transport: () => PerfTransport;
  /** Row ids drawn at the pick; the new chat's rows are the first frame with none of them. */
  before: Set<string>;
  frames: number;
  paintFrame?: number;
  paintedAt?: number;
  rows?: number;
  quiet: number;
  settledAt?: number;
  handle?: unknown;
};

/** Chat-switch span: pick to after the paint of the frame drawing the new chat's rows (budget `chat.switch_paint`). */
export function chatSwitchSpan(state: ChatSwitchTiming, end: number): PerfSpan {
  const painted = state.paintedAt ?? end;
  const marks: [string, number][] = [["rows painted", painted]];
  if (state.settledAt !== undefined) marks.push(["settled", Math.max(painted, state.settledAt)]);
  return {
    // l10n-allow: perf-report span names, a developer metric
    name: "chat switch",
    budget: "chat.switch_paint",
    ms: round(Math.max(0, painted - state.start)),
    parts: partsOf(marks, state.start),
    detail: {
      rows: state.rows ?? 0,
      transport: state.transport(),
      settledMs: state.settledAt === undefined ? null : round(Math.max(0, state.settledAt - state.start)),
      painted: state.paintedAt !== undefined,
    },
  };
}

/** What a frame draws, for send and chat-switch spans (the page's DOM). */
export type PerfProbe = {
  /** Whether the frame draws row `rowId` and a transcript row after it (the reserved turn). */
  sendRows: (rowId: string) => { user: boolean; reserved: boolean };
  /** The transcript row ids drawn now. */
  rowIds: () => string[];
};

const ROW_SELECTOR = ".acpmux-row[data-row-id]";

function domProbe(): PerfProbe {
  return {
    sendRows: (rowId) => {
      const user = document.querySelector(`${ROW_SELECTOR}[data-row-id="${cssEscape(rowId)}"]`);
      if (!user) return { user: false, reserved: false };
      let reserved = false;
      for (const row of document.querySelectorAll(ROW_SELECTOR)) {
        if (row === user || row.classList.contains("acpmux-user")) continue;
        if (user.compareDocumentPosition(row) & Node.DOCUMENT_POSITION_FOLLOWING) {
          reserved = true;
          break;
        }
      }
      return { user: true, reserved };
    },
    rowIds: () => {
      const nodes = document.querySelectorAll<HTMLElement>(ROW_SELECTOR);
      const out: string[] = [];
      for (let i = 0; i < nodes.length; i += 1) out.push(nodes[i]!.dataset.rowId ?? "");
      return out;
    },
  };
}

/** Runs `run` after the current frame's paint (posted message from its frame callback). */
function afterPaintBrowser(run: () => void): void {
  const channel = new MessageChannel();
  channel.port1.onmessage = () => {
    channel.port1.close();
    run();
  };
  channel.port2.postMessage(0);
}

/** Bytes per method of wire entries after `afterSeq`, excluding the watch's own, largest first. */
export function bytesByMethod(entries: readonly WireEntry[], afterSeq: number): { label: string; bytes: number }[] {
  const sums = new Map<string, number>();
  for (const entry of entries) {
    if (entry.seq <= afterSeq || entry.size === undefined || entry.kind === "lifecycle") continue;
    const label = entry.method ?? entry.kind;
    if (label === OWN_METHOD) continue;
    sums.set(label, (sums.get(label) ?? 0) + entry.size);
  }
  const out: { label: string; bytes: number }[] = [];
  sums.forEach((bytes, label) => out.push({ label, bytes }));
  out.sort((left, right) => right.bytes - left.bytes);
  return out.length > 64 ? out.slice(0, 64) : out;
}

/**
 * Renders per component since `last` (perf.ts `renders` counts). A row's first mount (`mount:<id>`)
 * is not a re-render; remounts (`remount:<id>`) sum as `row remount`. A count below its last was
 * reset (debug bench): all of it is new.
 */
export function renderDelta(
  current: ReadonlyMap<string, number>,
  last: ReadonlyMap<string, number>,
): Record<string, number> {
  const out: Record<string, number> = {};
  for (const [name, count] of current) {
    if (name.startsWith("mount:")) continue;
    const before = last.get(name) ?? 0;
    const delta = count >= before ? count - before : count;
    if (delta <= 0) continue;
    const key = name.startsWith("remount:") ? "row remount" : name;
    out[key] = (out[key] ?? 0) + delta;
  }
  return out;
}

/** A shifted node as tag and first class: no chat text. */
function describeNode(node: unknown): string {
  const element = node as { tagName?: string; classList?: { item(index: number): string | null } } | null;
  if (!element?.tagName) return "";
  const first = element.classList?.item(0);
  return `${element.tagName.toLowerCase()}${first ? `.${first}` : ""}`;
}

type Observe = (type: string, onEntries: (entries: PerformanceEntry[]) => void) => (() => void) | undefined;

/** The engine's observer for `type`, or undefined if none. */
const observeEngine: Observe = (type, onEntries) => {
  const Observer = (globalThis as { PerformanceObserver?: typeof PerformanceObserver }).PerformanceObserver;
  if (!Observer?.supportedEntryTypes?.includes(type)) return undefined;
  try {
    const observer = new Observer((list) => onEntries(list.getEntries()));
    observer.observe({ type, buffered: false });
    return () => observer.disconnect();
  } catch {
    return undefined;
  }
};

export type PerfReporterEnv = {
  perf: AcpmuxPerf;
  wire: AcpWireLog;
  /** `performance.now()`. */
  now: () => number;
  /** `Date.now()`. */
  wall: () => number;
  every: (run: () => void, ms: number) => unknown;
  stopEvery: (handle: unknown) => void;
  frame: (run: (time: number) => void) => unknown;
  cancelFrame: (handle: unknown) => void;
  observe: Observe;
  /** Runs after the current frame's paint; default a posted message. */
  afterPaint?: (run: () => void) => void;
  /** What the page draws; default its DOM. */
  probe?: PerfProbe;
};

function browserEnv(): PerfReporterEnv {
  return {
    perf: acpmuxPerf,
    wire: acpWire,
    now: () => performance.now(),
    wall: () => Date.now(),
    every: (run, ms) => setInterval(run, ms),
    stopEvery: (handle) => clearInterval(handle as ReturnType<typeof setInterval>),
    frame: (run) => requestAnimationFrame(run),
    cancelFrame: (handle) => cancelAnimationFrame(handle as number),
    observe: observeEngine,
    afterPaint: afterPaintBrowser,
    probe: typeof document === "undefined" ? undefined : domProbe(),
  };
}

type Switch = { visible: number; firstFrame?: number; quiet: number; frames: number; handle?: unknown };

/** The page's reporter; one per page (`perfReporter`). */
/// Fixed-capacity FIFO circular ring buffer (O(1) push with overwrite, oldest-first drain, 0 Array.shift()).
class BoundedRing<T> {
  private items: (T | undefined)[] = [];
  private head = 0;
  private count = 0;

  constructor(private readonly cap: number) {}

  push(item: T): void {
    if (this.cap <= 0) return;
    this.items[this.head] = item;
    this.head = (this.head + 1) % this.cap;
    if (this.count < this.cap) this.count += 1;
  }

  drain(): T[] {
    if (this.count === 0) return [];
    const out: T[] = [];
    const start = (this.head - this.count + this.cap) % this.cap;
    for (let i = 0; i < this.count; i += 1) {
      const idx = (start + i) % this.cap;
      out.push(this.items[idx] as T);
      this.items[idx] = undefined;
    }
    this.head = 0;
    this.count = 0;
    return out;
  }

  clear(): void {
    if (this.count === 0 && this.items.length === 0) return;
    this.items.length = 0;
    this.head = 0;
    this.count = 0;
  }
}

export class PerfReporter {
  /** Whether the daemon said the watch is on. */
  on = false;
  /** The page's name in the daemon's notes. */
  page = "chat";
  private send: PerfSend | undefined;
  private checked = false;
  private lastStatusAt = Number.NEGATIVE_INFINITY;
  private lastSentAt = 0;
  private listeners = new Set<() => void>();
  // While on:
  private timer: unknown;
  private stops: (() => void)[] = [];
  private wasEnabled = false;
  private lastRenders = new Map<string, number>();
  private lastWireSeq = 0;
  private lastTyping = 0;
  private lastReportAt = 0;
  private readonly frames = new BoundedRing<number>(HELD_CAP);
  private readonly shifts = new BoundedRing<LayoutShiftReport>(HELD_CAP);
  private readonly spans = new BoundedRing<PerfSpan>(HELD_CAP);
  private ownFrames = false;
  private sending = false;
  private failures = 0;
  private pageLoadDone = false;
  private chatSpanFor: number | undefined;
  private switching: Switch | undefined;
  private disturbed = false;
  private sends: (SendTiming | undefined)[] = [];
  private sendsHead = 0;
  private sendFrame: unknown;
  private frameCount = 0;
  private shiftsObserved = false;
  private chatSwitch: ChatSwitchTiming | undefined;

  constructor(private readonly env: PerfReporterEnv = browserEnv()) {}

  /**
   * The client connected: `send` reaches the daemon. The first call asks once whether the watch is
   * on; off, nothing else runs.
   */
  attach(send: PerfSend): void {
    this.send = send;
    if (this.checked) return;
    this.checked = true;
    this.askStatus();
  }

  /** One status read; its answer turns the reporter on or off. */
  private askStatus(): void {
    const send = this.send;
    if (!send) return;
    this.lastStatusAt = this.env.now();
    void send({ op: "status" }).then(
      (status) => this.setOn(isOn(status)),
      () => undefined,
    );
  }

  /** Whether the watch is on, as the daemon last said (Perf tab switch, report answer). */
  setOn(on: boolean): void {
    if (on === this.on) return;
    if (on) this.start();
    else this.stop();
    for (const listener of this.listeners) listener();
  }

  subscribe(listener: () => void): () => void {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  }

  /** The transcript on screen was replaced whole (flickerLog.ts `noteTranscriptReplace`). */
  transcriptReplaced(): void {
    if (this.on) this.disturbed = true;
  }

  /** A long frame from flickerLog.ts's frame watch, used when the engine reports none. */
  longFrame(ms: number): void {
    if (this.on && !this.ownFrames) this.hold(this.frames, Math.round(ms));
  }

  /** The report due now, or undefined if nothing happened since the last. */
  buildReport(): PerfReport | undefined {
    const { perf, wire, now } = this.env;
    const at = now();
    const windowMs = Math.max(1, Math.round(at - this.lastReportAt));
    this.lastReportAt = at;
    this.collectPageLoad();
    this.collectTyping();
    const renders = renderDelta(perf.renders, this.lastRenders);
    this.lastRenders = new Map(perf.renders);
    const entries = wire.entries();
    const bytes = bytesByMethod(entries, this.lastWireSeq);
    this.lastWireSeq = entries.at(-1)?.seq ?? this.lastWireSeq;
    const report: PerfReport = {
      op: "report",
      page: this.page,
      windowMs,
      spans: this.spans.drain(),
      renders,
      frames: this.frames.drain(),
      layoutShifts: this.shifts.drain(),
      bytes,
    };
    const empty =
      !report.spans.length &&
      !report.frames.length &&
      !report.layoutShifts.length &&
      !report.bytes.length &&
      !Object.keys(renders).length;
    return empty ? undefined : report;
  }

  /** An empty report: says nothing; its answer tells a quiet page the watch went off. */
  private heartbeat(): PerfReport {
    return {
      op: "report",
      page: this.page,
      windowMs: REPORT_EVERY_MS,
      spans: [],
      renders: {},
      frames: [],
      layoutShifts: [],
      bytes: [],
    };
  }

  /** One report; skipped while the last is still out (items wait for the next). */
  tick(): void {
    if (!this.on) return;
    this.flushSends();
    if (this.sending || !this.send) return;
    const sentAt = this.lastSentAt;
    const report = this.buildReport() ?? (this.env.now() - sentAt >= HEARTBEAT_EVERY_MS ? this.heartbeat() : undefined);
    if (!report) return;
    this.lastSentAt = this.env.now();
    this.sending = true;
    void this.send(report).then(
      (answer) => {
        this.sending = false;
        this.failures = 0;
        if (answer && typeof answer === "object" && (answer as { on?: unknown }).on === false) this.setOn(false);
      },
      () => {
        this.sending = false;
        this.failures += 1;
        if (this.failures >= FAILURES_TO_STOP) this.setOn(false);
      },
    );
  }

  private start(): void {
    const { perf, wire, now, every, observe } = this.env;
    this.on = true;
    this.wasEnabled = perf.enabled;
    perf.enable();
    perf.markListener = (stage) => this.agentMarked(stage);
    perf.sendListener = (send) => this.sendStarted(send);
    perf.tokenListener = (at) => this.tokenCame(at);
    perf.switchListener = (sessionId, at, transport) => this.chatSwitched(sessionId, at, transport);
    this.lastRenders = new Map(perf.renders);
    this.lastWireSeq = wire.entries().at(-1)?.seq ?? 0;
    this.lastTyping = perf.typingPushed;
    this.lastReportAt = now();
    this.lastSentAt = now();
    this.failures = 0;
    this.chatSpanFor = undefined;
    const frames = (entries: PerformanceEntry[]) => {
      for (const entry of entries)
        if (entry.duration >= LONG_FRAME_REPORT_MS) this.hold(this.frames, Math.round(entry.duration));
    };
    const stopFrames = observe("long-animation-frame", frames) ?? observe("longtask", frames);
    this.ownFrames = stopFrames !== undefined;
    if (stopFrames) this.stops.push(stopFrames);
    const stopShifts = observe("layout-shift", (entries) => this.shifted(entries));
    this.shiftsObserved = stopShifts !== undefined;
    if (stopShifts) this.stops.push(stopShifts);
    this.timer = every(() => this.tick(), REPORT_EVERY_MS);
  }

  private stop(): void {
    const { perf, stopEvery } = this.env;
    this.on = false;
    stopEvery(this.timer);
    this.timer = undefined;
    for (const stop of this.stops.splice(0)) stop();
    this.cancelSwitch();
    this.cancelSends();
    this.cancelChatSwitch();
    perf.markListener = undefined;
    perf.sendListener = undefined;
    perf.tokenListener = undefined;
    perf.switchListener = undefined;
    if (!this.wasEnabled) perf.disable();
    this.frames.clear();
    this.shifts.clear();
    this.spans.clear();
    this.disturbed = false;
  }

  private hold<T>(ring: BoundedRing<T>, item: T): void {
    ring.push(item);
  }

  private agentMarked(stage: AgentMark): void {
    if (stage !== "firstToken") return;
    const marks = this.env.perf.agentMarkTimes();
    if (marks.handshakeStart === undefined || this.chatSpanFor === marks.handshakeStart) return;
    const span = newChatSpan(marks);
    if (!span) return;
    this.chatSpanFor = marks.handshakeStart;
    this.hold(this.spans, span);
  }

  /// Keys typed since the last report, up to the first whose frame-after mark is still due.
  private collectTyping(): void {
    const { perf, wall } = this.env;
    const fresh = perf.typingAfter(this.lastTyping);
    if (!fresh.length) return;
    const now = wall();
    let ready = 0;
    while (
      ready < fresh.length &&
      (fresh[ready]!.next_frame_ms !== undefined ||
        now - (fresh[ready]!.paint_epoch_ms ?? Number.NEGATIVE_INFINITY) >= KEY_NEXT_FRAME_WAIT_MS)
    )
      ready += 1;
    // Keys the ring dropped before this report are skipped, not waited for.
    this.lastTyping = perf.typingPushed - (fresh.length - ready);
    const span = keyPaintSpan(fresh.slice(0, ready));
    if (span) this.hold(this.spans, span);
  }

  private collectPageLoad(): void {
    if (this.pageLoadDone) return;
    const timeline = this.env.perf.launchTimeline();
    const painted = timeline.painted_epoch_ms;
    if (painted === undefined) return;
    const age = this.env.wall() - painted;
    if (age > PAGE_LOAD_MAX_AGE_MS) {
      this.pageLoadDone = true;
      return;
    }
    if (!pageLoadComplete(timeline) && age < PAGE_LOAD_WAIT_MS) return;
    const span = pageLoadSpan(timeline);
    if (!span) return;
    this.pageLoadDone = true;
    this.hold(this.spans, span);
  }

  private shifted(entries: PerformanceEntry[]): void {
    const origin = this.env.perf.launchTimeline();
    const painted =
      origin.painted_epoch_ms !== undefined && origin.page_origin_epoch_ms !== undefined
        ? origin.painted_epoch_ms - origin.page_origin_epoch_ms
        : undefined;
    for (const raw of entries) {
      const entry = raw as PerformanceEntry & {
        value?: number;
        hadRecentInput?: boolean;
        sources?: { node?: unknown }[];
      };
      if (!(typeof entry.value === "number" && entry.value > 0)) continue;
      this.sendShift(entry.startTime, entry.value, !!entry.hadRecentInput, entry.sources?.[0]?.node);
      if (entry.hadRecentInput) continue;
      this.disturbed = true;
      this.hold(this.shifts, {
        score: Math.round(entry.value * 10_000) / 10_000,
        afterPaint: painted !== undefined && entry.startTime > painted,
        what: describeNode(entry.sources?.[0]?.node),
      });
    }
  }

  /// Page shown or hidden (flickerLog.ts's `visibilitychange`, the page's one listener). Shown
  /// again: time it to its first frame and to the first SETTLED_FRAMES frames in a row with no
  /// transcript replace or shift.
  visibilityChanged(visible: boolean): void {
    if (!this.on) {
      // Off: another client may have turned it on; ask again, at most every RECHECK_EVERY_MS.
      if (visible && this.checked && this.env.now() - this.lastStatusAt >= RECHECK_EVERY_MS) this.askStatus();
      return;
    }
    this.cancelSwitch();
    if (!visible) return;
    const state: Switch = { visible: this.env.now(), quiet: 0, frames: 0 };
    this.switching = state;
    this.disturbed = false;
    const step = (time: number) => {
      if (this.switching !== state || !this.on) return;
      state.frames += 1;
      if (state.firstFrame === undefined) {
        state.firstFrame = time;
      } else if (this.disturbed) {
        state.quiet = 0;
      } else {
        state.quiet += 1;
      }
      this.disturbed = false;
      const settled = state.quiet >= SETTLED_FRAMES;
      if (settled || state.frames >= SWITCH_MAX_FRAMES) {
        this.switching = undefined;
        this.hold(this.spans, workspaceSwitchSpan(state.visible, state.firstFrame, time, settled));
        return;
      }
      state.handle = this.env.frame(step);
    };
    state.handle = this.env.frame(step);
  }

  /// A send started (perf.ts `markSend`): time its rows' first paint per frame, first token and shifts.
  sendStarted(mark: PerfSendMark): void {
    if (!this.on) return;
    if (this.sends.length - this.sendsHead >= SENDS_CAP) {
      const evicted = this.sends[this.sendsHead]!;
      this.sends[this.sendsHead] = undefined;
      this.sendsHead += 1;
      if (this.sendsHead >= SENDS_CAP && this.sendsHead * 2 >= this.sends.length) {
        this.sends.copyWithin(0, this.sendsHead);
        this.sends.length -= this.sendsHead;
        this.sendsHead = 0;
      }
      this.emitSend(evicted);
    }
    this.sends.push({
      ...mark,
      shifts: 0,
      inputShifts: 0,
      shiftScore: 0,
      shiftWhat: [],
      shiftsObserved: this.shiftsObserved,
    });
    this.watchSendFrames();
  }

  /// Agent text came (perf.ts `markToken`): each send awaiting a first token gets it, as painted.
  tokenCame(at: number): void {
    let waiting: SendTiming[] | undefined;
    for (let i = this.sendsHead; i < this.sends.length; i += 1) {
      const send = this.sends[i]!;
      if (!send.tokenSeen && send.start <= at) {
        send.tokenSeen = true;
        (waiting ??= []).push(send);
      }
    }
    if (!waiting) return;
    const pending = waiting;
    const afterPaint = this.env.afterPaint ?? ((run: () => void) => run());
    this.env.frame(() =>
      afterPaint(() => {
        const painted = this.env.now();
        for (const send of pending) send.tokenAt ??= painted;
      }),
    );
  }

  private watchSendFrames(): void {
    if (this.sendFrame !== undefined) return;
    const probe = this.env.probe;
    if (!probe) return;
    const step = () => {
      this.sendFrame = undefined;
      if (!this.on) return;
      const frame = ++this.frameCount;
      const now = this.env.now();
      const afterPaint = this.env.afterPaint ?? ((run: () => void) => run());
      let pending = false;
      for (let i = this.sendsHead; i < this.sends.length; i += 1) {
        const send = this.sends[i]!;
        if (send.userFrame !== undefined && send.reservedFrame !== undefined) continue;
        if (now - send.start > SEND_PAINT_MAX_MS) continue;
        const drawn = probe.sendRows(send.rowId);
        if (drawn.user && send.userFrame === undefined) {
          send.userFrame = frame;
          afterPaint(() => (send.userAt ??= this.env.now()));
        }
        if (drawn.user && drawn.reserved && send.reservedFrame === undefined) {
          send.reservedFrame = frame;
          afterPaint(() => (send.reservedAt ??= this.env.now()));
        }
        if (send.userFrame === undefined || send.reservedFrame === undefined) pending = true;
      }
      if (pending) this.sendFrame = this.env.frame(step);
    };
    this.sendFrame = this.env.frame(step);
  }

  private sendShift(at: number, value: number, input: boolean, node: unknown): void {
    for (let i = this.sendsHead; i < this.sends.length; i += 1) {
      const send = this.sends[i]!;
      if (at < send.start) continue;
      const until = Math.max(
        send.start + SEND_SHIFT_MIN_MS,
        send.tokenAt === undefined ? Number.POSITIVE_INFINITY : send.tokenAt + SEND_SHIFT_AFTER_TOKEN_MS,
      );
      if (at > until) continue;
      if (input) {
        send.inputShifts += 1;
        continue;
      }
      send.shifts += 1;
      send.shiftScore += value;
      const what = describeNode(node);
      if (what && send.shiftWhat.length < 3 && !send.shiftWhat.includes(what)) send.shiftWhat.push(what);
    }
  }

  /// Sends with a whole span (first token painted and shift window past, or past SEND_TOKEN_MAX_MS) go out.
  flushSends(): void {
    if (this.sendsHead >= this.sends.length) return;
    const now = this.env.now();
    let write = this.sendsHead;
    for (let i = this.sendsHead; i < this.sends.length; i += 1) {
      const send = this.sends[i]!;
      const settled =
        send.tokenAt !== undefined &&
        now >= Math.max(send.start + SEND_SHIFT_MIN_MS, send.tokenAt + SEND_SHIFT_AFTER_TOKEN_MS);
      if (!settled && now - send.start < SEND_TOKEN_MAX_MS) {
        if (write !== i) this.sends[write] = send;
        write += 1;
      } else {
        this.emitSend(send);
      }
    }
    if (write === this.sendsHead) {
      this.sends.length = 0;
      this.sendsHead = 0;
    } else if (write < this.sends.length) {
      this.sends.length = write;
      if (this.sendsHead > 0) {
        this.sends.copyWithin(0, this.sendsHead);
        this.sends.length -= this.sendsHead;
        this.sendsHead = 0;
      }
    }
  }

  private emitSend(send: SendTiming): void {
    this.hold(this.spans, sendSpan(send));
  }

  private cancelSends(): void {
    if (this.sendFrame !== undefined) this.env.cancelFrame(this.sendFrame);
    this.sendFrame = undefined;
    this.sends.length = 0;
    this.sendsHead = 0;
  }

  /// Another chat picked in this page (perf.ts `markChatSwitch`): time it to the first frame after
  /// paint drawing none of the rows drawn at the pick, then to two quiet frames.
  chatSwitched(sessionId: string, at: number, transport: () => PerfTransport): void {
    if (!this.on) return;
    const probe = this.env.probe;
    if (!probe) return;
    this.cancelChatSwitch();
    const state: ChatSwitchTiming = {
      start: at,
      sessionId,
      transport,
      before: new Set(probe.rowIds()),
      frames: 0,
      quiet: 0,
    };
    this.chatSwitch = state;
    const afterPaint = this.env.afterPaint ?? ((run: () => void) => run());
    const step = () => {
      if (this.chatSwitch !== state || !this.on) return;
      state.frames += 1;
      const now = this.env.now();
      if (state.paintFrame === undefined) {
        const ids = probe.rowIds();
        if (ids.length && ids.every((id) => !state.before.has(id))) {
          state.paintFrame = state.frames;
          state.rows = ids.length;
          this.disturbed = false;
          afterPaint(() => (state.paintedAt ??= this.env.now()));
        } else if (now - state.start > CHAT_SWITCH_MAX_MS) {
          this.chatSwitch = undefined;
          this.hold(this.spans, chatSwitchSpan(state, now));
          return;
        }
      } else {
        state.quiet = this.disturbed ? 0 : state.quiet + 1;
        this.disturbed = false;
        if (state.quiet >= SETTLED_FRAMES || state.frames >= SWITCH_MAX_FRAMES) {
          if (state.quiet >= SETTLED_FRAMES) state.settledAt = now;
          this.chatSwitch = undefined;
          this.hold(this.spans, chatSwitchSpan(state, now));
          return;
        }
      }
      state.handle = this.env.frame(step);
    };
    state.handle = this.env.frame(step);
  }

  private cancelChatSwitch(): void {
    const state = this.chatSwitch;
    this.chatSwitch = undefined;
    if (state?.handle !== undefined) this.env.cancelFrame(state.handle);
  }

  private cancelSwitch(): void {
    const state = this.switching;
    this.switching = undefined;
    if (state?.handle !== undefined) this.env.cancelFrame(state.handle);
  }
}

function isOn(status: unknown): boolean {
  return !!status && typeof status === "object" && (status as { on?: unknown }).on === true;
}

/** The page's reporter. */
export const perfReporter = new PerfReporter();
