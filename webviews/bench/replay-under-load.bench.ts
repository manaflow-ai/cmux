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
//   bun bench/replay-under-load.bench.ts [--log FILE] [--rate 40] [--seconds 60] [--warm 5] [--out FILE] [--profile] [--history-rows N] [--hidden-page ARM]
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
const PROFILE = argv.includes("--profile");
/// --trace FILE: a Chrome trace of the measured window (toplevel tasks, style, layout, paint, GC, compile) and the CPU
/// profile beside it, as {trace, profile} JSON, for scripts/measure/replay-attribution.py to attribute every main-thread
/// task over 8 ms to its owner. Tracing costs the page time of its own, so a traced run's busy % reads high.
const TRACE = flag("--trace");
const PAINTER = flag("--painter") ?? "react";
const HIDDEN_PAGE = flag("--hidden-page") ?? "off";
/// hiddenRebuild.ts LAST_REBUILD_KEY: the hold arm stamps it far ahead, so the page's minimum gap never passes.
const LAST_REBUILD_KEY = "cmux.hiddenRebuild.at";
/// How often a hidden arm reads the main thread's task time, so a reload (which starts the counters over) loses at most
/// this much of the window.
const HIDDEN_SAMPLE_MS = 2_000;
/// --history-rows N: the chat is open on N rows already (longLog's finished turns, served in the attach), and the
/// recorded log then streams live on top of them: the "100k-row chat open under load" case. 0 (default) attaches empty.
const HISTORY_ROWS = Number(flag("--history-rows") ?? 0);
/// Fewer gaps than this in the window is no frame p95 (the goal's sensor holds the same floor, perf_sensor.py).
const MIN_FRAMES = 60;
/// frameTally.ts BUCKET_MS and BUCKETS: bucket i holds gaps in [i * 0.1, (i + 1) * 0.1) ms; BUCKETS holds 100 ms+.
const BUCKET_MS = 0.1;
const BUCKETS = 1000;
/// frameTally.ts FLUSH_MS, plus margin: the window's last gaps arrive at most this long after it closes.
const FLUSH_WAIT_MS = 6_000;
if (
  ![RATE, SECONDS, WARM].every((n) => Number.isFinite(n) && n > 0) ||
  !(Number.isInteger(HISTORY_ROWS) && HISTORY_ROWS >= 0) ||
  !["react", "dom-floor", "worker", "native"].includes(PAINTER) ||
  !["off", "rebuild", "hold"].includes(HIDDEN_PAGE)
) {
  console.error(
    "usage: bun bench/replay-under-load.bench.ts [--log FILE] [--rate 40] [--seconds 60] [--warm 5] [--out FILE] [--profile] [--trace FILE] [--painter react|dom-floor|worker|native] [--history-rows N] [--hidden-page off|rebuild|hold]",
  );
  process.exit(2);
}

/** The pane's production build into OUT, in a child process, so the build's heap is gone before the replay; throws
 * with the child's output when it fails. */
async function buildPane(out: string, unminified: boolean): Promise<void> {
  const script = `const { build } = await import("vite");
await build({ configFile: ${JSON.stringify(path.join(webviews, "vite.config.acpmux-pane.mjs"))},
  build: { outDir: ${JSON.stringify(out)}, emptyOutDir: true${unminified ? ", minify: false" : ""} }, logLevel: "error" });`;
  const child = Bun.spawn([process.execPath, "--eval", script], { cwd: webviews, stdout: "pipe", stderr: "pipe" });
  const [said, err, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
  process.stderr.write(err);
  if (code !== 0) throw new Error(`pane build exited ${code}\n${(said + err).trim().slice(-4000)}`);
}

/** p-th quantile (0..1) of a bucketed tally, in ms (pure). The overflow bucket reads as its floor, 100 ms. */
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

/** Adds one `_acpmux/perf {op:"tally"}` request's gaps into counts (pure on its input; ignores anything else). */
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
  chromium: string;
  at: string;
};

/// The renderer main thread's task time (wall) and CPU time so far, in seconds.
async function taskSeconds(cdp: CDPSession): Promise<{ task: number; cpu: number }> {
  const { metrics } = (await cdp.send("Performance.getMetrics")) as {
    metrics: { name: string; value: number }[];
  };
  const read = (name: string) => metrics.find((m) => m.name === name)?.value ?? 0;
  return { task: read("TaskDuration"), cpu: read("ThreadTime") };
}

/// `seconds` of the window's `wallMs`, as a percentage to one decimal.
function pctOfWall(seconds: number, wallMs: number): number | null {
  return wallMs > 0 ? Math.round((seconds * 1000 * 1000) / wallMs) / 10 : null;
}

/// The log with `rows` rows of finished history before it (pure): longLog's turns, then the log's records renumbered
/// after them into the history's session, so the attach serves the history and the replay streams the log live.
/// `live` is how many records the replay streams.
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
    // ---------- the stand-in acpmux: serves the session, keeps the frame tally the page sends ----------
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
            // The arm's painter counts as the reading; a tally without `painter` is the pane's.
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
    const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "replay-under-load-"));
    releases.push(() => fs.rmSync(out, { recursive: true, force: true }));
    // The build runs in a child process that exits before the replay: in this process its ~1.1 GB stayed resident
    // through the replay, and under a lane VM's 2 GiB session cap the kernel killed the bench mid-window
    // ("Killed bun bench/replay-under-load.bench.ts", error "no bench output"; 2026-11-30, 6 runs of 6 with RENDERS=1).
    if (PAINTER !== "dom-floor") await buildPane(out, PROFILE || Boolean(TRACE));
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
      // The real pane with Experiments `nativeTranscript` on, as the app's push would set it the moment the
      // pane installs its bridge (pane/paneSnapshot.ts): the Rust transcript's Worker paints the viewport.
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
      // A shipped build's scheme, as Leo's NIGHTLY names: the dev host's default `cmux-dev` turns on the dev-only
      // layout-motion audit (devMotionAudit.ts), which sampled every box each frame and was ~8% of this reading.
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

    // ---------- the replay: RATE records a second on the stand-in's clock, never waiting on a frame ----------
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
          // TRACE_INVALIDATION=1: which node's style/layout/paint change invalidated each repaint (DevTools'
          // "paint invalidation" records); off by default, since tracking them costs the renderer time itself.
          ...(process.env.TRACE_INVALIDATION === "1"
            ? ["disabled-by-default-devtools.timeline.invalidationTracking"]
            : []),
        ],
      });
    // RENDERS=1: the components React committed in the window and why each record redrew the pane (perf.ts
    // `renders`, paneSnapshot.ts `redrawCause`); counting turns the pane's perf on, so its busy is not a clean one.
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
      // A rebuild's reload starts the page's counters over: sum each stretch, a drop meaning a new document.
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
        // The trace's bytes go to the file as they came (no parse and re-stringify: a minute's trace is hundreds of
        // MB), after the profile, so replay-attribution.py reads the profile first and streams the trace's events.
        const fd = fs.openSync(TRACE, "w");
        fs.writeSync(fd, `{"profile":${JSON.stringify(profile)},"trace":`);
        fs.writeSync(fd, await browser.stopTracing());
        fs.writeSync(fd, "}");
        fs.closeSync(fd);
      }
    }
    const pageEnd = await page.evaluate(() => performance.now());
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
    // The tally's last flush (at most FLUSH_MS after the window's last frames) still counts.
    await page.waitForTimeout(FLUSH_WAIT_MS);
    measuring = false;
    const long = (await page.evaluate(
      ([from, to]) =>
        (window as unknown as { __long: { at: number; ms: number }[] }).__long.filter(
          (t) => t.at >= from && t.at <= to,
        ),
      // After a rebuild the page's clock and its long-task list started over: count the new document's whole list.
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
  } catch (error) {
    // One line with the cause: a vite build error's message starts "Build failed with 1 error:" and names the file
    // and the Babel error only on the lines after it, and the sensor keeps a log's tail, which is stack frames.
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
