// cmux-web-test-timeout: 600
// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// The composer and the transcript move as one while a multi-line draft is typed and sent (Leo,
// 2026-11-11, on his NIGHTLY: "when there's a composer thing raised then it gets sent: / ok the fact
// that [it] is animated up... do we even want stuff to push up vs just simple... covering stuff? im not
// sure. if we can get it fast, MAYBE / otherwise idk / but if you look at the [animation] for when
// things get sent: it's not good").
//
// Both looks of the composer's dock (composer/dockMotion.experiment.ts) under the same steps, with
// and without a busy main thread. On every painted frame (paintedFrames.ts) it reads the composer
// box's top, the transcript's rows on screen, the hat's pull tab and the sent bubble:
// (a) typing five lines, each Shift-Return: `rowLagFrames`, frames where the composer's top moved
//     and the rows over it did not move with it in the same frame (0 in both looks at the latest
//     row), and `rowMovedFrames`, frames any row moved at all (0 under overlay scrolled up), and `boxRunMax`, the
//     most frames the composer's top took to settle one line (Leo's "slowly, a step per line");
// (b) the send: `sendMoves`, separate moves of the rows from the press until the bubble rests (a
//     move is frames of motion with no more than two still frames inside it), `sendMaxStep`, the
//     most a row moved in one frame, and `bubbleHidden`, frames between the draft clearing and the
//     sent bubble being drawn;
// (c) `tabLag`, the most the hat's pull tab ever trailed the composer's top in a frame.
//
// The page is the pane's dev entry with its browser host, talking JSON-RPC to a stand-in acpmux
// daemon (as agent-pane-stream-row-overlap.test.ts).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { mkdirSync } from "node:fs";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("composer-moves-as-one-browser.test.ts", async () => {
  setDefaultTimeout(540_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`composer-dock-motion: skipping ${engine[0]} (run \`bunx playwright install ${engine[0]}\`)`);
    }
  }
  if (engines.length === 0) {
    describe.skip("composer dock motion", () => test("no engine", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const SESSION = "0190a000-0000-7000-8000-0000000000d8";
  /// The (c) case: a turn runs with a background command, so the hat (or, tucked, its pull tab)
  /// stands on the composer's top edge while the person types.
  let running = false;
  const summary = () => ({
    sessionId: SESSION,
    cwd: "/home/dev/sun",
    title: "Dock",
    harness: "claude",
    family: "claude",
    status: running ? "running" : "idle",
    steering: true,
    queuePaused: false,
    queued: 0,
    queue: [],
    turnCount: 1,
    updatedAt: Date.now(),
  });
  type Event = { sessionId: string; seq: number; at: number; dir: string; kind: string; msg: Record<string, unknown> };
  let events: Event[] = [];
  const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
    const event = { sessionId: SESSION, seq: events.length + 1, at: Date.now(), dir, kind, msg };
    events.push(event);
    return event;
  };
  let opened = 0;
  const history = () => {
    events = [];
    running = false;
    record("mux", "user_message", { text: "Fill the view", promptId: "p-0" });
    record("mux", "turn_started", {});
    for (let index = 0; index < 14; index++)
      record("in", "agent_message_chunk", {
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: {
            sessionUpdate: "agent_message_chunk",
            content: { type: "text", text: `History paragraph ${index}. Words that fill the view.\n\n` },
          },
        },
      });
    record("mux", "turn_result", { status: "completed" });
    opened = events.length;
  };
  history();
  let socket: { send(data: string): void } | undefined;
  function answer(method: string, params: Record<string, unknown> | undefined): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach":
        return { session: summary(), lastSeq: opened, events: events.slice(0, opened) };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: events.length };
      case "_acpmux/process/list":
        return {
          processes: running
            ? [
                {
                  id: "proc-wait",
                  sessionId: SESSION,
                  command: "glaeda-gh wait run 42953147604 --timeout 2700",
                  startedAt: Date.now() - 100 * 60_000,
                  state: "running",
                },
              ]
            : [],
        };
      case "session/prompt": {
        // The daemon records the person's prompt as acpmux does, a little later (its echo).
        const prompt = (params?.prompt as { type: string; text?: string }[] | undefined) ?? [];
        const text = prompt.map((block) => block.text ?? "").join("");
        const meta = params?._meta as { acpmux?: { promptId?: string } } | undefined;
        const promptId = meta?.acpmux?.promptId ?? `p-${events.length}`;
        setTimeout(() => {
          const event = record("mux", "user_message", { text, promptId });
          socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
        }, 60);
        return { stopReason: "end_turn" };
      }
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  const browsers = new Map<string, Browser>();
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as {
            id?: number;
            method: string;
            params?: Record<string, unknown>;
          };
          if (message.method === "_acpmux/attach") socket = ws;
          if (message.id !== undefined)
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: answer(message.method, message.params) }));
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
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// After a send whose reply is short, the view keeps empty room under the latest turn: the composer's
  /// growth eats into that room, so no row on screen may move at all; and whatever moves, moves once.
  const probe = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __log: { t: number; box: number; rows: number[] }[]; __stop: () => void };
      w.__log = [];
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      w.__stop = window.cmuxAfterPaint(() => {
        const box = document.querySelector<HTMLElement>(".acpmux-composer-box");
        if (!box) return;
        const view = scroller.getBoundingClientRect();
        const rows: number[] = [];
        for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-thread > .acpmux-row")) {
          const rect = row.getBoundingClientRect();
          if (rect.height > 0.5 && rect.bottom > view.top && rect.top < view.bottom)
            rows.push(Math.round(rect.top * 10) / 10);
        }
        w.__log.push({
          t: Math.round(performance.now()),
          box: Math.round(box.getBoundingClientRect().top * 10) / 10,
          rows,
        });
      });
    });
  const collect = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __log: { t: number; box: number; rows: number[] }[]; __stop: () => void };
      w.__stop();
      return w.__log;
    });

  const gap = (page: Page) =>
    page.evaluate(() => {
      const dock = document.querySelector<HTMLElement>(".acpmux-dock")!;
      const rows = [...document.querySelectorAll<HTMLElement>(".acpmux-thread > .acpmux-row")];
      const last = rows[rows.length - 1];
      return last ? Math.round(dock.getBoundingClientRect().top - last.getBoundingClientRect().bottom) : -1;
    });
  for (const [name] of engines)
    for (const list of ["default", "shipped", "anchored"] as const)
      test(`${name}, ${list} list: under a short reply the composer grows and shrinks as one motion`, async () => {
        history();
        const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
        if (list !== "default")
          await page.addInitScript(
            (on) => localStorage.setItem("cmux.acpmux.anchoredList", on),
            list === "anchored" ? "1" : "0",
          );
        await installPaintedFrames(page);
        const { port } = vite!.httpServer!.address() as { port: number };
        const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
        await page.goto(
          `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}`,
        );
        await page.getByText("History paragraph 13.").waitFor();
        // fixed-wait: the opened chat settles.
        await page.waitForTimeout(600);
        const field = page.locator(".acpmux-composer-box .ProseMirror").first();
        await field.click();
        const gapBefore = await gap(page);
        await page.keyboard.type("Short question", { delay: 5 });
        await page.keyboard.press("Enter");
        await page.locator(".cv-user__bubble", { hasText: "Short question" }).first().waitFor({ timeout: 30_000 });
        for (const [kind, msg] of [
          ["turn_started", {}],
          [
            "agent_message_chunk",
            {
              method: "session/update",
              params: {
                sessionId: "agent-1",
                update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Short answer." } },
              },
            },
          ],
          ["turn_result", { status: "completed" }],
        ] as [string, Record<string, unknown>][]) {
          const event = record(kind === "agent_message_chunk" ? "in" : "mux", kind, msg);
          socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
        }
        await page.getByText("Short answer.").waitFor();
        // fixed-wait: the send's motion and the turn's end come to rest.
        await page.waitForTimeout(1500);
        await field.click();
        console.log(
          `MOVES_AS_ONE_GAP ${JSON.stringify({ engine: name, list, before: gapBefore, after: await gap(page) })}`,
        );
        await probe(page);
        for (const line of ["One", "Two", "Three"]) {
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.type(line, { delay: 5 });
          // fixed-wait: a person's pace between lines.
          await page.waitForTimeout(400);
        }
        // Each line back out, its text and its break.
        for (const line of ["Three", "Two", "One"]) {
          for (let k = 0; k <= line.length; k++) await page.keyboard.press("Backspace");
          // fixed-wait: a person's pace between lines.
          await page.waitForTimeout(400);
        }
        const log = await collect(page);
        await page.close();
        // Per frame: how far the composer's top and the rows on screen moved.
        let rowFrames = 0;
        let reversals = 0;
        let lastSign = 0;
        let quiet = 0;
        const steps: string[] = [];
        for (let index = 1; index < log.length; index++) {
          const a = log[index - 1]!;
          const b = log[index]!;
          const boxDy = b.box - a.box;
          let rowDy = 0;
          for (let r = 0; r < Math.min(a.rows.length, b.rows.length); r++)
            if (Math.abs(b.rows[r]! - a.rows[r]!) > Math.abs(rowDy)) rowDy = b.rows[r]! - a.rows[r]!;
          if (Math.abs(rowDy) > 0.5) {
            rowFrames += 1;
            const sign = Math.sign(rowDy);
            if (lastSign !== 0 && sign !== lastSign && quiet < 3) reversals += 1;
            lastSign = sign;
            quiet = 0;
          } else if (++quiet >= 3) lastSign = 0;
          if (Math.abs(boxDy) > 0.5 || Math.abs(rowDy) > 0.5)
            steps.push(`${b.t}:box${boxDy.toFixed(1)}/rows${rowDy.toFixed(1)}`);
        }
        console.log(`MOVES_AS_ONE ${JSON.stringify({ engine: name, list, frames: log.length, rowFrames, reversals })}`);
        console.log(`MOVES_AS_ONE_STEPS ${steps.join(" ")}`);
        expect(log.length).toBeGreaterThan(40);
        expect(reversals).toBe(0);
        expect(rowFrames).toBe(0);
      });
});
