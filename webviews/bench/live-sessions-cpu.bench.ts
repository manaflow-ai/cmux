// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// What the shared chat renderer pays per live session that is not on screen (Leo, 2026-11-29: "we need to improve
// cmux"; his Mac's NIGHTLY renderer held 101% of a core with about 25 live agent sessions).
//
// One Chromium with --process-per-site (the app gives every chat page one renderer, one V8 isolate) runs the
// production pane (a vite build of the pane's dev entry) on a stand-in acpmux. Of LIVE sessions, every one streams
// a coordinator-like turn (reply chunks, tool calls and their updates at RATE events/s) and acpmux's
// `_acpmux/session_changed` for it (its doing line) at CHANGE_RATE/s to every page that watches the list. OPEN of
// them have a chat page open; all but the last are hidden (a tab not shown), the last is the one on screen.
// For each arm of ARMS (`LIVE:OPEN,...`) it prints the renderers' CPU (% of one core, /proc) over SECONDS, its slope
// per live session and per open page against the first arm, and (PROFILE=1) the shared isolate's busiest functions
// by self time from a V8 sampling profile, so the per-session term is named, not guessed.
//
//   bun bench/live-sessions-cpu.bench.ts                      (ARMS=1:1,25:1,25:5,25:25)
//   ARMS=25:25 SECONDS=30 PROFILE=1 bun bench/live-sessions-cpu.bench.ts
// Env: RATE (events/s per live session, default 8), CHANGE_RATE (default 1), HISTORY (seed turns, default 20),
// TOP (profile rows, default 30), HIDE_RAF (0: hidden pages keep their animation frames, as headless gives them). Rows: PERF_ROW live_sessions_cpu.l<LIVE>.o<OPEN>.renderer_cpu_pct (clock cpu).
// Linux only (renderer CPU from /proc).
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { CDPSession, Page } from "playwright";
import { chromium } from "./browsers";
import { perfRow } from "./perfRow";
import { cpuTicks, renderers, TICK_HZ } from "./procStats";

const num = (name: string, fallback: number) => Number(process.env[name] ?? fallback);
const SECONDS = num("SECONDS", 20);
const RATE = num("RATE", 8);
const CHANGE_RATE = num("CHANGE_RATE", 1);
const HISTORY = num("HISTORY", 20);
const TOP = num("TOP", 30);
const PROFILE = process.env.PROFILE === "1";
const HIDE_RAF = process.env.HIDE_RAF !== "0";
const ARMS = (process.env.ARMS ?? "1:1,25:1,25:5,25:25").split(",").map((arm) => {
  const [live, open] = arm.split(":").map(Number);
  if (!(live! >= 1 && open! >= 1 && open! <= live!))
    throw new Error(`ARMS: bad arm ${arm} (LIVE:OPEN, 1 <= OPEN <= LIVE)`);
  return { live: live!, open: open! };
});
const webviews = path.resolve(import.meta.dir, "..");

type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
type Socket = { send(data: string): void };
type Chat = { id: string; index: number; events: Event[]; sockets: Set<Socket>; step: string; tools: number };
const sessionId = (index: number) => `0190b000-0000-7000-8000-${(0x300000 + index).toString(16).padStart(12, "0")}`;
const TOOLS = ["Bash", "Read", "Grep", "Edit", "mcp__acpmux__send", "mcp__acpmux__bg_output"];

type Profile = {
  nodes: { id: number; callFrame: { functionName: string; url: string; lineNumber: number; columnNumber: number } }[];
  samples: number[];
  timeDeltas: number[];
};
function topSelf(profile: Profile, top: number): { name: string; ms: number; pct: number }[] {
  const byNode = new Map(profile.nodes.map((node) => [node.id, node]));
  const self = new Map<string, number>();
  let total = 0;
  profile.samples.forEach((id, i) => {
    const dt = (profile.timeDeltas[i] ?? 0) / 1000;
    const frame = byNode.get(id)?.callFrame;
    if (!frame) return;
    const file = frame.url.split("/").pop() ?? "";
    const key = `${frame.functionName || "(anonymous)"} ${file}:${frame.lineNumber + 1}:${frame.columnNumber + 1}`;
    total += dt;
    self.set(key, (self.get(key) ?? 0) + dt);
  });
  return [...self.entries()]
    .filter(([key]) => !key.startsWith("(idle)"))
    .sort((a, b) => b[1] - a[1])
    .slice(0, top)
    .map(([name, ms]) => ({ name, ms: Math.round(ms), pct: Math.round((ms / Math.max(total, 1)) * 1000) / 10 }));
}

async function runArm(out: string, live: number, open: number) {
  const chats: Chat[] = Array.from({ length: live }, (_, index) => ({
    id: sessionId(index),
    index,
    events: [],
    sockets: new Set(),
    step: "starting",
    tools: 0,
  }));
  const byId = new Map(chats.map((chat) => [chat.id, chat]));
  const listWatchers = new Set<Socket>();
  let listSeq = 0;
  const summary = (chat: Chat) => ({
    sessionId: chat.id,
    name: `lane-${chat.index + 1}`,
    title: `Live lane ${chat.index + 1}`,
    agent: "claude",
    harness: "claude",
    cwd: "/tmp",
    status: "running",
    steering: true,
    queuePaused: false,
    queued: 0,
    queue: [],
    lane: { state: "working", step: chat.step },
    turn: { activity: chat.step },
    turnCount: chat.events.filter((event) => event.kind === "user_message").length,
    updatedAt: chat.events.at(-1)?.at ?? Date.now(),
  });
  const record = (chat: Chat, dir: string, kind: string, msg: Record<string, unknown>) => {
    const event = { sessionId: chat.id, seq: chat.events.length + 1, at: Date.now(), dir, kind, msg };
    chat.events.push(event);
    if (chat.sockets.size === 0) return;
    const line = JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event });
    for (const socket of chat.sockets) socket.send(line);
  };
  const update = (chat: Chat, update: Record<string, unknown>) =>
    record(chat, "in", "session_update", { method: "session/update", params: { sessionId: chat.id, update } });
  const chunk = (chat: Chat, text: string) =>
    update(chat, { sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  // One step of a coordinator turn: mostly reply chunks, a tool call every few steps, its result on the next.
  const step = (chat: Chat, n: number) => {
    const phase = n % 40;
    if (phase === 0) {
      record(chat, "mux", "user_message", { text: `Run step ${n / 40 + 1}`, promptId: `p-${chat.index}-${n}` });
      record(chat, "mux", "turn_started", {});
      return;
    }
    if (phase === 39) {
      record(chat, "mux", "turn_result", { status: "completed" });
      return;
    }
    if (phase % 5 === 1) {
      chat.tools += 1;
      const tool = TOOLS[chat.tools % TOOLS.length]!;
      chat.step = `${tool} step ${chat.tools}`;
      update(chat, {
        sessionUpdate: "tool_call",
        toolCallId: `t-${chat.index}-${chat.tools}`,
        title: `${tool} lane ${chat.index + 1} step ${chat.tools}`,
        kind: tool === "Edit" ? "edit" : tool === "Read" ? "read" : "execute",
        status: "in_progress",
        rawInput: { command: `rg -n step${chat.tools} cmux-tui/crates/acpmux/src` },
      });
      return;
    }
    if (phase % 5 === 2) {
      update(chat, {
        sessionUpdate: "tool_call_update",
        toolCallId: `t-${chat.index}-${chat.tools}`,
        status: "completed",
        content: [
          { type: "content", content: { type: "text", text: `src/hub.rs:${chat.tools}: fn step() {}\n`.repeat(6) } },
        ],
      });
      return;
    }
    chunk(chat, `Line ${n}: the lane read the file, the retry waits longer each time, capped at eight seconds. `);
  };
  for (const chat of chats) for (let n = 0; n < HISTORY * 40; n++) step(chat, n);

  const answer = (method: string, params: Record<string, unknown>, ws: Socket): unknown => {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        // A hidden page turns its watch off (`enabled: false`, SessionPager.pause) as acpmux honours it.
        if (params.enabled === false) listWatchers.delete(ws);
        else listWatchers.add(ws);
        return { sessions: chats.map(summary), listSeq };
      case "_acpmux/sessions":
        return { sessions: chats.map(summary), listSeq };
      case "_acpmux/attach": {
        const chat = byId.get(String(params.sessionId)) ?? chats[0]!;
        chat.sockets.add(ws);
        return { session: summary(chat), lastSeq: chat.events.length, events: chat.events.slice(-400) };
      }
      case "_acpmux/events": {
        const chat = byId.get(String(params.sessionId));
        return { events: [], hasMore: false, lastSeq: chat?.events.length ?? 0 };
      }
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
      message(ws, raw) {
        const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, unknown> };
        if (message.id === undefined) return;
        ws.send(
          JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params ?? {}, ws) }),
        );
      },
      close(ws) {
        listWatchers.delete(ws);
        for (const chat of chats) chat.sockets.delete(ws);
      },
    },
  });
  const statics = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const pathname = new URL(request.url).pathname;
      const file = Bun.file(path.join(out, pathname === "/" ? "index.html" : pathname));
      return (await file.exists()) ? new Response(file) : new Response("not found", { status: 404 });
    },
  });
  const server = await chromium.launchServer({
    headless: true,
    args: ["--process-per-site", "--js-flags=--expose-gc"],
  });
  const timers: ReturnType<typeof setInterval>[] = [];
  try {
    const browser = await chromium.connect(server.wsEndpoint());
    const context = await browser.newContext({ viewport: { width: 1200, height: 800 } });
    const urlFor = (index: number) =>
      `http://127.0.0.1:${statics.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&scheme=cmux&session=${sessionId(index)}`;
    // The open pages are the last OPEN sessions; the last of them is on screen.
    const pages: { page: Page; cdp: CDPSession }[] = [];
    for (let index = live - open; index < live; index++) {
      const page = await context.newPage();
      await page.goto(urlFor(index));
      await page.waitForSelector(".acpmux-scroll", { timeout: 60_000 });
      pages.push({ page, cdp: await context.newCDPSession(page) });
    }
    // Hidden as the app hides a tab it does not show (CEFTab.setContentVisible hides its page window, so Chromium
    // sets the page hidden): `visibilityState` says so and, with HIDE_RAF (default), no animation frame runs, as
    // Chromium runs none for a hidden page. A headless page is never hidden itself, so its frames ran on.
    for (const { page } of pages.slice(0, -1))
      await page.evaluate((holdFrames) => {
        Object.defineProperty(document, "visibilityState", { configurable: true, get: () => "hidden" });
        Object.defineProperty(document, "hidden", { configurable: true, get: () => true });
        if (holdFrames) {
          const held: FrameRequestCallback[] = [];
          window.requestAnimationFrame = (run) => held.push(run);
          window.cancelAnimationFrame = () => {};
        }
        document.dispatchEvent(new Event("visibilitychange"));
      }, HIDE_RAF);
    // Every live session streams, staggered over the interval as real ones are.
    const counters = new Map<Chat, number>(chats.map((chat) => [chat, HISTORY * 40]));
    for (const chat of chats) {
      setTimeout(
        () => {
          timers.push(
            setInterval(() => {
              const n = counters.get(chat)!;
              counters.set(chat, n + 1);
              step(chat, n);
            }, 1000 / RATE),
          );
          timers.push(
            setInterval(() => {
              const text = JSON.stringify({
                jsonrpc: "2.0",
                method: "_acpmux/session_changed",
                params: { kind: "updated", session: summary(chat), listSeq: ++listSeq },
              });
              for (const ws of listWatchers) ws.send(text);
            }, 1000 / CHANGE_RATE),
          );
        },
        (chat.index * 1000) / Math.max(RATE, CHANGE_RATE, 1) / live,
      );
    }
    await Bun.sleep(3000); // warm: the first seconds of streaming fill caches
    const probe = pages.at(-1)!.cdp;
    if (PROFILE) {
      await probe.send("Profiler.enable");
      await probe.send("Profiler.setSamplingInterval", { interval: 500 });
      await probe.send("Profiler.start");
    }
    // Each page's own draw work (Chromium's Performance domain): style recalcs and layouts a second, and the ms a
    // second of style, layout, script and all its tasks, so a per-row loop on screen shows apart from the stream.
    const METRICS = [
      "RecalcStyleCount",
      "LayoutCount",
      "RecalcStyleDuration",
      "LayoutDuration",
      "ScriptDuration",
      "TaskDuration",
    ];
    const metricsOf = async (cdp: CDPSession) => {
      const { metrics } = (await cdp.send("Performance.getMetrics")) as { metrics: { name: string; value: number }[] };
      return new Map(metrics.filter((m) => METRICS.includes(m.name)).map((m) => [m.name, m.value]));
    };
    for (const { cdp } of pages)
      await cdp.send("Performance.enable", { timeDomain: "threadTicks" }).catch(() => cdp.send("Performance.enable"));
    const m0 = await Promise.all(pages.map(({ cdp }) => metricsOf(cdp)));
    const pids = renderers(server.process().pid!);
    const t0 = cpuTicks(pids);
    const c0 = performance.now();
    await Bun.sleep(SECONDS * 1000);
    const elapsed = (performance.now() - c0) / 1000;
    const cpuPct = ((cpuTicks(pids) - t0) / TICK_HZ / elapsed) * 100;
    const m1 = await Promise.all(pages.map(({ cdp }) => metricsOf(cdp)));
    const rate = (from: Map<string, number>[], to: Map<string, number>[], at: number[], name: string, scale: number) =>
      at.reduce((sum, i) => sum + ((to[i]!.get(name) ?? 0) - (from[i]!.get(name) ?? 0)) * scale, 0) / elapsed;
    const shownAt = [pages.length - 1];
    const hiddenAt = pages.slice(0, -1).map((_, i) => i);
    const draw = (at: number[]) => ({
      styles: rate(m0, m1, at, "RecalcStyleCount", 1),
      layouts: rate(m0, m1, at, "LayoutCount", 1),
      styleMs: rate(m0, m1, at, "RecalcStyleDuration", 1000),
      layoutMs: rate(m0, m1, at, "LayoutDuration", 1000),
      scriptMs: rate(m0, m1, at, "ScriptDuration", 1000),
      taskMs: rate(m0, m1, at, "TaskDuration", 1000),
    });
    const shown = draw(shownAt);
    const hidden = draw(hiddenAt);
    // The loops each page keeps running (ui/pageLoops.ts: running infinite animations and registered clocks).
    const loops = await Promise.all(
      pages.map(({ page }) =>
        page
          .evaluate(() => {
            const debug = (
              window as { cmuxDebug?: { loops?: () => { loops: number; animations: { animationName?: string }[] } } }
            ).cmuxDebug;
            const report = debug?.loops?.();
            if (report) return { loops: report.loops, names: report.animations.map((a) => a.animationName ?? "?") };
            const running = document.getAnimations().filter((a) => a.playState === "running");
            return { loops: running.length, names: running.map((a) => (a as CSSAnimation).animationName ?? "?") };
          })
          .catch(() => ({ loops: -1, names: [] as string[] })),
      ),
    );
    let top: ReturnType<typeof topSelf> = [];
    if (PROFILE) {
      const { profile } = (await probe.send("Profiler.stop")) as { profile: Profile };
      top = topSelf(profile, TOP);
      const file = path.join(
        process.env.LIVE_SESSIONS_OUT ?? os.tmpdir(),
        `live-sessions-l${live}-o${open}.cpuprofile`,
      );
      try {
        fs.mkdirSync(path.dirname(file), { recursive: true });
        fs.writeFileSync(file, JSON.stringify(profile));
        console.log(`profile: ${file}`);
      } catch {
        // A profile that cannot be kept still prints its top rows.
      }
    }
    return { live, open, cpuPct, renderers: pids.length, watchers: listWatchers.size, top, shown, hidden, loops };
  } finally {
    for (const timer of timers) clearInterval(timer);
    await server.close().catch(() => {});
    await daemon.stop(true);
    await statics.stop(true);
  }
}

const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "live-sessions-cpu-"));
try {
  const { build } = await import("vite");
  await build({
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    build: { outDir: out, emptyOutDir: true, minify: process.env.MINIFY !== "0" },
    logLevel: "error",
  });
  const results = [];
  for (const { live, open } of ARMS) {
    const r = await runArm(out, live, open);
    results.push(r);
    console.log(
      `LSC live=${live} open=${open} renderer_cpu_pct=${r.cpuPct.toFixed(1)} renderers=${r.renderers} list_watchers=${r.watchers}`,
    );
    const fmt = (d: typeof r.shown) =>
      `styles/s=${d.styles.toFixed(1)} layouts/s=${d.layouts.toFixed(1)} style_ms/s=${d.styleMs.toFixed(1)} layout_ms/s=${d.layoutMs.toFixed(1)} script_ms/s=${d.scriptMs.toFixed(1)} task_ms/s=${d.taskMs.toFixed(1)}`;
    console.log(`LSC-DRAW l${live}.o${open} shown: ${fmt(r.shown)}`);
    if (open > 1) console.log(`LSC-DRAW l${live}.o${open} hidden(${open - 1}): ${fmt(r.hidden)}`);
    const shownLoops = r.loops.at(-1)!;
    const hiddenLoops = r.loops.slice(0, -1).reduce((sum, l) => sum + Math.max(l.loops, 0), 0);
    console.log(
      `LSC-LOOPS l${live}.o${open} shown=${shownLoops.loops} [${[...new Set(shownLoops.names)].join(",")}] hidden_total=${hiddenLoops}`,
    );
    for (const row of r.top) console.log(`LSC-TOP l${live}.o${open} ${row.ms}ms ${row.pct}% ${row.name}`);
    perfRow({ name: `live_sessions_cpu.l${live}.o${open}.renderer_cpu_pct`, p95: r.cpuPct, unit: "%", clock: "cpu" });
  }
  const base = results[0]!;
  for (const r of results.slice(1)) {
    const perLive = r.live > base.live ? (r.cpuPct - base.cpuPct) / (r.live - base.live) : null;
    const perOpen = r.open > base.open ? (r.cpuPct - base.cpuPct) / (r.open - base.open) : null;
    console.log(
      `LSC-SLOPE l${r.live}.o${r.open} vs l${base.live}.o${base.open}: ${perLive?.toFixed(2) ?? "-"}%/live session, ${perOpen?.toFixed(2) ?? "-"}%/open page (mixed when both grow)`,
    );
  }
} finally {
  fs.rmSync(out, { recursive: true, force: true });
}
