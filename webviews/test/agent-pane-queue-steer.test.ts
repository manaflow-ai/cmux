// l10n-allow-file: test fixture prompts and replies, not shipped UI.
// Queued and steering prompts as Leo saw them on cosmic-gray (2026-10-13): the queued prompts drew
// under the chat's pull request bar, one truncated line each, a prompt sent now looked like any
// queued one, and a steer's bubble never said whether the agent took it. The page is the pane's dev
// entry (vite.config.acpmux-pane.mjs) with its browser host, talking JSON-RPC over a WebSocket to a
// stand-in acpmux that replays a recorded chat: a turn that opened a pull request and is still
// writing its reply, with prompts queued behind it.
//
// - Pending prompts appear in the transcript with their full text, including when a later queue
//   listing carries only the 200-character preview.
// - A prompt sent now to an agent that cannot steer waits first in the queue with no "Steering" label, apart from the
//   queued ones, and its bubble's read receipt reads read once it runs.
// - A steer's read receipt (in its bubble's hover row, Claude Code desktop's ✓ / ✓✓) is one check
//   while the reply it went into still streams, and two once the agent's next message starts; a
//   second steer in the same step does not mark the first read. No "Steering" / "Steered" line
//   shows under the bubble (Leo, 2026-10-20).
//
// The stand-in sends what acpmux sends: the attach's `kinds` filter its page and its live events,
// with acpmux's list of transcript records (cmux-tui/crates/acpmux/src/hub/paging.rs). A live run
// lost "Steering" and "Sent now" because acpmux never streamed `queue_order` to the pane.
//
// Real Chromium and WebKit from Playwright; CI fails the file when either cannot launch
// (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, webkit, type Browser, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-queue-steer.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
    await (await webkit.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-queue-steer: skipping (run `bunx playwright install chromium webkit`)");
    describe.skip("queue and steer", () => test("chromium and webkit", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const SESSION = "0190a000-0000-7000-8000-0000000000c1";
  const START = Date.UTC(2026, 9, 13, 18, 50, 0);
  const LONG =
    "the pr thing blocks + the lower area being colored like that looks weird :( and the scrolling/streaming " +
    "text looks off when it reaches the bottom, also check that the queued prompts show in full when I open " +
    "them because right now I can only read the first line of what I asked";
  const update = (update: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update },
  });
  const say = (text: string, messageId: string) =>
    update({ sessionUpdate: "agent_message_chunk", messageId, content: { type: "text", text } });
  type Step = [dir: string, kind: string, msg: Record<string, unknown>];
  /// The recorded chat up to the moment the page opens: the turn opened a pull request and is
  /// writing its reply (message m1); two prompts wait behind it.
  const opening: Step[] = [
    ["mux", "user_message", { text: "Open the PR for the remapped cwd fix", promptId: "p-turn", turnId: "turn-1" }],
    ["mux", "turn_started", { turnId: "turn-1" }],
    [
      "in",
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: "t1",
        title: "gh pr create",
        kind: "execute",
        status: "in_progress",
        rawInput: { command: 'gh pr create --title "Adopt a moved Claude chat" --body x' },
      }),
    ],
    [
      "in",
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: "t1",
        status: "completed",
        content: [
          {
            type: "content",
            content: { type: "text", text: "https://github.com/acme/cmux/pull/20308\n" },
          },
        ],
        rawOutput: { exit_code: 0 },
      }),
    ],
    ["in", "agent_message_chunk", say("Opened #20308. Now checking the ", "m1")],
    ["mux", "queued", { text: LONG, promptId: "q-1", turnId: "turn-2", position: 1 }],
    ["mux", "queued", { text: "also man what happened with the space thing", promptId: "q-2", turnId: "turn-3" }],
  ];
  /// acpmux's mux records in the `transcript` kind (paging.rs `TRANSCRIPT_MUX_KINDS`).
  const TRANSCRIPT_MUX_KINDS = new Set([
    "user_message",
    "queued",
    "dequeued",
    "queue_removed",
    "prompt_retracted",
    "turn_started",
    "turn_result",
    "permission_request",
    "permission_auto",
    "permission_decision",
    "permission_group",
    "permission_chat_allowance",
    "message_superseded",
    "failover",
    "forked",
    "imported",
    "session_offer",
    "session_offer_decision",
    "mode",
    "model",
    "stopped",
    "exited",
  ]);
  /// acpmux's `EventFilter::matches`: a category or an exact record kind; none passes everything.
  let kinds: string[] | undefined;
  const passes = (rec: { dir: string; kind: string }) =>
    !kinds ||
    kinds.some(
      (kind) =>
        kind === "all" ||
        (kind === "transcript" && (rec.dir === "in" || TRANSCRIPT_MUX_KINDS.has(rec.kind))) ||
        (kind === "mux" && rec.dir === "mux") ||
        kind === rec.kind,
    );
  let steering = true;
  let seq = 0;
  let history: Record<string, unknown>[] = [];
  let queue: { promptId: string; prompt: string }[] = [];
  const record = ([dir, kind, msg]: Step) => ({
    sessionId: SESSION,
    seq: ++seq,
    at: START + seq * 1000,
    dir,
    kind,
    msg,
  });
  /// acpmux lists a queued prompt's preview: its first 200 characters on one line.
  const preview = (text: string) => {
    const line = text.split(/\s+/).filter(Boolean).join(" ");
    return line.length > 200 ? `${line.slice(0, 200)}…` : line;
  };
  const summary = () => ({
    sessionId: SESSION,
    cwd: "/home/dev/cmux",
    title: "Open the PR for the remapped cwd fix",
    harness: "claude",
    status: "running",
    steering,
    queued: queue.length,
    queue: queue.map((q) => ({ promptId: q.promptId, prompt: preview(q.prompt) })),
    turn: { turnId: "turn-1", promptId: "p-turn", startedAt: START },
    updatedAt: START,
  });

  type Socket = { send(data: string): void };
  let socket: Socket | undefined;
  const send = (step: Step) => {
    const rec = record(step);
    history.push(rec);
    if (step[0] === "mux") {
      if (step[1] === "queued") queue.push({ promptId: String(step[2].promptId), prompt: String(step[2].text) });
      if (step[1] === "dequeued") queue = queue.filter((q) => q.promptId !== step[2].promptId);
    }
    if (passes(rec)) socket?.send(JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: rec }));
  };
  /// acpmux's session_changed, which lists the queue as previews.
  const changed = () =>
    socket?.send(
      JSON.stringify({
        jsonrpc: "2.0",
        method: "_acpmux/session_changed",
        params: { sessionId: SESSION, session: summary(), kind: "queue", seq },
      }),
    );

  /// acpmux's `_acpmux/queue_edit` (queue_edit.rs `send_queued_now`): to an agent that cannot
  /// steer, a prompt sent now goes first (`queue_order` with `next`) and the running turn is
  /// cancelled; it runs once that turn ends. The test ends the turn itself.
  const onQueueEdit = (edit: { promptId?: string; op?: string }): unknown => {
    if (edit.op !== "steer" || steering) return { ok: false };
    const id = String(edit.promptId);
    const order = [id, ...queue.map((q) => q.promptId).filter((q) => q !== id)];
    setTimeout(() => send(["mux", "queue_order", { promptId: id, order, next: true }]), 0);
    return { ok: true, sent: "interrupt" };
  };
  function answer(ws: Socket, method: string, params: { kinds?: string[] } = {}): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [] } } };
      case "_acpmux/watch":
        return { sessions: [summary()] };
      case "_acpmux/attach":
        socket = ws;
        kinds = params.kinds;
        return {
          session: summary(),
          lastSeq: seq,
          events: history.filter((rec) => passes(rec as never)),
        };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: seq };
      case "_acpmux/queue_edit":
        return onQueueEdit(params as never);
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  let wkBrowser: Browser | undefined;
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
            params?: { kinds?: string[] };
          };
          const result = answer(ws, message.method, message.params);
          if (message.id !== undefined) ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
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
    browser = await chromium.launch({ headless: true });
    wkBrowser = await webkit.launch({ headless: true });
  });
  afterAll(async () => {
    await browser?.close();
    await wkBrowser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  async function openChat(
    agentSteers: boolean,
    viewport = { width: 900, height: 760 },
    more: Step[] = [],
    engine: "chromium" | "webkit" = "chromium",
  ): Promise<Page> {
    steering = agentSteers;
    seq = 0;
    history = [];
    queue = [];
    socket = undefined;
    kinds = undefined;
    for (const step of [...opening, ...more]) send(step);
    const page = await (engine === "webkit" ? wkBrowser! : browser!).newPage({ viewport });
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(`http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&session=${SESSION}`);
    // A cold dev server's first load can stall in CI: the first page waits longer.
    await page.locator(".acpmux-queued", { hasText: "space thing" }).waitFor({ timeout: 60_000 });
    await installPaintedFrames(page);
    return page;
  }
  /// Streams `text` onto the reply (message m1) and waits for it to draw: the page has handled
  /// every record sent before it.
  const caughtUp = async (page: Page, text: string) => {
    send(["in", "agent_message_chunk", say(text, "m1")]);
    await page.locator(".acpmux-scroll", { hasText: text }).waitFor({ timeout: 10_000 });
  };
  /// Unread steers have queue controls; sent/read prompts have the normal hover footer.
  const footer = (page: Page, text: string, read: boolean) =>
    page.locator(".cv-user", { hasText: text }).locator(read ? ".cv-user__time" : ".cv-user__pending");

  describe("queued and steering prompts", () => {
    test("a later queue listing leaves the full prompt in the transcript", async () => {
      const page = await openChat(true);
      changed();
      await caughtUp(page, "queued prompts.");
      const list = page.locator(".acpmux-scroll .acpmux-transcript-queue");
      expect(await list.getAttribute("aria-label")).toBe("Queued prompts (2)");
      expect(await list.locator(".cv-user__bubble", { hasText: "the pr thing" }).innerText()).toBe(LONG);
      await page.close();
    });

    test("in WebKit a multiline pending prompt shows every line without a click", async () => {
      const fiveLines = "alpha one\nbravo two\ncharlie three\ndelta four\necho five";
      const page = await openChat(
        true,
        undefined,
        [["mux", "queued", { text: fiveLines, promptId: "q-5", turnId: "turn-5" }]],
        "webkit",
      );
      const text = page.locator(".acpmux-transcript-queue .cv-user__bubble", { hasText: "alpha one" });
      await text.waitFor();
      const line = await text.evaluate((el) => parseFloat(getComputedStyle(el).lineHeight));
      expect((await text.boundingBox())!.height).toBeGreaterThanOrEqual(5 * line - 1);
      expect(await text.textContent()).toBe(fiveLines);
      await page.close();
    });

    test("the transcript queue stays clear of a permission request and the composer", async () => {
      const asks: Step[] = [
        [
          "in",
          "tool_call",
          update({
            sessionUpdate: "tool_call",
            toolCallId: "t2",
            title: "gh pr merge",
            kind: "execute",
            status: "pending",
          }),
        ],
        [
          "mux",
          "permission_request",
          {
            permissionId: "perm-1",
            request: {
              toolCall: { toolCallId: "t2", title: "gh pr merge", kind: "execute" },
              options: [
                { optionId: "allow", name: "Allow once", kind: "allow_once" },
                { optionId: "deny", name: "Deny", kind: "reject_once" },
              ],
            },
          },
        ],
      ];
      const page = await openChat(true, { width: 900, height: 655 }, asks);
      const card = page.locator(".acpmux-permission-card").first();
      const list = page.locator(".acpmux-scroll .acpmux-transcript-queue");
      const composer = page.locator(".acpmux-composer-box");
      await list.scrollIntoViewIfNeeded();
      await page.evaluate(() => window.cmuxPaintFrame());
      const listBox = (await list.boundingBox())!;
      const cardBox = (await card.boundingBox())!;
      const composerBox = (await composer.boundingBox())!;
      expect(listBox.y + listBox.height).toBeLessThanOrEqual(cardBox.y + 1);
      expect(cardBox.y + cardBox.height).toBeLessThanOrEqual(composerBox.y + 1);
      await page.close();
    });

    test("a prompt sent now to an agent that cannot steer waits as a queued row, then read under its bubble", async () => {
      const page = await openChat(false);
      send(["mux", "queued", { text: "stop and fix the space thing first", promptId: "q-now", turnId: "turn-4" }]);
      send(["mux", "queue_order", { promptId: "q-now", order: ["q-now", "q-1", "q-2"], next: true }]);
      const now = page.locator(".acpmux-queued", { hasText: "fix the space thing first" });
      // No "Steering" state: it waits as an ordinary queued row, first in line, with no Steer button.
      await now.waitFor({ timeout: 10_000 });
      expect(await page.locator(".acpmux-queued-kind").count()).toBe(0);
      expect(await now.getByRole("button", { name: "Stop & send", exact: true }).count()).toBe(0);
      // The queued prompts carry no number (Leo, 2026-10-21).
      expect(await page.locator(".acpmux-queued-mark").count()).toBe(0);
      send(["mux", "turn_result", { status: "cancelled", turnId: "turn-1" }]);
      send(["mux", "dequeued", { promptId: "q-now" }]);
      send([
        "mux",
        "user_message",
        { text: "stop and fix the space thing first", promptId: "q-now", turnId: "turn-4" },
      ]);
      await footer(page, "fix the space thing first", true).waitFor({
        state: "attached",
        timeout: 10_000,
      });
      expect(await page.locator(".cv-user__steer").count()).toBe(0);
      await page.close();
    });

    test("Stop & send keeps the pending row visible until it runs", async () => {
      // A live run: after Send now (now Steer) the row went at once and nothing showed until the stopped turn
      // ended, because the queue hid the row as if it were leaving.
      const page = await openChat(false);
      const row = page.locator(".acpmux-queued", { hasText: "space thing" });
      await row.hover();
      await row.getByRole("button", { name: "Stop & send", exact: true }).click();
      await row
        .getByRole("button", { name: "Stop & send", exact: true })
        .waitFor({ state: "detached", timeout: 10_000 });
      expect(await page.locator(".acpmux-queued-kind").count()).toBe(0);
      // The stopped turn has not ended yet: once the page has handled what came after Steer, the
      // row still shows.
      await caughtUp(page, "queue order.");
      expect(await row.isVisible()).toBe(true);
      send(["mux", "turn_result", { status: "cancelled", turnId: "turn-1" }]);
      send(["mux", "dequeued", { promptId: "q-2" }]);
      send([
        "mux",
        "user_message",
        { text: "also man what happened with the space thing", promptId: "q-2", turnId: "turn-3" },
      ]);
      await footer(page, "space thing", true).waitFor({ state: "attached", timeout: 10_000 });
      await row.waitFor({ state: "detached", timeout: 10_000 });
      await page.close();
    });

    test("a steer keeps queue controls while its reply streams and switches to hover actions once read", async () => {
      const page = await openChat(true);
      send(["mux", "user_message", { text: "use the cache dir", promptId: "s-1", turnId: "turn-1", steer: true }]);
      await footer(page, "use the cache dir", false).waitFor({
        state: "attached",
        timeout: 10_000,
      });
      // The rest of the reply it went into still streams: not read yet.
      await caughtUp(page, "remapped paths.");
      expect(await footer(page, "use the cache dir", false).count()).toBe(1);
      // The agent's next message answers the steer.
      send(["in", "agent_message_chunk", say("Using the cache dir now.", "m2")]);
      await footer(page, "use the cache dir", true).waitFor({ state: "attached", timeout: 10_000 });
      expect(await page.locator(".cv-user", { hasText: "use the cache dir" }).innerText()).not.toContain("Steer");
      await page.close();
    });

    test("a second steer in the same step leaves the first unread until the agent reads both", async () => {
      const page = await openChat(true);
      send(["mux", "user_message", { text: "use the cache dir", promptId: "s-1", turnId: "turn-1", steer: true }]);
      send(["mux", "user_message", { text: "and keep the old path", promptId: "s-2", turnId: "turn-1", steer: true }]);
      await footer(page, "and keep the old path", false).waitFor({
        state: "attached",
        timeout: 10_000,
      });
      expect(await footer(page, "use the cache dir", false).count()).toBe(1);
      send(["in", "agent_message_chunk", say("Using the cache dir and the old path.", "m2")]);
      await footer(page, "use the cache dir", true).waitFor({ state: "attached", timeout: 10_000 });
      await footer(page, "and keep the old path", true).waitFor({
        state: "attached",
        timeout: 10_000,
      });
      await page.close();
    });
  });
});
