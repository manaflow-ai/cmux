// l10n-allow-file: bench fixture prompts and replies, not shipped UI.
// What a person feels typing into a long chat's composer (cmuxterm-hq goals/chats-flat-at-any-length.md, part A2).
// Leo, 2026-11-29: "honestly how about we either go further on the goal or find more goals and better goals? without
// trying to reward hack, of course"; and "ya ok i'd like us to aim for smooth 120hz tbh".
//
// Two launches of the production pane (a vite build, as chat-100k-flat.bench.ts serves it) in headless Chromium with
// --process-per-site (the app's one cmux-page renderer), each on its own stand-in acpmux:
//   empty   CHATS (20) chats of one turn, the newest shown, the rest hidden and blurred (chat-100k-flat's hide);
//   big     the same CHATS chats, each grown live to ROWS rows (the shown one) and HIDDEN_ROWS rows (the hidden ones,
//           default ROWS), GROW_BATCH records a frame apart: a chat that ran for days in an open tab. A chat opened
//           at that length would load only its newest page, so it could not show what keeping the rows costs.
// Both stay open, and the keys alternate between them, a round at a time (empty, big, empty, big, ...), so the load
// the fleet host drifts through falls on both sides alike (the pairing of cmux#67792).
// States:
//   idle    nothing streams;
//   stream  every chat of the launch (the shown one and the hidden ones) streams a reply, TPS chunks a second each.
// Per key, measured in the page by a probe the bench installs (not the page's own perf code, which a change could
// game), from the key's real input event (Playwright's keyboard, a CDP Input.dispatchKeyEvent; the keydown's
// event.timeStamp) to:
//   glyph_frame  the start of the first animation frame whose DOM holds the typed character (rAF timestamp; the
//                composer's text read in that rAF): a lower bound of the paint;
//   painted      the end of that frame's main-thread rendering: a task posted from that rAF, which runs once the frame's
//                style, layout and paint are done (the after-frame proxy). The row metric.
//   event_ms     the browser's own Event Timing for the key (the longest keydown/keypress/input entry of its
//                interaction: input to the next paint after its handlers, 8 ms grain; entries under 16 ms are not
//                reported, so keys without one read 16 as an upper bound).
// Frames (the 120 Hz aim): every animation frame while the keys are typed, its interval (rAF to rAF) and its main-thread
// work (rAF start to the task posted from it). Headless Chromium draws at 60 Hz, so an interval cannot read under
// 16.7 ms here: frames_over_8ms counts frames whose main-thread work passed 8.33 ms (they could not make a 120 Hz frame),
// frame_work p99 is beside the 8.33 ms bound, and dropped counts intervals over 1.5 refreshes of this display. A
// ProMotion Mac's NIGHTLY is the proof; this is the pre-check.
// Rows (PERF_ROW): chat_felt.typing.{rows}.{state}.{metric}, {rows} = rows100000 etc., {state} = empty_idle,
// empty_stream, idle, stream; metric painted (p50, p95, p99 in samples), painted_p99, glyph_frame, event_ms,
// frame_work_p99, frames_over_8ms, dropped, invalid, and ratio_p50 / ratio_p99 (big over empty, same state).
// Bounds (report-only): painted p50 < 16.7 ms, p99 < 50 ms; frame work p99 <= 8.33 ms, 0 frames over it.
//   bun bench/chat-felt-typing.bench.ts [rows=100000] [chats=20]
// Env: HIDDEN_ROWS, KEYS (per round, 40), ROUNDS (6), GAP (ms between keys, 80), TPS (30), GROW_BATCH (400),
// GROW_WAIT_S (1800), STATES (idle,stream).
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import type { ServerWebSocket } from "bun";
import type { Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "../test/support/papercutChat";
import { chromium } from "./browsers";
import { newestPage } from "./daemonPage";
import { perfRow } from "./perfRow";

const ROWS = Number(process.argv[2] ?? 100_000);
const CHATS = Number(process.argv[3] ?? 20);
const HIDDEN_ROWS = Number(process.env.HIDDEN_ROWS ?? ROWS);
const KEYS = Number(process.env.KEYS ?? 40);
const ROUNDS = Number(process.env.ROUNDS ?? 6);
const GAP = Number(process.env.GAP ?? 80);
const TPS = Number(process.env.TPS ?? 30);
const GROW_BATCH = Number(process.env.GROW_BATCH ?? 400);
const GROW_WAIT_MS = Number(process.env.GROW_WAIT_S ?? 1800) * 1000;
const STATES = (process.env.STATES ?? "idle,stream").split(",");
const PROMPT = ".acpmux-composer-prompt[contenteditable='true'], .acpmux-composer-prompt [contenteditable='true']";
const BOUND_P50 = 1000 / 60;
const BOUND_P99 = 50;
const FRAME_BOUND = 1000 / 120;
const webviews = path.resolve(import.meta.dir, "..");

type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
const sessionId = (index: number) =>
  index === 0 ? PAPERCUT_CHAT : `0190b000-0000-7000-8000-${(0x300000 + index).toString(16).padStart(12, "0")}`;
const rekey = <T>(value: T, id: string): T =>
  id === PAPERCUT_CHAT ? value : JSON.parse(JSON.stringify(value).replaceAll(PAPERCUT_CHAT, id));
const pct = (xs: number[], p: number) => {
  const s = [...xs].sort((a, b) => a - b);
  return s.length ? s[Math.min(s.length - 1, Math.round((s.length - 1) * p))]! : Number.NaN;
};
const r2 = (x: number) => Math.round(x * 100) / 100;
const now = () => performance.now();

// The in-page probe: keydown (capture, first listener) to the frame that shows the glyph, and every frame's interval
// and main-thread work while armed. Installed before the page's own scripts.
function feltProbe() {
  type Key = { key: string; t: number; want: number; frame?: number; painted?: number };
  const felt = {
    armed: false,
    keys: [] as Key[],
    intervals: [] as number[],
    work: [] as number[],
    events: new Map<number, number>(),
    prompt: null as Element | null,
  };
  (window as unknown as { __felt: typeof felt }).__felt = felt;
  const channel = new MessageChannel();
  const after: (() => void)[] = [];
  channel.port1.onmessage = () => after.shift()?.();
  const text = () => {
    if (!felt.prompt?.isConnected)
      felt.prompt = document.querySelector(
        ".acpmux-composer-prompt[contenteditable='true'], .acpmux-composer-prompt [contenteditable='true']",
      );
    return (felt.prompt?.textContent ?? "").replace(/​/g, "");
  };
  document.addEventListener(
    "keydown",
    (event) => {
      if (!felt.armed || event.key.length !== 1) return;
      felt.keys.push({ key: event.key, t: event.timeStamp, want: text().length + 1 });
    },
    true,
  );
  let last: number | undefined;
  const tick = (ts: number) => {
    requestAnimationFrame(tick);
    if (!felt.armed) {
      last = undefined;
      return;
    }
    const start = performance.now();
    if (last !== undefined) felt.intervals.push(ts - last);
    last = ts;
    const len = text().length;
    const shown = felt.keys.filter((k) => k.frame === undefined && len >= k.want);
    for (const k of shown) k.frame = ts - k.t;
    after.push(() => {
      const end = performance.now();
      felt.work.push(end - start);
      for (const k of shown) k.painted = end - k.t;
    });
    channel.port2.postMessage(0);
  };
  requestAnimationFrame(tick);
  try {
    new PerformanceObserver((list) => {
      if (!felt.armed) return;
      for (const e of list.getEntries() as PerformanceEventTiming[]) {
        if (!["keydown", "keypress", "input", "beforeinput", "keyup"].includes(e.name) || !e.interactionId) continue;
        felt.events.set(e.interactionId, Math.max(felt.events.get(e.interactionId) ?? 0, e.duration));
      }
    }).observe({ type: "event", durationThreshold: 16, buffered: false } as PerformanceObserverInit);
  } catch {
    // No Event Timing: event_ms stays empty.
  }
}

type Launch = {
  name: string;
  shown: Page;
  pages: Page[];
  stream(on: boolean): void;
  close(): Promise<void>;
  growS: number;
};

const releases: (() => unknown)[] = [];
const release = async () => {
  for (const stop of releases.splice(0).reverse()) await Promise.resolve(stop()).catch(() => undefined);
};
process.once("SIGINT", () => void release().then(() => process.exit(130)));

let failed = false;
try {
  const out = fs.mkdtempSync(path.join(process.env.TMPDIR ?? os.tmpdir(), "chat-felt-typing-"));
  releases.push(() => fs.rmSync(out, { recursive: true, force: true }));
  const { build } = await import("vite");
  await build({
    configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
    build: { outDir: out, emptyOutDir: true },
    logLevel: "error",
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
  releases.push(() => statics.stop(true));
  const small = papercutEvents({ turns: 1, running: false });
  const baseEvents = small.events as Rec[];
  console.log(
    `chat-felt-typing: ${ROWS} rows shown (${HIDDEN_ROWS} each hidden) vs empty; ${CHATS} chats; ` +
      `${ROUNDS} rounds x ${KEYS} keys at ${GAP} ms a side; states ${STATES.join(",")}; stream ${TPS}/s a chat`,
  );

  const openLaunch = async (name: string, shownRows: number, hiddenRows: number): Promise<Launch> => {
    const began = now();
    const sessions = Array.from({ length: CHATS }, (_, index) => ({
      ...small.session,
      sessionId: sessionId(index),
      title: `Chat ${index + 1}`,
      status: "ready",
    }));
    const streamed = new Map<string, Rec[]>();
    const sockets = new Map<string, ServerWebSocket<undefined>>();
    const recordsOf = (id: string) => [...rekey(baseEvents, id), ...(streamed.get(id) ?? [])];
    const lastSeqOf = (id: string) => (streamed.get(id)?.at(-1) ?? baseEvents.at(-1))?.seq ?? 0;
    const summaryOf = (id: string) => ({ ...sessions.find((s) => s.sessionId === id)!, lastSeq: lastSeqOf(id) });
    const answer = (ws: ServerWebSocket<undefined>, method: string, params: Record<string, unknown>): unknown => {
      const id = String(params.sessionId ?? PAPERCUT_CHAT);
      switch (method) {
        case "initialize":
          return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
        case "_acpmux/watch":
          return { sessions: sessions.map((s) => summaryOf(s.sessionId)) };
        case "_acpmux/attach": {
          sockets.set(id, ws);
          const { page, hasMore } = newestPage(recordsOf(id), {
            limit: Number(params.limit ?? 400),
            maxBytes: params.maxBytes,
          });
          return { session: summaryOf(id), lastSeq: lastSeqOf(id), events: page, hasMore };
        }
        case "_acpmux/events": {
          const records = recordsOf(id);
          if (params.promptIndex === true) {
            const before = params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq);
            return {
              events: records.filter((r) => r.kind === "user_message" && r.seq < before),
              hasMore: false,
              lastSeq: lastSeqOf(id),
            };
          }
          if (params.beforeSeq !== undefined) {
            const { page, hasMore } = newestPage(records, {
              limit: Number(params.limit ?? 400),
              beforeSeq: Number(params.beforeSeq),
              maxBytes: params.maxBytes,
            });
            return { events: page, hasMore, lastSeq: lastSeqOf(id) };
          }
          return { events: [], hasMore: false, lastSeq: lastSeqOf(id) };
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
            JSON.stringify({
              jsonrpc: "2.0",
              id: message.id,
              result: answer(ws, message.method, message.params ?? {}),
            }),
          );
        },
      },
    });
    releases.push(() => daemon.stop(true));
    let dropped = 0;
    const notify = (id: string, method: string, params: unknown) => {
      if (sockets.get(id)?.send(JSON.stringify({ jsonrpc: "2.0", method, params })) === 0) dropped += 1;
    };
    const backpressured = () => [...sockets.values()].some((ws) => ws.getBufferedAmount() > 1 << 20);
    const emit = (id: string, dir: string, kind: string, msg: Record<string, unknown>) => {
      const list = streamed.get(id) ?? [];
      streamed.set(id, list);
      const record: Rec = { sessionId: id, seq: lastSeqOf(id) + 1, at: Date.now(), dir, kind, msg };
      list.push(record);
      notify(id, "_acpmux/event", record);
    };
    const setStatus = (id: string, status: string) => {
      sessions.find((s) => s.sessionId === id)!.status = status;
      notify(id, "_acpmux/session_changed", {
        sessionId: id,
        session: summaryOf(id),
        kind: "status",
        seq: lastSeqOf(id),
      });
    };
    const chunk = (id: string, text: string) =>
      emit(id, "in", "agent_message_chunk", {
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } },
        },
      });

    const server = await chromium.launchServer({ headless: true, args: ["--process-per-site"] });
    releases.push(() => server.close());
    const browser = await chromium.connect(server.wsEndpoint());
    const context = await browser.newContext({ viewport: { width: 1200, height: 800 } });
    await context.addInitScript(feltProbe);
    const origin = `http://127.0.0.1:${statics.port}`;
    const urlFor = (index: number) =>
      `${origin}/#endpoint=${encodeURIComponent(`ws://127.0.0.1:${daemon.port}/`)}&token=t&scheme=cmux&session=${sessionId(index)}`;
    const pages: Page[] = [];
    for (let index = 0; index < CHATS; index++) {
      const page = await context.newPage();
      // A renderer that dies names its chat and when (the 1M x 20 run's renderer crashed waiting for its last turn).
      page.on("crash", () =>
        console.log(`  ${name}: chat ${index} renderer crashed at ${((now() - began) / 1000).toFixed(0)} s`),
      );
      await page.goto(urlFor(index));
      await page.waitForFunction(() => document.body.textContent?.includes("Answer 1:"), null, {
        timeout: 180_000,
        polling: 250,
      });
      pages.push(page);
    }
    const shownIndex = CHATS - 1;
    // Grow: each chat takes its turns live (a question, its start, one answer, its result: two rows a turn).
    const turnsOf = (index: number) => Math.floor((index === shownIndex ? shownRows : hiddenRows) / 2);
    const most = Math.max(...pages.map((_, i) => turnsOf(i)));
    for (let turn = 1, batch = 0; turn <= most; turn++) {
      for (let index = 0; index < CHATS; index++) {
        if (turn > turnsOf(index)) continue;
        const id = sessionId(index);
        emit(id, "mux", "user_message", { text: `Grown question ${turn}` });
        emit(id, "mux", "turn_started", {});
        chunk(id, `Grown answer ${turn}: the checks on the merged head are green.`);
        emit(id, "mux", "turn_result", { status: "completed" });
        batch += 4;
      }
      if (batch >= GROW_BATCH) {
        batch = 0;
        // fixed-wait: one frame between batches, and while a page's socket holds over 1 MB unread.
        await Bun.sleep(16);
        while (backpressured()) await Bun.sleep(16);
      }
      if (turn % 50_000 === 0)
        console.log(`  ${name}: sent ${turn}/${most} turns (${((now() - began) / 1000).toFixed(0)} s)`);
    }
    const heap = async () =>
      pages[shownIndex]!.evaluate(() => {
        const m = (performance as any).memory;
        return m
          ? `${Math.round(m.usedJSHeapSize / 1048576)} MB of ${Math.round(m.jsHeapSizeLimit / 1048576)} MB`
          : "n/a";
      }).catch((e) => `unreadable (${String(e).split("\n")[0]})`);
    console.log(
      `  ${name}: all turns sent in ${((now() - began) / 1000).toFixed(0)} s; shown page JS heap ${await heap()}`,
    );
    for (let index = CHATS - 1; index >= 0; index--) {
      const turns = turnsOf(index);
      if (!turns) continue;
      await pages[index]!.waitForFunction((t) => document.body.textContent?.includes(t), `Grown answer ${turns}:`, {
        timeout: GROW_WAIT_MS,
        polling: 1000,
      });
    }
    console.log(`  ${name}: every chat drew its last turn; shown page JS heap ${await heap()}`);
    const growS = (now() - began) / 1000;
    console.log(`  ${name}: open and grown in ${growS.toFixed(1)} s${dropped ? `, ${dropped} records dropped` : ""}`);
    // Hide every chat but the shown one, as chat-100k-flat.bench.ts does (hidden document, composer blurred).
    for (const page of pages.slice(0, -1))
      await page.evaluate(() => {
        Object.defineProperty(document, "visibilityState", { configurable: true, get: () => "hidden" });
        Object.defineProperty(document, "hidden", { configurable: true, get: () => true });
        document.dispatchEvent(new Event("visibilitychange"));
        (document.activeElement as HTMLElement | null)?.blur?.();
      });
    const shown = pages[shownIndex]!;
    await shown.bringToFront();
    // Streams: every chat of the launch, TPS chunks a second each, until stopped.
    let streaming: ReturnType<typeof setInterval> | undefined;
    let word = 0;
    const stream = (on: boolean) => {
      if (on && !streaming) {
        for (let i = 0; i < CHATS; i++) {
          emit(sessionId(i), "mux", "user_message", { text: "Stream a reply" });
          emit(sessionId(i), "mux", "turn_started", {});
          setStatus(sessionId(i), "running");
        }
        let sent = 0;
        const t0 = now();
        streaming = setInterval(() => {
          const due = Math.floor(((now() - t0) / 1000) * TPS);
          for (; sent < due; sent++) for (let i = 0; i < CHATS; i++) chunk(sessionId(i), `word${word++} `);
        }, 5);
      } else if (!on && streaming) {
        clearInterval(streaming);
        streaming = undefined;
        for (let i = 0; i < CHATS; i++) {
          emit(sessionId(i), "mux", "turn_result", { status: "completed" });
          setStatus(sessionId(i), "ready");
        }
      }
    };
    return {
      name,
      shown,
      pages,
      stream,
      growS,
      close: async () => {
        stream(false);
        await context.close().catch(() => undefined);
        await server.close().catch(() => undefined);
        daemon.stop(true);
      },
    };
  };

  type Sample = {
    painted: number[];
    frame: number[];
    events: number[];
    work: number[];
    intervals: number[];
    invalid: number;
  };
  const fresh = (): Sample => ({ painted: [], frame: [], events: [], work: [], intervals: [], invalid: 0 });
  // One round: KEYS letters into the shown chat's composer at GAP ms, then read the probe and clear the composer.
  const round = async (launch: Launch, into: Sample) => {
    const page = launch.shown;
    await page.bringToFront();
    const prompt = page.locator(PROMPT).first();
    await prompt.click();
    await page.keyboard.press("Control+A");
    await page.keyboard.press("Backspace");
    await page.waitForTimeout(300);
    await page.evaluate(() => {
      const felt = (window as any).__felt;
      felt.keys = [];
      felt.intervals = [];
      felt.work = [];
      felt.events = new Map();
      felt.armed = true;
    });
    const letters = Array.from({ length: KEYS }, (_, i) => "abcdefghijklmnopqrstuvwxyz"[i % 26]!);
    const t0 = now();
    for (let i = 0; i < KEYS; i++) {
      const due = t0 + i * GAP;
      await new Promise((resolve) => setTimeout(resolve, Math.max(0, due - now())));
      await page.keyboard.press(letters[i]!);
    }
    await page
      .waitForFunction(
        (n) => (window as any).__felt.keys.filter((k: any) => k.painted !== undefined).length >= n,
        KEYS,
        {
          timeout: 10_000,
          polling: 50,
        },
      )
      .catch(() => undefined);
    const got = await page.evaluate(() => {
      const felt = (window as any).__felt;
      felt.armed = false;
      return {
        keys: felt.keys as { key: string; frame?: number; painted?: number }[],
        intervals: felt.intervals as number[],
        work: felt.work as number[],
        events: [...(felt.events as Map<number, number>).values()],
        text: (
          document.querySelector(
            ".acpmux-composer-prompt[contenteditable='true'], .acpmux-composer-prompt [contenteditable='true']",
          )?.textContent ?? ""
        ).replace(/​/g, ""),
      };
    });
    const ok =
      got.keys.length === KEYS && got.keys.every((k) => k.painted !== undefined) && got.text.endsWith(letters.join(""));
    if (!ok) {
      into.invalid += 1;
      console.log(
        `  ${launch.name}: invalid round (${got.keys.length} keys seen, text ${JSON.stringify(got.text.slice(-60))})`,
      );
    }
    for (const k of got.keys) {
      if (k.painted !== undefined) into.painted.push(k.painted);
      if (k.frame !== undefined) into.frame.push(k.frame);
    }
    // Event Timing reports only keys at 16 ms or more; the rest read 16, an upper bound.
    into.events.push(...got.events, ...Array(Math.max(0, got.keys.length - got.events.length)).fill(16));
    into.work.push(...got.work);
    into.intervals.push(...got.intervals);
  };

  const empty = await openLaunch("empty", 0, 0);
  const big = await openLaunch(`rows${ROWS}`, ROWS, HIDDEN_ROWS);
  const results = new Map<string, Sample>();
  for (const state of STATES) {
    const e = fresh();
    const b = fresh();
    for (let i = 0; i < ROUNDS; i++) {
      // Alternate which side goes first, so a drift inside a pair also cancels.
      const order: [Launch, Sample][] =
        i % 2
          ? [
              [big, b],
              [empty, e],
            ]
          : [
              [empty, e],
              [big, b],
            ];
      for (const [launch, sample] of order) {
        launch.stream(state === "stream");
        // Let the stream reach its rate (and an idle side its quiet) before the keys.
        await Bun.sleep(1000);
        await round(launch, sample);
        launch.stream(false);
      }
    }
    results.set(`empty_${state}`, e);
    results.set(state, b);
  }
  await big.close();
  await empty.close();

  const prefix = `chat_felt.typing.rows${ROWS}`;
  console.log(
    "state | keys | painted p50 / p95 / p99 | glyph_frame p50/p99 | event p99 | frame work p99 | over 8.33 | dropped | invalid",
  );
  const refresh = (s: Sample) => {
    const sorted = s.intervals.filter((x) => x > 0).sort((a, b) => a - b);
    return sorted.length >= 10 ? sorted[Math.floor((sorted.length - 1) * 0.1)]! : 1000 / 60;
  };
  for (const [state, s] of results) {
    const p50 = pct(s.painted, 0.5);
    const p95 = pct(s.painted, 0.95);
    const p99 = pct(s.painted, 0.99);
    const over8 = s.work.filter((w) => w > FRAME_BOUND).length;
    const dropped = s.intervals.filter((x) => x > 1.5 * refresh(s)).length;
    console.log(
      `${state} | ${s.painted.length} | ${r2(p50)} / ${r2(p95)} / ${r2(p99)} | ${r2(pct(s.frame, 0.5))}/${r2(pct(s.frame, 0.99))} | ` +
        `${r2(pct(s.events, 0.99))} | ${r2(pct(s.work, 0.99))} | ${over8}/${s.work.length} | ${dropped}/${s.intervals.length} | ${s.invalid}`,
    );
    const row = `${prefix}.${state}`;
    perfRow({ name: `${row}.invalid`, p50: s.invalid, p95: s.invalid, unit: "count", target: 0, floor: 0.5 });
    if (!s.painted.length) continue;
    perfRow({ name: `${row}.painted`, p50, p95, target: BOUND_P50 });
    perfRow({ name: `${row}.painted_p99`, p50: p99, p95: p99, target: BOUND_P99 });
    perfRow({ name: `${row}.glyph_frame`, p50: pct(s.frame, 0.5), p95: pct(s.frame, 0.99) });
    perfRow({ name: `${row}.event_ms`, p50: pct(s.events, 0.5), p95: pct(s.events, 0.99), target: BOUND_P99 });
    perfRow({ name: `${row}.frame_work_p99`, p50: pct(s.work, 0.5), p95: pct(s.work, 0.99), target: FRAME_BOUND });
    perfRow({ name: `${row}.frames_over_8ms`, p50: over8, p95: over8, unit: "count", target: 0, floor: 1 });
    perfRow({ name: `${row}.dropped`, p50: dropped, p95: dropped, unit: "count", target: 0, floor: 1 });
  }
  for (const state of STATES) {
    const b = results.get(state)!;
    const e = results.get(`empty_${state}`)!;
    if (!b.painted.length || !e.painted.length) continue;
    const ratio50 = pct(b.painted, 0.5) / pct(e.painted, 0.5);
    const ratio99 = pct(b.painted, 0.99) / pct(e.painted, 0.99);
    console.log(`${state}: ratio vs empty p50 ${r2(ratio50)}x, p99 ${r2(ratio99)}x`);
    perfRow({ name: `${prefix}.${state}.ratio_p50`, p50: ratio50, p95: ratio50, unit: "ratio", target: 1.2 });
    perfRow({ name: `${prefix}.${state}.ratio_p99`, p50: ratio99, p95: ratio99, unit: "ratio", target: 1.2 });
  }
  perfRow({ name: `${prefix}.grow_s`, p50: big.growS, p95: big.growS, unit: "s" });
} catch (error) {
  failed = true;
  console.error(`chat-felt-typing: ${error instanceof Error ? (error.stack ?? error.message) : String(error)}`);
} finally {
  await release();
}
process.exit(failed ? 1 : 0);
