// l10n-allow-file: benchmark output, not shipped UI.
// The perf goals' always-available reading: a recorded transcript replayed live into the real pane while the machine
// is loaded, read through the same always-on frame tally Leo's NIGHTLY reports (#50373: frameTally.ts, the page's
// `_acpmux/perf {op:"tally"}` sends) and the renderer main thread's task time.
//
// Leo, 2026-11-23 (relayed): "Run the #50373 frame tally against a replayed transcript in a headless nightly on a GCP
// VM with stress-ng at 4x cores, and get frame_p95_ms and renderer_main_busy_pct publishing from there on every sensor
// pass, with the [his Mac's] reading as a second series. Done when the board has a number for both goals while my
// nightly is closed."
//
// cmuxterm-hq goals/visible-frame-p95-under-load.md and goals/renderer-main-busy.md read
// `perf_sensor.leo_nightly.*`, a sample of Leo's running NIGHTLY on his Mac; when it is closed they have no
// number. This bench is their proxy: scripts/measure/replay-under-load.sh runs it under `stress-ng --cpu 4*nproc` on a
// fleet VM and NOW publishes the reading as `perf_sensor.vm_replay`.
//
// The pane is a vite build of its dev entry (vite.config.acpmux-pane.mjs, production React), in headless Chromium,
// joined to a stand-in acpmux that serves one recorded session (default the chat simulator's replay fixture,
// test/fixtures/chat-sim/replay-lane-session.ndjson, a real lane chat sanitized). The page attaches to the session
// empty and running; the stand-in then sends the log's records as `_acpmux/event`s at RATE records a second, on its
// own clock as a daemon does, never waiting on a frame. After WARM seconds the measured window opens for SECONDS:
//   frame_p95_ms            the p95 of the frame gaps the page's frame tally sent in the window (its 0.1 ms buckets;
//                           a gap of 100 ms or more is its overflow bucket and reads 100). Null with frame_p95_reason
//                           when fewer than MIN_FRAMES gaps came: the chat drew nothing to count.
//   frame_p50_ms, frame_p99_ms, frames, frames_over_50ms   the same tally's other reads
//   renderer_main_busy_pct  the renderer main thread's task time over the window's wall time (CDP TaskDuration), %
//   renderer_main_cpu_pct   the same thread's CPU time over the window's wall time (CDP ThreadTime), %. TaskDuration is
//                           wall time from a task's start to its end, so it counts the time the thread waited for a
//                           CPU inside a task: a traced run on a shared 16-core host (2026-11-28, load average 90)
//                           read 89.9% busy on 4.9% CPU, its longest task 11477 ms wall on 23 ms CPU. A cut's own
//                           work shows here; busy over CPU is how much a task waits for a CPU (cpu_wait_x)
//   cpu_wait_x              renderer_main_busy_pct / renderer_main_cpu_pct: 1 is a thread that never waits
//   long_tasks              tasks of 50 ms or more in the window, and longest_task_ms
//   records                 the records sent in the window
//   painter                 --painter ARM, who paints the viewport (bench-only A/B, support/viewportPainter.ts):
//                           react (the real pane, the default), dom-floor (a minimal main-thread page appending text
//                           nodes: the floor of any main-thread painter) or worker (the real pane plus an
//                           OffscreenCanvas painted from a dedicated Worker on its own socket and frame loop; frame_*
//                           are then the worker's frames and react_frame_p95_ms the pane's, in the same run)
//                           or native (the real pane with Experiments `nativeTranscript` on: the Rust transcript's
//                           Worker, nativeTranscript/, paints the viewport; frame_* are its frames, as for worker)
//   history_rows            --history-rows N: the rows the chat already held when it opened (0: attached empty)
//   hidden_page             --hidden-page ARM, a hidden chat page under the same replay (Leo: "Why should non visible
//                           thing even affect the renderer thread anyways?"): off (the default: the shown pane), rebuild
//                           (the page reads hidden from its first script, so hiddenRebuild.ts may reload a grown page) or
//                           hold (hidden too, but its last-rebuild stamp is in the future, so it never rebuilds). A hidden
//                           arm adds navigations, rebuild_lines (its `cmux.hiddenRebuild` console lines) and
//                           renderer_process_cpu_pct (every renderer process's CPU over the window, CDP SystemInfo, which
//                           a reload's new document or process still counts); its busy and CPU sum across reloads. Its
//                           frame_* are not a visible-frame reading: a forced-hidden headless page still draws.
// With --rows (off by default: it turns the page's acpmuxPerf counters on, which costs main-thread time, so its
// busy and frame numbers are not the sensor's), a `rows` block: per display frame, the transcript rows React drew
// (perf.ts `row:`/`content:`/`mount:` counts, read each frame through window.cmuxAcpmuxDebug.renders()) against
// the rows inside the scroller's viewport plus ROWS_MARGIN_PX (an IntersectionObserver), and the rows drawn while
// outside it by row kind and trigger (mount, content: its row data changed, frame: only its frame's props did).
// (hidden_page's quote of Leo above is the question --rows answers by count.)
//   bun bench/replay-under-load.bench.ts [--log FILE] [--rate 40] [--seconds 60] [--warm 5] [--out FILE] [--profile] [--history-rows N] [--hidden-page ARM] [--rows]
// Exit 0 with a reading (even a null frame p95, which says why), 1 when the page never attached or the run failed.
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium } from "./browsers";
import type { CDPSession } from "playwright";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import { parseLog, type ReplayLog, longLog, rowsIn } from "./replayLogs";
import { printProfile, type CpuProfile } from "./support/profile";
import { sharedPaneDir } from "./support/sharedBuilds";
import { DOM_FLOOR_HTML, PAINTER_WORKER_JS, workerOverlay } from "./support/viewportPainter";

const argv = process.argv.slice(2);
const flag = (name: string) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
const webviews = path.resolve(import.meta.dir, "..");
const LOG_FILE = flag("--log") ?? path.join(webviews, "test/fixtures/chat-sim/replay-lane-session.ndjson");
/// Records a second the stand-in sends: a streaming agent's token and tool updates come about this fast.
const RATE = Number(flag("--rate") ?? 40);
const SECONDS = Number(flag("--seconds") ?? 60);
const WARM = Number(flag("--warm") ?? 5);
const OUT = flag("--out");
const ROWS = argv.includes("--rows");
/// Rows this far above or below the scroller's viewport still count as visible (an overscan's worth).
const ROWS_MARGIN_PX = 200;
const PROFILE = argv.includes("--profile");
/// --trace FILE: writes {trace, profile} JSON (Chrome trace of the measured window plus CPU profile) for
/// scripts/measure/replay-attribution.py to attribute main-thread tasks over 8 ms. Tracing costs page time, so busy % reads high.
const TRACE = flag("--trace");
const PAINTER = flag("--painter") ?? "react";
const HIDDEN_PAGE = flag("--hidden-page") ?? "off";
/// hiddenRebuild.ts LAST_REBUILD_KEY: the hold arm stamps it far ahead so the minimum gap never passes.
const LAST_REBUILD_KEY = "cmux.hiddenRebuild.at";
/// How often a hidden arm reads main-thread task time; a reload resets the counters, losing at most this much.
const HIDDEN_SAMPLE_MS = 2_000;
/// --history-rows N: chat opens with N rows already (longLog's finished turns, served in the attach), then the
/// recorded log streams live on top: the "100k-row chat open under load" case. 0 attaches empty.
const HISTORY_ROWS = Number(flag("--history-rows") ?? 0);
/// Fewer gaps than this is no frame p95 (same floor as the goal's sensor, perf_sensor.py).
const MIN_FRAMES = 60;
/// frameTally.ts BUCKET_MS and BUCKETS: bucket i holds gaps in [i * 0.1, (i + 1) * 0.1) ms; BUCKETS holds 100 ms+.
const BUCKET_MS = 0.1;
const BUCKETS = 1000;
/// frameTally.ts FLUSH_MS plus margin: the last gaps arrive at most this long after the window closes.
const FLUSH_WAIT_MS = 6_000;
if (
  ![RATE, SECONDS, WARM].every((n) => Number.isFinite(n) && n > 0) ||
  !(Number.isInteger(HISTORY_ROWS) && HISTORY_ROWS >= 0) ||
  !["react", "dom-floor", "worker", "native"].includes(PAINTER) ||
  !["off", "rebuild", "hold"].includes(HIDDEN_PAGE) ||
  // --rows drains cmuxAcpmuxDebug.renders() every frame, so RENDERS=1's window totals would read near zero.
  (ROWS && process.env.RENDERS === "1") ||
  // A rebuild reloads the page, which starts the row probe over with measurement off.
  (ROWS && HIDDEN_PAGE === "rebuild")
) {
  console.error(
    "usage: bun bench/replay-under-load.bench.ts [--log FILE] [--rate 40] [--seconds 60] [--warm 5] [--out FILE] [--profile] [--trace FILE] [--painter react|dom-floor|worker|native] [--history-rows N] [--hidden-page off|rebuild|hold] [--rows] (--rows combines with neither RENDERS=1 nor --hidden-page rebuild)",
  );
  process.exit(2);
}

/** p-th quantile (0..1) of a bucketed tally, in ms (pure). Overflow bucket reads as 100 ms. */
export function quantile(counts: Map<number, number>, p: number): number | null {
  const total = [...counts.values()].reduce((sum, n) => sum + n, 0);
  if (total === 0) return null;
  const rank = Math.ceil(p * total);
  let seen = 0;
  for (const index of [...counts.keys()].sort((a, b) => a - b)) {
    seen += counts.get(index)!;
    if (seen >= rank) return Math.round(Math.min(index, BUCKETS) * BUCKET_MS * 10) / 10;
  }
  return null;
}

type RowFrameSample = { touched: number; visible: number; offscreen: number };
export type RowsReading = {
  margin_px: number;
  frames: number;
  frames_touching: number;
  rows_touched_p50: number | null;
  rows_touched_p95: number | null;
  rows_visible_p50: number | null;
  rows_visible_p95: number | null;
  rows_mounted_p95: number | null;
  /// Over the frames that drew any row: per-frame touched/visible.
  touched_over_visible_p50: number | null;
  touched_over_visible_p95: number | null;
  rows_touched_total: number;
  rows_touched_offscreen_total: number;
  /// "kind:trigger" -> offscreen row draws, most first.
  offscreen_by_kind_trigger: Record<string, number>;
  /// The window's other render counters (perf.ts `renders` past the rows), most first.
  other_renders_top: Record<string, number>;
  reason: string | null;
};

/** Nearest-rank p-th quantile (0..1) of plain numbers (pure); null when empty. */
export function plainQuantile(values: number[], p: number): number | null {
  if (values.length === 0) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.max(0, Math.ceil(p * sorted.length) - 1)]!;
}

/** The --rows block from the page's per-frame samples (pure). */
export function rowsReading(
  samples: (RowFrameSample & { mounted: number })[],
  offscreen: Record<string, number>,
  other: Record<string, number>,
  reason: string | null,
): RowsReading {
  const touching = samples.filter((s) => s.touched > 0);
  const ratios = touching.filter((s) => s.visible > 0).map((s) => s.touched / s.visible);
  const round = (n: number | null) => (n === null ? null : Math.round(n * 100) / 100);
  const top = (m: Record<string, number>, n: number) =>
    Object.fromEntries(
      Object.entries(m)
        .sort((a, b) => b[1] - a[1])
        .slice(0, n),
    );
  return {
    margin_px: ROWS_MARGIN_PX,
    frames: samples.length,
    frames_touching: touching.length,
    rows_touched_p50: plainQuantile(
      touching.map((s) => s.touched),
      0.5,
    ),
    rows_touched_p95: plainQuantile(
      touching.map((s) => s.touched),
      0.95,
    ),
    rows_visible_p50: plainQuantile(
      samples.map((s) => s.visible),
      0.5,
    ),
    rows_visible_p95: plainQuantile(
      samples.map((s) => s.visible),
      0.95,
    ),
    rows_mounted_p95: plainQuantile(
      samples.map((s) => s.mounted),
      0.95,
    ),
    touched_over_visible_p50: round(plainQuantile(ratios, 0.5)),
    touched_over_visible_p95: round(plainQuantile(ratios, 0.95)),
    rows_touched_total: samples.reduce((sum, s) => sum + s.touched, 0),
    rows_touched_offscreen_total: samples.reduce((sum, s) => sum + s.offscreen, 0),
    offscreen_by_kind_trigger: top(offscreen, 12),
    other_renders_top: top(other, 12),
    reason,
  };
}

/** Adds one `_acpmux/perf {op:"tally"}` request's gaps into counts (pure; ignores other input). */
export function addTally(counts: Map<number, number>, params: unknown): number {
  const p = params as {
    op?: unknown;
    bucketMs?: unknown;
    gaps?: unknown;
  } | null;
  if (!p || p.op !== "tally" || p.bucketMs !== BUCKET_MS || !Array.isArray(p.gaps)) return 0;
  let added = 0;
  for (const pair of p.gaps) {
    if (!Array.isArray(pair) || pair.length !== 2) continue;
    const [index, count] = pair as [unknown, unknown];
    if (!Number.isInteger(index) || !Number.isInteger(count) || (index as number) < 0 || (count as number) <= 0)
      continue;
    const at = Math.min(BUCKETS, index as number);
    counts.set(at, (counts.get(at) ?? 0) + (count as number));
    added += count as number;
  }
  return added;
}

type Reading = {
  schema: "replay-under-load/v1";
  scenario: string;
  log: string;
  log_records: number;
  history_rows: number;
  rate: number;
  seconds: number;
  records: number;
  painter: string;
  hidden_page: string;
  navigations?: number;
  rebuild_lines?: number;
  renderer_process_cpu_pct?: number | null;
  react_frame_p95_ms?: number | null;
  frames: number;
  frame_p50_ms: number | null;
  frame_p95_ms: number | null;
  frame_p99_ms: number | null;
  frames_over_50ms: number;
  frame_p95_reason: string | null;
  frame_p95_source: "frame_tally";
  renderer_main_busy_pct: number | null;
  renderer_main_cpu_pct: number | null;
  cpu_wait_x: number | null;
  long_tasks: number;
  longest_task_ms: number;
  rows?: RowsReading;
  chromium: string;
  at: string;
};

async function taskSeconds(cdp: CDPSession): Promise<{ task: number; cpu: number }> {
  const { metrics } = (await cdp.send("Performance.getMetrics")) as {
    metrics: { name: string; value: number }[];
  };
  const read = (name: string) => metrics.find((m) => m.name === name)?.value ?? 0;
  return { task: read("TaskDuration"), cpu: read("ThreadTime") };
}

function pctOfWall(seconds: number, wallMs: number): number | null {
  return wallMs > 0 ? Math.round((seconds * 1000 * 1000) / wallMs) / 10 : null;
}

/// The log preceded by `rows` rows of finished history (pure): longLog's turns, then the log's records renumbered
/// into the history's session. `live` is how many records the replay streams.
export function withHistory(log: ReplayLog, rows: number): ReplayLog & { live: number } {
  if (rows <= 0) return { ...log, live: log.events.length };
  const sample = longLog({ turns: 200, checkpoints: [] });
  const perTurn = rowsIn(sample.events) / 200;
  let base = longLog({ turns: Math.ceil(rows / perTurn), checkpoints: [] });
  for (let turns = Math.ceil(rows / perTurn); rowsIn(base.events) < rows; turns += Math.ceil(turns / 50))
    base = longLog({ turns, checkpoints: [] });
  const offset = base.events.length;
  const lastAt = base.events[offset - 1]?.at ?? 0;
  const firstAt = log.events[0]?.at ?? 0;
  const live = log.events.map((event, index) => ({
    ...event,
    sessionId: base.sessionId,
    seq: offset + index + 1,
    at: lastAt + 60_000 + (event.at - firstAt),
    msg:
      event.msg && typeof event.msg === "object" && "params" in (event.msg as Record<string, unknown>)
        ? JSON.parse(
            JSON.stringify(event.msg).replaceAll(JSON.stringify(log.sessionId), JSON.stringify(base.sessionId)),
          )
        : event.msg,
  }));
  return { ...base, name: `${log.name} after ${rows} rows`, events: [...base.events, ...live], live: live.length };
}

async function run(): Promise<Reading> {
  const log = withHistory(parseLog(path.basename(LOG_FILE), fs.readFileSync(LOG_FILE, "utf8")), HISTORY_ROWS);
  const history = log.events.length - log.live;
  const releases: (() => unknown)[] = [];
  try {
    // ---------- stand-in acpmux: serves the session, keeps the page's frame tally ----------
    let served = history;
    let status = "running";
    // Every attached socket gets the records: the worker arm's painter attaches beside the pane.
    const sockets = new Set<{ send(data: string): void }>();
    let measuring = false;
    const counts = new Map<number, number>();
    /// The pane's own tally in the worker arm (frame_* there are the worker's).
    const paneCounts = new Map<number, number>();
    const summary = () => ({
      ...log.summary,
      status,
      steering: true,
      queuePaused: false,
      queued: 0,
      queue: [],
      turnCount: log.events.filter((event) => event.kind === "user_message").length,
      updatedAt: log.events[Math.max(0, served - 1)]?.at ?? Date.now(),
    });
    const answer = (method: string): unknown => {
      switch (method) {
        case "initialize":
          return {
            protocolVersion: 1,
            _meta: {
              acpmux: { origin: "local", extensions: [], operations: [] },
            },
          };
        case "_acpmux/watch":
          return { sessions: [summary()] };
        case "_acpmux/attach":
          return {
            session: summary(),
            lastSeq: log.events[served - 1]?.seq ?? 0,
            events: log.events.slice(0, served),
          };
        case "_acpmux/events":
          return {
            events: [],
            hasMore: false,
            lastSeq: log.events[served - 1]?.seq ?? 0,
          };
        default:
          return null;
      }
    };
    const daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        // A --history-rows attach answer is one message of hundreds of MB (Bun's default cap is 16 MB).
        maxPayloadLength: 1 << 30,
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as {
            id?: number;
            method: string;
            params?: unknown;
          };
          if (message.method === "_acpmux/attach") sockets.add(ws);
          if (message.method === "_acpmux/perf" && measuring) {
            // The arm's painter is the reading; a tally without `painter` is the pane's.
            const by = (message.params as { painter?: string } | null)?.painter ?? "react";
            if (by === PAINTER) addTally(counts, message.params);
            else if (by === "react") addTally(paneCounts, message.params);
          }
          if (message.id !== undefined)
            ws.send(
              JSON.stringify({
                jsonrpc: "2.0",
                id: message.id,
                result: answer(message.method),
              }),
            );
        },
      },
    });
    releases.push(() => daemon.stop(true));
    const emit = (event: EventRecord) => {
      const text = JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/event",
        params: event,
      });
      for (const ws of sockets) ws.send(text);
    };

    // ---------- the pane, built as production React ----------
    const prebuilt = PAINTER !== "dom-floor" ? sharedPaneDir({ variant: Boolean(PROFILE || TRACE) }) : undefined;
    const out = prebuilt ?? fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "replay-under-load-"));
    if (!prebuilt) releases.push(() => fs.rmSync(out, { recursive: true, force: true }));
    if (PAINTER !== "dom-floor" && !prebuilt) {
      const { build } = await import("vite");
      await build({
        configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
        build: {
          outDir: out,
          emptyOutDir: true,
          ...(PROFILE || TRACE ? { minify: false } : {}),
        },
        logLevel: "error",
      });
    }
    const statics = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        const pathname = new URL(request.url).pathname;
        if (pathname === "/__painter-worker.js")
          return new Response(PAINTER_WORKER_JS, {
            headers: { "content-type": "text/javascript" },
          });
        if (pathname === "/__painter-dom.html")
          return new Response(DOM_FLOOR_HTML, {
            headers: { "content-type": "text/html" },
          });
        const file = Bun.file(path.join(out, pathname === "/" ? "index.html" : pathname));
        return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
      },
    });
    releases.push(() => statics.stop(true));
    const browser = await chromium.launch({ headless: true });
    releases.push(() => browser.close());
    const page = await browser.newPage({
      viewport: { width: 900, height: 700 },
    });
    await page.addInitScript(() => {
      const w = window as unknown as { __long: { at: number; ms: number }[] };
      w.__long = [];
      new PerformanceObserver((list) => {
        for (const entry of list.getEntries()) w.__long.push({ at: entry.startTime, ms: entry.duration });
      }).observe({ type: "longtask", buffered: true });
    });
    if (ROWS)
      await page.addInitScript((margin: number) => {
        type Probe = {
          on: boolean;
          samples: { touched: number; visible: number; offscreen: number; mounted: number }[];
          offscreen: Record<string, number>;
          other: Record<string, number>;
          reason: string | null;
        };
        const w = window as unknown as {
          __rows: Probe;
          cmuxAcpmuxDebug?: { renders(): Record<string, number> };
        };
        const probe: Probe = { on: false, samples: [], offscreen: {}, other: {}, reason: null };
        w.__rows = probe;
        const visible = new Set<string>();
        let io: IntersectionObserver | undefined;
        let root: Element | null = null;
        const watch = (node: Node) => {
          if (!(node instanceof Element) || !io) return;
          if (node.matches(".acpmux-row")) io.observe(node);
          for (const row of node.querySelectorAll(".acpmux-row")) io.observe(row);
        };
        new MutationObserver((list) => {
          const scroller = document.querySelector(".acpmux-scroll");
          if (scroller && scroller !== root) {
            root = scroller;
            io?.disconnect();
            visible.clear();
            io = new IntersectionObserver(
              (entries) => {
                for (const entry of entries) {
                  const id = (entry.target as HTMLElement).dataset.rowId;
                  if (!id) continue;
                  if (entry.isIntersecting) visible.add(id);
                  else visible.delete(id);
                }
              },
              { root: scroller, rootMargin: `${margin}px 0px` },
            );
            watch(scroller);
            return;
          }
          for (const record of list) for (const node of record.addedNodes) watch(node);
        }).observe(document, { childList: true, subtree: true });
        const kindOf = (id: string) => {
          const node = document.querySelector(`.acpmux-row[data-row-id="${CSS.escape(id)}"]`);
          const kind = node
            ? [...node.classList].find((c) => c.startsWith("acpmux-") && !c.startsWith("acpmux-row"))
            : undefined;
          return kind ? kind.slice("acpmux-".length) : node ? "row" : "unmounted";
        };
        const frame = () => {
          requestAnimationFrame(frame);
          if (!probe.on) return;
          const debug = w.cmuxAcpmuxDebug;
          if (!debug?.renders) {
            probe.reason = "the page has no cmuxAcpmuxDebug.renders()";
            return;
          }
          const counts = debug.renders();
          const touched = new Map<string, Set<string>>();
          for (const [key, n] of Object.entries(counts)) {
            const at = key.indexOf(":");
            const what = at > 0 ? key.slice(0, at) : "";
            if (what === "row" || what === "content" || what === "mount" || what === "frame") {
              const id = key.slice(at + 1);
              if (!touched.has(id)) touched.set(id, new Set());
              touched.get(id)!.add(what);
            } else if (!key.startsWith("remount:")) probe.other[key] = (probe.other[key] ?? 0) + n;
          }
          let offscreen = 0;
          for (const [id, whats] of touched) {
            if (visible.has(id)) continue;
            offscreen += 1;
            const trigger = whats.has("mount") ? "mount" : whats.has("content") ? "content" : "frame";
            const key = `${kindOf(id)}:${trigger}`;
            probe.offscreen[key] = (probe.offscreen[key] ?? 0) + 1;
          }
          probe.samples.push({
            touched: touched.size,
            visible: visible.size,
            offscreen,
            mounted: document.querySelectorAll(".acpmux-row").length,
          });
        };
        requestAnimationFrame(frame);
      }, ROWS_MARGIN_PX);
    let navigations = 0;
    let rebuildLines = 0;
    let browserCdp: CDPSession | undefined;
    if (HIDDEN_PAGE !== "off") {
      await page.addInitScript(
        ({ hold, key }) => {
          Object.defineProperty(Document.prototype, "visibilityState", { get: () => "hidden", configurable: true });
          Object.defineProperty(Document.prototype, "hidden", { get: () => true, configurable: true });
          if (hold) sessionStorage.setItem(key, String(9e15));
        },
        { hold: HIDDEN_PAGE === "hold", key: LAST_REBUILD_KEY },
      );
      page.on("framenavigated", (frame) => {
        if (frame === page.mainFrame() && measuring) navigations++;
      });
      page.on("console", (m) => {
        if (measuring && m.text().includes("cmux.hiddenRebuild")) rebuildLines++;
      });
      browserCdp = await browser.newBrowserCDPSession();
    }
    const rendererCpu = async () => {
      if (!browserCdp) return 0;
      const { processInfo } = (await browserCdp.send("SystemInfo.getProcessInfo")) as {
        processInfo: { type: string; cpuTime: number }[];
      };
      return processInfo.filter((p) => p.type === "renderer").reduce((sum, p) => sum + p.cpuTime, 0);
    };
    const cdp = await page.context().newCDPSession(page);
    await cdp.send("Performance.enable");
    if (PROFILE || TRACE) {
      await cdp.send("Profiler.enable");
      await cdp.send("Profiler.setSamplingInterval", { interval: 200 });
      await cdp.send("Profiler.start");
    }
    const endpoint = `ws://127.0.0.1:${daemon.port}/`;
    if (PAINTER === "native")
      // Real pane with Experiments `nativeTranscript` on, as the app's push sets it when the pane installs its bridge
      // (pane/paneSnapshot.ts): the Rust transcript's Worker paints the viewport.
      await page.addInitScript(() => {
        let bridge: { applyExperiments?: (value: unknown) => void } | undefined;
        Object.defineProperty(window, "cmuxAcpmuxBridge", {
          configurable: true,
          get: () => bridge,
          set: (value: typeof bridge) => {
            bridge = value;
            value?.applyExperiments?.({ nativeTranscript: true });
          },
        });
      });
    if (PAINTER === "worker")
      await page.addInitScript(workerOverlay, {
        endpoint,
        session: log.sessionId,
      });
    const url =
      `http://127.0.0.1:${statics.port}/${PAINTER === "dom-floor" ? "__painter-dom.html" : ""}#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}` +
      `&token=t&session=${encodeURIComponent(log.sessionId)}` +
      // Shipped-build scheme, as Leo's NIGHTLY names: the dev default `cmux-dev` enables the dev-only layout-motion
      // audit (devMotionAudit.ts), ~8% of this reading.
      `&scheme=cmux` +
      (PAINTER === "native" ? "&nativeTally=1" : "");
    const consoleTail: string[] = [];
    page.on("console", (m) => consoleTail.push(`${m.type()}: ${m.text()}`.slice(0, 300)));
    page.on("pageerror", (e) => consoleTail.push(`pageerror: ${e.message}`.slice(0, 300)));
    page.on("response", (r) => {
      if (r.status() >= 400) consoleTail.push(`http ${r.status()}: ${r.url()}`.slice(0, 300));
    });
    page.on("websocket", (ws) => {
      consoleTail.push(`ws open: ${ws.url()}`.slice(0, 200));
      ws.on("close", () => consoleTail.push("ws closed"));
      ws.on("socketerror", (e) => consoleTail.push(`ws error: ${e}`.slice(0, 200)));
    });
    await page.goto(url);
    try {
      await page.locator(PAINTER === "dom-floor" ? "#painter" : ".acpmux-scroll").waitFor({ timeout: 120_000 });
    } catch (error) {
      const body = (await page.evaluate(() => document.body?.innerText ?? "")).slice(0, 400);
      throw new Error(
        `the pane never drew its transcript: ${String(error).split("\n")[0]}; page: ${JSON.stringify(body)}; console: ${consoleTail.slice(-8).join(" | ")}`,
      );
    }
    const want = PAINTER === "worker" || PAINTER === "native" ? 2 : 1;
    const attachStart = Date.now();
    for (let tries = 0; sockets.size < want && tries < 600; tries++) await page.waitForTimeout(50);
    if (sockets.size < want)
      throw new Error(
        `${log.name}: the pane never attached (${sockets.size}/${want} sockets after ${Date.now() - attachStart} ms); console: ${consoleTail.slice(-8).join(" | ")}`,
      );

    // ---------- replay: RATE records a second on the stand-in's clock, never waiting on a frame ----------
    let sent = 0;
    const tickMs = 25;
    const perTick = RATE * (tickMs / 1000);
    let owed = 0;
    const timer = setInterval(() => {
      owed += perTick;
      while (owed >= 1 && served < log.events.length) {
        owed -= 1;
        emit(log.events[served++]!);
        if (measuring) sent += 1;
      }
    }, tickMs);
    releases.push(() => clearInterval(timer));
    await page.waitForTimeout(WARM * 1000);
    if (served >= log.events.length) throw new Error(`${log.name}: the log ran out in the warm-up; lower --rate`);
    measuring = true;
    if (ROWS)
      await page.evaluate(() => {
        const w = window as unknown as {
          __rows: { on: boolean };
          cmuxAcpmuxDebug?: { renders(): Record<string, number> };
        };
        w.cmuxAcpmuxDebug?.renders(); // from zero, and measurement on
        w.__rows.on = true;
      });
    if (TRACE)
      await browser.startTracing(page, {
        categories: [
          "toplevel",
          "devtools.timeline",
          "disabled-by-default-devtools.timeline",
          "v8",
          "v8.execute",
          "blink.user_timing",
          "disabled-by-default-v8.gc",
          // TRACE_INVALIDATION=1: which node's change invalidated each repaint (DevTools "paint invalidation");
          // off by default since tracking costs renderer time.
          ...(process.env.TRACE_INVALIDATION === "1"
            ? ["disabled-by-default-devtools.timeline.invalidationTracking"]
            : []),
        ],
      });
    // RENDERS=1: components React committed in the window and why each record redrew the pane (perf.ts `renders`,
    // paneSnapshot.ts `redrawCause`); turns the pane's perf on, so busy is not clean.
    const RENDERS = process.env.RENDERS === "1";
    if (RENDERS) await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.());
    const pageStart = await page.evaluate(() => performance.now());
    const taskBefore = await taskSeconds(cdp);
    const procBefore = await rendererCpu();
    const wallBefore = performance.now();
    let taskAfter: { task: number; cpu: number };
    if (HIDDEN_PAGE === "off") {
      await page.waitForTimeout(SECONDS * 1000);
      taskAfter = await taskSeconds(cdp);
    } else {
      // A rebuild's reload resets the page's counters: sum each stretch; a drop means a new document.
      const sum = { task: taskBefore.task, cpu: taskBefore.cpu };
      let last = taskBefore;
      while (performance.now() - wallBefore < SECONDS * 1000) {
        await page.waitForTimeout(Math.min(HIDDEN_SAMPLE_MS, SECONDS * 1000 - (performance.now() - wallBefore)));
        let now: { task: number; cpu: number };
        try {
          now = await taskSeconds(cdp);
        } catch {
          continue; // mid-navigation
        }
        const fresh = now.task < last.task;
        sum.task += fresh ? now.task : now.task - last.task;
        sum.cpu += fresh ? now.cpu : now.cpu - last.cpu;
        last = now;
      }
      taskAfter = sum;
    }
    const wallMs = performance.now() - wallBefore;
    const procAfter = await rendererCpu();
    if (PROFILE || TRACE) {
      const profile = ((await cdp.send("Profiler.stop")) as { profile: CpuProfile }).profile;
      if (PROFILE) printProfile(profile, "replay", wallMs);
      if (TRACE) {
        // Trace bytes are written as they came (a minute's trace is hundreds of MB), after the profile, so
        // replay-attribution.py reads the profile first, then streams the trace events.
        const fd = fs.openSync(TRACE, "w");
        fs.writeSync(fd, `{"profile":${JSON.stringify(profile)},"trace":`);
        fs.writeSync(fd, await browser.stopTracing());
        fs.writeSync(fd, "}");
        fs.closeSync(fd);
      }
    }
    const pageEnd = await page.evaluate(() => performance.now());
    const rowsProbe = ROWS
      ? ((await page.evaluate(() => {
          const probe = (window as unknown as { __rows: { on: boolean } }).__rows;
          probe.on = false;
          return probe;
        })) as unknown as {
          samples: (RowFrameSample & { mounted: number })[];
          offscreen: Record<string, number>;
          other: Record<string, number>;
          reason: string | null;
        })
      : undefined;
    if (RENDERS) {
      const counts = (await page.evaluate(() => (window as any).cmuxAcpmuxDebug?.renders?.() ?? {})) as Record<
        string,
        number
      >;
      const top = Object.entries(counts)
        .filter(([name]) => !name.startsWith("row:") && !name.startsWith("content:") && !name.startsWith("mount:"))
        .sort((x, y) => y[1] - x[1])
        .filter(([name], i) => i < 40 || name.startsWith("miss:"));
      console.log(`renders in the window (${sent} records sent; top 40, then every miss:):`);
      for (const [name, count] of top) console.log(`  ${String(count).padStart(6)}  ${name}`);
    }
    clearInterval(timer);
    // The tally's last flush (at most FLUSH_MS after the last frames) still counts.
    await page.waitForTimeout(FLUSH_WAIT_MS);
    measuring = false;
    const long = (await page.evaluate(
      ([from, to]) =>
        (window as unknown as { __long: { at: number; ms: number }[] }).__long.filter(
          (t) => t.at >= from && t.at <= to,
        ),
      // After a rebuild the page's clock and long-task list restart: count the new document's whole list.
      [navigations > 0 ? 0 : pageStart, pageEnd] as const,
    )) as { at: number; ms: number }[];
    const frames = [...counts.values()].reduce((sum, n) => sum + n, 0);
    const over50 = [...counts.entries()].reduce((sum, [index, n]) => sum + (index * BUCKET_MS >= 50 ? n : 0), 0);
    const enough = frames >= MIN_FRAMES;
    const busyPct = pctOfWall(taskAfter.task - taskBefore.task, wallMs);
    const cpuPct = pctOfWall(taskAfter.cpu - taskBefore.cpu, wallMs);
    return {
      schema: "replay-under-load/v1",
      scenario: `replay ${log.name} at ${RATE} records/s, ${SECONDS} s window${PAINTER === "react" ? "" : `, painter ${PAINTER}`}${HIDDEN_PAGE === "off" ? "" : `, hidden page ${HIDDEN_PAGE}`}`,
      log: log.name,
      log_records: log.events.length - history,
      history_rows: HISTORY_ROWS > 0 ? rowsIn(log.events, history) : 0,
      rate: RATE,
      seconds: SECONDS,
      records: sent,
      painter: PAINTER,
      hidden_page: HIDDEN_PAGE,
      ...(HIDDEN_PAGE === "off"
        ? {}
        : {
            navigations,
            rebuild_lines: rebuildLines,
            renderer_process_cpu_pct: pctOfWall(procAfter - procBefore, wallMs),
          }),
      ...(PAINTER === "worker" || PAINTER === "native" ? { react_frame_p95_ms: quantile(paneCounts, 0.95) } : {}),
      frames,
      frame_p50_ms: quantile(counts, 0.5),
      frame_p95_ms: enough ? quantile(counts, 0.95) : null,
      frame_p99_ms: quantile(counts, 0.99),
      frames_over_50ms: over50,
      frame_p95_reason: enough
        ? null
        : `${frames} frames in the window, under ${MIN_FRAMES}: the chat drew too little to count`,
      frame_p95_source: "frame_tally",
      renderer_main_busy_pct: busyPct,
      renderer_main_cpu_pct: cpuPct,
      cpu_wait_x: busyPct !== null && cpuPct ? Math.round((busyPct / cpuPct) * 10) / 10 : null,
      long_tasks: long.length,
      longest_task_ms: Math.round(Math.max(0, ...long.map((t) => t.ms))),
      ...(rowsProbe
        ? { rows: rowsReading(rowsProbe.samples, rowsProbe.offscreen, rowsProbe.other, rowsProbe.reason) }
        : {}),
      chromium: browser.version(),
      at: new Date().toISOString().replace(/\.\d+Z$/, "Z"),
    };
  } finally {
    for (const stop of releases.reverse()) {
      try {
        await stop();
      } catch {
        // Release the rest.
      }
    }
  }
}

if (import.meta.main) {
  try {
    const reading = await run();
    const text = JSON.stringify(reading, null, 1);
    if (OUT) fs.writeFileSync(OUT, `${text}\n`);
    console.log(text);
    console.log(
      `replay-under-load: frame p95 ${reading.frame_p95_ms ?? "null"} ms over ${reading.frames} frames, renderer main ` +
        `${reading.renderer_main_busy_pct ?? "null"}% busy on ${reading.renderer_main_cpu_pct ?? "null"}% CPU, ${reading.records} records in ${reading.seconds} s`,
    );
    if (reading.rows)
      console.log(
        `replay-under-load: rows touched p95 ${reading.rows.rows_touched_p95} vs visible p95 ` +
          `${reading.rows.rows_visible_p95} (touched/visible p95 ${reading.rows.touched_over_visible_p95}), ` +
          `${reading.rows.rows_touched_offscreen_total} of ${reading.rows.rows_touched_total} row draws offscreen`,
      );
  } catch (error) {
    // One-line cause: a vite build error's message starts "Build failed with 1 error:" and names the file and Babel
    // error only afterward, while the sensor keeps a log's tail (stack frames).
    const message = error instanceof Error ? error.message : String(error);
    const cause = message
      .split("\n")
      .map((line) => line.trim())
      .filter(Boolean)
      .slice(0, 3)
      .join(" | ");
    console.error(`replay-under-load: FAILED: ${cause.slice(0, 500)}`);
    if (message.includes("\n")) console.error(message);
    process.exitCode = 1;
  }
}
