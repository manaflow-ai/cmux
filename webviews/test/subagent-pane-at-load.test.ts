// l10n-allow-file: test fixture prompts, replies and subagent names, not shipped UI.
//
// Leo, 2026-12-11: "did we figure out the opening a subagent tfrom gui chat thing always only seeing
// the main original chat? at least it's like... only displaying the original gui chat right now
// instead of the subagent's transcript at super high load". Earlier asks: "me clicking the subagent
// does not show it", "whats the deal with me not being able to load in subagents in gui?".
//
// A pane opened on a subagent (`subagent:<id>` reveal, subagents/subagentPanes.ts) must show that
// subagent, or its loading state, and never its parent chat, however slow acpmux answers and
// whatever the link does on the way: a slow attach, a dropped socket, an attach refused once (a
// request that timed out on a loaded Mac), a slow or failed read of the subagent's own records.
// The stand-in daemon takes delay and failure injection; the page records every frame after the
// reveal, and a frame that draws the chat's own composer or its queued prompt fails the test.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, beforeEach, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import type { ServerWebSocket } from "bun";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { installPaintedFrames } from "./support/paintedFrames";

await requireBrowserLane("subagent-pane-at-load.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("subagent-pane-at-load: skipping (run `bunx playwright install chromium`)");
    describe.skip("subagent pane at load", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const CHAT = "0190a000-0000-7000-8000-0000000000f7";
  const START = Date.now() - 60_000;
  const update = (update: Record<string, unknown>, meta?: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update, ...(meta ? { _meta: { acpmux: meta } } : {}) },
  });
  type Step = [dir: string, kind: string, msg: Record<string, unknown>];
  const steps: Step[] = [
    ["mux", "user_message", { text: "Audit the uploader with a reviewer" }],
    ["mux", "turn_started", {}],
    [
      "in",
      "subagent_spawned",
      update(
        { sessionUpdate: "subagent_spawned" },
        {
          subagents: [
            {
              id: "a1",
              parent: null,
              name: "Reviewer",
              state: "running",
              startedAt: START + 3000,
              agentId: "a39e817af38ddf5e7",
            },
          ],
        },
      ),
    ],
    [
      "in",
      "agent_message_chunk",
      update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Parent chat reply." } }),
    ],
    ["mux", "queued", { text: "parent queued prompt", promptId: "q1", position: 1 }],
  ];
  const events = steps.map(([dir, kind, msg], index) => ({
    sessionId: CHAT,
    seq: index + 1,
    at: START + (index + 1) * 1000,
    dir,
    kind,
    msg,
  }));
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/uploader",
    title: "Uploader audit",
    harness: "claude",
    family: "claude",
    status: "working",
    turnCount: 1,
    steering: true,
    queue: [{ promptId: "q1", prompt: "parent queued prompt" }],
    updatedAt: START,
  };

  /// Load knobs, reset per test: what a Mac at load 100+ does to acpmux's answers.
  const knobs = {
    attachDelayMs: 0,
    eventsDelayMs: 0,
    /// Attaches answered with an error before one is served (a timed-out or refused attach).
    refuseAttaches: 0,
    attaches: 0,
    /// A daemon just restarted at load (12-08: exit 72, "run no task for too long"): its list lacks
    /// the chat and its attach answers `no_session` until the chat is restored.
    chatMissing: false,
  };
  const sockets = new Set<ServerWebSocket<unknown>>();

  function answer(method: string): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: knobs.chatMissing ? [] : [session] };
      case "_acpmux/sessions":
      case "_acpmux/list":
        return { sessions: knobs.chatMissing ? [] : [session] };
      case "_acpmux/attach":
        return { session, lastSeq: steps.length, events };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: 0 };
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  beforeAll(async () => {
    daemon = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch(request, server) {
        return server.upgrade(request, { data: undefined }) ? undefined : new Response("acpmux", { status: 426 });
      },
      websocket: {
        open(ws) {
          sockets.add(ws);
        },
        close(ws) {
          sockets.delete(ws);
        },
        message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: unknown };
          if (message.id === undefined) return;
          const reply = (body: Record<string, unknown>) => {
            if (ws.readyState === 1) ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, ...body }));
          };
          if (message.method === "_acpmux/attach") {
            knobs.attaches += 1;
            if (knobs.chatMissing) {
              reply({ error: { code: -32602, message: "no such session", data: { reason: "no_session" } } });
              return;
            }
            const refuse = knobs.refuseAttaches > 0;
            if (refuse) knobs.refuseAttaches -= 1;
            setTimeout(
              () =>
                refuse
                  ? reply({ error: { code: -32000, message: "attach timed out" } })
                  : reply({ result: answer(message.method) }),
              knobs.attachDelayMs,
            );
            return;
          }
          if (message.method === "_acpmux/events") {
            setTimeout(() => reply({ result: answer(message.method) }), knobs.eventsDelayMs);
            return;
          }
          reply({ result: answer(message.method) });
        },
      },
    });
    vite = await createServer({
      configFile: path.join(webviews, "vite.config.acpmux-pane.mjs"),
      server: { port: 0, host: "127.0.0.1", strictPort: false },
      logLevel: "error",
      plugins: [
        {
          name: "subagent-pane-test-state",
          configureServer(server) {
            // Install before Vite's HTML fallback so the browser receives JSON.
            server.middlewares.use("/__test/state", (_request, response) => {
              response.setHeader("Content-Type", "application/json");
              response.end(JSON.stringify({ attaches: knobs.attaches }));
            });
          },
        },
      ],
    });
    await vite.listen();
    await warmViteServer(vite, "/");
    browser = await chromium.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });
  beforeEach(() => {
    knobs.attachDelayMs = 0;
    knobs.eventsDelayMs = 0;
    knobs.refuseAttaches = 0;
    knobs.attaches = 0;
    knobs.chatMissing = false;
  });

  const goto = async (): Promise<Page> => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${CHAT}`);
    return page;
  };
  /// Sends the app's `subagent:a1` reveal once the page's bridge takes it, then records each frame:
  /// a frame drawing the chat's own composer or its queued prompt is the parent shown in its place.
  const revealAndWatch = async (page: Page) => {
    await installPaintedFrames(page);
    await page.waitForFunction(
      () =>
        Boolean((window as unknown as { cmuxAcpmuxBridge?: { revealTurn?: unknown } }).cmuxAcpmuxBridge?.revealTurn),
      undefined,
      { timeout: 60_000 },
    );
    await page.evaluate(() => {
      type Bridge = { revealTurn?(value: string): void };
      const w = window as unknown as {
        cmuxAcpmuxBridge?: Bridge;
        cmuxAfterPaint?: (read: (frame: number) => boolean | void) => () => void;
        __parentFrames?: string[];
        __frames?: number;
      };
      w.cmuxAcpmuxBridge!.revealTurn!("subagent:a1");
      w.__parentFrames = [];
      w.__frames = 0;
      w.cmuxAfterPaint!(() => {
        w.__frames! += 1;
        const chatComposer = document.querySelectorAll(".acpmux-composer:not([data-composer-relay])").length;
        const queued = document.querySelectorAll(".acpmux-queued").length;
        if (chatComposer > 0 || queued > 0)
          w.__parentFrames!.push(`${performance.now().toFixed(0)}ms composer=${chatComposer} queued=${queued}`);
        return true;
      });
    });
  };
  const parentFrames = (page: Page) =>
    page.evaluate(() => (window as unknown as { __parentFrames?: string[] }).__parentFrames ?? []);
  const showsSubagent = (page: Page) =>
    page.locator('.acpmux-composer[data-composer-relay] [aria-label="Message Reviewer"]').waitFor({ timeout: 20_000 });
  const dropSockets = () => {
    for (const ws of sockets) ws.close(1011, "load");
  };

  test("a slow attach: the subagent's pane waits on its subagent, never draws the chat", async () => {
    knobs.attachDelayMs = 3_000;
    const page = await goto();
    await revealAndWatch(page);
    await showsSubagent(page);
    expect(await parentFrames(page)).toEqual([]);
    await page.close();
  });

  test("the link drops and the next attach is slow: the pane comes back on its subagent", async () => {
    const page = await goto();
    await revealAndWatch(page);
    await showsSubagent(page);
    knobs.attachDelayMs = 2_500;
    const before = knobs.attaches;
    dropSockets();
    await page.waitForFunction(
      (target) =>
        fetch("/__test/state")
          .then((response) => response.json())
          .then((state) => state.attaches > target),
      before,
      { timeout: 20_000 },
    );
    await showsSubagent(page);
    expect(await parentFrames(page)).toEqual([]);
    await page.close();
  });

  test("an attach refused once (timed out at load): the pane comes back on its subagent, never the chat", async () => {
    const page = await goto();
    await revealAndWatch(page);
    await showsSubagent(page);
    knobs.refuseAttaches = 1;
    knobs.attachDelayMs = 1_000;
    const before = knobs.attaches;
    dropSockets();
    await page.waitForFunction(
      (target) =>
        fetch("/__test/state")
          .then((response) => response.json())
          .then((state) => state.attaches >= target + 2),
      before,
      { timeout: 20_000 },
    );
    await showsSubagent(page);
    expect(await parentFrames(page)).toEqual([]);
    await page.close();
  });

  test("the daemon restarts at load and the chat is missing for a while: the pane comes back on its subagent", async () => {
    const page = await goto();
    await revealAndWatch(page);
    await showsSubagent(page);
    knobs.chatMissing = true;
    const before = knobs.attaches;
    dropSockets();
    await page.waitForFunction(
      (target) =>
        fetch("/__test/state")
          .then((response) => response.json())
          .then((state) => state.attaches > target),
      before,
      { timeout: 20_000 },
    );
    // The page read the chat as missing; the restored daemon lists it again and says so.
    const missingTimeAttaches = knobs.attaches;
    knobs.chatMissing = false;
    for (const ws of sockets)
      ws.send(
        JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/session_changed", params: { kind: "updated", session } }),
      );
    await page.waitForFunction(
      (target) =>
        fetch("/__test/state")
          .then((response) => response.json())
          .then((state) => state.attaches > target),
      missingTimeAttaches,
      { timeout: 20_000 },
    );
    expect(knobs.attaches).toBeGreaterThan(missingTimeAttaches);
    await showsSubagent(page);
    expect(await parentFrames(page)).toEqual([]);
    await page.close();
  });

  test("the subagent's own records are slow: its loading state, never the chat", async () => {
    knobs.eventsDelayMs = 6_000;
    const page = await goto();
    await revealAndWatch(page);
    await showsSubagent(page);
    expect(await parentFrames(page)).toEqual([]);
    await page.close();
  });
});
