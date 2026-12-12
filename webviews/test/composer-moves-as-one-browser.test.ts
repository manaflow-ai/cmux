// cmux-web-test-timeout: 900
// The composer's change moves the layout as one motion (Leo, 2026-12-12: "adding and removing attachments
// need to get the memo that the layout moves as one, not multiple motions. get the motion working as a
// unit, and look for how we can fix these entire classes of bugs"). In his recording the latest turn was a
// short reply, so the transcript kept empty room under it (the sent turn owns a view of height): each new
// line raised the rows with the composer, and then the room took the growth and the rows glided back down,
// two motions for one key. The same for an attachment placed and removed.
//
// On every painted frame this reads the composer box's top and edges, its controls row, and each row on
// screen by its id, and judges them with src/layout/oneMotion.ts: no box may turn back or stop and start
// again within one change (`split` 0). Each list that can draw the chat: TanStack (the default), the
// anchored list and the shipped VirtualTranscript.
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
import { judgeOneMotion } from "../src/layout/oneMotion";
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
    // A fresh worker transforms some 2,500 modules cold: 100 s (the default) ran out twice on the pool.
    await warmViteServer(vite, "/", { timeoutMs: 300_000 });
    for (const [name, engine] of engines) browsers.set(name, await engine.launch({ headless: true }));
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Samples each painted frame: the composer box's top and bottom, its controls row, each row on screen.
  const probe = (page: Page) =>
    page.evaluate(() => {
      const w = window as unknown as { __log: Record<string, number>[]; __stop: () => void };
      w.__log = [];
      const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
      w.__stop = window.cmuxAfterPaint(() => {
        const frame: Record<string, number> = {};
        const box = document.querySelector<HTMLElement>(".acpmux-composer-box");
        if (box) {
          const rect = box.getBoundingClientRect();
          frame["composer.top"] = rect.top;
          frame["composer.bottom"] = rect.bottom;
          const controls = box.querySelector<HTMLElement>(".acpmux-send");
          if (controls) frame["composer.controls"] = controls.getBoundingClientRect().top;
          const text = box.querySelector<HTMLElement>(".ProseMirror > :first-child");
          if (text) frame["composer.text"] = text.getBoundingClientRect().top;
          // Read for a split's account only (`dbg.`: never judged): the field's scroll and heights.
          const field = box.querySelector<HTMLElement>(".acpmux-md-field");
          if (field) {
            frame["dbg.fieldScroll"] = field.scrollTop;
            frame["dbg.fieldHeight"] = field.getBoundingClientRect().height;
            frame["dbg.fieldScrollHeight"] = field.scrollHeight;
          }
          const pm = box.querySelector<HTMLElement>(".ProseMirror");
          if (pm) frame["dbg.textHeight"] = pm.getBoundingClientRect().height;
        }
        frame["dbg.listScroll"] = scroller.scrollTop;
        frame["dbg.listScrollHeight"] = scroller.scrollHeight;
        const view = scroller.getBoundingClientRect();
        for (const row of scroller.querySelectorAll<HTMLElement>(".acpmux-thread > .acpmux-row, [data-row-id]")) {
          const id = row.getAttribute("data-row-id");
          if (!id) continue;
          const rect = row.getBoundingClientRect();
          if (rect.height > 0.5 && rect.bottom > view.top && rect.top < view.bottom) frame[`row:${id}`] = rect.top;
        }
        w.__log.push(frame);
      });
    });
  /// Stops sampling and judges the frames: each box's track, frame by frame (absent: undefined).
  const judge = async (page: Page, label: string) => {
    const log = await page.evaluate(() => {
      const w = window as unknown as { __log: Record<string, number>[]; __stop: () => void };
      w.__stop();
      return w.__log;
    });
    const names = new Set(log.flatMap((frame) => Object.keys(frame)));
    const tracks = new Map<string, (number | undefined)[]>();
    for (const name of names)
      tracks.set(
        name,
        log.map((frame) => frame[name]),
      );
    const judged = new Map([...tracks].filter(([name]) => !name.startsWith("dbg.")));
    const verdict = judgeOneMotion(judged as Map<string, number[]>);
    // Each split's account: its track and the field's and list's numbers around the frame it split at.
    const round = (value: number | undefined) => (value === undefined ? null : Math.round(value * 100) / 100);
    for (const split of verdict.splits.slice(0, 3)) {
      const from = Math.max(0, split.frame - 12);
      const around: Record<string, (number | null)[]> = {};
      for (const name of [
        split.label,
        "composer.top",
        "composer.text",
        ...[...names].filter((n) => n.startsWith("dbg.")),
      ])
        around[name] = (tracks.get(name) ?? []).slice(from, split.frame + 10).map(round);
      console.log(
        `MOVES_AS_ONE_SPLIT ${JSON.stringify({ label, split: split.label, frame: split.frame, from, around })}`,
      );
    }
    const moved = [...tracks].filter(([name, track]) => {
      const seen = track.filter((value): value is number => value !== undefined);
      return name.startsWith("row:") && seen.length > 1 && Math.max(...seen) - Math.min(...seen) > 0.5;
    }).length;
    console.log(
      `MOVES_AS_ONE ${JSON.stringify({ label, frames: log.length, split: verdict.split, rowsMoved: moved, splits: verdict.splits.slice(0, 6) })}`,
    );
    return { frames: log.length, ...verdict };
  };
  const pasteImage = (page: Page) =>
    page.evaluate(async () => {
      const canvas = document.createElement("canvas");
      canvas.width = 640;
      canvas.height = 400;
      const context = canvas.getContext("2d")!;
      context.fillStyle = "#3a6";
      context.fillRect(0, 0, 640, 400);
      const blob = await new Promise<Blob>((resolve) => canvas.toBlob((png) => resolve(png!), "image/png"));
      const data = new DataTransfer();
      data.items.add(new File([blob], "shot.png", { type: "image/png" }));
      const paste = new ClipboardEvent("paste", { clipboardData: data, bubbles: true, cancelable: true });
      if (paste.clipboardData !== data) Object.defineProperty(paste, "clipboardData", { value: data });
      document.querySelector(".acpmux-composer-box .ProseMirror")!.dispatchEvent(paste);
    });

  const LISTS = { tanstack: undefined, anchored: "tanstackVirtual=0", shipped: "anchoredList=0" } as const;
  for (const [name] of engines)
    for (const [list, hash] of Object.entries(LISTS))
      test(`${name}, ${list} list: under a short reply, lines and an attachment each move the layout as one`, async () => {
        history();
        const page = await browsers.get(name)!.newPage({ viewport: { width: 900, height: 640 } });
        await installPaintedFrames(page);
        const { port } = vite!.httpServer!.address() as { port: number };
        const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
        await page.goto(
          `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}${hash ? `&${hash}` : ""}`,
        );
        await page.getByText("History paragraph 13.").waitFor();
        // fixed-wait: the opened chat settles.
        await page.waitForTimeout(600);
        const field = page.locator(".acpmux-composer-box .ProseMirror").first();
        await field.click();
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
        const results: Awaited<ReturnType<typeof judge>>[] = [];
        // Lines typed, then taken back, at a person's pace: each line its own change.
        await probe(page);
        for (const line of ["One", "Two", "Three"]) {
          await page.keyboard.press("Shift+Enter");
          await page.keyboard.type(line, { delay: 5 });
          // fixed-wait: a person's pace between lines.
          await page.waitForTimeout(400);
        }
        for (const line of ["Three", "Two", "One"]) {
          for (let k = 0; k <= line.length; k++) await page.keyboard.press("Backspace");
          // fixed-wait: a person's pace between lines.
          await page.waitForTimeout(400);
        }
        results.push(await judge(page, `${name}/${list}/lines`));
        // An attachment placed, then removed with its ×.
        await probe(page);
        await pasteImage(page);
        await page.waitForFunction(
          () => {
            const image = document.querySelector<HTMLImageElement>(".acpmux-composer-box [data-inline-attachment] img");
            return !!image && image.complete && image.naturalWidth > 0;
          },
          undefined,
          { timeout: 30_000 },
        );
        // fixed-wait: the placement's motion comes to rest.
        await page.waitForTimeout(700);
        const chip = page.locator(".acpmux-composer-box [data-inline-attachment]").first();
        await chip.hover();
        await chip.locator(".acpmux-attachment-remove").click();
        await page.waitForFunction(
          () => !document.querySelector(".acpmux-composer-box [data-inline-attachment]"),
          undefined,
          { timeout: 10_000 },
        );
        // fixed-wait: the removal's motion comes to rest.
        await page.waitForTimeout(700);
        results.push(await judge(page, `${name}/${list}/attachment`));
        await page.close();
        for (const result of results) {
          expect(result.frames).toBeGreaterThan(20);
          expect(result.splits).toEqual([]);
        }
      });
});
