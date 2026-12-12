// l10n-allow-file: benchmark output, not shipped UI.
// The transcript replay harness: recorded and generated acpmux session logs (bench/replayLogs.ts, keyed by seq) played
// into the real pane (a vite build of the pane's dev entry, joined to a stand-in acpmux) at the page's top speed under
// a replay clock: `Date` reads the time of the newest record played, so a session hours long replays in seconds and
// every elapsed label reads what it read live. Timers stay real; nothing waits on wall time between records.
// Each log is played twice, each time in its own page (live only for a log of 8 records or more: a seeded chat of a
// prompt and its reply says nothing live that its open does not):
//   open   `_acpmux/attach` hands the page the whole log; every row box in the view is sampled each painted frame from
//          the first row painted until the view rests. The first frame should be the final frame.
//   live   the page attaches to an empty session and the log arrives record by record as `_acpmux/event`s: up to
//          BATCH records per painted frame, and a measured burst (`bursts`) one record per frame.
// Rows (bench/perfRow.ts; Chromium only: CDP gives the main thread's task time and the JS heap):
//   transcript_replay.open.cls             worst Layout Instability sum, first paint to rest, over every log (0.01)
//   transcript_replay.open.moved_px        worst move of a row in view at first paint, until rest (1 px; a row that
//                                          left the view counts the view's height)
//   transcript_replay.live.cls             worst layout-shift sum while a log streams in (0.01)
//   transcript_replay.live.long_tasks      long tasks (> 50 ms) while bursts play, all logs (0)
//   transcript_replay.long.token_ms        main-thread ms per streamed reply token, p50 over checkpoints, p95 the worst
//                                          (10 ms: a frame's work)
//   transcript_replay.long.token_slope_ms_per_krow   growth of that per 1000 rows already in the transcript, a
//                                          least-squares slope over the checkpoints (0.1: no O(rows) work per token)
//   transcript_replay.long.tool_output_ms  and .tool_output_slope_ms_per_krow: the same for a shell call's streamed
//                                          output update
//   transcript_replay.long.thought_ms      and .thought_slope_ms_per_krow: the same for a streamed thought token
//   transcript_replay.long.tool_call_ms    and .tool_call_slope_ms_per_krow: the same for a read call's start or end
//                                          (a new row, the bulk of an agent's turn)
//   transcript_replay.long.heap_mb         JS heap after GC, the long log open, less the empty pane's (64 MB)
//   (a check, not a row) each kind's cost at the largest checkpoint within GROWTH_FACTOR (1.5x) of the smallest's
//   transcript_replay.long.idle_ms_per_s   main-thread ms per second once the replay has settled (1 ms/s: no idle CPU)
// A row over its budget prints a `BUDGET MISS` line that says what broke; with --strict the bench then exits 1. The
// suite (web-ui-suite.ts) runs it without --strict: the perf cron's advisory issue is where a regression shows.
// Every sampler stops when its page closes; finally closes the servers, the browser and the build directory.
// PROFILE=1 builds the pane unminified, takes a CPU profile of every burst and prints, per kind, the functions whose self
// time per record grew most from the first checkpoint to the last: where the O(rows) work is; then the same for each
// function's total time, its callees' included: which caller a native function's self time belongs to.
// --log FILE (repeatable) plays a recorded acpmux log too: JSON lines of SessionEvents or {events: [...]}, seq-keyed.
// FIXTURE=god plays the god session (bench/godFixture.ts) in the long log's place, alone: its rows are the long log's
// with `god` after the prefix (transcript_replay.god.long.token_ms pairs with transcript_replay.long.token_ms).
//   bun bench/transcript-replay.bench.ts [--turns 600] [--checkpoints T,T,...] [--tokens 80] [--updates 30]
//     [--only long,recorded,mock] [--log FILE]...
//     [--strict]
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium } from "./browsers";
import type { Browser, CDPSession, Page } from "playwright";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import { installFoldProbe, measureToggle } from "../test/support/foldFrameReport";
import { installPaintedFrames } from "../test/support/paintedFrames";
import { benchFixture, godLog, scaledPerfRow } from "./godFixture";
import { perfRow as printRow, TARGET_MS, type PerfRow } from "./perfRow";
import {
  BURST_KINDS,
  type Burst,
  type BurstKind,
  checkSeq,
  longLog,
  mockLogs,
  parseLog,
  recordedLog,
  rowsIn,
  slope,
  type ReplayLog,
} from "./replayLogs";
import { cpuSession } from "./stability";
import { newestPage } from "./daemonPage";
import { sharedPaneDir } from "./support/sharedBuilds";

const argv = process.argv.slice(2);
const flag = (name: string) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
const TURNS = Number(flag("--turns") ?? 600);
const ONLY = (flag("--only") ?? "long,recorded,mock").split(",");
const STRICT = argv.includes("--strict");
const PROFILE = process.env.PROFILE === "1";
/// `ALLOC=1` (with PROFILE=1) samples the heap allocations of every burst: bytes per record by allocating function.
const ALLOC = process.env.ALLOC === "1";
/// `BENCH_CHROME_ARGS` (space-separated) passes on to Chromium: `--js-flags=--trace-gc` (with `DEBUG=pw:browser`)
/// prints each page's collections, which says whether the god page collects more often or each collection costs more.
const CHROME_ARGS = process.env.BENCH_CHROME_ARGS?.split(" ").filter(Boolean);
/// `PROBE=1` counts, per burst record, geometry reads, forced layouts and row renders (BurstResult `probe`), with a
/// DevTools trace on: its time is not a clean measurement, its counts are.
const PROBE = process.env.PROBE === "1";
/// `CLOCK=cpu` times each burst in main-thread CPU time (`threadTicks`), not wall time: a busy shared runner
/// stretches wall time by whatever else it runs (p95 swung 40% between runs), CPU time much less.
const CPU_CLOCK = process.env.CLOCK === "cpu";
/// `PAIRED=1` (with `--only long`) plays the god session and the long log live at once, each in its own page, each
/// burst of one right after the same burst of the other (`pairedLiveRound`), and prints both runs' rows: the god
/// ones with `god` in their names, as FIXTURE=god does. No open phase. bench/god-ratio-ab.sh runs it this way.
const PAIRED = process.env.PAIRED === "1";
/// `RENDERS=1` counts, per burst record, the components React committed again (perf.ts `renders`, counted by
/// `useCountedRender` and `acpmuxPerf.render`): the pane, its header and composer, each transcript row and its content.
/// It emits `transcript_replay.long.<kind>.renders_per_record` (every component) and `.row_renders_per_record` (the
/// transcript's `row:` frames) and prints each kind's components. An appended record that touches one row commits one
/// row and nothing else. Counting turns the pane's perf measurement on, so a RENDERS run's ms rows are not clean ones.
const RENDERS = process.env.RENDERS === "1";
/// `INVALIDATIONS=1` prints, per burst, what restyled the page and the rows React drew (`invalidations`).
const INVALIDATIONS = process.env.INVALIDATIONS === "1";
/// `SPLIT=1` prints, per burst, the ms per record of each main-thread phase (script, style, layout, forced
/// layout, paint, layerize, GC, other) and the components React drew per record (`split`).
const SPLIT = process.env.SPLIT === "1";
/// `HEAP_SNAPSHOT=FILE` writes a heap snapshot (DevTools' .heapsnapshot) of the burst log's page once its replay
/// has settled, right after the heap row is read: what holds the heap that row reports.
const HEAP_SNAPSHOT = process.env.HEAP_SNAPSHOT;
/// The long log's checkpoint turns (`--checkpoints 11,110,1105`: about 50, 500 and 5,000 rows), else
/// its default fifths.
const CHECKPOINTS = flag("--checkpoints")?.split(",").map(Number);
/// Tokens and output updates each checkpoint streams (`--tokens 80 --updates 30` by default): more of
/// each measures a checkpoint with less noise.
const TOKENS = flag("--tokens") === undefined ? undefined : Number(flag("--tokens"));
const UPDATES = flag("--updates") === undefined ? undefined : Number(flag("--updates"));
const LOG_FILES = argv.flatMap((arg, index) => (argv[index - 1] === "--log" ? [arg] : []));
const FIXTURE = benchFixture();
const perfRow = scaledPerfRow(printRow, FIXTURE);
/// The log whose bursts make the per-update rows: the long log, or at god scale the god session.
const BURST_LOG = FIXTURE === "god" ? "god" : "long";
/// `GOD_TURNS=N` sizes the god session (bench/godFixture.ts, 7,000 turns by default), for the length curve
/// (bench/god-length-curve.sh: the same per-update and heap rows at 1k, 10k and 100k turns, which must stay flat).
const GOD_TURNS = process.env.GOD_TURNS === undefined ? undefined : Number(process.env.GOD_TURNS);
if (GOD_TURNS !== undefined && (!Number.isInteger(GOD_TURNS) || GOD_TURNS < 10)) {
  console.error("transcript-replay: GOD_TURNS is a whole number of turns, 10 or more");
  process.exit(2);
}
/// `TAIL=1` opens the live page at the last checkpoint (`tailStart`) and plays only its records live.
const TAIL = process.env.TAIL === "1";
const godOf = () => godLog("god", GOD_TURNS === undefined ? {} : { turns: GOD_TURNS });
/// With PAIRED=1 the small page plays the god session's own mix at the long log's length (600 turns, each rare kind
/// at the god rate: subagent chains, image Reads, the four MB outputs), named `long`, so the god / small ratio
/// compares length alone and not also the kinds only the god session has (those kinds alone cost the god page about
/// 6 MB of extra optimized code, a fixed offset). `SMALL=long` plays the plain long log instead, as before.
const SMALL_MIX = process.env.SMALL !== "long";
const mixSmall = (): ReplayLog => {
  const god = 7000;
  const turns = TURNS;
  const log = godLog("god", {
    turns,
    days: Math.max(1, Math.round((120 * turns) / god)),
    chainEvery: Math.max(2, Math.round((800 * turns) / god)),
    imageEvery: Math.max(2, Math.round((250 * turns) / god)),
  });
  return JSON.parse(JSON.stringify({ ...log, name: "long" }).replaceAll('"replay-god"', '"replay-long"'));
};
if (!Number.isInteger(TURNS) || TURNS < 8 || ONLY.some((name) => !["long", "recorded", "mock"].includes(name))) {
  console.error("usage: bun bench/transcript-replay.bench.ts [--turns 600] [--only long,recorded,mock] [--strict]");
  process.exit(2);
}
/// How much more one update may cost at the largest checkpoint than at the smallest (the same work
/// at 5,000 rows as at 50, within run-to-run noise).
const GROWTH_FACTOR = 1.5;
/// Records a frame takes outside a burst: a daemon's catch-up arrives about this fast.
const BATCH = 25;
/// The budgets, one rule each (header).
const BUDGET = {
  cls: 0.01,
  movedPx: 1,
  longTasks: 0,
  slope: 0.1,
  heapMb: 64,
  idleMsPerS: 1,
  /// Pane redraws per record for a record whose one changed row the running turn's closed fold hides.
  hiddenPaneRenders: 0.1,
  /// Transcript renders per streamed token, as counted: each render counts twice (VirtualTranscript's
  /// `useCountedRender` at commit and `acpmuxPerf.render` in the body), so 2.4 is 1.2 real renders a
  /// token. A token is one render; more is a second pass a layout read or a listener queued.
  tokenTranscriptRenders: 2.4,
} as const;
const webviews = path.resolve(import.meta.dir, "..");

// ---------- the stand-in acpmux ----------
type Play = { log: ReplayLog; served: number; status: string; socket?: { send(data: string): void } };
/// A stand-in acpmux and the log it serves (`play`, which `openPage` sets): one per page that plays at once.
type Daemon = { port: number; play?: Play };
const summary = (p: Play) => ({
  ...p.log.summary,
  status: p.status,
  steering: true,
  queuePaused: false,
  queued: 0,
  queue: [],
  turnCount: p.log.events.filter((event) => event.kind === "user_message").length,
  updatedAt: p.log.events.at(-1)?.at ?? Date.now(),
});
/// `OPEN=whole` hands the page the whole log at attach, as this bench did before god-chat-snapshot-tail: a full
/// replay acpmux never does. By default the stand-in pages as acpmux does (hub/paging.rs via `newestPage`):
/// attach the newest page under the pane's `limit`/`maxBytes`, older pages by `beforeSeq`, the prompt index
/// whole, so the pane's open costs what is on screen, not the chat's length.
const OPEN_WHOLE = process.env.OPEN === "whole";
function answer(p: Play, method: string, params: Record<string, any> = {}): unknown {
  const served = () => p.log.events.slice(0, p.served);
  switch (method) {
    case "initialize":
      return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
    case "_acpmux/watch":
      return { sessions: [summary(p)] };
    case "_acpmux/attach": {
      if (OPEN_WHOLE) return { session: summary(p), lastSeq: p.served, events: served() };
      const records = served();
      if (params.afterSeq !== undefined) {
        const after = Number(params.afterSeq);
        return { session: summary(p), lastSeq: p.served, events: records.filter((event) => event.seq > after) };
      }
      const { page, hasMore } = newestPage(records, { limit: Number(params.limit ?? 400), maxBytes: params.maxBytes });
      return { session: summary(p), lastSeq: p.served, events: page, hasMore };
    }
    case "_acpmux/events": {
      if (OPEN_WHOLE) return { events: [], hasMore: false, lastSeq: p.served };
      const records = served();
      const before = params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq);
      if (params.promptIndex === true)
        return {
          events: records.filter((event) => event.kind === "user_message" && event.seq < before),
          hasMore: false,
          lastSeq: p.served,
        };
      if (params.beforeSeq !== undefined) {
        const { page, hasMore } = newestPage(records, {
          limit: Number(params.limit ?? 400),
          beforeSeq: before,
          maxBytes: params.maxBytes,
        });
        return { events: page, hasMore, lastSeq: p.served };
      }
      if (params.afterSeq !== undefined) {
        const after = Number(params.afterSeq);
        const limit = Number(params.limit ?? 400);
        const page = records.filter((event) => event.seq > after).slice(0, limit);
        return { events: page, hasMore: page.length === limit && page.at(-1)!.seq < p.served, lastSeq: p.served };
      }
      return { events: [], hasMore: false, lastSeq: p.served };
    }
    default:
      return null;
  }
}
const send = (p: Play, message: unknown) => p.socket?.send(JSON.stringify(message));
const emit = (p: Play, event: EventRecord) => send(p, { jsonrpc: "2.0", method: "_acpmux/event", params: event });
const changed = (p: Play) =>
  send(p, {
    jsonrpc: "2.0",
    method: "_acpmux/session_changed",
    params: { sessionId: p.log.sessionId, session: summary(p), kind: "status", seq: p.served },
  });

// ---------- the page side ----------
/** Init script: the replay clock, layout-shift and long-task buffers. Self-contained (Playwright serializes it). */
export function instrument(start: number) {
  const w = window as unknown as {
    __replayAt?: (at: number) => void;
    __shifts: { at: number; value: number; input: boolean; sources: string[] }[];
    __long: { at: number; ms: number }[];
  };
  if (w.__replayAt) return;
  const Real = Date;
  let now = start;
  class ReplayDate extends Real {
    constructor(...args: unknown[]) {
      if (args.length === 0) super(now);
      else super(...(args as [string]));
    }
    static now() {
      return now;
    }
  }
  (window as unknown as { Date: DateConstructor }).Date = ReplayDate as unknown as DateConstructor;
  w.__replayAt = (at) => {
    if (at > now) now = at;
  };
  w.__shifts = [];
  w.__long = [];
  const describe = (node: Node | null | undefined) => {
    if (!(node instanceof Element)) return node ? node.nodeName.toLowerCase() : "?";
    const row = node.closest<HTMLElement>("[data-row-id]")?.dataset.rowId;
    const cls = typeof node.className === "string" ? node.className.split(" ").filter(Boolean)[0] : undefined;
    return `${node.tagName.toLowerCase()}${cls ? `.${cls}` : ""}${row ? ` (row ${row})` : ""}`;
  };
  try {
    new PerformanceObserver((list) => {
      for (const entry of list.getEntries() as unknown as {
        startTime: number;
        value: number;
        hadRecentInput: boolean;
        sources?: { node?: Node | null }[];
      }[])
        w.__shifts.push({
          at: entry.startTime,
          value: entry.value,
          input: entry.hadRecentInput,
          sources: (entry.sources ?? []).map((source) => describe(source.node)),
        });
    }).observe({ type: "layout-shift", buffered: true });
    new PerformanceObserver((list) => {
      for (const entry of list.getEntries()) w.__long.push({ at: entry.startTime, ms: entry.duration });
    }).observe({ type: "longtask", buffered: true });
  } catch {
    // An engine without them: the rows that need them read 0, and the box samples still score moves.
  }
}

export const paint = (page: Page, frames: number) =>
  page.evaluate(async (count) => {
    for (let frame = 0; frame < count; frame++) await window.cmuxPaintFrame();
  }, frames);
/// Resolves once the transcript's offset and height have held, with nothing animating, for 12 painted frames.
export const rest = (page: Page) =>
  page.evaluate(async () => {
    const scroller = () => document.querySelector<HTMLElement>(".acpmux-scroll");
    const moving = () =>
      document
        .getAnimations()
        .some(
          (animation) =>
            animation.playState === "running" && Number.isFinite(animation.effect?.getComputedTiming().endTime),
        );
    let last = "";
    for (let held = 0, frames = 0; held < 12 && frames < 900; frames += 1) {
      await window.cmuxPaintFrame();
      const node = scroller();
      const now = node ? `${node.scrollTop}:${node.scrollHeight}` : "none";
      held = now === last && !moving() ? held + 1 : 0;
      last = now;
    }
  });
const clockTo = (page: Page, at: number) =>
  page.evaluate((at) => (window as unknown as { __replayAt: (at: number) => void }).__replayAt(at), at);

type Sample = { id: string; y: number; height: number };
/// Samples the rows in view each painted frame, from the first frame that shows one.
function sampleRows() {
  const w = window as unknown as { __rowFrames: Sample[][]; __stopRows?: () => void; __firstRowAt?: number };
  w.__rowFrames = [];
  const read = () => {
    const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
    if (!scroller) return;
    const view = scroller.getBoundingClientRect();
    const frame: Sample[] = [];
    for (const row of scroller.querySelectorAll<HTMLElement>("[data-row-id]")) {
      const box = row.getBoundingClientRect();
      if (box.height <= 0 || box.bottom <= view.top || box.top >= view.bottom) continue;
      frame.push({ id: row.dataset.rowId!, y: box.y - view.y, height: box.height });
    }
    if (!frame.length && !w.__rowFrames.length) return;
    if (!w.__rowFrames.length) w.__firstRowAt = performance.now();
    w.__rowFrames.push(frame);
  };
  w.__stopRows = window.cmuxAfterPaint(() => {
    read();
  });
}

/// How far any row in view at the first painted frame moved until the last (pure); a row gone counts `viewHeight`.
export function movedPx(frames: Sample[][], viewHeight: number): { px: number; row: string } {
  const first = frames[0] ?? [];
  let px = 0;
  let row = "none";
  for (const start of first)
    for (const frame of frames) {
      const now = frame.find((each) => each.id === start.id);
      const moved = now ? Math.abs(now.y - start.y) : viewHeight;
      if (moved > px) [px, row] = [moved, start.id];
    }
  return { px: Math.round(px * 10) / 10, row };
}

async function metric(cdp: CDPSession, name: string): Promise<number> {
  const { metrics } = (await cdp.send("Performance.getMetrics")) as { metrics: { name: string; value: number }[] };
  return metrics.find((each) => each.name === name)?.value ?? 0;
}
/// INVALIDATIONS=1: what made the page restyle and lay out again while `run` played a burst, from a DevTools
/// trace with invalidation tracking: per record, style recalcs and the elements they touched, and the most
/// common invalidation reasons by element (`reason node`), and which rows React drew.
async function invalidations(cdp: CDPSession, run: () => Promise<void>, page: Page, records: number): Promise<string> {
  const events: { name: string; args?: { data?: Record<string, unknown>; elementCount?: number } }[] = [];
  const onData = (data: { value: object[] }) => events.push(...(data.value as typeof events));
  cdp.on("Tracing.dataCollected", onData);
  await cdp.send("Tracing.start", {
    traceConfig: {
      recordMode: "recordAsMuchAsPossible",
      includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline.invalidationTracking"],
    },
    transferMode: "ReportEvents",
  });
  await run();
  await paint(page, 2);
  const done = new Promise<void>((resolve) => cdp.once("Tracing.tracingComplete", () => resolve()));
  await cdp.send("Tracing.end");
  await done;
  cdp.off("Tracing.dataCollected", onData);
  const reasons = new Map<string, number>();
  let styled = 0;
  let recalcs = 0;
  for (const event of events) {
    if (event.name === "UpdateLayoutTree") {
      recalcs += 1;
      styled += event.args?.elementCount ?? 0;
    }
    if (!event.name.endsWith("InvalidationTracking")) continue;
    const data = event.args?.data ?? {};
    // A subtree invalidation names the classes and attributes its invalidation set matched: which one
    // flipped on the node, so the whole thread restyled.
    type InvalidationSet = { classes?: string[]; attributes?: string[]; ids?: string[]; subtree?: boolean };
    const sets = [
      ...((data.invalidationList as InvalidationSet[] | undefined) ?? []).flatMap((set) => [
        ...(set.subtree ? ["subtree"] : []),
        ...(set.classes ?? []).map((name) => `.${name}`),
        ...(set.attributes ?? []).map((name) => `[${name}]`),
        ...(set.ids ?? []).map((name) => `#${name}`),
      ]),
      ...((data.selectors as { selector?: string }[] | undefined) ?? []).map((each) => `{${each.selector ?? ""}}`),
    ]
      .slice(0, 4)
      .join(" ");
    const why =
      (data.reason as string | undefined) ??
      [
        data.changedAttribute && `attr ${String(data.changedAttribute)}`,
        data.changedClass && `class ${String(data.changedClass)}`,
        data.changedPseudo && `pseudo ${String(data.changedPseudo)}`,
        data.changedId && `id`,
        data.invalidationSet && "set",
      ]
        .filter(Boolean)
        .join(",");
    const what = [why, sets].filter(Boolean).join(" ");
    const node = String(data.nodeName ?? "").slice(0, 60);
    const key = `${event.name.replace("InvalidationTracking", "")}: ${what || "?"} @ ${node}`;
    reasons.set(key, (reasons.get(key) ?? 0) + 1);
  }
  const renders = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.() ?? {})) as Record<
    string,
    number
  >;
  const rows = Object.entries(renders)
    .filter(([name]) => name.startsWith("row:") || name.startsWith("content:"))
    .sort((a, b) => b[1] - a[1])
    .slice(0, 6)
    .map(([name, count]) => `${name.slice(0, 40)}=${count}`)
    .join(" ");
  const per = (value: number) => Math.round((value / records) * 10) / 10;
  const top = [...reasons.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, Number(process.env.INVALIDATIONS_TOP) || 14)
    .map(([key, count]) => `\n      ${per(count)}/rec ${key}`)
    .join("");
  return `style recalcs ${per(recalcs)}/rec, ${per(styled)} elements/rec; renders ${rows}${top}`;
}

/// SPLIT=1: where a burst's main-thread time went, from a DevTools timeline trace: per record, the ms of
/// each renderer main-thread phase (script, style, layout, pre-paint, paint, layerize, GC), and the rest of
/// its tasks' time as `other`. Phases nest in tasks, so each is summed only outside another phase.
async function split(cdp: CDPSession, run: () => Promise<void>, page: Page, records: number): Promise<string> {
  type Ev = { name: string; ph: string; ts: number; dur?: number; tid: number; pid: number };
  const events: Ev[] = [];
  const onData = (data: { value: object[] }) => events.push(...(data.value as Ev[]));
  cdp.on("Tracing.dataCollected", onData);
  await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.());
  await cdp.send("Tracing.start", {
    traceConfig: {
      recordMode: "recordAsMuchAsPossible",
      includedCategories: ["devtools.timeline", "v8", "disabled-by-default-devtools.timeline"],
    },
    transferMode: "ReportEvents",
  });
  await run();
  await paint(page, 2);
  const done = new Promise<void>((resolve) => cdp.once("Tracing.tracingComplete", () => resolve()));
  await cdp.send("Tracing.end");
  await done;
  cdp.off("Tracing.dataCollected", onData);
  const phase: Record<string, string> = {
    FunctionCall: "script",
    EvaluateScript: "script",
    TimerFire: "script",
    FireAnimationFrame: "script",
    EventDispatch: "script",
    "V8.Execute": "script",
    RunMicrotasks: "script",
    v8__run_microtasks: "script",
    UpdateLayoutTree: "style",
    Layout: "layout",
    PrePaint: "prepaint",
    Paint: "paint",
    Layerize: "layerize",
    Commit: "commit",
    MinorGC: "gc",
    MajorGC: "gc",
    ScavengeTask: "gc",
  };
  // The main thread: the one with the most RunTask time in the renderer that ran CrRendererMain.
  const tasks = events.filter((e) => e.ph === "X" && e.name === "RunTask");
  const byThread = new Map<string, number>();
  for (const t of tasks) byThread.set(`${t.pid}:${t.tid}`, (byThread.get(`${t.pid}:${t.tid}`) ?? 0) + (t.dur ?? 0));
  const main = [...byThread.entries()].sort((a, b) => b[1] - a[1])[0]?.[0];
  const on = events
    .filter((e) => e.ph === "X" && `${e.pid}:${e.tid}` === main)
    .sort((a, b) => a.ts - b.ts || (b.dur ?? 0) - (a.dur ?? 0));
  const sums = new Map<string, number>();
  let taskUs = 0;
  // Outermost-phase accounting: a phase event inside another phase's span counts to the outer one, except
  // style/layout forced from script, which count to themselves and come off script.
  const stack: { end: number; kind: string }[] = [];
  for (const e of on) {
    const end = e.ts + (e.dur ?? 0);
    while (stack.length && stack.at(-1)!.end <= e.ts) stack.pop();
    if (e.name === "RunTask" && stack.length === 0) taskUs += e.dur ?? 0;
    const kind = phase[e.name];
    if (!kind) continue;
    const outer = stack.find((s) => s.kind !== "task")?.kind;
    if (outer === undefined) sums.set(kind, (sums.get(kind) ?? 0) + (e.dur ?? 0));
    else if (outer === "script" && (kind === "style" || kind === "layout" || kind === "gc")) {
      sums.set(kind, (sums.get(kind) ?? 0) + (e.dur ?? 0));
      sums.set("script", (sums.get("script") ?? 0) - (e.dur ?? 0));
      sums.set(`${kind}(forced)`, (sums.get(`${kind}(forced)`) ?? 0) + (e.dur ?? 0));
    }
    stack.push({ end, kind });
  }
  const known = [...sums.entries()].filter(([k]) => !k.includes("(")).reduce((a, [, v]) => a + v, 0);
  sums.set("other", taskUs - known);
  const per = (us: number) => (us / 1000 / records).toFixed(3);
  const renders = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.() ?? {})) as Record<
    string,
    number
  >;
  const drawn = Object.entries(renders)
    .sort((a, b) => b[1] - a[1])
    .slice(0, 16)
    .map(([name, count]) => `${name.slice(0, 40)}=${(count / records).toFixed(2)}`)
    .join(" ");
  return (
    `renders/rec ${drawn}\n    task ${per(taskUs)} ms/rec: ` +
    [...sums.entries()]
      .sort((a, b) => b[1] - a[1])
      .map(([k, v]) => `${k} ${per(v)}`)
      .join(", ")
  );
}

async function heapMb(cdp: CDPSession): Promise<number> {
  await cdp.send("HeapProfiler.collectGarbage");
  const { usedSize } = (await cdp.send("Runtime.getHeapUsage")) as { usedSize: number };
  return usedSize / 2 ** 20;
}

async function writeHeapSnapshot(cdp: CDPSession, file: string): Promise<void> {
  const out = fs.openSync(file, "w");
  const onChunk = ({ chunk }: { chunk: string }) => fs.writeSync(out, chunk);
  cdp.on("HeapProfiler.addHeapSnapshotChunk", onChunk);
  try {
    await cdp.send("HeapProfiler.takeHeapSnapshot", { reportProgress: false });
  } finally {
    cdp.off("HeapProfiler.addHeapSnapshotChunk", onChunk);
    fs.closeSync(out);
  }
}

/// The browser, the stand-in daemons (one per page that plays at once: PAIRED=1 plays two) and a log's page URL on one.
type Ctx = { browser: Browser; daemons: Daemon[]; url: (log: ReplayLog, daemon: Daemon) => string };
type Shift = { at: number; value: number; input: boolean; sources: string[] };

async function openPage(ctx: Ctx, daemon: Daemon, log: ReplayLog, served: number, status: string, start: number) {
  const play: Play = { log, served, status };
  daemon.play = play;
  const page = await ctx.browser.newPage({ viewport: { width: 900, height: 700 } });
  await page.addInitScript(instrument, start);
  const VARIANT = process.env.VARIANT ?? "base";
  if (VARIANT.includes("nofade"))
    await page.addInitScript(() => {
      document.addEventListener("DOMContentLoaded", () => {
        const st = document.createElement("style");
        st.textContent = ".cv-fresh{animation:none !important}";
        document.head.appendChild(st);
      });
    });
  if (VARIANT.includes("nofieldset"))
    await page.addInitScript(() => {
      const strip = () => {
        for (const sheet of Array.from(document.styleSheets)) {
          try {
            for (let i = sheet.cssRules.length - 1; i >= 0; i--)
              if (sheet.cssRules[i]!.cssText.includes("fieldset:disabled")) sheet.deleteRule(i);
          } catch {}
        }
      };
      window.addEventListener("load", strip);
      setTimeout(strip, 500);
    });
  await installPaintedFrames(page);
  if (PROBE) await installFoldProbe(page);
  const cdp = await page.context().newCDPSession(page);
  await cdp.send("Performance.enable");
  if (PROFILE) await cdp.send("Profiler.enable");
  return { page, cdp, play };
}

/// The elements that shifted most, by the layout-shift value they took part in, summed (pure).
export function shiftSources(shifts: readonly Shift[], top = 3): string[] {
  const sum = new Map<string, number>();
  for (const shift of shifts)
    for (const source of shift.sources.length ? shift.sources : ["?"])
      sum.set(source, (sum.get(source) ?? 0) + shift.value);
  return [...sum.entries()]
    .sort((a, b) => b[1] - a[1])
    .slice(0, top)
    .map(
      ([source, value]) =>
        `${source} ${value.toFixed(4)} in ${shifts.filter((s) => s.sources.includes(source)).length} shifts`,
    );
}

type Open = { log: string; cls: number; moved: number; movedRow: string; shiftNotes: string[] };
/// The open phase: the whole log handed over on attach; the rows in view from first paint to rest.
async function openRound(ctx: Ctx, log: ReplayLog): Promise<Open> {
  const last = log.events.at(-1)?.at ?? Date.now();
  const status =
    typeof log.summary.status === "string"
      ? log.summary.status
      : log.events.at(-1)?.kind === "turn_result"
        ? "idle"
        : "running";
  const daemon = ctx.daemons[0]!;
  const { page } = await openPage(ctx, daemon, log, log.events.length, status, last + 1000);
  try {
    await page.addInitScript(sampleRows);
    await page.goto(ctx.url(log, daemon));
    await page.locator("[data-row-id]").first().waitFor({ timeout: 60_000 });
    await rest(page);
    await page.waitForTimeout(400);
    await paint(page, 2);
    const result = await page.evaluate(() => {
      const w = window as unknown as {
        __rowFrames: Sample[][];
        __stopRows?: () => void;
        __firstRowAt?: number;
        __shifts: Shift[];
      };
      w.__stopRows?.();
      const view = document.querySelector<HTMLElement>(".acpmux-scroll")?.getBoundingClientRect().height ?? 0;
      return {
        frames: w.__rowFrames,
        view,
        shifts: w.__shifts.filter((shift) => !shift.input && shift.at >= (w.__firstRowAt ?? 0)),
      };
    });
    const moved = movedPx(result.frames, result.view);
    return {
      log: log.name,
      cls: Math.round(result.shifts.reduce((sum, shift) => sum + shift.value, 0) * 1e4) / 1e4,
      moved: moved.px,
      movedRow: moved.row,
      shiftNotes: shiftSources(result.shifts),
    };
  } finally {
    await page.close();
  }
}

type BurstResult = {
  kind: string;
  rows: number;
  msPerRecord: number;
  selfMs?: Map<string, number>;
  /// Each function's total time per record, its callees' included (PROFILE=1): which caller the native self time
  /// (`getBoundingClientRect`, `getAnimations`) belongs to.
  totalMs?: Map<string, number>;
  /// Each React effect's time per record, its callees' included (PROFILE=1, `effectTimes`): which effect a commit's
  /// effect time belongs to.
  effectMs?: Map<string, number>;
  /// KB allocated per record by each function (ALLOC=1, `allocKb`): the garbage a record makes, which the GC rows pay for.
  allocKb?: Map<string, number>;
  /// What the page held when the burst ended: its elements, the transcript rows mounted and the animations running.
  dom?: { elements: number; mounted: number; animations: number };
  /// PROBE=1: what one record cost besides time (foldFrameReport.ts): geometry reads from script, the
  /// layouts script forced, transcript rows React drew again, and the most layout objects and restyled
  /// elements one pass touched. Work per update that follows the rows in view shows here.
  /// RENDERS=1: committed renders per record by component (`row:<id>` counts as `row`), and their sum (events apart).
  renders?: { total: number; byComponent: Record<string, number> };
  probe?: {
    reads: number;
    forced: number;
    rowRenders: number;
    contentRenders: number;
    layoutObjects: number;
    styled: number;
    /// The trace's main-thread ms per record by phase: where the time no script profile names goes.
    phases: { script: number; style: number; layout: number; paint: number };
  };
};
/// Names of perf.ts `renders` that count something other than one more component commit: the transcript's anchor
/// passes, scroll flushes and layout flags, a row's mount (`mount:`), RowFrame's commit (`frame:`), which is the
/// same render `row:` already counted, and the pane's notes on records whose row is hidden (`record:`, `pane:`). They print, but stay out of a record's render total.
const RENDER_EVENTS = /^(transcript:|layout\.|frame:|mount:|pane:|record:)/;
/// Names whose part after the first `:` is one row's id: each folds into its kind (`row:a`, `row:b` count as `row`).
const PER_ROW = new Set(["row", "content", "notice", "frame", "mount"]);
/// A burst's render counts (perf.ts `renders`) per record, by component (pure): `total` sums components' commits,
/// events (`RENDER_EVENTS`) apart; `byComponent` lists both, most first.
export function rendersPerRecord(
  counts: Record<string, number>,
  records: number,
): { total: number; byComponent: Record<string, number> } {
  const per = (value: number) => Math.round((value / Math.max(records, 1)) * 100) / 100;
  const groups = new Map<string, number>();
  let total = 0;
  for (const [name, count] of Object.entries(counts)) {
    const head = name.split(":")[0]!;
    const group = PER_ROW.has(head) ? head : name;
    groups.set(group, (groups.get(group) ?? 0) + count);
    if (!RENDER_EVENTS.test(name)) total += count;
  }
  const byComponent = Object.fromEntries(
    [...groups.entries()].sort((a, b) => b[1] - a[1]).map(([name, count]) => [name, per(count)]),
  );
  return { total: per(total), byComponent };
}
/// One row per record kind of `bursts` (RENDERS=1), means over its bursts (pure): pane and transcript renders per
/// record, the share of records whose one changed row the running turn's closed fold hides (`record:row-hidden`), and
/// the pane renders per record those hidden ones still cost (`pane:row-hidden`), which should be 0.
export function kindRenderTable(
  bursts: readonly Pick<BurstResult, "kind" | "renders">[],
): { kind: string; pane: number; transcript: number; hiddenShare: number; hiddenPane: number }[] {
  const byKind = new Map<string, Record<string, number>[]>();
  for (const burst of bursts)
    if (burst.renders) byKind.set(burst.kind, [...(byKind.get(burst.kind) ?? []), burst.renders.byComponent]);
  const mean = (all: Record<string, number>[], name: string) =>
    Math.round((all.reduce((sum, each) => sum + (each[name] ?? 0), 0) / all.length) * 100) / 100;
  return [...byKind.entries()].map(([kind, all]) => ({
    kind,
    pane: mean(all, "pane"),
    transcript: mean(all, "transcript"),
    hiddenShare: mean(all, "record:row-hidden"),
    hiddenPane: mean(all, "pane:row-hidden"),
  }));
}
/// The page's size as a burst leaves it: a per-update cost that grows with the transcript while these stay flat is
/// script work over every row; one that grows with them is the page's own (style, layout).
const domSize = (page: Page) =>
  page.evaluate(() => ({
    elements: document.getElementsByTagName("*").length,
    mounted: document.querySelectorAll("[data-row-id]").length,
    animations: document.getAnimations().length,
  }));
type CpuProfile = {
  nodes: {
    id: number;
    callFrame: { functionName: string; url: string; lineNumber: number };
    positionTicks?: { line: number; ticks: number }[];
    children?: number[];
  }[];
  samples: number[];
  timeDeltas: number[];
};
/// Self time per function (ms) in a profile, each divided by `records` (pure).
/// With `lines` (PROFILE_LINES=1), each function's self time is split over the lines it was sampled
/// on (the profile's `positionTicks`), keyed `fn file:line@sampled-line`: where in a long function
/// (a layout effect) the time went.
export function selfTimes(profile: CpuProfile, records: number, lines = false): Map<string, number> {
  const byId = new Map(profile.nodes.map((node) => [node.id, node]));
  const self = new Map<string, number>();
  const add = (key: string, ms: number) => self.set(key, (self.get(key) ?? 0) + ms);
  const nodeMs = new Map<number, number>();
  profile.samples.forEach((id, index) => {
    nodeMs.set(id, (nodeMs.get(id) ?? 0) + (profile.timeDeltas[index] ?? 0) / 1000 / records);
  });
  for (const [id, ms] of nodeMs) {
    const node = byId.get(id);
    const frame = node?.callFrame;
    if (!frame || frame.functionName === "(idle)" || frame.functionName === "(program)") continue;
    const file = frame.url.split("/").pop() ?? "";
    const key = `${frame.functionName || "(anon)"}${file ? ` ${file}:${frame.lineNumber + 1}` : ""}`;
    const ticks = lines ? (node.positionTicks ?? []) : [];
    const total = ticks.reduce((sum, tick) => sum + tick.ticks, 0);
    if (!total) add(key, ms);
    else for (const tick of ticks) add(`${key}@${tick.line}`, (ms * tick.ticks) / total);
  }
  return self;
}
/// Total time per function (ms) in a profile, its callees' included, each divided by `records` (pure): a sample counts
/// once for every distinct function on its stack.
export function totalTimes(profile: CpuProfile, records: number): Map<string, number> {
  const parent = new Map<number, number>();
  for (const node of profile.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
  const byId = new Map(profile.nodes.map((node) => [node.id, node]));
  const keyOf = (id: number) => {
    const frame = byId.get(id)?.callFrame;
    if (
      !frame ||
      frame.functionName === "(root)" ||
      frame.functionName === "(idle)" ||
      frame.functionName === "(program)"
    )
      return undefined;
    const file = frame.url.split("/").pop() ?? "";
    return `${frame.functionName || "(anon)"}${file ? ` ${file}:${frame.lineNumber + 1}` : ""}`;
  };
  const total = new Map<string, number>();
  profile.samples.forEach((id, index) => {
    const ms = (profile.timeDeltas[index] ?? 0) / 1000 / records;
    const seen = new Set<string>();
    for (let at: number | undefined = id; at !== undefined; at = parent.get(at)) {
      const key = keyOf(at);
      if (key && !seen.has(key)) {
        seen.add(key);
        total.set(key, (total.get(key) ?? 0) + ms);
      }
    }
  });
  return total;
}
/// Time per record (ms) of each React effect, its callees' included (pure): a sample under React's effect runner
/// (`commitHookEffectListMount`, `commitHookEffectListUnmount`) counts for the function right below the runner on its
/// stack, the effect's own body, keyed `fn file:line` as `selfTimes` keys it (an anonymous effect by its line).
const EFFECT_RUNNERS = new Set(["commitHookEffectListMount", "commitHookEffectListUnmount"]);
export function effectTimes(profile: CpuProfile, records: number): Map<string, number> {
  const parent = new Map<number, number>();
  for (const node of profile.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
  const byId = new Map(profile.nodes.map((node) => [node.id, node]));
  const effects = new Map<string, number>();
  profile.samples.forEach((id, index) => {
    let below: number | undefined;
    for (let at: number | undefined = id; at !== undefined; below = at, at = parent.get(at)) {
      if (!EFFECT_RUNNERS.has(byId.get(at)?.callFrame.functionName ?? "")) continue;
      const frame = below === undefined ? undefined : byId.get(below)?.callFrame;
      if (!frame) break;
      const file = frame.url.split("/").pop() ?? "";
      const key = `${frame.functionName || "(anon)"}${file ? ` ${file}:${frame.lineNumber + 1}` : ""}`;
      effects.set(key, (effects.get(key) ?? 0) + (profile.timeDeltas[index] ?? 0) / 1000 / records);
      break;
    }
  });
  return effects;
}
/// A heap sampling profile (`HeapProfiler.stopSampling`): a call tree whose nodes carry the bytes allocated by that frame.
type HeapProfile = {
  head: HeapNode;
};
type HeapNode = {
  callFrame: { functionName: string; url: string; lineNumber: number };
  selfSize: number;
  children: HeapNode[];
};
/// KB allocated per record by each function, by the frame that allocated (pure), keyed as `selfTimes` keys it.
export function allocKb(profile: HeapProfile, records: number): Map<string, number> {
  const out = new Map<string, number>();
  const visit = (node: HeapNode) => {
    const frame = node.callFrame;
    const file = frame.url.split("/").pop() ?? "";
    const key = `${frame.functionName || "(anon)"}${file ? ` ${file}:${frame.lineNumber + 1}` : ""}`;
    if (node.selfSize > 0) out.set(key, (out.get(key) ?? 0) + node.selfSize / 1024 / records);
    for (const child of node.children ?? []) visit(child);
  };
  visit(profile.head);
  return out;
}
/// The functions whose self time per record grew most from `first` to `last` (pure).
export function grew(first: Map<string, number>, last: Map<string, number>, top = 12): [string, number, number][] {
  return [...last.entries()]
    .map(([key, ms]) => [key, first.get(key) ?? 0, ms] as [string, number, number])
    .sort((a, b) => b[2] - b[1] - (a[2] - a[1]))
    .slice(0, top);
}
type Live = {
  log: string;
  cls: number;
  longTasks: number;
  longestTaskMs: number;
  bursts: BurstResult[];
  heapMb: number;
  idleMsPerS: number;
  seconds: number;
  shiftNotes: string[];
};
/// A live replay in its own page, played a step at a time (`startLive`): `next` plays the records up to the next
/// measured burst and names it, `measure` plays and times that burst, `finish` settles the page and reads the rest.
/// `liveRound` plays one log that way from start to end; PAIRED=1 plays two side by side, each burst of one right
/// after the same burst of the other (`pairedLiveRound`).
type LiveReplay = {
  next(): Promise<Burst | undefined>;
  measure(burst: Burst): Promise<void>;
  finish(measureIdle: boolean): Promise<Live>;
  close(): Promise<void>;
};
/// TAIL=1: the index of the first record of the log's last checkpoint, the latest burst from which on every burst
/// kind the log has plays (pure; exported for the test).
export function tailStart(log: Pick<ReplayLog, "events" | "bursts">): number {
  const kinds = new Set(log.bursts.map((burst) => burst.kind));
  const seen = new Set<string>();
  let from = log.bursts.length;
  while (from > 0 && seen.size < kinds.size) seen.add(log.bursts[--from]!.kind);
  const seq = log.bursts[from]?.fromSeq;
  if (seq === undefined) return 0;
  // From the record after the last one not in a burst before it: the checkpoint turn's prompt plays live too.
  let at = log.events.findIndex((event) => event.seq === seq);
  while (at > 0 && log.events[at - 1]!.kind !== "turn_result") at--;
  return Math.max(0, at);
}

/// The live phase: an empty session, then every record as a live event at the page's top speed.
async function startLive(ctx: Ctx, daemon: Daemon, log: ReplayLog): Promise<LiveReplay> {
  // TAIL=1: open the chat at its last checkpoint, as a pane opens a long chat (the newest page, older pages on
  // scroll), and play live only that checkpoint's records, instead of the whole transcript from an empty pane.
  const tailFrom = TAIL ? tailStart(log) : 0;
  const first = (tailFrom ? log.events[tailFrom - 1]?.at : log.events[0]?.at) ?? Date.now();
  const { page, cdp, play } = await openPage(
    ctx,
    daemon,
    log,
    tailFrom ? log.events[tailFrom - 1]!.seq : 0,
    "running",
    first,
  );
  const started = performance.now();
  try {
    await page.goto(ctx.url(log, daemon));
    await page.locator(".acpmux-scroll").waitFor({ timeout: 60_000 });
    for (let tries = 0; !play.socket && tries < 600; tries++) await paint(page, 1);
    if (!play.socket) throw new Error(`${log.name}: the pane never attached`);
    await rest(page);
  } catch (error) {
    await page.close();
    throw error;
  }
  const heapBefore = await heapMb(cdp);
  // CLOCK=cpu: the per-update rows count the renderer main thread's CPU time in its tasks, not their wall
  // time, which also counts the time a task waits on a busy shared runner.
  const clock = CPU_CLOCK ? ((await cpuSession(page, true)) ?? cdp) : cdp;
  const since = await page.evaluate(() => performance.now());
  const bursts: BurstResult[] = [];
  const inBurst = new Map<number, Burst>();
  for (const burst of log.bursts) inBurst.set(burst.fromSeq, burst);
  const burstWindows: [number, number][] = [];
  let index = tailFrom;
  return {
    async next() {
      while (index < log.events.length) {
        const burst = inBurst.get(log.events[index]!.seq);
        if (burst) return burst;
        const batch: EventRecord[] = [];
        while (index < log.events.length && batch.length < BATCH && !inBurst.has(log.events[index]!.seq))
          batch.push(log.events[index++]!);
        await clockTo(page, batch.at(-1)!.at);
        for (const event of batch) {
          play.served = event.seq;
          emit(play, event);
        }
        await paint(page, 1);
      }
      return undefined;
    },
    async measure(burst) {
      await paint(page, 2);
      if (PROFILE) await cdp.send("Profiler.start");
      if (PROFILE && ALLOC)
        await cdp.send("HeapProfiler.startSampling", {
          samplingInterval: 4096,
          includeObjectsCollectedByMajorGC: true,
          includeObjectsCollectedByMinorGC: true,
        });
      const taskBefore = await metric(clock, "TaskDuration");
      const windowStart = await page.evaluate(() => performance.now());
      const playBurst = async () => {
        for (; index < log.events.length && log.events[index]!.seq <= burst.toSeq; index++) {
          const event = log.events[index]!;
          await clockTo(page, event.at);
          play.served = event.seq;
          emit(play, event);
          await paint(page, 1);
        }
      };
      const records = burst.toSeq - burst.fromSeq + 1;
      let probe: BurstResult["probe"];
      let renders: BurstResult["renders"];
      if (PROBE) {
        await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.());
        const cost = await measureToggle(page, burst.kind, playBurst, () => paint(page, 2), cdp);
        const renders = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.() ?? {})) as Record<
          string,
          number
        >;
        const sum = (prefix: string) =>
          Object.entries(renders).reduce((total, [name, count]) => total + (name.startsWith(prefix) ? count : 0), 0);
        const per = (value: number) => Math.round((value / records) * 100) / 100;
        probe = {
          reads: per(cost.reads),
          forced: per(cost.forcedLayouts ?? 0),
          rowRenders: per(sum("row:")),
          contentRenders: per(sum("content:")),
          layoutObjects: cost.layoutObjectsMax ?? 0,
          styled: cost.styleElementsMax ?? 0,
          phases: {
            script: per(cost.scriptMs ?? 0),
            style: per(cost.styleMs ?? 0),
            layout: per(cost.layoutMs ?? 0),
            paint: per(cost.paintMs ?? 0),
          },
        };
      } else if (RENDERS) {
        await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.());
        await playBurst();
        await paint(page, 2);
        const counts = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.() ?? {})) as Record<
          string,
          number
        >;
        renders = rendersPerRecord(counts, records);
      } else if (SPLIT) {
        console.log(`  ${burst.kind} at ${burst.rows} rows: ${await split(cdp, playBurst, page, records)}`);
      } else if (INVALIDATIONS) {
        await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.());
        console.log(`  ${burst.kind} at ${burst.rows} rows: ${await invalidations(cdp, playBurst, page, records)}`);
      } else {
        await playBurst();
        await paint(page, 2);
      }
      const taskMs = ((await metric(clock, "TaskDuration")) - taskBefore) * 1000;
      const profiled = PROFILE ? ((await cdp.send("Profiler.stop")) as { profile: CpuProfile }).profile : undefined;
      // RAWDIR=dir keeps each burst's raw profile, to read past the summary's top functions.
      if (profiled && process.env.RAWDIR)
        fs.writeFileSync(
          `${process.env.RAWDIR}/${burst.kind}-${Date.now()}.cpuprofile`,
          JSON.stringify({ records, profile: profiled }),
        );
      const allocated =
        PROFILE && ALLOC
          ? ((await cdp.send("HeapProfiler.stopSampling")) as { profile: HeapProfile }).profile
          : undefined;
      burstWindows.push([windowStart, await page.evaluate(() => performance.now())]);
      const dom = await domSize(page);
      bursts.push({
        dom,
        ...(probe ? { probe } : {}),
        ...(renders ? { renders } : {}),
        kind: burst.kind,
        rows: burst.rows,
        msPerRecord: Math.round((taskMs / records) * 1000) / 1000,
        ...(profiled
          ? {
              selfMs: selfTimes(profiled, records, process.env.PROFILE_LINES === "1"),
              totalMs: totalTimes(profiled, records),
              effectMs: effectTimes(profiled, records),
              ...(allocated ? { allocKb: allocKb(allocated, records) } : {}),
            }
          : {}),
      });
    },
    async finish(measureIdle) {
      play.status = "idle";
      changed(play);
      await rest(page);
      let idleMsPerS = 0;
      if (measureIdle) {
        // Two seconds more first: a chat's own settling (fold timers, deferred measurement) is not idle work.
        await page.waitForTimeout(2000);
        // CPU time, not TaskDuration (wall time, which grows while a task waits on a busy host), from a session of
        // its own so the per-token rows' session keeps its wall-clock domain.
        const idleCdp = await cpuSession(page, true);
        const idleBefore = await metric(idleCdp!, "ThreadTime");
        await page.waitForTimeout(3000);
        idleMsPerS = (((await metric(idleCdp!, "ThreadTime")) - idleBefore) * 1000) / 3;
        await idleCdp!.detach();
      }
      const heapAfter = await heapMb(cdp);
      // PAIRED=1 finishes two pages: each writes its own snapshot, FILE with the log's name before its extension.
      if (HEAP_SNAPSHOT && measureIdle)
        await writeHeapSnapshot(
          cdp,
          PAIRED ? HEAP_SNAPSHOT.replace(/(\.heapsnapshot)?$/, `.${log.name}$1`) : HEAP_SNAPSHOT,
        );
      const { shifts, long } = await page.evaluate((since) => {
        const w = window as unknown as { __shifts: Shift[]; __long: { at: number; ms: number }[] };
        return { shifts: w.__shifts.filter((shift) => !shift.input && shift.at >= since), long: w.__long };
      }, since);
      const burstLong = long.filter((task) => burstWindows.some(([from, to]) => task.at >= from && task.at <= to));
      return {
        log: log.name,
        cls: Math.round(shifts.reduce((sum, shift) => sum + shift.value, 0) * 1e4) / 1e4,
        longTasks: burstLong.length,
        longestTaskMs: Math.round(Math.max(0, ...long.map((task) => task.ms))),
        bursts,
        heapMb: Math.round((heapAfter - heapBefore) * 10) / 10,
        idleMsPerS: Math.round(idleMsPerS * 100) / 100,
        seconds: Math.round((performance.now() - started) / 100) / 10,
        shiftNotes: shiftSources(shifts),
      };
    },
    close: () => page.close(),
  };
}
async function liveRound(ctx: Ctx, log: ReplayLog, measureIdle: boolean): Promise<Live> {
  const live = await startLive(ctx, ctx.daemons[0]!, log);
  try {
    for (let burst = await live.next(); burst; burst = await live.next()) await live.measure(burst);
    return await live.finish(measureIdle);
  } finally {
    await live.close();
  }
}
/// PAIRED=1: the god log and the long log live at once, each in its own page (its own renderer) on its own daemon,
/// each burst of one measured right after the same burst of the other (which goes first turns each burst), so a
/// minute the shared runner runs slow slows both alike: their ratio pairs work measured seconds apart, not the
/// minutes between two runs (a round's god / small ratio swung 1.1x to 1.7x on the same code run after run).
async function pairedLiveRound(ctx: Ctx, god: ReplayLog, small: ReplayLog): Promise<[Live, Live]> {
  const a = await startLive(ctx, ctx.daemons[0]!, god);
  try {
    const b = await startLive(ctx, ctx.daemons[1]!, small);
    try {
      for (let turn = 0; ; turn++) {
        const [burstA, burstB] = [await a.next(), await b.next()];
        if (!burstA || !burstB) {
          if (burstA || burstB) throw new Error(`PAIRED=1: ${god.name} and ${small.name} have different bursts`);
          break;
        }
        if (burstA.kind !== burstB.kind)
          throw new Error(`PAIRED=1: burst ${turn} is ${burstA.kind} against ${burstB.kind}`);
        if (turn % 2) {
          await b.measure(burstB);
          await a.measure(burstA);
        } else {
          await a.measure(burstA);
          await b.measure(burstB);
        }
      }
      return [await a.finish(true), await b.finish(true)];
    } finally {
      await b.close();
    }
  } finally {
    await a.close();
  }
}

/// PAIRED=1 with PROFILE=1 (PROFILE_TOP=N lists N functions a kind, 20 by default): per burst kind, the functions that cost god more per record than small, from the same
/// checkpoints played seconds apart (pure). Self and total time per record are summed over the kind's checkpoints, so
/// a function whose cost grows with the rows a chat holds leads the list; the self line also gives each page's sum, and
/// the effect lines name the React effect (`effectTimes`) a commit's extra time went to.
export function pairedProfile(god: Live, small: Live, top = Number(process.env.PROFILE_TOP) || 20): string[] {
  const lines: string[] = [];
  const r3 = (ms: number) => Math.round(ms * 1000) / 1000;
  for (const kind of ["token", "thought", "tool_output", "tool_call"] as const) {
    const pick = (live: Live) => live.bursts.filter((burst) => burst.kind === kind && burst.selfMs);
    const [g, s] = [pick(god), pick(small)];
    if (!g.length || g.length !== s.length) continue;
    for (const field of ["selfMs", "totalMs", "effectMs", "allocKb"] as const) {
      if (field === "allocKb" && !g.some((burst) => burst.allocKb)) continue;
      const summed = (bursts: BurstResult[]) => {
        const into = new Map<string, number>();
        for (const burst of bursts)
          for (const [key, ms] of burst[field] ?? []) into.set(key, (into.get(key) ?? 0) + ms);
        return into;
      };
      const [gm, sm] = [summed(g), summed(s)];
      const sum = (m: Map<string, number>) => [...m.values()].reduce((a, b) => a + b, 0);
      lines.push(
        `paired profile ${kind} ${{ selfMs: "self", totalMs: "total", effectMs: "effect", allocKb: "alloc" }[field]} ${field === "allocKb" ? "KB" : "ms"} per record over ${g.length} checkpoints` +
          (field === "selfMs" ? `: god ${r3(sum(gm))} small ${r3(sum(sm))}` : "") +
          "; god minus small:",
      );
      const keys = [...new Set([...gm.keys(), ...sm.keys()])];
      for (const [key, more, gms, sms] of keys
        .map((key) => [key, (gm.get(key) ?? 0) - (sm.get(key) ?? 0), gm.get(key) ?? 0, sm.get(key) ?? 0] as const)
        .sort((a, b) => b[1] - a[1])
        .slice(0, top))
        lines.push(`  +${r3(more)} (god ${r3(gms)} small ${r3(sms)}) ${key}`);
    }
  }
  return lines;
}

/// Each burst kind as a budget line names one of its records.
const BURST_NAMES: Record<BurstKind, string> = {
  token: "reply token",
  thought: "thought token",
  tool_output: "tool output update",
  tool_call: "tool call start or end",
};
const median = (values: number[]) => [...values].sort((a, b) => a - b)[Math.floor((values.length - 1) / 2)] ?? 0;
const worst = (values: number[]) => Math.max(0, ...values);

/// The rows and the budget misses of a run (pure).
export function judge(opens: Open[], lives: Live[], burstLog = "long"): { rows: PerfRow[]; misses: string[] } {
  const rows: PerfRow[] = [];
  const misses: string[] = [];
  const row = (r: PerfRow, why: string) => {
    rows.push(r);
    if (r.target !== undefined && r.p95 > r.target)
      misses.push(`BUDGET MISS ${r.name} = ${r.p95} ${r.unit ?? "ms"} (budget ${r.target}): ${why}`);
  };
  if (opens.length) {
    const cls = opens.map((o) => o.cls);
    const moved = opens.map((o) => o.moved);
    const worstCls = opens.reduce((a, b) => (b.cls > a.cls ? b : a));
    const worstMove = opens.reduce((a, b) => (b.moved > a.moved ? b : a));
    row(
      {
        name: "transcript_replay.open.cls",
        p50: median(cls),
        p95: worst(cls),
        unit: "score",
        target: BUDGET.cls,
        floor: 0.001,
      },
      `opening ${worstCls.log} shifted the layout after its first paint (${worstCls.shiftNotes.join("; ") || "no sources"})`,
    );
    row(
      {
        name: "transcript_replay.open.moved_px",
        p50: median(moved),
        p95: worst(moved),
        unit: "px",
        target: BUDGET.movedPx,
        floor: 1,
      },
      `opening ${worstMove.log}, row ${worstMove.movedRow} moved after the first frame: the first frame was not the final frame`,
    );
  }
  if (lives.length) {
    const cls = lives.map((l) => l.cls);
    const worstCls = lives.reduce((a, b) => (b.cls > a.cls ? b : a));
    row(
      {
        name: "transcript_replay.live.cls",
        p50: median(cls),
        p95: worst(cls),
        unit: "score",
        target: BUDGET.cls,
        floor: 0.001,
      },
      `streaming ${worstCls.log} shifted rows already painted (${worstCls.shiftNotes.join("; ") || "no sources"})`,
    );
    const long = lives.map((l) => l.longTasks);
    row(
      {
        name: "transcript_replay.live.long_tasks",
        p50: median(long),
        p95: worst(long),
        unit: "count",
        target: BUDGET.longTasks,
        floor: 0.5,
      },
      `a streamed token or tool update took a task over 50 ms (longest ${worst(lives.map((l) => l.longestTaskMs))} ms)`,
    );
  }
  const longLive = lives.find((l) => l.log === burstLog);
  if (longLive) {
    for (const kind of BURST_KINDS) {
      const points = longLive.bursts
        .filter((b) => b.kind === kind)
        .map((b) => ({ x: b.rows / 1000, y: b.msPerRecord }));
      if (!points.length) continue;
      const ms = points.map((p) => p.y);
      row(
        {
          name: `transcript_replay.long.${kind}_ms`,
          p50: median(ms),
          p95: worst(ms),
          target: TARGET_MS.frameWork,
          floor: 0.5,
        },
        `one ${BURST_NAMES[kind]} costs more main-thread time than a frame's work`,
      );
      const counted = longLive.bursts.filter((b) => b.kind === kind && b.renders);
      if (counted.length) {
        const totals = counted.map((b) => b.renders!.total);
        row(
          {
            name: `transcript_replay.long.${kind}.renders_per_record`,
            p50: median(totals),
            p95: worst(totals),
            unit: "count",
            floor: 0.5,
          },
          `one ${BURST_NAMES[kind]} commits this many components again`,
        );
        const rowRenders = counted.map((b) => b.renders!.byComponent.row ?? 0);
        row(
          {
            name: `transcript_replay.long.${kind}.row_renders_per_record`,
            p50: median(rowRenders),
            p95: worst(rowRenders),
            unit: "count",
            floor: 0.5,
          },
          `one ${BURST_NAMES[kind]} commits this many transcript rows again`,
        );
        // A record whose one changed row the running turn's closed fold hides draws nothing anyone
        // sees in its row: the pane must not redraw for it (drawnRows.ts, `pane:row-hidden`). A quiet
        // call's start or end moves only the live line, which hears it without the pane
        // (liveCallLine.ts); a shell's or an edit's still redraws it.
        const hiddenPane = counted.map((b) => b.renders!.byComponent["pane:row-hidden"] ?? 0);
        row(
          {
            name: `transcript_replay.long.${kind}.hidden_pane_renders_per_record`,
            p50: median(hiddenPane),
            p95: worst(hiddenPane),
            unit: "count",
            target: BUDGET.hiddenPaneRenders,
            floor: 0.05,
          },
          `one ${BURST_NAMES[kind]} whose row sits under the running turn's closed fold still redraws the pane`,
        );
        if (kind === "token") {
          const transcript = counted.map((b) => b.renders!.byComponent.transcript ?? 0);
          row(
            {
              name: "transcript_replay.long.token.transcript_renders_per_record",
              p50: median(transcript),
              p95: worst(transcript),
              unit: "count",
              target: BUDGET.tokenTranscriptRenders,
              floor: 0.5,
            },
            "one streamed token renders the transcript more than once",
          );
        }
      }
      const growth = Math.round(slope(points) * 1000) / 1000;
      row(
        {
          name: `transcript_replay.long.${kind}_slope_ms_per_krow`,
          p50: growth,
          p95: growth,
          target: BUDGET.slope,
          floor: 0.05,
        },
        `each ${BURST_NAMES[kind]} costs ${growth} ms more per 1000 rows already in the ` +
          `transcript (${points.map((p) => `${Math.round(p.x * 1000)} rows: ${p.y} ms`).join(", ")}): O(rows) work per update`,
      );
      // The largest checkpoint against the smallest (`--checkpoints 11,110,1105`: 5,000 rows against
      // 50): within GROWTH_FACTOR, or each update's work grows with the transcript. A bench check
      // (a BUDGET MISS, which --strict fails on), not a perf row.
      const [smallest, largest] = [points[0]!, points.at(-1)!];
      const factor = Math.round((largest.y / Math.max(smallest.y, 0.001)) * 100) / 100;
      if (points.length > 1 && factor > GROWTH_FACTOR)
        misses.push(
          `BUDGET MISS ${kind} growth = ${factor}x (budget ${GROWTH_FACTOR}x): one ${BURST_NAMES[kind]} ` +
            `costs ${largest.y} ms at ${Math.round(largest.x * 1000)} rows against ${smallest.y} ms at ${Math.round(smallest.x * 1000)} rows`,
        );
    }
    row(
      {
        name: "transcript_replay.long.heap_mb",
        p50: longLive.heapMb,
        p95: longLive.heapMb,
        unit: "MB",
        target: BUDGET.heapMb,
        floor: 4,
      },
      `the long chat holds ${longLive.heapMb} MB of JS heap after GC`,
    );
    row(
      {
        name: "transcript_replay.long.idle_ms_per_s",
        p50: longLive.idleMsPerS,
        p95: longLive.idleMsPerS,
        target: BUDGET.idleMsPerS,
        clock: "cpu",
        version: 3,
        floor: 0.5,
      },
      `the pane keeps working (${longLive.idleMsPerS} ms each second) after the replay settled: idle CPU`,
    );
  }
  return { rows, misses };
}

if (import.meta.main) {
  const releases: (() => unknown)[] = [];
  const release = async () => {
    for (const stop of [...releases].reverse()) {
      try {
        await stop();
      } catch {
        // Release the rest.
      }
    }
  };
  process.once("SIGINT", () => void release().then(() => process.exit(130)));
  try {
    const now = Date.now();
    const logs: ReplayLog[] = [];
    if (FIXTURE === "god") logs.push(godOf());
    else if (ONLY.includes("long"))
      logs.push(
        longLog({
          turns: TURNS,
          ...(CHECKPOINTS ? { checkpoints: CHECKPOINTS } : {}),
          ...(TOKENS ? { tokenCount: TOKENS } : {}),
          ...(UPDATES ? { outputUpdates: UPDATES } : {}),
        }),
      );
    if (FIXTURE === "small" && ONLY.includes("recorded")) logs.push(recordedLog());
    if (FIXTURE === "small" && ONLY.includes("mock")) logs.push(...mockLogs(now));
    for (const file of LOG_FILES) logs.push(parseLog(path.basename(file), fs.readFileSync(file, "utf8")));
    for (const log of logs) checkSeq(log);
    // Two stand-in daemons: PAIRED=1 plays two pages at once, each on its own.
    const daemons: Daemon[] = [0, 1].map(() => {
      const daemon: Daemon = { port: 0 };
      const server = Bun.serve({
        port: 0,
        hostname: "127.0.0.1",
        fetch(request, server) {
          return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
        },
        websocket: {
          message(ws, raw) {
            const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
            const p = daemon.play;
            if (message.method === "_acpmux/attach" && p) p.socket = ws;
            if (message.id !== undefined)
              ws.send(
                JSON.stringify({
                  jsonrpc: "2.0",
                  id: message.id,
                  result: p ? answer(p, message.method, message.params) : null,
                }),
              );
          },
        },
      });
      daemon.port = server.port ?? 0;
      releases.push(() => server.stop(true));
      return daemon;
    });
    // Under bench/web-ui-suite.ts, the suite's one pane build of the run (bench/support/sharedBuilds.ts).
    // PROFILE_BUILD keeps the build it made, so it makes its own.
    const variant = Boolean(PROFILE || process.env.PROFILE_BUILD);
    const shared = sharedPaneDir({ variant });
    const out = shared ?? fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "transcript-replay-bench-"));
    // PROFILE_BUILD=DIR keeps the pane's build there: a profile's `file:line` read against it names an anonymous function.
    if (!shared)
      releases.push(() =>
        process.env.PROFILE_BUILD
          ? fs.renameSync(out, process.env.PROFILE_BUILD)
          : fs.rmSync(out, { recursive: true, force: true }),
      );
    const builtAt = performance.now();
    const { build } = await import("vite");
    if (!shared)
      await build({
        configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
        build: { outDir: out, emptyOutDir: true, ...(PROFILE ? { minify: false } : {}) },
        logLevel: "error",
      });
    console.log(
      shared
        ? `transcript-replay: the suite's pane build (${shared})`
        : `transcript-replay: pane built in ${((performance.now() - builtAt) / 1000).toFixed(0)} s`,
    );
    const statics = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        const pathname = new URL(request.url).pathname;
        const file = Bun.file(path.join(out, pathname === "/" ? "index.html" : pathname));
        return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
      },
    });
    releases.push(() => statics.stop(true));
    const browser = await chromium.launch({
      headless: true,
      ...(CHROME_ARGS?.length ? { args: CHROME_ARGS } : {}),
    });
    releases.push(() => browser.close());
    const ctx: Ctx = {
      browser,
      daemons,
      url: (log, daemon) =>
        `http://127.0.0.1:${statics.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&scheme=cmux&session=${encodeURIComponent(log.sessionId)}`,
    };
    if (PAIRED) {
      const small = SMALL_MIX ? mixSmall() : logs.find((log) => log.name === "long");
      if (!small) throw new Error("PAIRED=1 plays the long log beside the god session: run it with --only long");
      const god = godOf();
      checkSeq(god);
      logs.length = 0;
      const [godLive, smallLive] = await pairedLiveRound(ctx, god, small);
      for (const [log, live] of [
        [god, godLive],
        [small, smallLive],
      ] as const) {
        console.log(
          `transcript-replay: paired ${log.name} (${log.events.length} records, ${rowsIn(log.events)} rows) live ` +
            `${live.seconds} s cls ${live.cls} long tasks ${live.longTasks} (longest ${live.longestTaskMs} ms) ` +
            `heap +${live.heapMb} MB idle ${live.idleMsPerS} ms/s`,
        );
        for (const burst of live.bursts)
          console.log(`  ${log.name} ${burst.kind} at ${burst.rows} rows: ${burst.msPerRecord} ms per record`);
      }
      if (PROFILE) for (const line of pairedProfile(godLive, smallLive)) console.log(line);
      for (const each of judge([], [godLive], "god").rows) scaledPerfRow(printRow, "god")(each);
      for (const each of judge([], [smallLive], "long").rows) printRow(each);
    }
    let failed = 0;
    const opens: Open[] = [];
    const lives: Live[] = [];
    for (const log of logs) {
      try {
        const open = await openRound(ctx, log);
        opens.push(open);
        // A seeded chat of a prompt and its reply streams in too few records to say anything live; the open covers it.
        const live =
          log.name.startsWith("mock:") && log.events.length < 8
            ? undefined
            : await liveRound(ctx, log, log.name === BURST_LOG);
        if (live) lives.push(live);
        console.log(
          `transcript-replay: ${log.name} (${log.events.length} records, ${rowsIn(log.events)} rows) open cls ${open.cls} ` +
            `moved ${open.moved} px (${open.movedRow})` +
            (live
              ? ` | live ${live.seconds} s cls ${live.cls} long tasks ${live.longTasks} (longest ${live.longestTaskMs} ms) ` +
                `heap +${live.heapMb} MB` +
                (log.name === BURST_LOG ? ` idle ${live.idleMsPerS} ms/s` : "")
              : ""),
        );
        for (const note of [
          ...open.shiftNotes.map((n) => `open shift: ${n}`),
          ...(live?.shiftNotes ?? []).map((n) => `live shift: ${n}`),
        ])
          if (!note.includes(" 0.0000 ")) console.log(`  ${note}`);
        for (const burst of live?.bursts ?? [])
          console.log(
            `  ${burst.kind} at ${burst.rows} rows: ${burst.msPerRecord} ms per record` +
              (burst.dom
                ? ` (${burst.dom.elements} elements, ${burst.dom.mounted} rows mounted, ${burst.dom.animations} animations)`
                : "") +
              (burst.probe
                ? ` probe per record: reads ${burst.probe.reads} forced ${burst.probe.forced} row renders ` +
                  `${burst.probe.rowRenders} content renders ${burst.probe.contentRenders}; most layout objects ` +
                  `${burst.probe.layoutObjects} restyled ${burst.probe.styled}; ms script ` +
                  `${burst.probe.phases.script} style ${burst.probe.phases.style} layout ${burst.probe.phases.layout} ` +
                  `paint ${burst.probe.phases.paint}`
                : "") +
              (burst.renders
                ? ` renders per record ${burst.renders.total}: ` +
                  Object.entries(burst.renders.byComponent)
                    .slice(0, Number(process.env.RENDERS_TOP) || 12)
                    .map(([name, count]) => `${name}=${count}`)
                    .join(" ")
                : ""),
          );
        // PROFILE_JSON=FILE writes every profiled burst's self and total times, for comparing two runs.
        if (process.env.PROFILE_JSON && live)
          fs.writeFileSync(
            process.env.PROFILE_JSON,
            JSON.stringify(
              live.bursts
                .filter((burst) => burst.selfMs)
                .map((burst) => ({
                  kind: burst.kind,
                  rows: burst.rows,
                  msPerRecord: burst.msPerRecord,
                  self: Object.fromEntries(burst.selfMs!),
                  total: Object.fromEntries(burst.totalMs ?? []),
                })),
            ),
          );
        for (const kind of BURST_KINDS) {
          const profiled = (live?.bursts ?? []).filter((burst) => burst.kind === kind && burst.selfMs);
          if (profiled.length < 2) continue;
          const [first, last] = [profiled[0]!, profiled.at(-1)!];
          console.log(`  ${kind}: self ms per record that grew from ${first.rows} rows to ${last.rows} rows`);
          for (const [fn, before, after] of grew(first.selfMs!, last.selfMs!))
            console.log(`    ${before.toFixed(3)} -> ${after.toFixed(3)}  ${fn}`);
          // And where a record's time goes at the smallest and the largest checkpoint, growing or
          // not: the smallest is the cost every chat pays, however short.
          for (const at of [first, last]) {
            console.log(`  ${kind}: most self ms per record at ${at.rows} rows`);
            for (const [fn, ms] of [...at.selfMs!.entries()].sort((a, b) => b[1] - a[1]).slice(0, 15))
              console.log(`    ${ms.toFixed(3)}  ${fn}`);
          }
          // A cost that does not grow still counts against the frame: which callers hold it at the largest checkpoint.
          console.log(`  ${kind}: most total ms per record at ${last.rows} rows`);
          for (const [fn, ms] of [...last.totalMs!.entries()].sort((a, b) => b[1] - a[1]).slice(0, 40))
            console.log(`    ${ms.toFixed(3)}  ${fn}`);
          console.log(`  ${kind}: total ms per record that grew from ${first.rows} rows to ${last.rows} rows`);
          for (const [fn, before, after] of grew(first.totalMs!, last.totalMs!, 25))
            console.log(`    ${before.toFixed(3)} -> ${after.toFixed(3)}  ${fn}`);
        }
      } catch (error) {
        failed += 1;
        console.log(`transcript-replay: ${log.name} FAILED: ${error instanceof Error ? error.message : String(error)}`);
      }
    }
    if (RENDERS)
      for (const live of lives) {
        const table = kindRenderTable(live.bursts);
        if (!table.length) continue;
        console.log(`transcript-replay: ${live.log} renders per record by kind`);
        console.log("  kind         pane  transcript  hidden-row share  pane per hidden record");
        for (const each of table)
          console.log(
            `  ${each.kind.padEnd(12)} ${String(each.pane).padStart(4)}  ${String(each.transcript).padStart(10)}  ` +
              `${String(each.hiddenShare).padStart(16)}  ${String(each.hiddenPane).padStart(22)}`,
          );
      }
    const { rows, misses } = judge(opens, lives, BURST_LOG);
    for (const each of rows) perfRow(each);
    for (const miss of misses) console.log(`transcript-replay: ${miss}`);
    if (!misses.length) console.log("transcript-replay: every budget held");
    if (failed || (STRICT && misses.length)) process.exitCode = 1;
  } finally {
    await release();
  }
}
