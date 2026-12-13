// cmux-web-test-timeout: 240
// l10n-allow-file: test fixture prompts, not shipped UI.
// A long chat with pending prompts keeps its latest row visible and preserves its scroll anchor
// as the queue changes or the composer grows. Real Chromium and WebKit with wheel and key events.
import { afterAll, afterEach, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type BrowserType, type Page } from "playwright";
import { PAPERCUT_CHAT, papercutEvents } from "./support/papercutChat";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { MAIN_DOCK } from "../src/agent-session/acpmux/composerSelectors";

await requireBrowserLane("agent-pane-queue-scroll-bottom.test.ts", async () => {
  /// Pins the composer dock to its push arm (composer/dockMotion.experiment.ts): these cases measure the
  /// rows riding the composer's growth, which the overlay arm (the default) leaves still under the card
  /// by design (test/agent-pane-composer-dock-motion.test.ts measures both arms).
  const pushDock = () => localStorage.setItem("cmux.experiments", JSON.stringify({ "composer-dock-motion": "push" }));
  setDefaultTimeout(300_000);
  const engines: [string, BrowserType][] = [];
  for (const engine of [
    ["chromium", chromium],
    ["webkit", webkit],
  ] as [string, BrowserType][]) {
    try {
      await (await engine[1].launch({ headless: true })).close();
      engines.push(engine);
    } catch {
      console.warn(`agent-pane-queue-scroll-bottom: skipping ${engine[0]}`);
    }
  }
  if (engines.length === 0) {
    describe.skip("queue scroll bottom", () => test("browsers", () => {}));
    return;
  }

  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");
  const queue = ["one", "two", "three", "four", "five", "six"].map((word, index) => ({
    promptId: `q-${index + 1}`,
    prompt: `The ${word} queued prompt, about the parser and its tests`,
  }));
  const chatWithQueue = (queue: { promptId: string; prompt: string }[], running: boolean, fields = {}) => {
    const { events, session } = papercutEvents({
      turns: 40,
      running,
      session: { steering: true, queuePaused: false, ...fields },
    });
    return { events, session: { ...session, queued: queue.length, queue } };
  };
  /// A second chat, idle, with one queued prompt of its own: switched to from the first (#24182).
  const OTHER_CHAT = "0190a000-0000-7000-8000-00000000fc02";
  const other = chatWithQueue([{ promptId: "b-1", prompt: "The other chat's queued prompt, about the docs" }], false, {
    sessionId: OTHER_CHAT,
    title: "Other papercuts",
  });
  other.events.forEach((event) => (event.sessionId = OTHER_CHAT));
  const initialChats = new Map([
    [PAPERCUT_CHAT, chatWithQueue(queue, true)],
    [OTHER_CHAT, other],
  ]);
  let chats = structuredClone(initialChats);
  const answer = (method: string, params: { sessionId?: string; afterSeq?: number }): unknown => {
    const chat = chats.get(params.sessionId ?? PAPERCUT_CHAT) ?? chats.get(PAPERCUT_CHAT)!;
    switch (method) {
      case "initialize":
        return {
          protocolVersion: 1,
          _meta: { acpmux: { origin: "local", extensions: [], operations: [] } },
        };
      case "_acpmux/watch":
        return { sessions: [...chats.values()].map((each) => each.session) };
      case "_acpmux/attach":
        return {
          session: chat.session,
          lastSeq: chat.session.lastSeq,
          events: chat.events,
          hasMore: false,
        };
      case "_acpmux/events": {
        const afterSeq = params.afterSeq ?? chat.session.lastSeq;
        return {
          events: chat.events.filter((event) => event.seq > afterSeq),
          hasMore: false,
          lastSeq: chat.session.lastSeq,
        };
      }
      default:
        return null;
    }
  };
  /// Another client takes a prompt off the queue. Keep the session listing and attach history
  /// current so a reconnect can read the same state as the live event presents.
  let socket: { send(data: string): void } | undefined;
  const removePrompt = (kind: "dequeued" | "queue_removed", promptId: string, sessionId = PAPERCUT_CHAT) => {
    const chat = chats.get(sessionId)!;
    const remaining = chat.session.queue.filter((entry) => entry.promptId !== promptId);
    chat.session = { ...chat.session, queue: remaining, queued: remaining.length, lastSeq: chat.session.lastSeq + 1 };
    const event = { sessionId, seq: chat.session.lastSeq, at: Date.now(), dir: "mux", kind, msg: { promptId } };
    chat.events.push(event);
    socket!.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: event }));
  };
  const browsers = new Map<string, Browser>();
  let activePage: Page | undefined;
  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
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
            params?: { sessionId?: string; afterSeq?: number };
          };
          if (message.method === "_acpmux/attach") socket = ws;
          if (message.id !== undefined)
            ws.send(
              JSON.stringify({
                jsonrpc: "2.0",
                id: message.id,
                result: answer(message.method, message.params ?? {}),
              }),
            );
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
  afterEach(async () => {
    await activePage?.close();
    activePage = undefined;
    socket = undefined;
  });
  afterAll(async () => {
    for (const browser of browsers.values()) await browser.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Where the transcript's end is, in a painted frame: `fromEnd` is the scroller's distance from its
  /// end, `gap` how far the last row ends above the bottom stack (negative: under it).
  type Placement = { top: number; fromEnd: number; gap: number };
  /// The placement in each painted frame for `ms`, starting with the next one; `act` runs first.
  async function paintedFor(page: Page, ms: number, act?: () => Promise<unknown>): Promise<Placement[]> {
    const done = page.evaluate(
      ({ ms, MAIN_DOCK }) =>
        new Promise<Placement[]>((resolve) => {
          const out: Placement[] = [];
          let start: number | undefined;
          window.cmuxAfterPaint((frame) => {
            start ??= frame;
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const rows = document.querySelectorAll<HTMLElement>(".acpmux-thread .acpmux-row");
            const dock = document.querySelector<HTMLElement>(MAIN_DOCK)!;
            out.push({
              top: scroller.scrollTop,
              fromEnd: scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight,
              gap: dock.getBoundingClientRect().top - rows[rows.length - 1].getBoundingClientRect().bottom,
            });
            // At least the frames expectAtRest reads (6): a starved runner paints 3 in 300 ms (the
            // CI runner's WebKit, run 40699648618), too few to judge, not a layout fault.
            if (frame - start < ms || out.length < 6) return true;
            resolve(out);
            return false;
          });
        }),
      { ms, MAIN_DOCK },
    );
    await act?.();
    return done;
  }
  /// Waits until the transcript and the stack hold still over 12 painted frames, and no finite
  /// animation runs.
  const settle = (page: Page) =>
    page.evaluate(
      ({ MAIN_DOCK }) =>
        new Promise<void>((resolve) => {
          let last = "";
          let still = 0;
          let frames = 0;
          window.cmuxAfterPaint(() => {
            frames++;
            const scroller = document.querySelector<HTMLElement>(".acpmux-scroll")!;
            const rows = document.querySelectorAll<HTMLElement>(".acpmux-thread .acpmux-row");
            const dock = document.querySelector<HTMLElement>(MAIN_DOCK)!;
            const now = [
              scroller.scrollTop,
              scroller.scrollHeight,
              dock.getBoundingClientRect().top,
              rows[rows.length - 1].getBoundingClientRect().bottom,
            ].join(",");
            const running = document
              .getAnimations()
              .some(
                (animation) =>
                  animation.playState === "running" && animation.effect?.getComputedTiming().endTime !== Infinity,
              );
            still = now === last && !running ? still + 1 : 0;
            last = now;
            if (still < 12 && frames < 600) return true;
            resolve();
            return false;
          });
        }),
      { MAIN_DOCK },
    );
  const placement = async (page: Page) => (await paintedFor(page, 0))[0];
  /// The wheel over the transcript's rows above the stack, in steps of 40 px as a trackpad sends.
  async function wheel(page: Page, total: number) {
    await page.mouse.move(450, 120);
    for (let moved = 0; moved < Math.abs(total); moved += 40) await page.mouse.wheel(0, Math.sign(total) * 40);
  }
  const prompt = (page: Page) =>
    page.locator(".acpmux-composer-box [contenteditable=true], .acpmux-composer-box textarea").first();

  /// Opens the chat at its latest row and notes where the last row rests over the stack there.
  async function open(name: string, look?: "push") {
    // 980px: the 88px side gutters this suite had at 900px beside the old 720px column, so a point 8px
    // left of the composer is the transcript's, clear of the thread rail at the pane's edge.
    chats = structuredClone(initialChats);
    const page = (activePage = await browsers.get(name)!.newPage({ viewport: { width: 980, height: 700 } }));
    if (look === "push") await page.addInitScript(pushDock);
    await installPaintedFrames(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${PAPERCUT_CHAT}`,
    );
    await page.locator(".acpmux-transcript-queue").waitFor({ timeout: 120_000 });
    await page.getByText("Answer 40:", { exact: false }).waitFor({ timeout: 120_000 });
    await settle(page);
    const rest = await placement(page);
    expect({ rest: rest.fromEnd <= 1 && rest.gap >= 0 }).toEqual({ rest: true });
    return { page, rest: rest.gap };
  }

  /// Every frame in `frames` shows the last row whole, where the latest row rests over the stack.
  function expectAtRest(name: string, frames: Placement[], rest: number) {
    expect(frames.length).toBeGreaterThan(5);
    const off = frames.filter((frame) => frame.fromEnd > 1.5 || Math.abs(frame.gap - rest) > 2);
    expect({
      name,
      off: off.slice(0, 4).map((frame) => ({ fromEnd: frame.fromEnd, gap: frame.gap })),
      rest,
    }).toEqual({
      name,
      off: [],
      rest,
    });
  }

  for (const [name] of engines) {
    describe(name, () => {
      const stack = (page: Page) => page.locator(MAIN_DOCK).evaluate((dock) => dock.getBoundingClientRect().height);
      test("the latest pending prompt is visible and a completed prompt leaves the dock height alone", async () => {
        const { page, rest } = await open(name);
        await wheel(page, -1200);
        await settle(page);
        expect((await placement(page)).fromEnd).toBeGreaterThan(600);
        await wheel(page, 2400);
        await settle(page);
        expectAtRest(`${name}: latest pending prompt`, await paintedFor(page, 500), rest);

        const before = await stack(page);
        removePrompt("dequeued", "q-5");
        await page.locator('.acpmux-queued[data-prompt-id="q-5"]').waitFor({ state: "detached" });
        await settle(page);
        expect(Math.abs((await stack(page)) - before)).toBeLessThanOrEqual(1);
        expectAtRest(`${name}: after a dequeue`, await paintedFor(page, 500), rest);
      });

      // Codex review of #24182 at 71d0781: the queue noted in one chat is not another chat's. Switched
      // to a chat with its own queue, the first chat's prompts read as cards that left, and stayed held
      // for: a prompt withdrawn from the second chat later kept room above its stack, as for a sent one.
      test("in a chat switched to, a queued prompt withdrawn leaves no room held for the last chat's queue", async () => {
        const { page } = await open(name);
        await page.evaluate((id) => {
          const actions = (window as { cmuxAcpmuxActions?: Record<string, (params: object) => Promise<unknown>> })
            .cmuxAcpmuxActions;
          void actions?.["chat.select"]?.({ sessionId: id });
        }, OTHER_CHAT);
        await page.locator('.acpmux-queued[data-prompt-id="b-1"]').waitFor({ timeout: 60_000 });
        await page.waitForFunction(() => !document.querySelector('.acpmux-queued[data-prompt-id="q-1"]'));
        await settle(page);
        const rest = await placement(page);
        expect({ rest: rest.fromEnd <= 1 && rest.gap >= 0 }).toEqual({ rest: true });
        const before = await stack(page);
        const frames = await paintedFor(page, 1500, async () => removePrompt("queue_removed", "b-1", OTHER_CHAT));
        await page.waitForFunction(() => !document.querySelector('.acpmux-queued[data-prompt-id="b-1"]'));
        expect(Math.abs((await stack(page)) - before)).toBeLessThanOrEqual(1);
        // From the frame the card left on: the last row ends where the chat's latest row rests.
        const left = frames.findIndex((frame, index) => index > 0 && frame.gap !== frames[0].gap);
        expectAtRest(`${name}: withdrawn after a switch`, frames.slice(Math.max(0, left) + 2), rest.gap);
      });

      test("a growing composer follows the latest row and keeps the scroll position while reading older rows", async () => {
        const { page, rest } = await open(name, "push");
        await prompt(page).click();
        await page.keyboard.type("Check the parser");
        await settle(page);
        for (let line = 0; line < 3; line++) {
          const frames = await paintedFor(page, 300, () => page.keyboard.press("Shift+Enter"));
          expectAtRest(`${name}: new line ${line + 1} at the latest row`, frames, rest);
        }
        // The push dock makes the viewport shorter. Older rows stay at the same scroll offset.
        await wheel(page, -600);
        await settle(page);
        const before = await placement(page);
        expect(before.fromEnd).toBeGreaterThan(300);
        await prompt(page).click();
        const beforeHeight = await stack(page);
        for (let line = 0; line < 3; line++) {
          const frames = await paintedFor(page, 300, () => page.keyboard.press("Shift+Enter"));
          const moved = frames.filter((frame) => Math.abs(frame.top - before.top) > 1);
          expect({ name, line, moved: moved.slice(0, 3) }).toEqual({ name, line, moved: [] });
        }
        expect(await stack(page)).toBeGreaterThan(beforeHeight);
      });

      test("the wheel beside the composer card scrolls the transcript", async () => {
        const { page } = await open(name);
        await wheel(page, -1200);
        await settle(page);
        for (const part of [".acpmux-composer-box"]) {
          const box = (await page.locator(`.acpmux-main > .acpmux-dock > .acpmux-composer > ${part}`).boundingBox())!;
          const y = box.y + box.height / 2;
          for (const x of [box.x - 8, box.x + box.width + 8]) {
            const reaches = await page.evaluate(
              ([x, y]) => Boolean(document.elementFromPoint(x, y)?.closest(".acpmux-scroll")),
              [x, y] as const,
            );
            expect({ part, x, reaches }).toEqual({ part, x, reaches: true });
            for (const delta of [-300, 300]) {
              const before = (await placement(page)).top;
              await page.mouse.move(x, y);
              await page.mouse.wheel(0, delta);
              await settle(page);
              const moved = (await placement(page)).top - before;
              expect({
                part,
                x,
                delta,
                scrolls: Math.sign(moved) === Math.sign(delta) && Math.abs(moved) > 100,
              }).toEqual({ part, x, delta, scrolls: true });
            }
          }
        }
      });
    });
  }
});
