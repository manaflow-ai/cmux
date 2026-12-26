// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// A fast wheel over the compact thread rail's own list (threadMinimap/ThreadMinimap.tsx, the list's onScroll)
// on a 1,000-prompt chat, in the real pane (a production build of its dev entry and a stand-in acpmux, as
// thread-rail-hover.bench.ts) on Chromium. WHEELS wheel events (120 by default), one every WHEEL_MS (8.33 ms,
// a 120 Hz frame), each DELTA px up the list. Arms:
//   strip   the pointer on the strip between the pane's edge and the rail: the wheel scrolls the list with no
//           row under the pointer (no hover, no card).
//   ticks   the pointer on the rail's ticks: the row under the still pointer changes as the list moves.
//   load    `strip` while the stand-in acpmux streams LOAD_RATE records a second into the chat's running turn.
// Per arm it reports the rail's React commits per 120 scroll events (a commit renders the rail's <nav>, seen as
// its props object changing in a commit, via a stand-in React DevTools hook), the main thread's busy time per
// frame (a Chrome trace, as thread-rail-hover.bench.ts) at p50, p95 and p99 against the 8.33 ms budget of a
// 120 Hz frame, and blank frames: frames whose painted list shows its view past the rows drawn (read after
// layout, before paint, in a ResizeObserver callback; Leo 2026-10-31: "it can flicker and disapper at the edges").
// It first checks, in Chromium and in WebKit, that an animation frame callback asked for in a scroll event runs
// in that same frame (the list's onScroll commits in one when the rows change).
//   bun bench/thread-rail-wheel.bench.ts [rounds=3] [turns=1000]
// ARMS=strip,ticks,load picks arms; PROD_DIR reuses a built pane (bench another tree's build on the same host).
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { chromium, webkit } from "./browsers";
import type { Browser, Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "../test/support/papercutChat";

const ROUNDS = Number(process.argv[2] ?? 3);
const TURNS = Number(process.argv[3] ?? 1000);
const ARMS = (process.env.ARMS?.split(",") ?? ["strip", "ticks", "load"]) as readonly string[];
const WHEELS = Number(process.env.WHEELS ?? 120);
const WHEEL_MS = Number(process.env.WHEEL_MS ?? 1000 / 120);
const DELTA = Number(process.env.DELTA ?? 24);
const LOAD_RATE = Number(process.env.LOAD_RATE ?? 60);
const BUDGET = 1000 / 120;
const webviews = path.resolve(import.meta.dir, "..");
const PROD_DIR = process.env.PROD_DIR;
const log = (...args: unknown[]) => console.error("thread-rail-wheel:", ...args);

async function buildPane(): Promise<string> {
  if (PROD_DIR) return PROD_DIR;
  const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "rail-wheel-pane-"));
  const { build } = await import("vite");
  await build({
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    build: { outDir: out, emptyOutDir: true, minify: true },
    logLevel: "error",
  });
  log(`built the pane's dev entry into ${out}`);
  return out;
}

/// Whether an animation frame callback asked for in a scroll event runs in that event's frame: the frame's own
/// callback (asked for before the scroll) and the scroll's get the same frame time.
async function sameFrame(browser: Browser): Promise<{ scrolls: number; same: number }> {
  const page = await browser.newPage({ viewport: { width: 400, height: 400 } });
  await page.setContent(`<div id="s" style="height:300px;overflow:auto"><div style="height:30000px"></div></div>`);
  const result = await page.evaluate(
    () =>
      new Promise<{ scrolls: number; same: number }>((resolve) => {
        const node = document.getElementById("s")!;
        let frameTime = -1;
        let scrolls = 0;
        let same = 0;
        let pending = false;
        const loop = (now: number) => {
          frameTime = now;
          requestAnimationFrame(loop);
        };
        requestAnimationFrame(loop);
        node.addEventListener("scroll", () => {
          if (pending) return;
          pending = true;
          scrolls++;
          // The loop's callback for this frame was asked for in the last frame, so it runs first.
          requestAnimationFrame((now) => {
            pending = false;
            if (now === frameTime) same++;
          });
        });
        let step = 0;
        const drive = () => {
          node.scrollTop += 40;
          if (++step < 60) setTimeout(drive, 8);
          else setTimeout(() => resolve({ scrolls, same }), 100);
        };
        setTimeout(drive, 100);
      }),
  );
  await page.close();
  return result;
}

const idle = papercutEvents({ turns: TURNS, running: false });
const busyChat = papercutEvents({ turns: TURNS, running: true });
type Socket = { send(text: string): unknown };
type Conn = { load: boolean };
const answer = (method: string, conn: Conn): unknown => {
  const { events, session } = conn.load ? busyChat : idle;
  switch (method) {
    case "initialize":
      return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
    case "_acpmux/watch":
      return { sessions: [session] };
    case "_acpmux/attach":
      return { session, lastSeq: events.length, events, hasMore: false };
    case "_acpmux/events":
      return { events: [], hasMore: false, lastSeq: events.length };
    default:
      return null;
  }
};
let url = "";
const loadSockets = new Set<Socket>();
let loadSeq = busyChat.events.length;
let loadTimer: ReturnType<typeof setInterval> | undefined;
function startLoad() {
  if (loadTimer || LOAD_RATE <= 0) return;
  let n = 0;
  const send = (kind: string, msg: Record<string, unknown>, dir = "in") => {
    const line = JSON.stringify({
      jsonrpc: "2.0",
      method: "_acpmux/event",
      params: { sessionId: PAPERCUT_CHAT, seq: ++loadSeq, at: Date.now(), dir, kind, msg },
    });
    for (const ws of loadSockets) ws.send(line);
  };
  const update = (u: Record<string, unknown>) =>
    send("session_update", { method: "session/update", params: { sessionId: "agent-1", update: u } });
  const tick = () => {
    n++;
    update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: `word${n} ` } });
  };
  const perTick = LOAD_RATE / 60;
  let owed = 0;
  loadTimer = setInterval(() => {
    owed += perTick;
    for (; owed >= 1; owed--) tick();
  }, 1000 / 60);
}
function stopLoad() {
  if (loadTimer) clearInterval(loadTimer);
  loadTimer = undefined;
}

async function open(browser: Browser, arm: string): Promise<Page> {
  const page = await browser.newPage({ viewport: { width: 1200, height: 800 } });
  const target = arm === "load" ? url.replace(`${encodeURIComponent("/")}&token`, `${encodeURIComponent("/load")}&token`) : url; // prettier-ignore
  await page.addInitScript(() => {
    localStorage.setItem("cmux.experiments", JSON.stringify({ "thread-minimap-layout": "compact" }));
    // A stand-in DevTools hook: React calls onCommitFiberRoot after each commit.
    const w = window as any;
    w.benchCommits = 0;
    w.__REACT_DEVTOOLS_GLOBAL_HOOK__ = {
      isDisabled: false,
      supportsFiber: true,
      renderers: new Map(),
      inject: () => 1,
      checkDCE: () => {},
      onScheduleFiberRoot: () => {},
      onCommitFiberUnmount: () => {},
      onPostCommitFiberRoot: () => {},
      onCommitFiberRoot: () => w.benchOnCommit?.(),
    };
  });
  await page.goto(target);
  await page.getByText(`Answer ${TURNS}:`, { exact: false }).waitFor({ timeout: 180_000 });
  await page.locator(".acpmux-minimap__tick").first().waitFor({ timeout: 30_000 });
  await page.waitForTimeout(1500);
  return page;
}

type TraceEvent = { name: string; ph: string; ts: number; dur?: number; pid: number; tid: number; args?: any };
const pct = (values: number[], p: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.floor((p / 100) * sorted.length))] ?? 0;
};
function busyPerFrame(file: string): number[] {
  const all = (JSON.parse(fs.readFileSync(file, "utf8")) as { traceEvents: TraceEvent[] }).traceEvents;
  const mark = (message: string) => all.find((e) => e.name === "TimeStamp" && e.args?.data?.message === message);
  const begin = mark("bench-begin");
  const end = mark("bench-end");
  if (!begin || !end) throw new Error("no bench marks in the trace");
  const start = begin.ts / 1000;
  const stop = end.ts / 1000;
  const edges = all
    .filter((e) => e.name === "TimeStamp" && e.args?.data?.message === "f" && e.pid === begin.pid)
    .map((e) => e.ts / 1000)
    .filter((t) => t >= start && t <= stop)
    .sort((x, y) => x - y);
  const tasks = all
    .filter(
      (e) =>
        e.pid === begin.pid &&
        e.tid === begin.tid &&
        e.ph === "X" &&
        e.dur !== undefined &&
        (e.name === "ThreadControllerImpl::RunTask" || e.name === "RunTask"),
    )
    .map((e) => [e.ts / 1000, (e.ts + e.dur!) / 1000] as [number, number])
    .sort((a, b) => a[0] - b[0]);
  const out = Array.from({ length: Math.max(0, edges.length - 1) }, () => 0);
  for (const [a, b] of tasks)
    for (let slot = 0; slot < out.length; slot++) {
      if (edges[slot + 1]! <= a) continue;
      if (edges[slot]! >= b) break;
      out[slot] += Math.max(0, Math.min(b, edges[slot + 1]!) - Math.max(a, edges[slot]!));
    }
  return out;
}

type Run = { scrolls: number; commits: number; blank: number; frames: number; busy: number[] };

async function wheel(page: Page, arm: string): Promise<Omit<Run, "busy">> {
  const at = await page.evaluate((onTicks) => {
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!.getBoundingClientRect();
    const strip = document.querySelector<HTMLElement>(".acpmux-minimap__strip")!.getBoundingClientRect();
    const box = onTicks ? list : strip;
    return { x: box.left + Math.min(4, box.width / 2), y: list.top + list.height / 2 };
  }, arm === "ticks");
  await page.mouse.move(at.x + 300, at.y);
  await page.mouse.move(at.x, at.y);
  await page.waitForTimeout(400);
  await page.evaluate(() => {
    const w = window as any;
    const list = document.querySelector<HTMLElement>(".acpmux-minimap__list")!;
    const nav = document.querySelector<HTMLElement>(".acpmux-minimap__rail")!;
    const propsKey = Object.keys(nav).find((key) => key.startsWith("__reactProps$"))!;
    let props = (nav as any)[propsKey];
    w.benchScrolls = 0;
    w.benchCommits = 0;
    w.benchBlank = 0;
    w.benchFrames = 0;
    w.benchOn = true;
    w.benchOnCommit = () => {
      const now = (nav as any)[propsKey];
      if (now !== props && w.benchOn) w.benchCommits++;
      props = now;
    };
    list.addEventListener("scroll", () => w.benchOn && w.benchScrolls++);
    // After this frame's layout, before its paint: the list's view must lie within the rows drawn.
    const probe = document.createElement("div");
    probe.style.cssText = "position:fixed;left:0;top:0;height:1px;pointer-events:none;visibility:hidden";
    document.body.append(probe);
    let width = 1;
    new ResizeObserver(() => {
      if (!w.benchOn) return;
      w.benchFrames++;
      const ticks = list.querySelectorAll<HTMLElement>(".acpmux-minimap__tick");
      if (!ticks.length) return;
      const view = list.getBoundingClientRect();
      const first = ticks[0]!.getBoundingClientRect();
      const last = ticks[ticks.length - 1]!.getBoundingClientRect();
      // Rows drawn as one block around the view (tickWindow.ts), plus kept rows apart: check the block's ends
      // against the view by the drawn rows nearest each edge.
      let above = false;
      let below = false;
      for (const tick of ticks) {
        const r = tick.getBoundingClientRect();
        if (r.top <= view.top + 1) above = true;
        if (r.bottom >= view.bottom - 1) below = true;
        if (above && below) break;
      }
      const atTop = list.scrollTop <= 0 && first.top >= view.top - 1;
      const atEnd = list.scrollTop + list.clientHeight >= list.scrollHeight - 1 && last.bottom <= view.bottom + 1;
      if (!(above || atTop) || !(below || atEnd)) w.benchBlank++;
    }).observe(probe);
    const flip = () => {
      if (!w.benchOn) return;
      width = width === 1 ? 2 : 1;
      probe.style.width = `${width}px`;
      requestAnimationFrame(flip);
    };
    requestAnimationFrame(flip);
    console.timeStamp("bench-begin");
    const stamp = () => {
      if (!w.benchOn) return;
      console.timeStamp("f");
      requestAnimationFrame(stamp);
    };
    requestAnimationFrame(stamp);
  });
  const t0 = performance.now();
  for (let step = 0; step < WHEELS; step++) {
    await page.mouse.wheel(0, -DELTA);
    const wait = t0 + (step + 1) * WHEEL_MS - performance.now();
    if (wait > 0) await new Promise((resolve) => setTimeout(resolve, wait));
  }
  await page.waitForTimeout(300);
  return page.evaluate(() => {
    const w = window as any;
    w.benchOn = false;
    console.timeStamp("bench-end");
    return { scrolls: w.benchScrolls, commits: w.benchCommits, blank: w.benchBlank, frames: w.benchFrames };
  });
}

const results: Record<string, Run[]> = {};
const releases: Array<[string, () => unknown]> = [];
const frameChecks: string[] = [];
let browser!: Browser;
try {
  const tmp = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "rail-wheel-bench-"));
  releases.push(["traces", () => fs.rmSync(tmp, { recursive: true, force: true })]);
  for (const [name, type] of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as const) {
    try {
      const check = await type.launch({ headless: true });
      const { scrolls, same } = await sameFrame(check);
      frameChecks.push(
        `${name}: ${same}/${scrolls} scroll events ran their animation frame callback in the same frame`,
      );
      await check.close();
    } catch (error) {
      frameChecks.push(`${name}: not checked (${String(error).split("\n")[0]})`);
    }
  }
  const daemon = Bun.serve<Conn>({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request, server) {
      const load = new URL(request.url).pathname === "/load";
      return server.upgrade(request, { data: { load } }) ? undefined : new Response("acpmux", { status: 426 });
    },
    websocket: {
      open(ws) {
        if (ws.data.load) loadSockets.add(ws);
      },
      close(ws) {
        loadSockets.delete(ws);
      },
      message(ws, raw) {
        const message = JSON.parse(String(raw)) as { id?: number; method: string };
        if (message.id !== undefined)
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, ws.data) }));
      },
    },
  });
  releases.push(["stand-in acpmux", () => (stopLoad(), daemon.stop(true))]);
  const prodDir = await buildPane();
  if (!PROD_DIR) releases.push(["pane build", () => fs.rmSync(prodDir, { recursive: true, force: true })]);
  const statics = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = new URL(request.url).pathname;
      const file = Bun.file(path.join(prodDir, pathname === "/" ? "index.html" : pathname));
      return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
    },
  });
  releases.push(["static server", () => statics.stop(true)]);
  url = `http://127.0.0.1:${statics.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&scheme=cmux&session=${PAPERCUT_CHAT}`;
  browser = await chromium.launch({ headless: true });
  releases.push(["browser", () => browser.close()]);
  await (await open(browser, "strip")).close();
  for (let round = 0; round < ROUNDS; round++) {
    for (const arm of round % 2 ? [...ARMS].reverse() : ARMS) {
      const page = await open(browser, arm);
      const file = path.join(tmp, `${arm}-${round}.json`);
      await browser.startTracing(page, { path: file, categories: ["devtools.timeline", "toplevel", "blink.console"] });
      if (arm === "load") startLoad();
      const run = await wheel(page, arm);
      stopLoad();
      await browser.stopTracing();
      (results[arm] ??= []).push({ ...run, busy: busyPerFrame(file) });
      await page.close();
    }
  }
  // SHOTS_OUT: a picture of the rail mid-wheel (the wheel's 40th event, no pause before it) in each browser, named
  // by SHOTS_LABEL (before, after): the rows must reach both edges of the list's view.
  if (process.env.SHOTS_OUT) {
    fs.mkdirSync(process.env.SHOTS_OUT, { recursive: true });
    for (const [name, type] of [
      ["chromium", chromium],
      ["webkit", webkit],
    ] as const) {
      try {
        const shots = name === "chromium" ? browser : await type.launch({ headless: true });
        const page = await open(shots, "ticks");
        const box = await page.evaluate(() => {
          const r = document.querySelector<HTMLElement>(".acpmux-minimap__rail")!.getBoundingClientRect();
          return { x: Math.max(0, r.left - 8), y: Math.max(0, r.top - 8), width: r.width + 360, height: r.height + 16 };
        });
        await page.mouse.move(box.x + 12, box.y + box.height / 2);
        await page.waitForTimeout(300);
        for (let step = 0; step < 40; step++) await page.mouse.wheel(0, -DELTA * 2);
        const file = path.join(process.env.SHOTS_OUT, `rail-wheel-${name}-${process.env.SHOTS_LABEL ?? "shot"}.png`);
        await page.screenshot({ path: file, clip: box });
        log(`wrote ${file}`);
        await page.close();
        if (shots !== browser) await shots.close();
      } catch (error) {
        log(`no ${name} picture: ${String(error).split("\n")[0]}`);
      }
    }
  }
} finally {
  for (const [name, release] of releases.reverse()) {
    try {
      await release();
    } catch (error) {
      log(`could not release the ${name}:`, error);
    }
  }
}

for (const line of frameChecks) console.log(line);
console.log(
  `turns=${TURNS} rounds=${ROUNDS} wheels=${WHEELS} every ${WHEEL_MS.toFixed(2)} ms, ${DELTA} px up; load=${LOAD_RATE}/s (frames of every round pooled)`,
);
console.log("arm     scrolls  commits/120 scrolls  busy p50  busy p95  busy p99   >8.33ms frames  blank frames");
const fmt = (n: number) => n.toFixed(2).padStart(8);
for (const [arm, runs] of Object.entries(results)) {
  const busy = runs.flatMap((r) => r.busy);
  const scrolls = runs.reduce((a, r) => a + r.scrolls, 0);
  const commits = runs.reduce((a, r) => a + r.commits, 0);
  const frames = runs.reduce((a, r) => a + r.frames, 0);
  const blank = runs.reduce((a, r) => a + r.blank, 0);
  console.log(
    `${arm.padEnd(7)} ${String(scrolls).padStart(7)}  ${((commits / Math.max(1, scrolls)) * 120).toFixed(1).padStart(19)}  ${fmt(pct(busy, 50))}  ${fmt(pct(busy, 95))}  ${fmt(pct(busy, 99))}   ${String(busy.filter((b) => b > BUDGET).length).padStart(6)}/${String(busy.length).padEnd(6)} ${String(blank).padStart(5)}/${frames}`,
  );
}
