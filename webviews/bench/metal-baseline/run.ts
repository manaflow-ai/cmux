// l10n-allow-file: benchmark output, not shipped UI.
// The old Mac agent-chat transcript, measured on the shared Metal-transcript fixtures: the "before" half of the
// old-vs-Metal comparison. macOS only (a real WKWebView and headed Chrome in shown windows; run it on a Mac with a
// GUI session, ideally on a 120 Hz main display).
//
// Each fixture (fixtureRecords.ts) is served by a stand-in acpmux that pages it as acpmux does (server.ts) to the
// production pane build, opened at 1440x900 in each engine:
//   webkit    wk-driver.swift: a WKWebView at the display's full rate (the app's agent pane on WebKit);
//   chromium  installed Google Chrome, headed, through Playwright (the app's default: the agent chat shows in
//             cmux's own Chromium, AgentPaneTunables.chromium, when the browser engine is Chromium).
// Phases (probe.js does the page side):
//   open             navigation to the newest row's first rendered frame (OPEN_RUNS loads, median), frames meanwhile;
//                    renderer footprint once it settles.
//   fling            bottom to top then top to bottom at FLING_VELOCITY px/s (scrollTop each frame, step from the
//                    frame's time), each direction at most FLING_MS; per frame interval and blank (viewport px with no
//                    mounted row after the frame rendered).
//   stream-30cps     a new turn whose reply streams STREAM_SLOW_BYTES every 33 ms, viewport pinned to the bottom.
//   stream-firehose  2 KB every 8 ms (about one 120 Hz frame), pinned.
//   stream-reading   firehose while the reader sits two viewports up: how far the read row moves (anchor).
// Renderer footprint after the streams. --profile adds profiles (WebKit: `sample` of the WebContent process,
// bucketed by profileBuckets.ts; Chromium: a DevTools trace and CPU profile of the renderer). --media records
// flings and streams (PNG frames, then ffmpeg) and stills of each content type, light and dark, into OUT/media.
//
//   bun bench/metal-baseline/run.ts [--out=DIR] [--engines=webkit,chromium] [--profile] [--media] [FIXTURE ...]
//   (FIXTURE: mixed-1k mixed-10k mixed-100k markdown-huge[:BYTES] diff-huge code-huge; wk-driver.swift is compiled
//   with swiftc unless --wk-driver=PATH names a built one). On a fleet display worker at 120 Hz:
//   cmux-ci run --class exclusive --measurement --label measure --label gui-session-v1 \
//     --script scripts/measure/webviews-bench-120hz.sh --ref SHA --arg=bench/metal-baseline/run.ts \
//     --arg=--artifact=artifacts/metal-baseline.tgz --arg=mixed-10k --artifact artifacts/metal-baseline.tgz
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { Browser, BrowserContext, CDPSession, Page } from "playwright";
import { chromium } from "../browsers";
import { sourceMapper } from "../sourceMapper";
import { loadItems, toRecords } from "./fixtureRecords";
import { bucketSample, type Buckets } from "./profileBuckets";
import { buildPane, serveChat, type StreamMode } from "./server";

// Options: `--name=value` arguments (a fleet step passes arguments, not variables), else the variables of the
// same name in upper case (`--fling-ms=9000` or FLING_MS=9000); every other argument is a fixture.
const flags = new Map(
  process.argv
    .slice(2)
    .filter((arg) => arg.startsWith("--"))
    .map((arg) => {
      const [key, ...rest] = arg.slice(2).split("=");
      return [key!.toUpperCase().replaceAll("-", "_"), rest.length ? rest.join("=") : "1"] as const;
    }),
);
const opt = (name: string, fallback: string) => flags.get(name) ?? process.env[name] ?? fallback;
const ARTIFACT = opt("ARTIFACT", "");
const OUT = opt("OUT", ARTIFACT ? path.resolve(import.meta.dir, "../../../artifacts/metal-baseline") : fs.mkdtempSync(path.join(os.tmpdir(), "metal-baseline-")));
const ENGINES = opt("ENGINES", "webkit,chromium").split(",");
let WK_DRIVER = opt("WK_DRIVER", "");
const WIDTH = 1440;
const HEIGHT = 900;
const OPEN_RUNS = Number(opt("OPEN_RUNS", "2"));
const FLING_VELOCITY = Number(opt("FLING_VELOCITY", "24000"));
const FLING_MS = Number(opt("FLING_MS", "15000"));
const STREAM_S = Number(opt("STREAM_S", "10"));
// The firehose runs shorter: at 2 KB every 8 ms the page falls minutes behind the socket (see catchUpMs).
const FIREHOSE_S = Number(opt("FIREHOSE_S", "5"));
const STREAM_SLOW_BYTES = Number(opt("STREAM_SLOW_BYTES", "40"));
const PROFILE = opt("PROFILE", "0") === "1";
const PROFILE_FIXTURES = opt("PROFILE_FIXTURES", "mixed-10k,markdown-huge").split(",");
const MEDIA = flags.has("MEDIA") || process.env.MEDIA ? path.join(OUT, "media") : undefined;
const PHASES = new Set(opt("PHASES", "open,fling,stream").split(","));
const OPEN_TIMEOUT_MS = Number(opt("OPEN_TIMEOUT_MS", "600000"));
const VDISPLAY = Number(opt("VDISPLAY", "120"));
let FAST_SCREEN: { x: number; y: number; fps: number } | undefined;
const named = process.argv.slice(2).filter((arg) => !arg.startsWith("--"));
const FIXTURES = named.length ? named : ["mixed-1k", "mixed-10k", "mixed-100k", "markdown-huge", "diff-huge", "code-huge"];
const PROBE = fs.readFileSync(path.join(import.meta.dir, "probe.js"), "utf8");
fs.mkdirSync(path.join(OUT, "raw"), { recursive: true });
const log = (line: string) => console.log(`[${new Date().toISOString().slice(11, 19)}] ${line}`);

// ---------------------------------------------------------------- engines
interface Engine {
  name: string;
  version: string;
  raw?: (command: Record<string, unknown>) => Promise<Record<string, any>>;
  open(url: string, dark: boolean): Promise<Record<string, unknown>>;
  eval<T = unknown>(body: string): Promise<T>;
  pid(): Promise<number>;
  dark(on: boolean): Promise<void>;
  shot(file: string): Promise<void>;
  record(dir: string): Promise<void>;
  recordStop(): Promise<void>;
  profileStart?(): Promise<void>;
  profileStop?(dir: string, label: string): Promise<Record<string, unknown>>;
  close(): Promise<void>;
}

async function webkitEngine(): Promise<Engine> {
  const child = Bun.spawn([WK_DRIVER], { stdin: "pipe", stdout: "pipe", stderr: "inherit" });
  const reader = child.stdout.getReader();
  const decoder = new TextDecoder();
  let buffered = "";
  const send = async (command: Record<string, unknown>): Promise<Record<string, any>> => {
    child.stdin.write(`${JSON.stringify(command)}\n`);
    child.stdin.flush();
    for (;;) {
      const newline = buffered.indexOf("\n");
      if (newline >= 0) {
        const line = buffered.slice(0, newline);
        buffered = buffered.slice(newline + 1);
        if (line.startsWith("{")) return JSON.parse(line);
        continue;
      }
      const { value, done } = await reader.read();
      if (done) throw new Error("wk-driver exited");
      buffered += decoder.decode(value);
    }
  };
  const version = (() => {
    try {
      const plist = fs.readFileSync("/System/Library/Frameworks/WebKit.framework/Resources/Info.plist", "utf8");
      return `WebKit ${plist.match(/CFBundleVersion<\/key>\s*<string>([^<]+)/)?.[1] ?? "?"}`;
    } catch {
      return "WebKit (system)";
    }
  })();
  return {
    raw: send,
    name: "webkit",
    version,
    open: (url, dark) => send({ op: "open", url, width: WIDTH, height: HEIGHT, dark, probe: PROBE }),
    async eval<T>(body: string) {
      const answer = await send({ op: "eval", js: body });
      if (!answer.ok) throw new Error(`webkit eval: ${answer.error}`);
      return answer.value as T;
    },
    pid: async () => (await send({ op: "pid" })).pid as number,
    dark: async (on) => void (await send({ op: "dark", on })),
    shot: async (file) => void (await send({ op: "shot", path: file })),
    record: async (dir) => void (await send({ op: "record", dir, fps: 30 })),
    recordStop: async () => void (await send({ op: "record_stop" })),
    async close() {
      try {
        await send({ op: "close" });
      } catch {}
      child.kill();
      await child.exited;
    },
  };
}

async function chromiumEngine(dist: string): Promise<Engine> {
  const args = ["--process-per-site"];
  if (FAST_SCREEN) args.push(`--window-position=${FAST_SCREEN.x + 20},${FAST_SCREEN.y + 40}`);
  const browser: Browser = await chromium.launch({ headless: false, args });
  let context: BrowserContext | undefined;
  let page: Page | undefined;
  let cdp: CDPSession | undefined;
  let frames: { dir: string; n: number; stop: () => Promise<void> } | undefined;
  const mapper = sourceMapper(dist);
  return {
    name: "chromium",
    version: `Chrome ${browser.version()}`,
    async open(url, dark) {
      await context?.close();
      context = await browser.newContext({ viewport: { width: WIDTH, height: HEIGHT }, colorScheme: dark ? "dark" : "light" });
      await context.addInitScript(PROBE);
      page = await context.newPage();
      cdp = await context.newCDPSession(page);
      const started = performance.now();
      await page.goto(url, { waitUntil: "commit" });
      return { ok: true, commitMs: performance.now() - started };
    },
    eval: <T>(body: string) => page!.evaluate(`(async () => { ${body} })()`) as Promise<T>,
    async pid() {
      const browserCdp = await browser.newBrowserCDPSession();
      const info = (await browserCdp.send("SystemInfo.getProcessInfo")) as { processInfo: { type: string; id: number }[] };
      await browserCdp.detach();
      const renderers = info.processInfo.filter((p) => p.type === "renderer").map((p) => p.id);
      // The page's renderer: the one with the biggest footprint.
      let best = -1;
      let most = -1;
      const all = info.processInfo.map((p) => `${p.type}:${p.id}=${footprintMB(p.id)}MB`);
      log(`chromium processes: ${all.join(" ")}`);
      for (const pid of renderers) {
        const mb = footprintMB(pid);
        if (mb > most) {
          most = mb;
          best = pid;
        }
      }
      return best;
    },
    dark: async (on) => void (await page!.emulateMedia({ colorScheme: on ? "dark" : "light" })),
    shot: async (file) => void (await page!.screenshot({ path: file })),
    async record(dir) {
      fs.mkdirSync(dir, { recursive: true });
      const state = { dir, n: 0, stop: async () => {} };
      const onFrame = async (frame: { data: string; sessionId: number }) => {
        fs.writeFileSync(path.join(dir, `f${String(state.n++).padStart(5, "0")}.png`), Buffer.from(frame.data, "base64"));
        await cdp!.send("Page.screencastFrameAck", { sessionId: frame.sessionId }).catch(() => {});
      };
      cdp!.on("Page.screencastFrame", onFrame);
      await cdp!.send("Page.startScreencast", { format: "png", everyNthFrame: 1 });
      state.stop = async () => {
        await cdp!.send("Page.stopScreencast");
        cdp!.off("Page.screencastFrame", onFrame);
      };
      frames = state;
    },
    async recordStop() {
      await frames?.stop();
      frames = undefined;
    },
    async profileStart() {
      await cdp!.send("Profiler.enable");
      await cdp!.send("Profiler.setSamplingInterval", { interval: 200 });
      await cdp!.send("Profiler.start");
      await browser.startTracing(page!, {
        categories: [
          "devtools.timeline",
          "disabled-by-default-devtools.timeline",
          "disabled-by-default-devtools.timeline.frame",
          "v8.execute",
        ],
      });
    },
    async profileStop(dir, label) {
      const trace = await browser.stopTracing();
      const { profile } = (await cdp!.send("Profiler.stop")) as { profile: CpuProfile };
      fs.writeFileSync(path.join(dir, `${label}.trace.json`), trace);
      fs.writeFileSync(path.join(dir, `${label}.cpuprofile`), JSON.stringify(profile));
      return {
        mainThread: traceBuckets(JSON.parse(trace.toString())),
        topSelf: topSites(selfTimes(profile, mapper), 25),
        topFiles: topSites(fileTimes(profile, mapper), 15),
      };
    },
    async close() {
      await context?.close();
      await browser.close();
    },
  };
}

// ---------------------------------------------------------------- process readings
function footprintMB(pid: number): number {
  const run = Bun.spawnSync(["/usr/bin/footprint", "-p", String(pid)], { stdout: "pipe", stderr: "pipe" });
  const text = run.stdout.toString();
  const match = text.match(/phys_footprint:\s*([\d.]+)\s*([KMG])B/i) ?? text.match(/Footprint:\s*([\d.]+)\s*([KMG])B/i);
  if (match) {
    const scale = { K: 1 / 1024, M: 1, G: 1024 }[match[2]!.toUpperCase() as "K" | "M" | "G"];
    return Math.round(Number(match[1]) * scale * 10) / 10;
  }
  const rss = Bun.spawnSync(["ps", "-o", "rss=", "-p", String(pid)], { stdout: "pipe" }).stdout.toString().trim();
  return rss ? Math.round(Number(rss) / 102.4) / 10 : -1;
}

/// `sample PID SECONDS` in the background; resolves with its call graph's buckets.
function sampleProcess(pid: number, seconds: number, file: string): Promise<Buckets | { error: string }> {
  const child = Bun.spawn(["/usr/bin/sample", String(pid), String(seconds), "1", "-mayDie", "-file", file], {
    stdout: "ignore",
    stderr: "pipe",
  });
  return child.exited.then(async (code) => {
    if (code !== 0 || !fs.existsSync(file)) return { error: `sample exited ${code}: ${(await new Response(child.stderr).text()).slice(0, 300)}` };
    return bucketSample(fs.readFileSync(file, "utf8"));
  });
}

// ---------------------------------------------------------------- Chromium profile readers
type CpuProfile = {
  nodes: { id: number; callFrame: { functionName: string; url: string; lineNumber: number; columnNumber: number } }[];
  samples?: number[];
  timeDeltas?: number[];
};
type Mapper = (file: string, line: number, column: number) => string;
function selfTimes(cpu: CpuProfile, sources: Mapper) {
  const byId = new Map(cpu.nodes.map((node) => [node.id, node]));
  const out = new Map<string, number>();
  const samples = cpu.samples ?? [];
  const deltas = cpu.timeDeltas ?? [];
  for (let i = 0; i < samples.length; i++) {
    const frame = byId.get(samples[i]!)?.callFrame;
    if (!frame) continue;
    const file = frame.url.split("/").pop() ?? "";
    const where = frame.url ? sources(file, frame.lineNumber, frame.columnNumber) : "";
    const site = `${frame.functionName || "(anonymous)"} ${where}`.trim();
    out.set(site, (out.get(site) ?? 0) + (deltas[i + 1] ?? 0) / 1000);
  }
  return out;
}
function fileTimes(cpu: CpuProfile, sources: Mapper) {
  const out = new Map<string, number>();
  for (const [site, ms] of selfTimes(cpu, sources)) {
    const file = site.match(/ (\S+?):\d+$/)?.[1] ?? site.split(" ")[0]!;
    out.set(file, (out.get(file) ?? 0) + ms);
  }
  return out;
}
const topSites = (sites: Map<string, number>, limit: number) =>
  [...sites]
    .sort((a, b) => b[1] - a[1])
    .slice(0, limit)
    .map(([site, ms]) => ({ site, ms: Math.round(ms * 10) / 10 }));

/// Self time on the renderer main thread by trace event, grouped: style, layout, paint/composite, script, GC, parse.
function traceBuckets(trace: { traceEvents: any[] }) {
  const events = trace.traceEvents;
  const threads = events.filter((e) => e.ph === "M" && e.name === "thread_name" && e.args?.name === "CrRendererMain");
  // The busiest renderer main thread is the page's.
  const busy = new Map<string, number>();
  for (const e of events)
    if (e.ph === "X" && threads.some((t) => t.pid === e.pid && t.tid === e.tid))
      busy.set(`${e.pid}:${e.tid}`, (busy.get(`${e.pid}:${e.tid}`) ?? 0) + (e.dur ?? 0));
  const main = [...busy].sort((a, b) => b[1] - a[1])[0]?.[0];
  if (!main) return {};
  const mine = events
    .filter((e) => e.ph === "X" && `${e.pid}:${e.tid}` === main && typeof e.dur === "number")
    .sort((a, b) => a.ts - b.ts || b.dur - a.dur);
  const self = new Map<string, number>();
  const stack: { end: number; name: string; child: number }[] = [];
  const close = (until: number) => {
    while (stack.length && stack.at(-1)!.end <= until) {
      const done = stack.pop()!;
      void done;
    }
  };
  for (const e of mine) {
    close(e.ts);
    const parent = stack.at(-1);
    if (parent) self.set(parent.name, (self.get(parent.name) ?? 0) - e.dur);
    self.set(e.name, (self.get(e.name) ?? 0) + e.dur);
    stack.push({ end: e.ts + e.dur, name: e.name, child: 0 });
  }
  const group = (name: string) =>
    /UpdateLayoutTree|RecalculateStyles|ParseAuthorStyleSheet|InvalidateLayout|ScheduleStyleRecalculation/.test(name)
      ? "style"
      : /^Layout$|UpdateLayerTree|LayoutShift|IntersectionObserverController|ResizeObserver|HitTest/.test(name)
        ? "layout"
        : /Paint|PrePaint|Layerize|Commit|CompositeLayers|Rasterize|UpdateLayer|Animation|BeginMainThreadFrame|ScrollLayer/.test(name)
          ? "paint/composite"
          : /GC|Collect|Sweep|Mark/.test(name)
            ? "gc"
            : /ParseHTML|ParseFragment/.test(name)
              ? "html parse"
              : /FunctionCall|EvaluateScript|v8\.|RunMicrotasks|TimerFire|FireAnimationFrame|EventDispatch|V8\.|v8\.run|ProfileCall|XHR|WebSocket|MessagePort|RunTask|ThreadControllerImpl::RunTask/.test(name)
                ? "script & tasks"
                : "other";
  const groups: Record<string, number> = {};
  const names: Record<string, number> = {};
  for (const [name, us] of self) {
    if (us <= 0) continue;
    groups[group(name)] = Math.round(((groups[group(name)] ?? 0) + us / 1000) * 10) / 10;
    names[name] = Math.round(us / 100) / 10;
  }
  const topNames = Object.fromEntries(
    Object.entries(names)
      .sort((a, b) => b[1] - a[1])
      .slice(0, 20),
  );
  return { groups, topNames };
}

// ---------------------------------------------------------------- numbers
const pct = (values: number[], p: number) => {
  if (!values.length) return null;
  const sorted = [...values].sort((a, b) => a - b);
  return Math.round(sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))]! * 100) / 100;
};
const frameStats = (intervals: number[], missing: number[] = []) => ({
  frames: intervals.length,
  p50: pct(intervals, 50),
  p95: pct(intervals, 95),
  p99: pct(intervals, 99),
  max: intervals.length ? Math.round(Math.max(...intervals) * 100) / 100 : null,
  over8ms: intervals.filter((ms) => ms > 1000 / 120 + 0.5).length,
  over16ms: intervals.filter((ms) => ms > 1000 / 60 + 0.5).length,
  blankFrames: missing.length ? missing.filter((px) => px > 0.5).length : null,
});

type Row = Record<string, unknown> & { fixture: string; phase: string; engine: string };
const rows: Row[] = [];
const host = (() => {
  const model = Bun.spawnSync(["sysctl", "-n", "hw.model"]).stdout.toString().trim();
  const chip = Bun.spawnSync(["sysctl", "-n", "machdep.cpu.brand_string"]).stdout.toString().trim();
  const osv = Bun.spawnSync(["sw_vers", "-productVersion"]).stdout.toString().trim();
  return `${model} ${chip} macOS ${osv}`;
})();
const save = () => fs.writeFileSync(path.join(OUT, "baseline-mac.json"), `${JSON.stringify(rows, null, 1)}\n`);
const push = (row: Row) => {
  rows.push({ host: `${host}; ${FAST_SCREEN ? `${FAST_SCREEN.fps} Hz window screen` : "screen unknown"} (${displayLine.split(" ").slice(0, 3).join(" ")})`, ...row });
  save();
  log(`ROW ${JSON.stringify(row).slice(0, 400)}`);
};

function encode(dir: string, mp4: string, fps = 30) {
  if (!fs.existsSync(dir)) return;
  const files = fs.readdirSync(dir).filter((name) => name.endsWith(".png")).sort();
  if (!files.length) return;
  // Each frame is shown for as long as it was on screen (its file's write time to the next one's), so a page
  // that stops drawing plays as a still for that long instead of being skipped; the output is resampled to
  // `fps` and capped at 20 s.
  const at = files.map((name) => fs.statSync(path.join(dir, name)).mtimeMs);
  const list = files.flatMap((name, i) => [
    `file '${path.join(dir, name)}'`,
    `duration ${(Math.max(1, (at[i + 1] ?? at[i]! + 1000 / fps) - at[i]!) / 1000).toFixed(4)}`,
  ]);
  list.push(`file '${path.join(dir, files.at(-1)!)}'`);
  fs.writeFileSync(path.join(dir, "frames.txt"), `${list.join("\n")}\n`);
  const run = Bun.spawnSync(
    ["ffmpeg", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0", "-i", path.join(dir, "frames.txt"), "-t", "20",
      "-vf", `fps=${fps},scale=trunc(iw/2)*2:trunc(ih/2)*2`, "-c:v", "libx264", "-pix_fmt", "yuv420p", mp4],
    { stderr: "pipe" },
  );
  if (run.exitCode !== 0) log(`ffmpeg ${mp4}: ${run.stderr.toString().slice(0, 300)}`);
}

// ---------------------------------------------------------------- one fixture in one engine
async function measure(engine: Engine, fixture: string, url: string, server: ReturnType<typeof serveChat>, streamText: string, dist: string) {
  const raw = path.join(OUT, "raw", `${fixture}-${engine.name}`);
  fs.mkdirSync(raw, { recursive: true });
  const profiling = PROFILE && PROFILE_FIXTURES.includes(fixture);
  const base = { fixture, engine: engine.version.startsWith("Chrome") ? `chromium (${engine.version})` : `webkit (${engine.version})` };
  // open: OPEN_RUNS loads, the median's numbers
  const opens: { ttff: number; intervals: number[]; rows: number; commit: number }[] = [];
  let pid = -1;
  for (let run = 0; run < (PHASES.has("open") ? OPEN_RUNS : 1); run++) {
    const opened = await engine.open(url, false);
    pid = await engine.pid();
    const sampled =
      profiling && run === 0 && engine.name === "webkit" ? sampleProcess(pid, 4, path.join(raw, "open.sample.txt")) : undefined;
    if (profiling && run === 0) await engine.profileStart?.();
    const first = await engine.eval<{ ms: number; rows: number } | null>(
      `return await Promise.race([window.__mb.firstFrame, new Promise((r) => setTimeout(() => r(null), ${OPEN_TIMEOUT_MS}))]);`,
    );
    await engine.eval(`await new Promise((r) => setTimeout(r, 1500)); return 0;`);
    const intervals = await engine.eval<number[]>(`return window.__mb.stopOpen();`);
    if (profiling && run === 0 && engine.profileStop) {
      const profile = await engine.profileStop(raw, "open");
      push({ ...base, phase: "profile-open", profile });
    }
    if (sampled) push({ ...base, phase: "profile-open", profile: await sampled });
    if (!first) {
      push({ ...base, phase: "open", ...frameStats(intervals), ttffMs: null, memMB: footprintMB(pid), notes: `newest row never drew in ${OPEN_TIMEOUT_MS / 1000} s` });
      return;
    }
    opens.push({ ttff: first.ms, intervals, rows: first.rows, commit: Number(opened.commitMs ?? 0) });
    log(`${fixture} ${engine.name} open ${run + 1}: ttff ${Math.round(first.ms)} ms, ${first.rows} rows`);
  }
  const settle = await engine.eval<{ ms: number }>(`return await window.__mb.settle(30, 20000);`);
  await engine.eval(`await new Promise((r) => setTimeout(r, 2000)); return 0;`);
  if (engine.name === "chromium") pid = await engine.pid();
  const loadedMB = footprintMB(pid);
  const state = await engine.eval<Record<string, number>>(`return window.__mb.state();`);
  // The dev-only layout-motion audit must be off, as in NIGHTLY and Release (server.ts `scheme`).
  const audit = await engine.eval<boolean>(`return Boolean(window.cmuxMotionAudit);`);
  if (audit) log(`${fixture} ${engine.name}: the dev layout-motion audit is running; numbers include it`);
  if (PHASES.has("open")) {
    const sorted = [...opens].sort((a, b) => a.ttff - b.ttff);
    const mid = sorted[Math.floor((sorted.length - 1) / 2)]!;
    push({
      ...base,
      phase: "open",
      ...frameStats(mid.intervals),
      blankFrames: null,
      ttffMs: Math.round(mid.ttff),
      memMB: loadedMB,
      notes: `ttff per load ${opens.map((o) => Math.round(o.ttff)).join(", ")} ms (median shown); frames from document start to 1.5 s after first frame; ${mid.rows} rows mounted at first frame; scrollHeight ${state?.height} px; settled after ${Math.round(settle.ms)} ms; dev motion audit ${audit ? "ON" : "off"}`,
    });
  }
  if (PHASES.has("fling")) {
    for (const dir of ["up", "down"]) {
      const sampled = profiling && dir === "up" && engine.name === "webkit" ? sampleProcess(pid, 10, path.join(raw, "fling.sample.txt")) : undefined;
      if (profiling && dir === "up") await engine.profileStart?.();
      const fling = await engine.eval<{ intervals: number[]; missing: number[]; distance: number; stalled: number; reachedEnd: boolean; ms: number; probeMs: number }>(
        `return await window.__mb.fling({ velocity: ${FLING_VELOCITY}, dir: "${dir}", maxMs: ${FLING_MS} });`,
      );
      if (profiling && dir === "up" && engine.profileStop) push({ ...base, phase: "profile-fling", profile: await engine.profileStop(raw, "fling") });
      if (sampled) push({ ...base, phase: "profile-fling", profile: await sampled });
      fs.writeFileSync(path.join(raw, `fling-${dir}.json`), JSON.stringify(fling));
      push({
        ...base,
        phase: dir === "up" ? "fling" : "fling-down",
        ...frameStats(fling.intervals, fling.missing),
        ttffMs: null,
        memMB: null,
        notes: `${dir === "up" ? "bottom to top" : "top to bottom"} at ${FLING_VELOCITY} px/s for ${Math.round(fling.ms)} ms: moved ${Math.round(fling.distance)} px of ${state?.height} px first loaded, ${fling.reachedEnd ? "reached the end" : "did not reach the end (time cap)"}; ${fling.stalled} frames held at the loaded edge waiting for older pages; max blank ${Math.max(0, ...fling.missing)} px; probe ${Math.round(fling.probeMs)} ms`,
      });
    }
    await engine.eval(`window.__mb.toBottom(); return await window.__mb.settle(30, 20000);`);
  }
  if (PHASES.has("stream")) {
    const modes: [string, StreamMode, "pinned" | "reading"][] = [
      ["stream-30cps", { chunkBytes: STREAM_SLOW_BYTES, everyMs: 1000 / 30, seconds: STREAM_S }, "pinned"],
      ["stream-firehose", { chunkBytes: 2048, everyMs: 8, seconds: FIREHOSE_S }, "pinned"],
      ["stream-reading", { chunkBytes: 2048, everyMs: 8, seconds: FIREHOSE_S }, "reading"],
    ];
    // A fresh load first: the pane follows the tail from the state an open leaves (at the bottom); a raw
    // scrollTop write back to the bottom after the fling does not re-arm its follow (no user input), so
    // streaming after the fling would read as "not following".
    await engine.open(url, false);
    if (engine.name === "webkit") pid = await engine.pid();
    await engine.eval(`await window.__mb.firstFrame; return await window.__mb.settle(30, 20000);`);
    for (const [phase, mode, watch] of modes) {
      if (watch === "pinned") await engine.eval(`return await window.__mb.settle(20, 10000);`);
      // The reader scrolls up two screens by hand: a wheel first, so the pane's user-scroll intent
      // (conversation/userScroll.ts) sees reader input and stops following. A bare scrollTop write is the
      // layout's own motion to the pane, and the follow pulled the view back down mid-stream.
      if (watch === "reading")
        await engine.eval(
          `const s = document.querySelector(".acpmux-scroll"); s.dispatchEvent(new WheelEvent("wheel", { deltaY: -s.clientHeight * 2, bubbles: true, cancelable: true })); s.scrollTop -= s.clientHeight * 2; return await window.__mb.settle(20, 10000);`,
        );
      const sampled = profiling && phase === "stream-firehose" && engine.name === "webkit" ? sampleProcess(pid, FIREHOSE_S + 5, path.join(raw, "stream.sample.txt")) : undefined;
      if (profiling && phase === "stream-firehose") await engine.profileStart?.();
      const watching = engine.eval<{ intervals: number[]; missing: number[]; gaps: number[]; lastText: number[]; scrollMoves: number; scrollTravel: number; anchorMoves: number[]; anchorDrift: number; anchorLost?: boolean; scrollerReplaced?: number; ms: number }>(
        `return await window.__mb.watch({ ms: ${mode.seconds * 1000 + 500}, mode: "${watch}" });`,
      );
      const sent = await server.stream(streamText, mode);
      // Catch-up: from the last chunk sent until the page's main thread answers a task queued behind the
      // socket's messages (each message is a task, in order).
      const caught = performance.now();
      await engine.eval(`return await new Promise((r) => setTimeout(() => r(1), 0));`);
      const catchUpMs = Math.round(performance.now() - caught);
      const seen = await watching;
      if (profiling && phase === "stream-firehose" && engine.profileStop) push({ ...base, phase: "profile-stream", profile: await engine.profileStop(raw, "stream") });
      if (sampled) push({ ...base, phase: "profile-stream", profile: await sampled });
      fs.writeFileSync(path.join(raw, `${phase}.json`), JSON.stringify({ sent, seen }));
      const gapNote =
        watch === "pinned"
          ? `scroller moved on ${seen.scrollMoves} frames (${Math.round(seen.scrollTravel)} px); newest row's bottom below the viewport p50 ${pct(seen.lastText, 50)} / max ${Math.max(0, ...seen.lastText)} px (<= 0: the streamed tail is on screen); scroll room under the viewport p50 ${pct(seen.gaps, 50)} px`
          : `read row moved ${seen.anchorMoves.length} times, max drift ${Math.round(seen.anchorDrift)} px${seen.anchorLost ? ", read row unmounted" : ""}`;
      push({
        ...base,
        phase,
        ...frameStats(seen.intervals, seen.missing),
        ...(seen.scrollerReplaced ? { scrollerReplaced: seen.scrollerReplaced } : {}),
        catchUpMs,
        ttffMs: null,
        memMB: null,
        notes: `${sent.chunks} chunks, ${sent.bytes} bytes in ${Math.round(sent.ms)} ms (${mode.chunkBytes} B every ${Math.round(mode.everyMs)} ms); page caught up ${catchUpMs} ms after the last chunk; ${gapNote}`,
      });
    }
    await engine.eval(`await new Promise((r) => setTimeout(r, 2000)); return 0;`);
    if (engine.name === "chromium") pid = await engine.pid();
    push({ ...base, phase: "memory-after-stream", memMB: footprintMB(pid), notes: `renderer (pid ${pid}) footprint after the three streamed turns` });
  }
  void dist;
}

async function media(engine: Engine, fixture: string, url: string, server: ReturnType<typeof serveChat>, streamText: string) {
  const dir = MEDIA!;
  fs.mkdirSync(dir, { recursive: true });
  const tag = engine.name;
  for (const dark of [false, true]) {
    const look = dark ? "dark" : "light";
    await engine.open(url, dark);
    await engine.eval(`return await window.__mb.firstFrame;`);
    await engine.eval(`return await window.__mb.settle(30, 20000);`);
    if (fixture === "mixed-1k") {
      await engine.shot(path.join(dir, `mac-old-${tag}-text-${look}.png`));
      const kinds: [string, Record<string, unknown>][] = [
        ["code", { want: ".acpmux-row pre" }],
        // A finished turn's commands sit under "Ran N commands" inside its "Worked for" fold: open both.
        ["tool", { want: ".acpmux-row", text: "Ran ", unfold: true, click: '[aria-expanded="false"]' }],
        ["diff", { want: '.acpmux-edited-toggle[aria-expanded="false"]', click: ".acpmux-edited-toggle" }],
        ["image", { want: ".acpmux-row img", unfold: true }],
      ];
      for (const [kind, ask] of kinds) {
        await engine.open(url, dark);
        await engine.eval(`await window.__mb.firstFrame; return await window.__mb.settle(20, 10000);`);
        const found = await engine.eval<{ found: boolean }>(`return await window.__mb.find(${JSON.stringify(ask)});`);
        await engine.eval(`return await window.__mb.settle(10, 5000);`);
        if (found?.found) await engine.shot(path.join(dir, `mac-old-${tag}-${kind}-${look}.png`));
        else log(`media: no ${kind} row found in ${fixture}`);
      }
      await engine.open(url, dark);
      await engine.eval(`await window.__mb.firstFrame; return await window.__mb.settle(20, 10000);`);
      const streaming = server.stream(streamText, { chunkBytes: STREAM_SLOW_BYTES * 4, everyMs: 1000 / 30, seconds: 4 });
      await engine.eval(`await new Promise((r) => setTimeout(r, 2500)); return 0;`);
      await engine.shot(path.join(dir, `mac-old-${tag}-streaming-${look}.png`));
      await streaming;
      continue;
    }
    const frames = path.join(os.tmpdir(), `mb-frames-${tag}-${fixture}-${look}-${Date.now()}`);
    await engine.record(path.join(frames, "fling"));
    await engine.eval(`return await window.__mb.fling({ velocity: ${FLING_VELOCITY / 2}, dir: "up", maxMs: 9000 });`);
    await engine.eval(`return await window.__mb.fling({ velocity: ${FLING_VELOCITY / 2}, dir: "down", maxMs: 9000 });`);
    await engine.recordStop();
    encode(path.join(frames, "fling"), path.join(dir, `mac-old-${tag}-fling-${fixture}-${look}.mp4`));
    if (fixture === "mixed-10k") {
      await engine.eval(`window.__mb.toBottom(); return await window.__mb.settle(20, 10000);`);
      // 30 chunks/s first: after the firehose the page is tens of seconds behind, and that backlog would play
      // in the slower clip. The firehose clip runs 6 s past its last chunk, so the backlog shows.
      await engine.record(path.join(frames, "stream30"));
      await server.stream(streamText, { chunkBytes: STREAM_SLOW_BYTES, everyMs: 1000 / 30, seconds: 8 });
      await engine.recordStop();
      encode(path.join(frames, "stream30"), path.join(dir, `mac-old-${tag}-stream-30cps-${look}.mp4`));
      await engine.record(path.join(frames, "stream"));
      await server.stream(streamText, { chunkBytes: 2048, everyMs: 8, seconds: 8 });
      await engine.eval(`await new Promise((r) => setTimeout(r, 6000)); return 0;`);
      await engine.recordStop();
      encode(path.join(frames, "stream"), path.join(dir, `mac-old-${tag}-stream-firehose-${look}.mp4`));
    }
    fs.rmSync(frames, { recursive: true, force: true });
  }
}

// ---------------------------------------------------------------- main
log(`metal-baseline: ${FIXTURES.join(" ")} in ${ENGINES.join(", ")}; out ${OUT}`);
// A virtual display at VDISPLAY Hz (scripts/ci/frame-pacing/vdisplay.m, as webviews-bench-120hz.sh holds one), so
// frames tick at 120 Hz on a host whose own screen is 60 Hz; both engines' windows open on it.
let vdisplay: ReturnType<typeof Bun.spawn> | undefined;
let displayLine = "real display";
if (VDISPLAY > 0) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), "mb-vd-"));
  const app = path.join(dir, "VDisplay.app/Contents/MacOS");
  fs.mkdirSync(app, { recursive: true });
  const src = path.resolve(import.meta.dir, "../../../scripts/ci/frame-pacing");
  const built = Bun.spawnSync(["xcrun", "clang", "-fobjc-arc", "-O2", "-Wno-deprecated-declarations", "-framework", "AppKit",
    "-framework", "CoreVideo", path.join(src, "vdisplay.m"), "-o", path.join(app, "VDisplay")], { stderr: "pipe" });
  if (built.exitCode === 0) {
    fs.copyFileSync(path.join(src, "VDisplay-Info.plist"), path.join(dir, "VDisplay.app/Contents/Info.plist"));
    Bun.spawnSync(["codesign", "-s", "-", "--force", path.join(dir, "VDisplay.app")]);
    vdisplay = Bun.spawn([path.join(app, "VDisplay"), String(VDISPLAY), "7200", "-", "1920x1200"], { stdout: "pipe", stderr: "pipe" });
    const reader = vdisplay.stdout.getReader();
    let text = "";
    const deadline = Date.now() + 20000;
    while (Date.now() < deadline && !/^(ready|error).*$/m.test(text)) {
      const chunk = await Promise.race([reader.read(), Bun.sleep(1000).then(() => undefined)]);
      if (chunk?.value) text += new TextDecoder().decode(chunk.value);
      if (chunk?.done) break;
    }
    displayLine = text.match(/^(ready|error).*$/m)?.[0] ?? "virtual display never reported";
    reader.releaseLock();
  } else displayLine = `vdisplay did not compile: ${built.stderr.toString().slice(0, 200)}`;
  log(`display: ${displayLine}`);
  process.on("exit", () => vdisplay?.kill());
}
if (ENGINES.includes("webkit") && !WK_DRIVER) {
  // In a directory of its own: WebKit keeps caches under $TMPDIR/<executable name>.
  WK_DRIVER = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "mb-wk-")), "metal-baseline-wk");
  const built = Bun.spawnSync(["swiftc", "-O", path.join(import.meta.dir, "wk-driver.swift"), "-o", WK_DRIVER], { stderr: "pipe" });
  if (built.exitCode !== 0) throw new Error(`wk-driver did not compile: ${built.stderr.toString().slice(0, 600)}`);
}
{
  // Where the fastest screen is (Chromium's window goes there too), from the driver's own AppKit view.
  if (WK_DRIVER) {
    const probe = await webkitEngine();
    const screens = (await probe.raw!({ op: "screens" })).screens as
      { x: number; y: number; fps: number; fastest: boolean }[];
    await probe.close();
    FAST_SCREEN = screens.find((s) => s.fastest);
    log(`screens: ${JSON.stringify(screens)}`);
  }
}
const dist = opt("PANE_DIR", "") || (await buildPane());
log(`pane at ${dist}`);
const streamText = (await loadItems("stream", 3_000_000))[0]!.text;
for (const spec of FIXTURES) {
  const [set, sizeText] = spec.split(":");
  const size = sizeText ? Number(sizeText) : undefined;
  const fixture = size ? `${set}-${size >= 1e6 ? `${Math.round(size / 1e6)}mb` : size}` : set!;
  const t0 = performance.now();
  let chat: ReturnType<typeof toRecords>;
  try {
    chat = toRecords(await loadItems(set!, size));
  } catch (error) {
    for (const engine of ENGINES) push({ fixture, engine, phase: "open", notes: `fixture did not convert: ${String(error).slice(0, 300)}` });
    continue;
  }
  log(`${fixture}: ${chat.events.length} records, ${chat.turns} turns (${Math.round(performance.now() - t0)} ms to make)`);
  for (const name of ENGINES) {
    // Each engine gets the chat as made (a previous engine's streamed turns are not in it).
    const server = serveChat(dist, chat);
    let engine: Engine | undefined;
    try {
      engine = name === "webkit" ? await webkitEngine() : await chromiumEngine(dist);
      if (MEDIA) await media(engine, fixture, server.url, server, streamText);
      else await measure(engine, fixture, server.url, server, streamText, dist);
    } catch (error) {
      push({ fixture, engine: name, phase: "error", notes: String(error).slice(0, 500) });
    } finally {
      await engine?.close().catch(() => {});
      await server.close();
    }
  }
}
log(`done: ${path.join(OUT, "baseline-mac.json")}`);
console.log(`METAL_BASELINE_JSON ${JSON.stringify(rows)}`);
if (ARTIFACT) {
  const tgz = path.resolve(import.meta.dir, "../../..", ARTIFACT);
  fs.mkdirSync(path.dirname(tgz), { recursive: true });
  Bun.spawnSync(["tar", "-czf", tgz, "-C", path.dirname(OUT), path.basename(OUT)]);
  log(`artifact ${tgz}`);
}
process.exit(0);
