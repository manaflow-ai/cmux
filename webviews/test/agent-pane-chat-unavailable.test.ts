// l10n-allow-file: test fixture titles and machine names, not shipped UI.
// A tab's chat that the daemon does not list (`sessionMustExist`): the pane says which case it is
// (Leo 2026-10-21: "second pic is weird has "this chat isn't available""), centered where the chat
// would be and in the pane's own type. Deleted: "This chat was deleted" and Remove from Sidebar.
// Its machine is not connected: a calm "<machine> isn't connected" (Leo, #26115; no "Reconnecting…"
// line, Leo 2026-11-16), when it was last seen, and
// Reconnect. A chat that is only loading (its attach in flight, or its machine still connecting)
// never reads as unavailable,
// and a chat on another machine whose tab names it by another id than acpmux's opens.
//
// Real Chromium from Playwright, against a stand-in acpmux on a WebSocket and the pane's Vite dev
// server; skipped where it is not installed.
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-chat-unavailable.test.ts", async () => {
  setDefaultTimeout(240_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-chat-unavailable: skipping (run `bunx playwright install chromium`)");
    describe.skip("chat unavailable", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const START = Date.UTC(2026, 9, 21, 9, 0, 0);
  const summary = (sessionId: string, extra: Record<string, unknown> = {}) => ({
    sessionId,
    title: `Chat ${sessionId}`,
    cwd: "/home/dev/atlas",
    harness: "claude",
    family: "claude",
    status: "ready",
    indicator: "done",
    turnCount: 1,
    createdAt: START,
    updatedAt: START,
    lastSeq: 3,
    ...extra,
  });
  const events = (sessionId: string) => [
    { sessionId, seq: 1, at: START, dir: "mux", kind: "user_message", msg: { text: `Opened ${sessionId}` } },
    { sessionId, seq: 2, at: START + 1, dir: "mux", kind: "turn_started", msg: {} },
    { sessionId, seq: 3, at: START + 2, dir: "mux", kind: "turn_result", msg: { status: "completed" } },
  ];

  /// What the stand-in daemon answers; each test sets it before it opens its page.
  type Scenario = {
    sessions: ReturnType<typeof summary>[];
    peers: Record<string, unknown>[];
    /// Set on a chat on another machine's wire (RemoteAcpmuxWire `tabSessionId`).
    tabSessionId?: string;
    /// The attach waits for this, as a slow link would.
    attachHeld?: Promise<void>;
    recall?: (session: string) => Promise<unknown[]>;
    /// Sessions whose attach fails, as one on a machine that dropped again would.
    attachFails?: Set<string>;
    /// Sessions whose next attach fails once, then attaches.
    attachFailsOnce?: Set<string>;
  };
  let scenario: Scenario = { sessions: [], peers: [] };
  const statusAsked: number[] = [];
  /// Resolved, then dropped, on each `_acpmux/status` request the daemon answers.
  let statusWaiters: (() => void)[] = [];
  const nextStatus = () => new Promise<void>((resolve) => statusWaiters.push(resolve));
  /// Resolves on the daemon's next `_acpmux/attach` request.
  let attachAsked: () => void = () => {};
  /// Resolves on the daemon's next `_acpmux/detach` request (an open of a chat, leaving the one before).
  let detachAsked: () => void = () => {};
  type Socket = { send(data: string): unknown };
  let socket: Socket | undefined;

  function answer(method: string, params: Record<string, any>): unknown {
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/status":
        statusAsked.push(Date.now());
        for (const resolve of statusWaiters.splice(0)) queueMicrotask(resolve);
        return { peers: scenario.peers };
      case "_acpmux/watch":
      case "_acpmux/sessions":
        return {
          sessions: scenario.sessions,
          ...(scenario.tabSessionId ? { tabSessionId: scenario.tabSessionId } : {}),
        };
      case "_acpmux/attach": {
        const session = scenario.sessions.find((item) => item.sessionId === params.sessionId);
        if (!session) throw new Error("no such session");
        if (scenario.attachFails?.has(session.sessionId)) throw new Error("peer_unreachable");
        if (scenario.attachFailsOnce?.delete(session.sessionId)) throw new Error("peer_unreachable");
        return { session, events: events(session.sessionId), hasMore: false, lastSeq: 3 };
      }
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: 3 };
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
          socket = ws;
        },
        async message(ws, raw) {
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
          if (message.id === undefined) return;
          if (message.method === "_acpmux/detach") detachAsked();
          if (message.method === "_acpmux/attach") {
            attachAsked();
            await scenario.attachHeld;
          }
          try {
            const params = message.params ?? {};
            const result =
              message.method === "_acpmux/events" &&
              params.limit === 8 &&
              params.kinds?.includes("session_info_update") &&
              scenario.recall
                ? { events: await scenario.recall(params.sessionId), hasMore: false, lastSeq: 3 }
                : answer(message.method, params);
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
          } catch (error) {
            const failure = { code: -32602, message: String(error) };
            ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, error: failure }));
          }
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
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Opens the pane on the tab's chat `chat`, which must exist (`#must`, the app's `sessionMustExist`).
  async function open(chat: string, machine?: string): Promise<Page> {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    const hash = new URLSearchParams({ endpoint, token: "t", session: chat });
    if (machine) hash.set("machine", machine);
    await page.goto(`http://127.0.0.1:${port}/#${hash.toString()}`);
    return page;
  }
  const state = (page: Page) => page.evaluate(() => (window as any).cmuxAcpmuxDebug.chatState() as Record<string, any>);
  const notify = (method: string, params: Record<string, unknown>) =>
    socket!.send(JSON.stringify({ jsonrpc: "2.0", method, params }));
  /// Every line the pane drew that says a chat is gone or cannot be reached, from the page's first frame.
  const UNAVAILABLE = /isn't available|was deleted|isn't connected|no longer on/i;
  async function watchForUnavailable(page: Page) {
    await page.addInitScript((pattern) => {
      const seen: string[] = [];
      (window as any).__unavailableSeen = seen;
      const check = () => {
        const text = document.body?.innerText ?? "";
        const match = new RegExp(pattern, "i").exec(text);
        if (match) seen.push(match[0]);
      };
      new MutationObserver(check).observe(document, { childList: true, subtree: true, characterData: true });
    }, UNAVAILABLE.source);
  }

  // The app sends a chat's Terminal and Browser here, including opens from a New Tab page.
  async function cloudChat(cloudV2: Record<string, unknown>, sessions: ReturnType<typeof summary>[] = []) {
    const sessionId = "chat-home";
    scenario = { sessions: [summary(sessionId, { harness: "cloud-v2", cloudV2 }), ...sessions], peers: [] };
    const page = await browser!.newPage();
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.addInitScript(
      ({ endpoint, sessionId }) => {
        const calls: { method: string; params: Record<string, unknown> }[] = [];
        let refused = true;
        const postMessage = async (call: (typeof calls)[number]) => {
          const { method } = call;
          if (method === "ready")
            return {
              ok: true,
              value: { protocolVersion: 1, transport: "acpmux-websocket", endpoint, token: "t", sessionId },
            };
          if (method === "cloudMachine.list")
            return { ok: true, value: { signedIn: true, loaded: true, machines: [] } };
          if (["tab.open", "pane.action", "pane.toast"].includes(method)) calls.push(call);
          if (method === "tab.open" && refused) return { ok: false, error: { message: "private host error" } };
          return { ok: true, value: null };
        };
        Object.assign(window, {
          calls,
          accept: () => {
            refused = false;
          },
          webkit: { messageHandlers: { agentSession: { postMessage } } },
        });
      },
      { endpoint, sessionId },
    );
    const { port } = vite!.httpServer!.address() as { port: number };
    await page.goto(`http://127.0.0.1:${port}/`);
    await page.getByText("Opened chat-home", { exact: true }).waitFor({ timeout: 60_000 });
    const open = (tool: string, target = sessionId) =>
      page.evaluate((name) => window.cmuxAcpmuxBridge!.command!(name), `cloudTool:${tool}|${target}`);
    const calls = async (count: number) => {
      await page.waitForFunction((n) => (window as any).calls.length >= n, count, { timeout: 5000 });
      return page.evaluate(() => (window as any).calls.map(({ method, params }: any) => [method, params]));
    };
    return { page, open, calls };
  }

  test("Cloud tools distinguish a machine starting from a missing route without opening a local tab", async () => {
    for (const status of ["starting", "idle"]) {
      const { page, open, calls } = await cloudChat({ status });
      try {
        const message =
          status === "starting" ? "Starting in Cloud…" : "This chat is not connected right now. Try again in a moment.";
        await open("terminal");
        await open("browser");
        expect(await calls(2)).toEqual(
          Array(2).fill(["pane.toast", expect.objectContaining({ message, tone: "neutral" })]),
        );
      } finally {
        await page.close();
      }
    }
  });

  test("a refused Cloud tab says what did not open and a new gesture retries on the same machine", async () => {
    const { page, open, calls } = await cloudChat({
      status: "running",
      machineId: "home",
      terminal: "cmux-cloud-v2 term --session chat-home",
      browser: { machine: "home", host: "127.0.0.1", port: 1234 },
    });
    try {
      await open("terminal");
      await open("browser");
      await page.evaluate(() => (window as any).accept());
      await open("terminal");
      const tab = (kind: string) => [
        "tab.open",
        expect.objectContaining({ kind, machine: expect.objectContaining({ id: "home" }) }),
      ];
      const failure = (message: string) => ["pane.toast", expect.objectContaining({ message, tone: "error" })];
      expect(await calls(3)).toEqual([
        tab("terminal"),
        failure("The terminal didn't open."),
        tab("browser"),
        failure("The page didn't open."),
        tab("terminal"),
      ]);
    } finally {
      await page.close();
    }
  });

  for (const reply of ["empty", "valid"]) {
    test(`Cloud tool lookups stay with their chat after a switch (late ${reply} reply)`, async () => {
      const other = "chat-other";
      const { page, open, calls } = await cloudChat({ status: "starting" }, [summary(other, { harness: "cloud-v2" })]);
      const hold = () => {
        const asked = Promise.withResolvers<void>();
        const result = Promise.withResolvers<unknown[]>();
        let reads = 0;
        return {
          read: () => {
            if (++reads === 2) asked.resolve();
            return result.promise;
          },
          asked: asked.promise,
          release: result.resolve,
        };
      };
      const a = hold();
      const b = hold();
      const routes = (sessionId: string) => {
        const cloud = {
          backend: "v2",
          machineId: sessionId,
          terminal: `cmux-cloud-v2 term --session ${sessionId}`,
          browser: { machine: sessionId, host: "127.0.0.1", port: 1234, username: "fixture", password: "x".repeat(32) },
        };
        const update = { sessionUpdate: "session_info_update", _meta: { "cmux.cloud": cloud } };
        return [
          {
            seq: 3,
            dir: "in",
            kind: "session_info_update",
            msg: { method: "session/update", params: { sessionId, update } },
          },
        ];
      };
      try {
        await page.evaluate(() => (window as any).accept());
        // An attach can draw before the session list arrives. Selection needs the list.
        await page.waitForFunction(
          (id) =>
            (window as any).cmuxAcpmuxDebug.chatState().sessions.some((s: { sessionId: string }) => s.sessionId === id),
          other,
        );
        scenario.recall = (session) => (session === "chat-home" ? a.read() : Promise.resolve([]));
        await open("terminal");
        await open("browser");
        await a.asked;
        expect(await page.evaluate((id) => (window as any).cmuxAcpmuxDebug.selectSession(id), other)).toEqual({
          selected: other,
        });
        await page.getByText("Opened chat-other", { exact: true }).waitFor({ timeout: 60_000 });
        scenario.recall = (session) => (session === other ? b : a).read();
        await open("terminal", other);
        await open("browser", other);
        await b.asked;
        // Both chats use the same socket. Seeing B's opens proves the prior replies to A were delivered.
        a.release(reply === "empty" ? [] : routes("chat-home"));
        b.release(routes(other));
        await page.waitForFunction(
          (id) => (window as any).calls.filter((c: any) => c.params.machine?.id === id).length === 2,
          other,
        );
        expect(await calls(2)).toEqual(
          ["terminal", "browser"].map((kind) => [
            "tab.open",
            expect.objectContaining({ kind, machine: expect.objectContaining({ id: other }) }),
          ]),
        );
      } finally {
        await page.close();
      }
    });
  }

  test("loading never shows the unavailable text: a slow attach, then a machine still connecting", async () => {
    // A listed chat whose attach is in flight.
    let releaseAttach = () => {};
    scenario = {
      sessions: [summary("chat-slow")],
      peers: [],
      attachHeld: new Promise((resolve) => (releaseAttach = resolve)),
    };
    const asked = new Promise<void>((resolve) => (attachAsked = resolve));
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await watchForUnavailable(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#${new URLSearchParams({ endpoint, token: "t", session: "chat-slow", must: "" })}`,
    );
    // The pane has read the list and is waiting on the chat's attach: what it draws now is loading.
    await asked;
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(null)))),
    );
    releaseAttach();
    await page.getByText("Opened chat-slow", { exact: true }).waitFor({ timeout: 60_000 });
    expect(await page.evaluate(() => (window as any).__unavailableSeen)).toEqual([]);
    await page.close();

    // A chat on a machine acpmux is still connecting to: the pane shows nothing (Leo, 2026-10-29:
    // "Stop showing nonsense on load"), never that the chat is unavailable, and opens it
    // once that machine lists it.
    scenario = {
      sessions: [summary("chat-other")],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const waiting = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await watchForUnavailable(waiting);
    await waiting.goto(
      `http://127.0.0.1:${port}/#${new URLSearchParams({ endpoint, token: "t", session: "chat-on-box", must: "" })}`,
    );
    const connecting = waiting.locator('[data-unavailable="connecting"]');
    await connecting.waitFor({ timeout: 60_000 });
    // An empty area: no spinner, no "Reconnecting…", no buttons until the grace ends.
    expect(await connecting.innerText()).toBe("");
    expect(await connecting.locator("*").count()).toBe(0);
    expect(await connecting.getAttribute("role")).toBeNull();
    // The socket opens and acpmux is still in its handshake (it says `connected` before it has read
    // that machine's chats): still connecting, never "deleted". The pane reads the peers again every
    // 2 s while connecting; after two reads it has drawn the first.
    scenario.peers = [
      { name: "build-box", transport: "ssh", connected: true, state: "degraded", attempts: 0, lastSeen: Date.now() },
    ];
    await nextStatus();
    await nextStatus();
    await waiting.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(null)))),
    );
    expect(await connecting.innerText()).toBe("");
    // The machine connects and acpmux lists its chats.
    scenario.peers = [{ name: "build-box", transport: "ssh", connected: true, state: "connected" }];
    const listed = summary("chat-on-box", { peer: "build-box" });
    scenario.sessions = [...scenario.sessions, listed];
    notify("_acpmux/session_changed", { kind: "created", session: listed });
    await waiting.getByText("Opened chat-on-box", { exact: true }).waitFor({ timeout: 60_000 });
    expect((await state(waiting)).sessionId).toBe("chat-on-box");
    expect(await waiting.evaluate(() => (window as any).__unavailableSeen)).toEqual([]);
    await waiting.close();
  });

  /// The app host holds `chat`'s tail as another tab or the last launch read it (tailCache.ts
  /// `chat.tail.get`; the host forwards a miss to acpmux's disk copy): its one prompt says `text`.
  async function withHostTail(page: Page, chat: string, text: string) {
    await page.addInitScript(
      ({ chat, text, at }) => {
        const tail = {
          events: [{ sessionId: chat, seq: 1, at, dir: "mux", kind: "user_message", msg: { text } }],
          summary: {
            sessionId: chat,
            title: `Chat ${chat}`,
            cwd: "/home/dev/atlas",
            harness: "claude",
            peer: "build-box",
            // Kept while it ran: the pane must not read the unlisted chat as working.
            status: "running",
          },
        };
        const host = {
          "chat.tail.get": async (params: { sessionId?: string }) => (params?.sessionId === chat ? tail : null),
        };
        let actions: Record<string, unknown> = { ...host };
        Object.defineProperty(window, "cmuxAcpmuxActions", {
          configurable: true,
          get: () => actions,
          set: (value) => {
            actions = Object.assign(value ?? {}, host);
          },
        });
      },
      { chat, text, at: START },
    );
  }

  // Leo, 2026-11-05: "It should take a lot faster of a time to be loading, like within a few seconds,
  // really." A restored tab whose chat's machine is still connecting drew an empty area for up to the
  // 30 s grace although the app host held the chat's rows; they draw on the open's first frames now.
  test("a tab whose machine is still connecting draws the chat's kept rows at once, then opens it live", async () => {
    scenario = {
      sessions: [summary("chat-other")],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await watchForUnavailable(page);
    // What the host kept is the start of the machine's own log, as a kept tail always is.
    await withHostTail(page, "chat-on-box", "Opened chat-on-box");
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    const started = Date.now();
    await page.goto(
      `http://127.0.0.1:${port}/#${new URLSearchParams({ endpoint, token: "t", session: "chat-on-box", must: "" })}`,
    );
    await page.getByText("Opened chat-on-box", { exact: true }).waitFor({ timeout: 25_000 });
    const drawnMs = Date.now() - started;
    console.log(`chat-unavailable: kept rows of a chat whose machine is connecting drawn ${drawnMs} ms after open`);
    expect(drawnMs).toBeLessThan(3_000);
    // Still loading: no line over the rows, and no centered state in their place. Nothing runs.
    expect(await page.locator("[data-unavailable]").count()).toBe(0);
    expect((await state(page)).isWorking).toBe(false);
    // The machine connects and acpmux lists the chat: it opens live, continuing the kept rows.
    scenario.peers = [{ name: "build-box", transport: "ssh", connected: true, state: "connected" }];
    const listed = summary("chat-on-box", { peer: "build-box" });
    scenario.sessions = [...scenario.sessions, listed];
    notify("_acpmux/session_changed", { kind: "created", session: listed });
    await page.waitForFunction(
      () => {
        const chat = (window as any).cmuxAcpmuxDebug.chatState() as Record<string, any>;
        return chat.sessionId === "chat-on-box";
      },
      undefined,
      { timeout: 60_000 },
    );
    expect(await page.getByText("Opened chat-on-box", { exact: true }).count()).toBe(1);
    expect(await page.evaluate(() => (window as any).__unavailableSeen)).toEqual([]);
    await page.close();
  });

  test("a tab whose machine is down shows its kept rows under one offline line with every action", async () => {
    scenario = {
      sessions: [summary("chat-other")],
      peers: [
        { name: "build-box", transport: "ssh", connected: false, state: "offline", attempts: 6, lastSeen: START },
      ],
    };
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await withHostTail(page, "chat-on-box", "Kept chat-on-box");
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#${new URLSearchParams({ endpoint, token: "t", session: "chat-on-box", must: "" })}`,
    );
    await page.getByText("Kept chat-on-box", { exact: true }).waitFor({ timeout: 25_000 });
    const line = page.locator('.acpmux-unavailable-line[data-unavailable="offline"]');
    await line.waitFor({ timeout: 25_000 });
    // One state: the line over the rows, never the centered state as well.
    expect(await page.locator("[data-unavailable]").count()).toBe(1);
    expect(await line.innerText()).toContain("build-box isn't connected");
    expect(await line.innerText()).not.toContain("Reconnecting");
    expect((await state(page)).isWorking).toBe(false);
    for (const action of ["reconnect", "resume", "close"])
      expect(await line.locator(`[data-action="${action}"]`).count()).toBe(1);
    await page.close();
  });

  test("loading stays an empty transcript area above the composer as the pane resizes", async () => {
    scenario = {
      sessions: [summary("chat-other", { peer: "build-box" })],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const page = await open("chat-on-box");
    const shown = page.locator('[data-unavailable="connecting"]');
    await shown.waitFor({ timeout: 60_000 });
    expect(await shown.innerText()).toBe("");
    expect(await shown.locator("*").count()).toBe(0);
    expect(await shown.getAttribute("role")).toBeNull();

    const measure = () =>
      page.evaluate(() => {
        const rect = (selector: string) => {
          const node = document.querySelector<HTMLElement>(selector);
          if (!node) throw new Error(`missing ${selector}`);
          const box = node.getBoundingClientRect();
          return { top: box.top, bottom: box.bottom, left: box.left, right: box.right };
        };
        return {
          root: rect('[data-unavailable="connecting"]'),
          stage: rect(".acpmux-stage"),
          header: rect(".acpmux-stage > .acpmux-header"),
          composer: rect(".acpmux-composer-box"),
        };
      });
    for (const size of [
      { width: 900, height: 760 },
      { width: 760, height: 620 },
      { width: 400, height: 360 },
    ]) {
      await page.setViewportSize(size);
      await page.evaluate(() => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve))));
      const layout = await measure();
      expect(layout.root.top).toBeGreaterThanOrEqual(layout.stage.top);
      expect(layout.root.bottom).toBeLessThanOrEqual(layout.stage.bottom);
      expect(layout.stage.bottom).toBeLessThanOrEqual(layout.composer.top + 1);
      // #27163's contract: the loading area stays centered in the transcript's space, under the
      // header and above the composer card, even though the intentional loading state has no
      // spinner or copy to paint. An existing chat loading draws no new chat's location strip
      // (#29017), so nothing sits between that space and the card.
      const rootCenter = (layout.root.top + layout.root.bottom) / 2;
      const availableCenter = (layout.header.bottom + layout.composer.top) / 2;
      expect(Math.abs(rootCenter - availableCenter)).toBeLessThanOrEqual(2);
      expect(await page.locator(".acpmux-composer-strip").count()).toBe(0);
    }
    await page.close();
  });

  // While the chat connects (a reload, PaneBoundary's Try again) the stack sits in flow under the empty
  // loading area: a notice that took its height there shrank that area, moving whatever it centers up as
  // the notice came and down as it went (Leo, 2026-11-22: "layout shift galore with the \"cmux could not
  // open\" blah blah above the composer. that message should not shift layout"). It lies over the area's
  // empty foot instead (styles.css), for every notice the stack holds (noticeSlotModel.ts DOCK_NOTICE).
  test("a notice coming and going while the chat loads moves neither the loading area nor the composer", async () => {
    scenario = {
      sessions: [summary("chat-other", { peer: "build-box" })],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const page = await open("chat-on-box");
    await page.locator('[data-unavailable="connecting"]').waitFor({ timeout: 60_000 });
    const notices = {
      paneNotice:
        '<output class="acpmux-host-error acpmux-harness-notice" data-pane-notice="test"><div class="acpmux-host-error-card"><p class="acpmux-host-error-message">cmux blocked opening this chat.</p><div class="acpmux-host-error-actions"><button type="button">Retry</button></div></div></output>',
      uiNotice: '<div class="ui-notice" role="status">The agent service restarted.</div>',
      autoResume: '<output class="acpmux-switch-notice" data-auto-resume="waiting">Retrying in 5s…</output>',
    };
    for (const [name, html] of Object.entries(notices)) {
      const moved = await page.evaluate(async (html) => {
        const tops = () => {
          const area = document.querySelector<HTMLElement>('[data-unavailable="connecting"]')!.getBoundingClientRect();
          return {
            area: (area.top + area.bottom) / 2,
            composer: document.querySelector<HTMLElement>(".acpmux-composer-box")!.getBoundingClientRect().top,
          };
        };
        const painted = () =>
          new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
        const dock = document.querySelector<HTMLElement>(".acpmux-dock")!;
        const before = tops();
        const holder = document.createElement("div");
        holder.innerHTML = html;
        const notice = holder.firstElementChild as HTMLElement;
        dock.insertBefore(notice, dock.querySelector(":scope > .acpmux-composer"));
        await painted();
        const came = tops();
        const height = notice.getBoundingClientRect().height;
        notice.remove();
        await painted();
        const went = tops();
        const most = (key: "area" | "composer") =>
          Math.round(Math.max(Math.abs(came[key] - before[key]), Math.abs(went[key] - before[key])) * 10) / 10;
        return { height: Math.round(height), area: most("area"), composer: most("composer") };
      }, html);
      console.log(
        `loading, ${name} (${moved.height}px tall): loading area's center moved ${moved.area}px; composer moved ${moved.composer}px`,
      );
      expect(moved.height).toBeGreaterThan(12);
      expect(moved.area).toBeLessThanOrEqual(1);
      expect(moved.composer).toBeLessThanOrEqual(1);
    }
    await page.close();
  });

  test("a deleted chat says so, names its machine, and offers Remove from Sidebar", async () => {
    // The tab's chat was here and leaves the list while every machine is connected: it was deleted.
    scenario = { sessions: [summary("chat-kept"), summary("chat-gone")], peers: [] };
    const page = await open("chat-gone", "Studio");
    await page.getByText("Opened chat-gone", { exact: true }).waitFor({ timeout: 60_000 });
    scenario.sessions = [summary("chat-kept")];
    notify("_acpmux/lagged", { watch: true, dropped: 1 });
    const shown = page.locator('[data-unavailable="deleted"]');
    await shown.waitFor({ timeout: 60_000 });
    expect(await shown.locator("h2").innerText()).toBe("This chat was deleted");
    expect(await shown.innerText()).toContain("It's no longer on Studio.");
    expect(await shown.innerText()).not.toMatch(/isn't available/);
    // The way on the earlier missing-chat line offered stays: its saved transcript resumes from All Chats.
    expect(await shown.getByRole("button", { name: "Resume from Transcript…" }).count()).toBe(1);
    const remove = shown.getByRole("button", { name: "Remove from Sidebar" });
    await remove.click();
    await page.waitForFunction(() => ((globalThis as any).cmuxDevPaneActions ?? []).includes("closeTab"));
    // Never another chat in its place.
    expect((await state(page)).sessionId).toBeNull();
    expect((await state(page)).missingSession).toBe("chat-gone");
    await page.close();
  });

  test("a chat whose machine goes offline says it isn't connected, when it was last seen, and Reconnect opens it", async () => {
    scenario = {
      sessions: [summary("chat-kept"), summary("chat-on-box", { peer: "build-box" })],
      peers: [{ name: "build-box", transport: "ssh", connected: true, state: "connected", lastSeen: Date.now() }],
    };
    const page = await open("chat-on-box");
    await page.getByText("Opened chat-on-box", { exact: true }).waitFor({ timeout: 60_000 });
    // The machine drops and acpmux no longer lists the chat (a restarted daemon with no saved list
    // of that machine's chats): the pane reads the list again after a lag.
    const lastSeen = Date.now() - 5 * 60_000;
    scenario.peers = [
      { name: "build-box", transport: "ssh", connected: false, state: "reconnecting", attempts: 4, lastSeen },
    ];
    scenario.sessions = [summary("chat-kept")];
    notify("_acpmux/lagged", { watch: true, dropped: 1 });
    const shown = page.locator('[data-unavailable="offline"]');
    await shown.waitFor({ timeout: 60_000 });
    // A calm status, with no "Reconnecting…" line or spinner (Leo, 2026-11-16: "pls no messages like
    // this"): the machine, when it was last seen, and Reconnect.
    expect(await shown.locator("h2").innerText()).toBe("build-box isn't connected");
    expect(await shown.getAttribute("role")).toBe("status");
    expect(await shown.locator(".cv-spinner").count()).toBe(0);
    expect(await shown.innerText()).not.toContain("Reconnecting");
    await page.waitForFunction(() => document.body.innerText.includes("Last seen 5 minutes ago."));
    expect(await page.getByText(/isn't available|was deleted/).count()).toBe(0);
    const reconnect = shown.getByRole("button", { name: "Reconnect" });
    // Reconnect reads the machines and the list again; once the machine lists the chat it opens.
    scenario.peers = [
      { name: "build-box", transport: "ssh", connected: true, state: "connected", lastSeen: Date.now() },
    ];
    scenario.sessions = [...scenario.sessions, summary("chat-on-box", { peer: "build-box" })];
    const asked = statusAsked.length;
    await reconnect.click();
    await page.getByText("Opened chat-on-box", { exact: true }).waitFor({ timeout: 60_000 });
    expect(statusAsked.length).toBeGreaterThan(asked);
    expect((await state(page)).missingSession).toBeNull();
    await page.close();
  });

  test("the unavailable state is centered in the chat column and drawn in the pane's own type", async () => {
    scenario = { sessions: [], peers: [] };
    const page = await open("chat-gone");
    const shown = page.locator('[data-unavailable="notFound"]');
    await shown.waitFor({ timeout: 60_000 });
    const look = await page.evaluate(() => {
      const box = document.querySelector('[data-unavailable="notFound"]') as HTMLElement;
      const title = box.querySelector("h2") as HTMLElement;
      const button = box.querySelector("button") as HTMLElement;
      const column = box.parentElement!.getBoundingClientRect();
      const rect = title.getBoundingClientRect();
      const titleStyle = getComputedStyle(title);
      const buttonStyle = getComputedStyle(button);
      return {
        columnCenter: column.left + column.width / 2,
        titleCenter: rect.left + rect.width / 2,
        titleTop: rect.top,
        viewport: window.innerHeight,
        font: titleStyle.fontFamily,
        weight: titleStyle.fontWeight,
        size: titleStyle.fontSize,
        color: titleStyle.color,
        align: getComputedStyle(box).textAlign,
        buttonBorder: buttonStyle.borderTopStyle,
        buttonBackground: buttonStyle.backgroundColor,
      };
    });
    // Centered across the column, and well below the top (not the UA's top-left paragraph).
    expect(Math.abs(look.titleCenter - look.columnCenter)).toBeLessThan(4);
    expect(look.titleTop).toBeGreaterThan(look.viewport * 0.2);
    expect(look.align).toBe("center");
    // The pane's type, not the UA default (Times, bold 1.5em h2, black).
    expect(look.font).toContain("system-ui");
    expect(look.weight).toBe("400");
    expect(look.size).toBe("20px");
    expect(look.color).not.toBe("rgb(0, 0, 0)");
    expect(look.color).not.toBe("rgba(0, 0, 0, 0)");
    // The pane's quiet button, not the UA's outset one.
    expect(look.buttonBorder).toBe("none");
    expect(look.buttonBackground).not.toBe("rgb(239, 239, 239)");
    await page.close();
  });

  /// Sets the page's visibility as WebKit reports it for a hidden or shown web view.
  const setVisibility = (page: Page, next: "hidden" | "visible") =>
    page.evaluate((value) => {
      Object.defineProperty(document, "visibilityState", { configurable: true, get: () => value });
      Object.defineProperty(document, "hidden", { configurable: true, get: () => value === "hidden" });
      document.dispatchEvent(new Event("visibilitychange"));
    }, next);

  test("it keeps the missing-chat line's session id, and Close Tab on a chat whose machine is down", async () => {
    // What MissingChat.tsx (86dec887282) showed stays: which session it was, and Close Tab.
    const chat = "01a1201b-d3c3-7be1-8c40-1f1cbc87b8dc";
    scenario = {
      sessions: [summary("chat-kept")],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "offline", attempts: 6 }],
    };
    const page = await open(chat);
    const offline = page.locator('[data-unavailable="offline"]');
    await offline.waitFor({ timeout: 60_000 });
    expect(await offline.innerText()).toContain("Session 01a1201b-d3c3");
    expect(await offline.innerText()).not.toContain(chat);
    const close = offline.getByRole("button", { name: "Close Tab" });
    expect(await close.count()).toBe(1);
    expect(await offline.getByRole("button", { name: "Reconnect" }).count()).toBe(1);
    expect(await offline.getByRole("button", { name: "Resume from Transcript…" }).count()).toBe(1);
    await close.click();
    await page.waitForFunction(() => ((globalThis as any).cmuxDevPaneActions ?? []).includes("closeTab"));
    await page.close();

    // A chat never listed here with every machine connected (a tab whose chat is in another acpmux,
    // such as a Chief home's own): it is not found, never called deleted, and keeps both.
    scenario = { sessions: [summary("chat-kept")], peers: [] };
    const gone = await open(chat, "Studio");
    const notFound = gone.locator('[data-unavailable="notFound"]');
    await notFound.waitFor({ timeout: 60_000 });
    expect(await notFound.locator("h2").innerText()).toBe("Can't find this chat");
    expect(await notFound.innerText()).toContain("Studio doesn't have it.");
    expect(await notFound.innerText()).toContain("Session 01a1201b-d3c3");
    expect(await gone.getByText(/was deleted|Remove from Sidebar/).count()).toBe(0);
    expect(await notFound.getByRole("button", { name: "Close Tab" }).count()).toBe(1);
    await gone.close();
  });

  test("a missing chat whose open fails says why again, and Reconnect opens it", async () => {
    scenario = {
      sessions: [summary("chat-kept")],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const page = await open("chat-on-box");
    await page.locator('[data-unavailable="connecting"]').waitFor({ timeout: 60_000 });
    // Its machine lists the chat, then drops again before the pane's attach is answered.
    scenario.attachFails = new Set(["chat-on-box"]);
    scenario.peers = [
      {
        name: "build-box",
        transport: "ssh",
        connected: false,
        state: "reconnecting",
        attempts: 3,
        lastSeen: Date.now(),
      },
    ];
    const listed = summary("chat-on-box", { peer: "build-box" });
    scenario.sessions = [...scenario.sessions, listed];
    notify("_acpmux/session_changed", { kind: "created", session: listed });
    const offline = page.locator('[data-unavailable="offline"]');
    await offline.waitFor({ timeout: 60_000 });
    expect((await state(page)).sessionId).toBeNull();
    expect((await state(page)).missingSession).toBe("chat-on-box");
    // The machine is back: Reconnect opens the chat.
    scenario.attachFails = undefined;
    scenario.peers = [{ name: "build-box", transport: "ssh", connected: true, state: "connected" }];
    await offline.getByRole("button", { name: "Reconnect" }).click();
    await page.getByText("Opened chat-on-box", { exact: true }).waitFor({ timeout: 60_000 });
    expect((await state(page)).sessionId).toBe("chat-on-box");
    await page.close();
  });

  test("a failed reopen never undoes a newer open of the same chat", async () => {
    scenario = {
      sessions: [summary("chat-kept")],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const page = await open("chat-on-box");
    await page.locator('[data-unavailable="connecting"]').waitFor({ timeout: 60_000 });
    // The chat is listed; the pane's own reopen waits on a slow attach that will fail.
    let releaseAttach = () => {};
    scenario.attachHeld = new Promise((resolve) => (releaseAttach = resolve));
    scenario.attachFailsOnce = new Set(["chat-on-box"]);
    scenario.peers = [{ name: "build-box", transport: "ssh", connected: true, state: "connected" }];
    const listed = summary("chat-on-box", { peer: "build-box" });
    scenario.sessions = [...scenario.sessions, listed];
    const firstAttach = new Promise<void>((resolve) => (attachAsked = resolve));
    notify("_acpmux/session_changed", { kind: "created", session: listed });
    await firstAttach;
    // The person opens the same chat again (the list, a link) while that attach is in flight. The
    // pane draws the list once its switch hold ends (the attach is still in flight); the newer open
    // leaves the chat before it first (its detach), so it has taken its selection by then.
    await page.waitForFunction(() =>
      (window as any).cmuxAcpmuxDebug
        .chatState()
        .sessions.some((session: { sessionId: string }) => session.sessionId === "chat-on-box"),
    );
    const reopened = new Promise<void>((resolve) => (detachAsked = resolve));
    expect(await page.evaluate(() => (window as any).cmuxAcpmuxDebug.selectSession("chat-on-box"))).toEqual({
      selected: "chat-on-box",
    });
    await reopened;
    // The first attach fails, the second opens the chat: the stale failure must not undo it.
    releaseAttach();
    // The failure is answered first, on the same socket: by the time the chat draws, the stale
    // handler has run. One painted frame more, for anything it drew.
    await page.getByText("Opened chat-on-box", { exact: true }).waitFor({ timeout: 60_000 });
    await page.evaluate(
      () => new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve(null)))),
    );
    const now = await state(page);
    expect(now.sessionId).toBe("chat-on-box");
    expect(now.missingSession).toBeNull();
    expect(await page.locator("[data-unavailable]").count()).toBe(0);
    scenario.attachHeld = undefined;
    await page.close();
  });

  test("a missing chat that comes back while the pane is hidden stays unread until it shows", async () => {
    scenario = {
      sessions: [summary("chat-kept")],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "connecting", attempts: 0 }],
    };
    const page = await open("chat-on-box");
    await page.locator('[data-unavailable="connecting"]').waitFor({ timeout: 60_000 });
    // The tab's workspace goes to the background, then its machine connects with a turn the person
    // has not read: the pane opens the chat, but nobody has seen it.
    await setVisibility(page, "hidden");
    scenario.peers = [{ name: "build-box", transport: "ssh", connected: true, state: "connected" }];
    const listed = summary("chat-on-box", { peer: "build-box", unread: true });
    scenario.sessions = [...scenario.sessions, listed];
    notify("_acpmux/session_changed", { kind: "created", session: listed });
    await page.waitForFunction(() => (window as any).cmuxAcpmuxDebug.chatState().sessionId === "chat-on-box");
    const unread = async () =>
      ((await state(page)).sessions as { sessionId: string; unread: boolean }[]).find(
        (session) => session.sessionId === "chat-on-box",
      )?.unread;
    expect(await unread()).toBe(true);
    // Showing the page is seeing it.
    await setVisibility(page, "visible");
    await page.waitForFunction(
      () =>
        (window as any).cmuxAcpmuxDebug
          .chatState()
          .sessions.find((session: { sessionId: string }) => session.sessionId === "chat-on-box")?.unread === false,
    );
    await page.close();
  });

  test("a tab that recorded a chat's harness session id or its name opens that chat, even with a machine down", async () => {
    // An agent opened the tab with the chat's harness session id (acpmux `agentSessionId`, which
    // `acpmux ls --json` prints first), not acpmux's id. Another machine is down, so before the fix
    // the pane guessed the chat was there and showed "Reconnecting…" forever (Leo, 2026-11-05).
    const down = { name: "build-box", transport: "ssh", connected: false, state: "reconnecting", attempts: 5 };
    scenario = {
      sessions: [
        summary("chat-other"),
        summary("chat-lane", { name: "claude/cloud-lane", shortName: "cloud-lane", agentSessionId: "harness-lane-1" }),
      ],
      peers: [down],
    };
    const byHarnessId = await open("harness-lane-1");
    await byHarnessId.getByText("Opened chat-lane", { exact: true }).waitFor({ timeout: 60_000 });
    expect((await state(byHarnessId)).sessionId).toBe("chat-lane");
    expect((await state(byHarnessId)).missingSession).toBeNull();
    await byHarnessId.close();
    // The same tab named by the chat's short name.
    const byName = await open("cloud-lane");
    await byName.getByText("Opened chat-lane", { exact: true }).waitFor({ timeout: 60_000 });
    expect((await state(byName)).sessionId).toBe("chat-lane");
    await byName.close();
  });

  test("a tab whose id names more than one chat says the session no longer exists, never Reconnecting", async () => {
    scenario = {
      sessions: [
        summary("chat-a", { name: "claude/cloud-lane", shortName: "cloud-lane" }),
        summary("chat-b", { name: "codex/cloud-lane", shortName: "cloud-lane" }),
      ],
      peers: [{ name: "build-box", transport: "ssh", connected: false, state: "reconnecting", attempts: 5 }],
    };
    const page = await open("cloud-lane");
    const shown = page.locator('[data-unavailable="gone"]');
    await shown.waitFor({ timeout: 60_000 });
    expect(await shown.locator("h2").innerText()).toBe("This session no longer exists");
    expect(await shown.innerText()).not.toContain("Reconnecting");
    expect(await shown.getByRole("button", { name: "Reconnect" }).count()).toBe(0);
    expect(await shown.getByRole("button", { name: "Resume from Transcript…" }).count()).toBe(1);
    expect(await shown.getByRole("button", { name: "Close Tab" }).count()).toBe(1);
    expect((await state(page)).sessionId).toBeNull();
    await page.close();
  });

  test("an explicit link never opens the unrelated session recorded for the tab", async () => {
    scenario = { sessions: [summary("other-chat")], tabSessionId: "other-chat", peers: [] };
    const page = await open("requested-chat");
    try {
      await page.locator('[data-unavailable="notFound"]').waitFor();
      const opened = await state(page);
      expect(opened.sessionId).toBeNull();
      expect(opened.missingSession).toBe("requested-chat");
      expect(await page.getByText("Opened other-chat").count()).toBe(0);
    } finally {
      await page.close();
    }
  });

  test("a chat on another machine whose tab names it by another id than acpmux's opens", async () => {
    // The machine's daemon attached the session its store records for the tab (RemoteAcpmuxWire
    // `tabSessionId`); the tab named it "lane/review", acpmux's id is "acp-review-1".
    scenario = {
      sessions: [summary("acp-review-1", { name: "lane/review" })],
      peers: [],
      tabSessionId: "acp-review-1",
    };
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await watchForUnavailable(page);
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    await page.goto(
      `http://127.0.0.1:${port}/#${new URLSearchParams({ endpoint, token: "t", session: "lane/review", must: "", machine: "lawrence's MacBook Pro" })}`,
    );
    await page.getByText("Opened acp-review-1", { exact: true }).waitFor({ timeout: 60_000 });
    const opened = await state(page);
    expect(opened.sessionId).toBe("acp-review-1");
    expect(opened.missingSession).toBeNull();
    expect(await page.evaluate(() => (window as any).__unavailableSeen)).toEqual([]);
    await page.close();
  });
});
