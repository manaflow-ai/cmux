// cmux-web-test-timeout: 900
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// A chat loads in one motion, however slowly its records come (https://github.com/manaflow-ai/cmux/issues/48498,
// https://github.com/manaflow-ai/cmux/issues/66573). Austin, 2026-11-29: "a lot of layout shifts with the chat
// loading. Sometimes it starts from the bottom, it loads up, and then it just shifts all the way to the top... If
// there's not enough content to fill the page, it goes to the top... We just do it right the first time".
//
// The real pane's dev entry opens chats from a stand-in acpmux that pages them as acpmux does
// (bench/daemonPage.ts: the newest `limit` records within `maxBytes`, older pages on `_acpmux/events
// beforeSeq`), with throttled delivery: the attach comes back late and every older page later still, as from a
// busy daemon or a Cloud machine. The chats are the recorded acpmux chat the replay gallery plays
// (replay/replayFixture.ts), that chat behind a file read too big for the open's first page (the pane's first
// page is 16 KB, direct.ts FIRST_PAGE_BYTES, so a short chat with one long read opens on a cut page and pages the
// rest in), and a long real-shaped chat (loadFixture.ts).
//
// Every painted frame from navigation (or from the sidebar's `chat.select` for a switch) is read: the rows in
// view (id, top) and the scroller's offset. From the first frame that shows a row, a row in view in two
// frames in a row must not move (> 1 px), no frame may show no row, and the offset must not turn back. One
// `chat-load-no-jump:` JSON line per case gives the numbers a PR quotes before and after.
//
//   CMUX_BROWSER_TESTS=1 bun test test/chat-load-no-jump-browser.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { newestPage } from "../bench/daemonPage";
import { loadTurn } from "../src/agent-session/acpmux/loadFixture";
import { replayFixtureEvents } from "../src/agent-session/acpmux/replay/replayFixture";
import { TRANSCRIPT_ROW } from "../src/agent-session/acpmux/transcriptSelectors";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("chat-load-no-jump-browser.test.ts", async () => {
  setDefaultTimeout(600_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`chat-load-no-jump: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("chat load no jump", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  /// Throttled delivery: the attach's round trip, and every other call's (older pages, the prompt index).
  const LATENCY = { attach: 350, call: 900 };
  /// Nothing in view changed this long after the chat's latest line showed: the load is over.
  const QUIET_MS = 2_500;
  const LIMIT_MS = 25_000;
  /// A chat that starts at the view's top has its first row within this of it (thread top padding + inset).
  const TOP_BAND_PX = 120;
  /// Max time a held short open may stay out of sight here: one older read's round trip plus frames.
  const HOLD_MAX_MS = 2_000;

  type Rec = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
  type Chat = { id: string; title: string; events: Rec[]; latest: string };
  const START = Date.UTC(2026, 10, 1, 9, 0, 0);
  const restamp = (id: string, events: Omit<Rec, "sessionId" | "seq">[]): Rec[] =>
    events.map((event, index) => ({ ...event, sessionId: id, seq: index + 1 }));
  const update = (body: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update: body },
  });

  /// The recorded chat as acpmux's log holds it.
  const recorded = (id: string): Chat => ({
    id,
    title: "Recorded chat",
    events: restamp(id, replayFixtureEvents()),
    latest: "All 12 tests in api/client.test.ts pass.",
  });
  /// The recorded chat behind a turn that read a 40 KB file: the open's first page is cut and the rest pages in,
  /// and the whole chat is still shorter than the view once its read folds.
  const recordedAfterRead = (id: string): Chat => {
    const file = Array.from(
      { length: 700 },
      (_, i) => `export const limit${i} = clamp(total${i}, ceiling); // ${i}`,
    ).join("\n");
    const first: Omit<Rec, "sessionId" | "seq">[] = [
      { at: START, dir: "mux", kind: "user_message", msg: { text: "Read api/limits.ts and tell me what it caps." } },
      { at: START + 1, dir: "mux", kind: "turn_started", msg: {} },
      {
        at: START + 2,
        dir: "in",
        kind: "tool_call",
        msg: update({
          sessionUpdate: "tool_call",
          toolCallId: "read-limits",
          kind: "read",
          title: "Read api/limits.ts",
          status: "completed",
          locations: [{ path: "api/limits.ts" }],
          content: [{ type: "content", content: { type: "text", text: file } }],
        }),
      },
      {
        at: START + 3,
        dir: "in",
        kind: "agent_message_chunk",
        msg: update({
          sessionUpdate: "agent_message_chunk",
          content: { type: "text", text: "It caps each total at the ceiling." },
        }),
      },
      { at: START + 4, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
    ];
    return {
      ...recorded(id),
      title: "Recorded chat after a read",
      events: restamp(id, [...first, ...replayFixtureEvents()]),
    };
  };
  /// A long real-shaped chat: many screens, older pages paged in as the view asks.
  const long = (id: string, turns: number): Chat => {
    const events: Omit<Rec, "sessionId" | "seq">[] = [];
    for (let turn = 0; turn < turns; turn += 1)
      for (const step of loadTurn(turn, { diffLines: 30, logLines: 40 }))
        events.push(
          "update" in step
            ? {
                at: START + turn * 60_000,
                dir: "in",
                kind: String(step.update.sessionUpdate),
                msg: update(step.update),
              }
            : { at: START + turn * 60_000, dir: "mux", kind: step.mux, msg: step.msg ?? {} },
        );
    return { id, title: "Long chat", events: restamp(id, events), latest: `Done with turn ${turns - 1}:` };
  };
  const chats = [
    recorded("0190a000-0000-7000-8000-00000004a001"),
    recordedAfterRead("0190a000-0000-7000-8000-00000004a002"),
    long("0190a000-0000-7000-8000-00000004a003", 80),
  ];
  const [RECORDED, AFTER_READ, LONG] = chats as [Chat, Chat, Chat];
  const listed = (c: Chat) => ({
    sessionId: c.id,
    cwd: "/mock/project",
    title: c.title,
    harness: "claude",
    family: "claude",
    model: "claude-sonnet",
    status: "idle",
    turnCount: c.events.filter((event) => event.kind === "user_message").length,
    createdAt: START,
    updatedAt: c.events.at(-1)!.at + chats.indexOf(c),
    lastSeq: c.events.length,
    currentModeId: "default",
  });
  const find = (params: Record<string, any>) => chats.find((c) => c.id === params.sessionId) ?? RECORDED;
  const answer = (method: string, params: Record<string, any>): unknown => {
    const c = find(params);
    const lastSeq = c.events.length;
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: chats.map(listed) };
      case "_acpmux/attach": {
        const { page, hasMore } = newestPage(c.events, {
          limit: Number(params.limit ?? 400),
          maxBytes: params.maxBytes,
        });
        let turnOpener: unknown = null;
        for (let at = (page[0]?.seq ?? 1) - 2; hasMore && at >= 0; at -= 1)
          if (c.events[at]!.kind === "user_message" && c.events[at]!.dir === "mux") {
            turnOpener = c.events[at];
            break;
          }
        return { session: listed(c), lastSeq, events: page, hasMore, turnOpener };
      }
      case "_acpmux/events": {
        const before = params.beforeSeq === undefined ? Infinity : Number(params.beforeSeq);
        if (params.promptIndex === true)
          return {
            events: c.events
              .filter((event) => event.kind === "user_message" && event.seq < before)
              .map((event) => ({ ...event, msg: { text: String((event.msg as { text?: string }).text ?? "") } })),
            hasMore: false,
            lastSeq,
          };
        if (params.beforeSeq === undefined) return { events: [], hasMore: false, lastSeq };
        const { page, hasMore } = newestPage(c.events, {
          limit: Number(params.limit ?? 400),
          beforeSeq: before,
          maxBytes: params.maxBytes,
        });
        return { events: page, hasMore, lastSeq };
      }
      case "acp.trust.get":
        return { cwd: "/mock/project", level: "trusted" };
      default:
        return null;
    }
  };

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const url = (session: string) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    return `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${session}`;
  };
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
          if (message.id === undefined) return;
          const result = answer(message.method, message.params ?? {});
          const late =
            message.method === "_acpmux/attach"
              ? LATENCY.attach
              : message.method === "_acpmux/events"
                ? LATENCY.call
                : 15;
          // fixed-wait: the throttled daemon's round trip is the condition under test.
          setTimeout(() => ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result })), late);
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
    });
    await vite.listen();
    await warmViteServer(vite, "/");
  });
  afterAll(async () => {
    await vite?.close();
    await daemon?.stop(true);
  });

  type Frame = {
    t: number;
    rows: { id: string; top: number }[];
    scrollTop: number | null;
    marker: boolean;
    /// True while a short cut chat waits out of sight for the older fill read (transcript/openHold.ts).
    held: boolean;
  };
  /// Runs in the page: records every painted frame that differs from the one before, until nothing in view
  /// changed for `quietMs` after `marker` first showed (or `limitMs`), into `window.__noJump`.
  const recorder = ({
    marker,
    quietMs,
    limitMs,
    rowSelector,
  }: {
    marker: string;
    quietMs: number;
    limitMs: number;
    rowSelector: string;
  }) => {
    const started = performance.now();
    const frames: Frame[] = [];
    let last = "";
    let changedAt = started;
    let seen = false;
    let first: () => void = () => {};
    const w = window as unknown as { __noJumpStarted: Promise<void>; __noJump: Promise<Frame[]> };
    w.__noJumpStarted = new Promise<void>((resolve) => (first = resolve));
    w.__noJump = new Promise<Frame[]>((resolve) => {
      window.cmuxAfterPaint(() => {
        const now = performance.now();
        const scroller = document.querySelector<HTMLElement>(".acpmux-scroll");
        const root = document.getElementById("root");
        const held = scroller?.hasAttribute("data-open-hold") ?? false;
        const hidden = !root || getComputedStyle(root).opacity === "0" || root.style.opacity === "0";
        const view = scroller && !hidden ? scroller.getBoundingClientRect() : undefined;
        const rows: { id: string; top: number }[] = [];
        let marked = false;
        const fading = scroller?.getAnimations?.().some((animation) => animation.playState === "running") ?? false;
        if (!held && view && view.height > 0 && (fading || Number(getComputedStyle(scroller!).opacity) > 0))
          for (const row of Array.from(scroller!.querySelectorAll<HTMLElement>(rowSelector))) {
            const box = row.getBoundingClientRect();
            if (box.height <= 0 || box.bottom <= view.top || box.top >= view.bottom) continue;
            rows.push({ id: row.dataset.rowId ?? "", top: box.top - view.top });
            if (!marked && (row.textContent ?? "").includes(marker)) marked = true;
          }
        rows.sort((a, b) => a.top - b.top);
        if (marked) seen = true;
        const frame: Frame = {
          t: now - started,
          rows,
          scrollTop: view ? scroller!.scrollTop : null,
          marker: marked,
          held,
        };
        const signature = JSON.stringify([
          frame.held,
          rows.map((row) => [row.id, Math.round(row.top)]),
          frame.scrollTop === null ? null : Math.round(frame.scrollTop),
        ]);
        if (signature !== last) {
          last = signature;
          changedAt = now;
          frames.push(frame);
          if (frames.length === 1) first();
        }
        if (now - started < limitMs && (!seen || now - changedAt < quietMs)) return;
        resolve(frames);
        return false;
      });
    });
  };

  type Judged = {
    shifts: string[];
    blank: number;
    reversals: number;
    firstAtLatest: boolean;
    firstTop: number | undefined;
    frames: number;
    trace: string[];
  };
  /// From the first frame that shows a row (`from` for a switch: the frame after the one before it).
  /// Held frames of a short cut chat (`data-open-hold`) wait for the fill read by design (at most `HOLD_MAX_MS`).
  const judge = (all: Frame[], from?: number): Judged => {
    const start = from ?? all.findIndex((frame) => frame.rows.length > 0);
    const heldAt = all.findIndex((frame) => frame.held);
    const released = heldAt < 0 ? undefined : all.slice(heldAt).find((frame) => !frame.held);
    const heldMs = heldAt < 0 ? 0 : (released?.t ?? Number.POSITIVE_INFINITY) - all[heldAt]!.t;
    expect(heldMs).toBeLessThan(HOLD_MAX_MS);
    expect(all.some((frame) => frame.held && (frame.marker || frame.rows.length > 0))).toBe(false);
    const frames = (start < 0 ? [] : all.slice(start)).filter((frame) => !(frame.held && frame.rows.length === 0));
    const shifts: string[] = [];
    let blank = 0;
    let reversals = 0;
    let direction = 0;
    for (let at = 1; at < frames.length; at += 1) {
      const before = new Map(frames[at - 1]!.rows.map((row) => [row.id, row.top]));
      const now = frames[at]!;
      if (now.rows.length === 0) blank += 1;
      for (const row of now.rows) {
        const was = before.get(row.id);
        if (was !== undefined && Math.abs(row.top - was) > 1)
          shifts.push(`@${at} ${now.t.toFixed(0)}ms ${row.id} ${Math.round(was)}->${Math.round(row.top)}`);
      }
      const a = frames[at - 1]!.scrollTop;
      const b = now.scrollTop;
      if (a === null || b === null || Math.abs(b - a) <= 1) continue;
      const sign = Math.sign(b - a);
      if (direction !== 0 && sign !== direction) reversals += 1;
      direction = sign;
    }
    const trace = frames
      .slice(0, 30)
      .map(
        (frame) =>
          `${frame.t.toFixed(0)}ms top=${frame.scrollTop?.toFixed(0)} rows=${frame.rows.length} first=${frame.rows[0] ? Math.round(frame.rows[0].top) : "-"} last=${frame.rows.at(-1) ? Math.round(frame.rows.at(-1)!.top) : "-"}`,
      );
    return {
      shifts,
      blank,
      reversals,
      firstAtLatest: frames[0]?.marker ?? false,
      firstTop: frames[0]?.rows[0]?.top,
      frames: frames.length,
      trace,
    };
  };
  const holds = (name: string, judged: Judged) => {
    console.log(
      `chat-load-no-jump: ${JSON.stringify({ name, shifts: judged.shifts.length, blank: judged.blank, reversals: judged.reversals, firstAtLatest: judged.firstAtLatest, frames: judged.frames })}` +
        (judged.shifts.length ? `\n  ${judged.shifts.slice(0, 12).join("\n  ")}` : "") +
        `\n  ${judged.trace.join("\n  ")}`,
    );
    expect({
      shifts: judged.shifts,
      blank: judged.blank,
      reversals: judged.reversals,
      firstAtLatest: judged.firstAtLatest,
    }).toEqual({
      shifts: [],
      blank: 0,
      reversals: 0,
      firstAtLatest: true,
    });
  };
  const install = (c: Chat) =>
    `(${recorder.toString()})(${JSON.stringify({ marker: c.latest, quietMs: QUIET_MS, limitMs: LIMIT_MS, rowSelector: TRANSCRIPT_ROW })})`;

  for (const [engineName, engine] of engines)
    describe(engineName, () => {
      let browser: Browser | undefined;
      beforeAll(async () => {
        browser = await engine.launch({ headless: true });
        const warm = await browser.newPage();
        await warm.goto(url(RECORDED.id));
        await warm.getByText(RECORDED.latest, { exact: false }).first().waitFor({ timeout: 90_000 });
        await warm.close();
      });
      afterAll(async () => {
        await browser?.close();
      });
      const coldOpen = async (c: Chat) => {
        const tab: Page = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
        try {
          await installPaintedFrames(tab);
          await tab.addInitScript(`window.addEventListener("DOMContentLoaded", () => ${install(c)})`);
          await tab.goto(url(c.id));
          return judge(
            (await tab.evaluate(() => (window as unknown as { __noJump: Promise<Frame[]> }).__noJump)) as Frame[],
          );
        } finally {
          await tab.close();
        }
      };
      for (const c of chats)
        test(`cold open, throttled: ${c.title} lands once and holds still`, async () => {
          const judged = await coldOpen(c);
          holds(`${engineName} cold ${c.title}`, judged);
          if (c !== LONG) expect(judged.firstTop).toBeLessThan(TOP_BAND_PX);
        });
      test("switching between chats over a throttled daemon lands each once and holds still", async () => {
        const tab = await browser!.newPage({ viewport: { width: 1000, height: 760 } });
        try {
          await installPaintedFrames(tab);
          await tab.goto(url(LONG.id));
          await tab.getByText(LONG.latest, { exact: false }).first().waitFor({ timeout: 60_000 });
          for (const target of [AFTER_READ, RECORDED, LONG, AFTER_READ]) {
            await tab.evaluate(install(target));
            await tab.evaluate(() => (window as unknown as { __noJumpStarted: Promise<void> }).__noJumpStarted);
            await tab.evaluate(
              (id) =>
                (
                  window as unknown as {
                    cmuxAcpmuxActions: Record<string, (p: Record<string, unknown>) => Promise<unknown>>;
                  }
                ).cmuxAcpmuxActions["chat.select"]!({ sessionId: id }),
              target.id,
            );
            const frames = (await tab.evaluate(
              () => (window as unknown as { __noJump: Promise<Frame[]> }).__noJump,
            )) as Frame[];
            const judged = judge(frames, frames.length > 1 ? 1 : 0);
            holds(`${engineName} switch to ${target.title}`, judged);
            if (target !== LONG) expect(judged.firstTop).toBeLessThan(TOP_BAND_PX);
          }
        } finally {
          await tab.close();
        }
      });
    });
});
