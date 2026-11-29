// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// Opening a chat as a person feels it, at 100k and 1M rows (goal chats-flat-at-any-length, part A3; Leo, 2026-11-29:
// "honestly how about we either go further on the goal or find more goals and better goals? without trying to reward
// hack, of course"). The production pane (a vite build of the pane's dev entry) runs in Chromium with
// --process-per-site, as the app gives cmux-page one renderer, on a stand-in acpmux that pages as acpmux does
// (daemonPage.ts; the prompt index in one reply, hub/paging.rs). Per size, one launch:
//   others   OTHERS (default 19) chat tabs of ROWS rows each, opened, then hidden and blurred as CEF hides a tab
//            (chat-100k-flat.bench.ts); BG=grown instead opens them at one turn and streams ROWS rows into each live
//            (GROW_BATCH records a frame), as a tab that ran for days holds them.
//   switcher one shown tab per round, opened on a one-turn chat. A real click (Playwright's mouse, a trusted event) on a
//            stand-in sidebar row asks the pane to open the target chat the way the host's sidebar does
//            (`cmuxAcpmuxActions["chat.select"]`), from the click handler.
// Each round times, from the click event's timeStamp (the input's own time, not a timer the page starts):
//   paint    the first painted frame (test/support/paintedFrames.ts: read in a task after the frame rendered) whose
//            transcript viewport shows the target's newest answer;
//   usable   the first painted frame at or after `paint` with the composer's field editable and the frame within
//            50 ms of the one before it (the main thread free to take a key);
//   long_ms  long-task time from the click to `usable`;
//   frames   every painted frame's interval in the first FRAME_WINDOW_MS (1000) after the click (Leo, 2026-11-29: "ya ok
//            i'd like us to aim for smooth 120hz tbh"): frame_p99 and frame_max against 8.33 ms, frames_over_8ms (the
//            count over it) and missed_120hz (each interval misses floor(interval / 8.33) frames of a 120 Hz display).
//            Chrome runs unthrottled (--disable-frame-rate-limit --disable-gpu-vsync) and a 1 px mark changes each
//            frame, so a frame comes as soon as the last one is drawn and an interval is that frame's cost; Chrome's
//            own 60 Hz floors every interval at 16.7 ms (FRAME_LIMIT=1 keeps it). The probe's frames are cheap, so
//            frame_p99 over a second of them dilutes; frame_max and missed_120hz are the ones a stall cannot hide in.
// cold: the target's first open in that tab, CLICK_AFTER_MS (150) after the start chat painted, before the pane's
// idle read-ahead (direct.ts READ_AHEAD_DELAY_MS, 600 ms) could read it (a round where it was read anyway is flagged).
// warm: back to the start chat, left WARM_REST_MS (1200), then the target again: a switch back to a chat it drew.
// Each round opens the ROWS-row target and a one-turn target in two tabs, in alternating order, so the ratio
// (rows over empty, per round, then the median) pairs both against the same moment's runner load.
// Memory: after the rounds, with the others hidden and a tab showing the ROWS-row target, a collection on every page,
// then the renderers' proportional set size (/proc/PID/smaps_rollup Pss) and the shown page's JS heap. MEM_BASE=1
// (default) also launches the same tabs over one-turn chats, for renderer_mb's ratio.
// Rows (PERF_ROW): chat_felt.open.{rows}.{cold|warm}.{paint|usable|long_ms} (p50 and p90 as p95, absolute, with the
// bound as target: warm 200 ms, cold 500 ms), chat_felt.open.{rows}.{cold|warm}.{paint|usable}_ratio (x, over the
// one-turn target), chat_felt.open.{rows}.empty.{cold|warm}.{paint|usable}, chat_felt.open.{rows}.renderer_mb,
// .heap_mb, .renderer_mb_ratio, and per phase (and empty.) frame_p99, frame_max, frames_over_8ms, missed_120hz.
//   bun bench/chat-felt-open.bench.ts [rows=100000,1000000] [rounds=7] [others=19]
// Linux only (it reads /proc). The click starts in the page: the app's native sidebar to pane hop is not in it.
/// <reference types="bun" />
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { ServerWebSocket } from "bun";
import type { CDPSession, Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "../test/support/papercutChat";
import { installPaintedFrames } from "../test/support/paintedFrames";
import { chromium } from "./browsers";
import { newestPage } from "./daemonPage";
import { perfRow } from "./perfRow";
import { pssMB, renderers } from "./procStats";
import { sharedPaneDir } from "./support/sharedBuilds";

const SIZES = String(process.argv[2] ?? "100000,1000000")
  .split(",")
  .map(Number);
const ROUNDS = Number(process.argv[3] ?? 7);
const OTHERS = Number(process.argv[4] ?? 19);
if (SIZES.some((n) => !Number.isInteger(n) || n < 2) || !Number.isInteger(ROUNDS) || ROUNDS < 1 || OTHERS < 0) {
  console.error("usage: bun bench/chat-felt-open.bench.ts [rows=100000,1000000] [rounds=7] [others=19]");
  process.exit(2);
}
const BG = process.env.BG === "grown" ? "grown" : "long";
const GROW_BATCH = Number(process.env.GROW_BATCH ?? 400);
const CLICK_AFTER_MS = Number(process.env.CLICK_AFTER_MS ?? 150);
const WARM_REST_MS = Number(process.env.WARM_REST_MS ?? 1200);
const MEM_BASE = process.env.MEM_BASE !== "0";
const LOAD_TIMEOUT_MS = Number(process.env.LOAD_TIMEOUT_S ?? 600) * 1000;
const OPEN_TIMEOUT_MS = Number(process.env.OPEN_TIMEOUT_S ?? 120) * 1000;
const BOUND = { cold: 500, warm: 200 } as const;
/// Leo, 2026-11-29: "ya ok i'd like us to aim for smooth 120hz tbh". A frame at 120 Hz has 8.33 ms.
const FRAME_MS = 1000 / 120;
const FRAME_WINDOW_MS = Number(process.env.FRAME_WINDOW_MS ?? 1000);
/// Chrome draws at a locked 60 Hz, where no interval reads under 16.7 ms (sim-ladder.bench.ts); unthrottled
/// (--disable-frame-rate-limit --disable-gpu-vsync) a frame comes as soon as the last is drawn, so an interval is what
/// that frame cost the page (its tasks, style, layout and paint). FRAME_LIMIT=1 keeps Chrome's 60 Hz.
const UNTHROTTLED = process.env.FRAME_LIMIT !== "1";
const FIELD = ".acpmux-composer-prompt[contenteditable='true'], .acpmux-composer-prompt [contenteditable='true']";
const webviews = path.resolve(import.meta.dir, "..");

type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };

// A chat of `turns` papercut turns, its records made on demand from seq (4 a turn), so a 1M-row chat (2M records)
// costs the stand-in nothing until a page of it is asked for. Same records papercutEvents writes.
const one = papercutEvents({ turns: 1, running: false });
const shape = one.events as Rec[];
const PER_TURN = shape.length;
const START = shape[0]!.at;
const TURN_MS = 3000;
const recordAt = (id: string, seq: number, word = "Answer"): Rec => {
  const turn = Math.floor((seq - 1) / PER_TURN) + 1;
  const base = shape[(seq - 1) % PER_TURN]!;
  const at = base.at + (turn - 1) * TURN_MS;
  const msg = JSON.parse(
    JSON.stringify(base.msg).replace("Question 1", `Question ${turn}`).replace("Answer 1:", `${word} ${turn}:`),
  ) as Record<string, unknown>;
  return { ...base, sessionId: id, seq, at, msg };
};
type Chat = {
  id: string;
  turns: number;
  title: string;
  /// The word its answers start with ("Answer N:"), so two chats' rows never read alike.
  word: string;
  /// Records streamed in live (BG=grown), after the generated ones.
  live: Rec[];
};
const lastSeqOf = (chat: Chat) => chat.turns * PER_TURN + chat.live.length;
const recordOf = (chat: Chat, seq: number) =>
  seq <= chat.turns * PER_TURN ? recordAt(chat.id, seq, chat.word) : chat.live[seq - chat.turns * PER_TURN - 1]!;
/// The newest `limit` records before `beforeSeq`, as acpmux pages them (only that slice is made).
const pageOf = (chat: Chat, limit: number, beforeSeq: number, maxBytes: unknown) => {
  const end = Math.min(lastSeqOf(chat), beforeSeq - 1);
  const slice: Rec[] = [];
  for (let seq = Math.max(1, end - limit + 1); seq <= end; seq++) slice.push(recordOf(chat, seq));
  return newestPage(slice, { limit, maxBytes });
};
const summaryOf = (chat: Chat) => ({
  ...one.session,
  sessionId: chat.id,
  title: chat.title,
  status: "ready",
  turnCount: chat.turns + Math.floor(chat.live.length / PER_TURN),
  updatedAt: START + chat.turns * TURN_MS,
  lastSeq: lastSeqOf(chat),
});
const idOf = (n: number) => `0190c000-0000-7000-8000-${(0x300000 + n).toString(16).padStart(12, "0")}`;

const percentile = (values: number[], p: number) => {
  const sorted = [...values].sort((a, b) => a - b);
  return sorted[Math.min(sorted.length - 1, Math.max(0, Math.ceil(p * sorted.length) - 1))]!;
};
const median = (values: number[]) => percentile(values, 0.5);
const fmt = (n: number) => n.toFixed(1);

const releases: (() => unknown)[] = [];
const release = async () => {
  for (const stop of releases.splice(0).reverse()) {
    try {
      await stop();
    } catch {
      // Release the rest.
    }
  }
};
process.once("SIGINT", () => void release().then(() => process.exit(130)));

type Open = { paint: number; usable: number; longMs: number; frames: number[]; readBefore: boolean };
type Round = { cold: Open; warm: Open };

try {
  const shared = undefined as string | undefined;
  const out = shared ?? fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "chat-felt-open-"));
  if (!shared) {
    releases.push(() => fs.rmSync(out, { recursive: true, force: true }));
    const { build } = await import("vite");
    await build({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      build: { outDir: out, emptyOutDir: true, minify: false },
      logLevel: "error",
    });
  }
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

  const launch = async (rows: number, othersTurns: number, timed: boolean) => {
    const turns = Math.floor(rows / 2);
    const label = `${rows} rows${timed ? "" : " (memory base: one-turn chats)"}`;
    const chats = new Map<string, Chat>();
    const add = (id: string, turns: number, title: string, word = "Answer") =>
      chats.set(id, { id, turns, title, word, live: [] });
    const others = Array.from({ length: OTHERS }, (_, i) => idOf(i + 1));
    for (const [i, id] of others.entries()) add(id, BG === "grown" ? 1 : othersTurns, `Other ${i + 1}`);
    const START_CHAT = PAPERCUT_CHAT;
    const LONG = idOf(900);
    const EMPTY = idOf(901);
    add(START_CHAT, 1, "Start", "Opening");
    add(LONG, timed ? turns : othersTurns, "Long");
    add(EMPTY, 1, "Empty");
    // Reads per chat since `reads` was cleared: a cold round whose target was read before its click is flagged.
    // Only the timed tab's reads count (the other tabs read ahead in their own documents): its sockets are the ones
    // that first spoke after its round began.
    const reads = new Map<string, number>();
    const firstSeen = new WeakMap<ServerWebSocket<undefined>, number>();
    let roundBegan = Infinity;
    const switcherSockets = { has: (ws: ServerWebSocket<undefined>) => (firstSeen.get(ws) ?? 0) >= roundBegan };
    const sockets = new Map<string, Set<ServerWebSocket<undefined>>>();
    const promptIndexBytes: number[] = [];
    const answer = (ws: ServerWebSocket<undefined>, method: string, params: Record<string, unknown>): unknown => {
      const chat = chats.get(String(params.sessionId)) ?? chats.get(START_CHAT)!;
      switch (method) {
        case "initialize":
          return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
        case "_acpmux/watch":
          return { sessions: [...chats.values()].map(summaryOf) };
        case "_acpmux/attach": {
          if (switcherSockets.has(ws)) reads.set(chat.id, (reads.get(chat.id) ?? 0) + 1);
          const set = sockets.get(chat.id) ?? new Set();
          set.add(ws);
          sockets.set(chat.id, set);
          const { page, hasMore } = pageOf(chat, Number(params.limit ?? 400), Infinity, params.maxBytes);
          return { session: summaryOf(chat), lastSeq: lastSeqOf(chat), events: page, hasMore };
        }
        case "_acpmux/events": {
          if (switcherSockets.has(ws)) reads.set(chat.id, (reads.get(chat.id) ?? 0) + 1);
          const last = lastSeqOf(chat);
          const before = params.beforeSeq === undefined ? last + 1 : Number(params.beforeSeq);
          if (params.promptIndex === true) {
            // hub/paging.rs prompt_index: every prompt before `beforeSeq`, cut to its text, in one reply.
            const events: Rec[] = [];
            for (let seq = 1; seq < before; seq++) {
              const record = recordOf(chat, seq);
              if (record.kind === "user_message")
                events.push({ ...record, msg: { text: String((record.msg as { text?: string }).text ?? "") } });
              else if (seq <= chat.turns * PER_TURN) seq += PER_TURN - 2; // the next turn's prompt is its first record
            }
            return { events, hasMore: false, lastSeq: last };
          }
          if (params.beforeSeq !== undefined) {
            const { page, hasMore } = pageOf(chat, Number(params.limit ?? 400), before, params.maxBytes);
            return { events: page, hasMore, lastSeq: last };
          }
          return { events: [], hasMore: false, lastSeq: last };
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
          if (!firstSeen.has(ws)) firstSeen.set(ws, performance.now());
          const t0 = performance.now();
          const result = answer(ws, message.method, message.params ?? {});
          const reply = JSON.stringify({ jsonrpc: "2.0", id: message.id, result });
          const dt = performance.now() - t0;
          if (timed && (dt > 5 || message.method === "_acpmux/attach"))
            console.log(`  daemon ${t0.toFixed(0)} ${message.method} ${String(message.params?.sessionId).slice(-4)} pi=${message.params?.promptIndex === true} took ${dt.toFixed(1)} ms ${reply.length} B`);
          if (message.params?.promptIndex === true) promptIndexBytes.push(reply.length);
          ws.send(reply);
        },
      },
    });
    const server = await chromium.launchServer({
      headless: true,
      args: [
        "--process-per-site",
        "--js-flags=--expose-gc",
        ...(UNTHROTTLED ? ["--disable-frame-rate-limit", "--disable-gpu-vsync"] : []),
      ],
    });
    const root = server.process().pid!;
    const browser = await chromium.connect(server.wsEndpoint());
    const context = await browser.newContext({ viewport: { width: 1200, height: 800 } });
    const stop = async () => {
      await browser.close().catch(() => {});
      await server.close().catch(() => {});
      daemon.stop(true);
    };
    await context.addInitScript(() => {
      try {
        if (sessionStorage.getItem("bench.hidden") !== "1") return;
      } catch {
        return;
      }
      Object.defineProperty(document, "visibilityState", { configurable: true, get: () => "hidden" });
      Object.defineProperty(document, "hidden", { configurable: true, get: () => true });
    });
    const urlFor = (id: string) =>
      `http://127.0.0.1:${statics.port}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&scheme=cmux&session=${id}`;
    const said: string[] = [];
    const watch = (page: Page, name: string) => {
      page.on("console", (m) => {
        said.push(`${name} ${m.type()}: ${m.text().slice(0, 200)}`);
        if (said.length > 30) said.shift();
      });
      page.on("pageerror", (e) => said.push(`${name} pageerror: ${String(e).slice(0, 200)}`));
      page.on("crash", () => said.push(`${name} crashed`));
    };
    const waitText = async (page: Page, text: string, timeout: number, what: string) => {
      try {
        await page.waitForFunction((t) => document.body.textContent?.includes(t), text, { timeout, polling: 200 });
      } catch (error) {
        const seen = await page
          .evaluate(() => (document.body.textContent ?? "").slice(-200))
          .catch((e: unknown) => `evaluate: ${String(e)}`);
        throw new Error(
          `${label}: ${what} never showed "${text}" (${String(error).split("\n")[0]}): ${JSON.stringify({ seen, said: said.slice(-12) })}`,
        );
      }
    };
    const pages: { page: Page; cdp: CDPSession }[] = [];
    try {
      const began = performance.now();
      for (const [i, id] of others.entries()) {
        const page = await context.newPage();
        watch(page, `other${i + 1}`);
        await page.goto(urlFor(id));
        await waitText(page, `Answer ${chats.get(id)!.turns}:`, LOAD_TIMEOUT_MS, `other ${i + 1}`);
        pages.push({ page, cdp: await context.newCDPSession(page) });
      }
      if (BG === "grown" && othersTurns > 1) {
        // Each other chat takes othersTurns - 1 finished turns live, GROW_BATCH records at a time, a frame apart.
        for (let turn = 2, batch = 0; turn <= othersTurns; turn++) {
          for (const id of others) {
            const chat = chats.get(id)!;
            for (let k = 0; k < PER_TURN; k++) {
              const record = recordAt(id, (turn - 1) * PER_TURN + k + 1);
              const seq = lastSeqOf(chat) + 1;
              const live = { ...record, seq };
              chat.live.push(live);
              const text = JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: live });
              for (const ws of sockets.get(id) ?? []) ws.send(text);
              batch++;
            }
          }
          if (batch >= GROW_BATCH) {
            batch = 0;
            await new Promise((resolve) => setTimeout(resolve, 16));
            while ([...sockets.values()].some((set) => [...set].some((ws) => ws.getBufferedAmount() > 1 << 20)))
              await new Promise((resolve) => setTimeout(resolve, 50));
          }
        }
        for (const [i, { page }] of pages.entries())
          await waitText(page, `Answer ${othersTurns}:`, LOAD_TIMEOUT_MS, `grown other ${i + 1}`);
      }
      for (const { page } of pages)
        await page.evaluate(() => {
          Object.defineProperty(document, "visibilityState", { configurable: true, get: () => "hidden" });
          Object.defineProperty(document, "hidden", { configurable: true, get: () => true });
          sessionStorage.setItem("bench.hidden", "1");
          document.dispatchEvent(new Event("visibilitychange"));
          (document.activeElement as HTMLElement | null)?.blur?.();
        });
      console.log(
        `  ${label}: ${OTHERS} other tabs (${BG}, ${othersTurns * 2} rows each) ready in ${((performance.now() - began) / 1000).toFixed(1)} s`,
      );

      // One timed open: a tab on the start chat, a click to `target`, back, and the click again.
      const openRound = async (target: string, text: string): Promise<Round> => {
        roundBegan = performance.now();
        reads.clear();
        const page = await context.newPage();
        watch(page, "switcher");
        await installPaintedFrames(page);
        try {
          await page.goto(urlFor(START_CHAT));
          await waitText(page, "Opening 1:", OPEN_TIMEOUT_MS, "start chat");
          // The stand-in sidebar row: a trusted click on it opens `id` from its handler, as the host's sidebar does.
          await page.evaluate(() => {
            const row = document.createElement("button");
            row.id = "bench-sidebar-row";
            row.style.cssText =
              "position:fixed;left:0;top:0;width:8px;height:8px;z-index:2147483647;opacity:0;padding:0;border:0";
            document.documentElement.appendChild(row);
            const w = window as unknown as {
              __benchTarget: string;
              __benchClick: number;
              cmuxAcpmuxActions: Record<string, (params: Record<string, unknown>) => Promise<unknown>>;
            };
            row.addEventListener("click", (event) => {
              w.__benchClick = event.timeStamp;
              void w.cmuxAcpmuxActions["chat.select"]!({ sessionId: w.__benchTarget });
            });
          });
          const click = async (id: string, newest: string, timeout: number): Promise<Open> => {
            const readsBefore = reads.get(id) ?? 0;
            const armed = page.evaluate(
              ([id, newest, field, timeout, window_ms]) =>
                new Promise<{ paint: number; usable: number; longMs: number; frames: number[] }>((resolve, reject) => {
                  const w = window as unknown as { __benchTarget: string; __benchClick: number; __benchArmed: boolean };
                  w.__benchTarget = id as string;
                  w.__benchClick = 0;
                  let longMs = 0;
                  const longs = new PerformanceObserver((list) => {
                    for (const entry of list.getEntries())
                      if (w.__benchClick && entry.startTime >= w.__benchClick && !usable) longMs += entry.duration;
                  });
                  longs.observe({ type: "longtask" });
                  const shows = () => {
                    // Any transcript the tab draws (a kept one is out of view or has no box).
                    return [...document.querySelectorAll<HTMLElement>(".acpmux-scroll")].some((scroller) => {
                      const box = scroller.getBoundingClientRect();
                      if (box.height <= 0 || box.bottom <= 0 || box.top >= innerHeight) return false;
                      return [...scroller.querySelectorAll<HTMLElement>("[data-row-id]")].some((row) => {
                        if (!row.textContent?.includes(newest as string)) return false;
                        const r = row.getBoundingClientRect();
                        return r.height > 0 && r.bottom > box.top && r.top < box.bottom;
                      });
                    });
                  };
                  let paint = 0;
                  let usable = 0;
                  let previous = 0;
                  const frames: number[] = [];
                  // Unthrottled Chrome draws a frame with no damage at 60 Hz anyway: a 1 px mark that changes each
                  // frame keeps every frame drawn as soon as the last one is, so an interval is that frame's cost.
                  let mark = document.getElementById("bench-frame-mark");
                  if (!mark) {
                    mark = document.createElement("div");
                    mark.id = "bench-frame-mark";
                    mark.style.cssText =
                      "position:fixed;right:0;bottom:0;width:1px;height:1px;overflow:hidden;font-size:1px;z-index:2147483647;pointer-events:none";
                    document.documentElement.appendChild(mark);
                  }
                  let ticks = 0;
                  const tickDamage = () => {
                    mark!.textContent = String(++ticks % 10);
                  };
                  const giveUp = setTimeout(() => {
                    stopFrames();
                    longs.disconnect();
                    reject(new Error(`never painted ${newest} (paint ${paint})`));
                  }, timeout as number);
                  const stopFrames = window.cmuxAfterPaint(() => {
                    const now = performance.now();
                    const gap = previous ? now - previous : Infinity;
                    previous = now;
                    if (!w.__benchClick) return true;
                    // Every painted frame's interval in the first FRAME_WINDOW_MS after the click.
                    if (now - w.__benchClick <= (window_ms as number) && gap !== Infinity) frames.push(gap);
                    if (!paint && shows()) paint = now;
                    if (paint && !usable && gap < 50 && document.querySelector(field as string)) usable = now;
                    if (usable && now - w.__benchClick > (window_ms as number)) {
                      clearTimeout(giveUp);
                      longs.disconnect();
                      resolve({ paint: paint - w.__benchClick, usable: usable - w.__benchClick, longMs, frames });
                      return false;
                    }
                    return true;
                  }, tickDamage);
                  w.__benchArmed = true;
                }),
              [id, newest, FIELD, timeout, FRAME_WINDOW_MS] as const,
            );
            await page.waitForFunction(() => (window as unknown as { __benchArmed?: boolean }).__benchArmed === true);
            await page.evaluate(() => ((window as unknown as { __benchArmed?: boolean }).__benchArmed = false));
            console.log(`  click ${performance.now().toFixed(0)} ${id.slice(-4)}`);
            await page.mouse.click(4, 4);
            const got = await armed;
            return { ...got, readBefore: readsBefore > 0 };
          };
          // fixed-wait: the cold click lands before the pane's idle read-ahead (600 ms) on purpose.
          await page.evaluate((ms) => new Promise((resolve) => setTimeout(resolve, ms)), CLICK_AFTER_MS);
          const readsAtClick = reads.get(target) ?? 0;
          const cold = await click(target, text, OPEN_TIMEOUT_MS);
          cold.readBefore = readsAtClick > 0;
          await page.evaluate((ms) => new Promise((resolve) => setTimeout(resolve, ms)), WARM_REST_MS);
          await click(START_CHAT, "Opening 1:", OPEN_TIMEOUT_MS);
          // fixed-wait: the start chat rests past the read-ahead before the warm click.
          await page.evaluate((ms) => new Promise((resolve) => setTimeout(resolve, ms)), WARM_REST_MS);
          const pcdp = await context.newCDPSession(page);
          const traceEvents: any[] = [];
          pcdp.on("Tracing.dataCollected", (e: any) => traceEvents.push(...e.value));
          const traced = new Promise((r) => pcdp.once("Tracing.tracingComplete", r));
          await pcdp.send("Tracing.start", { traceConfig: { includedCategories: ["devtools.timeline", "disabled-by-default-devtools.timeline", "blink", "cc", "v8.execute", "toplevel", "disabled-by-default-devtools.timeline.frame"] }, transferMode: "ReportEvents" } as any);
          await pcdp.send("Profiler.enable");
          await pcdp.send("Profiler.setSamplingInterval", { interval: 100 });
          await pcdp.send("Profiler.start");
          const warm = await click(target, text, OPEN_TIMEOUT_MS);
          const { profile } = (await pcdp.send("Profiler.stop")) as any;
          await pcdp.send("Tracing.end");
          await traced;
          if (process.env.KEEP) fs.writeFileSync(`/tmp/cfws-trace-${target === LONG ? "long" : "empty"}-${Date.now()}-paint${Math.round(warm.paint)}.json`, JSON.stringify(traceEvents));
          {
            const self = new Map<string, number>();
            const byId = new Map<number, any>(profile.nodes.map((n: any) => [n.id, n]));
            const dt = profile.timeDeltas as number[];
            profile.samples.forEach((id: number, i: number) => {
              const n = byId.get(id)!;
              const cf = n.callFrame;
              const k = `${cf.functionName || "(anon)"} ${cf.url.split("/").pop()}:${cf.lineNumber}`;
              self.set(k, (self.get(k) ?? 0) + (dt[i] ?? 0) / 1000);
            });
            const top = [...self].sort((a, b) => b[1] - a[1]).slice(0, 40);
            console.log("PROFILE warm " + JSON.stringify(warm.frames.filter((f) => f > 20)));
            for (const [k, v] of top) console.log(`  ${v.toFixed(1)} ms ${k}`);
            if (process.env.KEEP) fs.writeFileSync(`/tmp/cfws-prof-${target === LONG ? "long" : "empty"}-${Date.now()}-paint${Math.round(warm.paint)}.cpuprofile`, JSON.stringify(profile));
          }
          return { cold, warm };
        } finally {
          await page.close();
        }
      };

      const longRounds: Round[] = [];
      const emptyRounds: Round[] = [];
      if (timed) {
        for (let round = 0; round < ROUNDS; round++) {
          const order = round % 2 ? (["empty", "long"] as const) : (["long", "empty"] as const);
          for (const which of order) {
            const got =
              which === "long" ? await openRound(LONG, `Answer ${turns}:`) : await openRound(EMPTY, "Answer 1:");
            (which === "long" ? longRounds : emptyRounds).push(got);
          }
          const l = longRounds.at(-1)!;
          const e = emptyRounds.at(-1)!;
          console.log(
            `  ${label} round ${round + 1}: long cold ${fmt(l.cold.paint)}/${fmt(l.cold.usable)} warm ${fmt(l.warm.paint)}/${fmt(l.warm.usable)}` +
              ` | empty cold ${fmt(e.cold.paint)}/${fmt(e.cold.usable)} warm ${fmt(e.warm.paint)}/${fmt(e.warm.usable)} (paint/usable ms)` +
              (l.cold.readBefore ? " [long read before click]" : ""),
          );
        }
      }

      // Memory: the others hidden, one tab showing the long target, a collection everywhere.
      roundBegan = Infinity;
      const shown = await context.newPage();
      watch(shown, "shown");
      await shown.goto(urlFor(LONG));
      await waitText(shown, `Answer ${chats.get(LONG)!.turns}:`, LOAD_TIMEOUT_MS, "memory tab");
      const shownCdp = await context.newCDPSession(shown);
      await new Promise((resolve) => setTimeout(resolve, 3000));
      for (const { cdp } of [...pages, { cdp: shownCdp }]) await cdp.send("HeapProfiler.collectGarbage");
      await new Promise((resolve) => setTimeout(resolve, 1500));
      const pids = renderers(root);
      const mb = pids.reduce((sum, pid) => sum + pssMB(pid), 0);
      const { usedSize } = (await shownCdp.send("Runtime.getHeapUsage")) as { usedSize: number };
      const heapMb = usedSize / (1 << 20);
      const dom = await shown.evaluate(() => document.querySelectorAll("*").length);
      console.log(
        `  ${label}: renderers ${pids.length}, ${fmt(mb)} MB Pss; heap ${fmt(heapMb)} MB; shown DOM ${dom} nodes;` +
          ` prompt index replies ${promptIndexBytes.length}, largest ${fmt(Math.max(0, ...promptIndexBytes) / (1 << 20))} MB`,
      );
      return { longRounds, emptyRounds, mb, heapMb };
    } finally {
      await stop();
    }
  };

  for (const rows of SIZES) {
    const turns = Math.floor(rows / 2);
    console.log(`chat-felt-open: ${rows} rows, ${OTHERS} other tabs (${BG}), ${ROUNDS} rounds`);
    const run = await launch(rows, turns, true);
    const base = MEM_BASE ? await launch(rows, 1, false) : undefined;
    const prefix = `chat_felt.open.${rows}`;
    for (const phase of ["cold", "warm"] as const) {
      for (const metric of ["paint", "usable", "long_ms"] as const) {
        const pick = (r: Round) => (metric === "long_ms" ? r[phase].longMs : r[phase][metric]);
        const values = run.longRounds.map(pick);
        const empty = run.emptyRounds.map(pick);
        perfRow({
          name: `${prefix}.${phase}.${metric}`,
          p50: median(values),
          p95: percentile(values, 0.9),
          ...(metric === "long_ms" ? {} : { target: BOUND[phase] }),
          samples: values,
        });
        perfRow({
          name: `${prefix}.empty.${phase}.${metric}`,
          p50: median(empty),
          p95: percentile(empty, 0.9),
          samples: empty,
        });
        if (metric !== "long_ms") {
          const ratios = values.map((v, i) => v / Math.max(1, empty[i]!));
          perfRow({
            name: `${prefix}.${phase}.${metric}_ratio`,
            p50: median(ratios),
            p95: percentile(ratios, 0.9),
            unit: "x",
          });
          const p90 = percentile(values, 0.9);
          console.log(
            `  ${prefix}.${phase}.${metric}: p50 ${fmt(median(values))} p90 ${fmt(p90)} ms (bound ${BOUND[phase]}: ${p90 < BOUND[phase] ? "within" : "OVER"}); empty p50 ${fmt(median(empty))}; ratio p50 ${median(ratios).toFixed(2)}x`,
          );
        }
      }
    }
    for (const phase of ["cold", "warm"] as const)
      for (const [which, list] of [
        ["", run.longRounds],
        ["empty.", run.emptyRounds],
      ] as const) {
        const p99s = list.map((r) => percentile(r[phase].frames, 0.99));
        const dropped = list.map((r) => r[phase].frames.filter((f) => f > FRAME_MS).length);
        const counts = list.map((r) => r[phase].frames.length);
        // The 120 Hz frames a display would have shown stale: each interval over 8.33 ms misses floor(interval / 8.33).
        const missed = list.map((r) => r[phase].frames.reduce((sum, f) => sum + Math.floor(f / FRAME_MS), 0));
        const worst = list.map((r) => Math.max(0, ...r[phase].frames));
        perfRow({
          name: `${prefix}.${which}${phase}.frame_max`,
          p50: median(worst),
          p95: percentile(worst, 0.9),
          target: FRAME_MS,
          samples: worst,
        });
        perfRow({
          name: `${prefix}.${which}${phase}.missed_120hz`,
          p50: median(missed),
          p95: percentile(missed, 0.9),
          unit: "frames",
          samples: missed,
        });
        perfRow({
          name: `${prefix}.${which}${phase}.frame_p99`,
          p50: median(p99s),
          p95: percentile(p99s, 0.9),
          target: FRAME_MS,
          samples: p99s,
        });
        perfRow({
          name: `${prefix}.${which}${phase}.frames_over_8ms`,
          p50: median(dropped),
          p95: percentile(dropped, 0.9),
          unit: "frames",
          samples: dropped,
        });
        console.log(
          `  ${prefix}.${which}${phase}: first ${FRAME_WINDOW_MS} ms after the click, ${median(counts)} frames (median), frame p99 ${fmt(median(p99s))} ms (worst round ${fmt(Math.max(...p99s))}; 120 Hz ${fmt(FRAME_MS)}), ${median(dropped)} frames over 8.33 ms (worst ${Math.max(...dropped)}), ${median(missed)} missed 120 Hz frames, longest frame ${fmt(median(worst))} ms (worst ${fmt(Math.max(...worst))})${UNTHROTTLED ? "" : " [60 Hz locked: intervals floor at 16.7]"}`,
        );
      }
    const readBefore = run.longRounds.filter((r) => r.cold.readBefore).length;
    if (readBefore) console.log(`  ${prefix}: ${readBefore} of ${ROUNDS} cold rounds read the target before the click`);
    perfRow({ name: `${prefix}.renderer_mb`, p95: run.mb, unit: "MB" });
    perfRow({ name: `${prefix}.heap_mb`, p95: run.heapMb, unit: "MB" });
    if (base) {
      perfRow({ name: `${prefix}.renderer_mb_ratio`, p95: run.mb / base.mb, unit: "x" });
      perfRow({ name: `${prefix}.heap_mb_ratio`, p95: run.heapMb / base.heapMb, unit: "x" });
    }
  }
} finally {
  await release();
}
