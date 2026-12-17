// l10n-allow-file: test fixture prompts, replies and model names, not shipped UI.
// One chat keeps one composer, one transcript and one chat view for its whole life (Leo, 2026-12-08:
// "are there other casees where it'd reload the chat? we basically never want that"; and "i also
// want my composer/the pane to not reload when im picking between things"). Every trigger below is
// something a person or acpmux does while a chat is on screen: a model, reasoning, harness or account
// pick, acpmux reporting the chat again, its harness list changing, the connection dropping. After
// each, the composer's editor, the transcript's scroller and the chat stage are the same DOM nodes
// they were (a mount counter on the page counts every time one is added), the draft is still typed
// and the transcript has not moved.
//
// The page is the pane's dev entry with its browser host, talking JSON-RPC to a stand-in acpmux.
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";

await requireBrowserLane("agent-pane-one-chat-one-mount.test.ts", async () => {
  setDefaultTimeout(180_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-one-chat-one-mount: skipping (run `bunx playwright install chromium`)");
    describe.skip("one chat, one mount", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const START = Date.UTC(2026, 11, 8, 9, 0, 0);
  const CWD = "/home/dev/uploader";
  const model = (id: string, shortName: string, vendor: string) => ({
    id,
    name: `${vendor} ${shortName}`,
    shortName,
    efforts: ["low", "medium", "high"],
    defaultEffort: "medium",
  });
  const claudeModels = [
    model("claude-opus-5-5", "Opus 5.5", "Claude"),
    model("claude-sonnet-5-5", "Sonnet 5.5", "Claude"),
  ];
  const codexModels = [model("gpt-6-1-sol", "GPT-6.1 Sol", "OpenAI"), model("gpt-6-1-mini", "GPT-6.1 mini", "OpenAI")];
  const HARNESSES = {
    harnesses: {
      claude: { kind: "claude-stdio", description: "found on PATH", family: "claude" },
      "claude-work": { kind: "claude-stdio", description: "work account", family: "claude" },
      codex: { kind: "codex", description: "found on PATH", family: "codex" },
    },
    families: { claude: ["claude", "claude-work"], codex: ["codex"] },
    defaultHarness: "claude",
  };
  const familyOf = (harness: string) => (harness === "codex" ? "codex" : "claude");
  const modelsFor = (harness: string) => (familyOf(harness) === "codex" ? codexModels : claudeModels);
  const MODELS = {
    harnesses: Object.keys(HARNESSES.harnesses).map((harness) => ({
      harness,
      kind: HARNESSES.harnesses[harness as keyof typeof HARNESSES.harnesses].kind,
      isDefault: harness === "claude",
      models: modelsFor(harness),
    })),
  };

  type Session = Record<string, any> & { sessionId: string; model: string; harness: string };
  type Chat = { session: Session; events: Record<string, unknown>[] };
  const chats = new Map<string, Chat>();
  const calls: { method: string; params: Record<string, any> }[] = [];
  /// Checks run once the daemon has taken each request.
  const checks = new Set<() => void>();
  function until(what: string, done: () => boolean): Promise<void> {
    if (done()) return Promise.resolve();
    return new Promise((resolve, reject) => {
      const check = () => {
        if (!done()) return;
        checks.delete(check);
        clearTimeout(timer);
        resolve();
      };
      const timer = setTimeout(() => {
        checks.delete(check);
        reject(new Error(`timed out waiting for ${what}`));
      }, 15_000);
      checks.add(check);
    });
  }
  /// The requests from `mark` on.
  const since = (mark: number) => calls.slice(mark);
  /// A session acpmux started on `harness` is open in the pane: started, then attached.
  const openedOn = (mark: number, harness: string) => () => {
    const started = new Set(
      [...chats.values()].filter((chat) => chat.session.harness === harness).map((chat) => chat.session.sessionId),
    );
    return since(mark).some((call) => call.method === "_acpmux/attach" && started.has(String(call.params.sessionId)));
  };
  const asked = (mark: number, method: string) => () => since(mark).some((call) => call.method === method);
  const sockets = new Set<Bun.ServerWebSocket<unknown>>();
  let started = 0;

  const broadcast = (method: string, params: unknown) => {
    const text = JSON.stringify({ jsonrpc: "2.0", method, params });
    for (const socket of sockets) socket.send(text);
  };
  const changed = (chat: Chat, kind: string) =>
    broadcast("_acpmux/session_changed", { sessionId: chat.session.sessionId, session: chat.session, kind });
  const summary = (sessionId: string, harness: string, extra: Record<string, unknown> = {}): Session => ({
    sessionId,
    cwd: CWD,
    title: "",
    harness,
    family: familyOf(harness),
    model: modelsFor(harness)[0]!.id,
    status: "idle",
    turnCount: 0,
    updatedAt: START,
    ...extra,
  });
  const configOptions = (chat: Chat) => [
    {
      id: "model",
      name: "Model",
      category: "model",
      type: "select",
      currentValue: chat.session.model,
      options: modelsFor(chat.session.harness).map((entry) => ({ value: entry.id, name: entry.name })),
    },
    {
      id: "reasoning_effort",
      name: "Reasoning",
      category: "thought_level",
      type: "select",
      currentValue: chat.session.effort ?? "medium",
      options: ["low", "medium", "high"].map((value) => ({ value, name: value })),
    },
  ];
  const withOptions = (chat: Chat) => ({ ...chat.session, configOptions: configOptions(chat) });

  /// A chat with `turns` turns, enough to scroll.
  function seeded(sessionId: string, title: string, turns: number): Chat {
    const chat: Chat = { session: summary(sessionId, "claude", { title, turnCount: turns }), events: [] };
    for (let turn = 0; turn < turns; turn++) {
      const at = START + turn * 4000;
      const push = (dir: string, kind: string, msg: Record<string, unknown>) =>
        chat.events.push({ sessionId, seq: chat.events.length + 1, at: at + chat.events.length, dir, kind, msg });
      push("mux", "user_message", { text: `Question ${turn}: how does retry ${turn} work?` });
      push("mux", "turn_started", {});
      push("in", "agent_message_chunk", {
        method: "session/update",
        params: {
          sessionId,
          update: {
            sessionUpdate: "agent_message_chunk",
            content: {
              type: "text",
              text: `Answer ${turn}. ` + "The uploader backs off and tries again with jitter. ".repeat(6),
            },
          },
        },
      });
      push("mux", "turn_result", { status: "completed" });
    }
    chats.set(sessionId, chat);
    return chat;
  }

  function answer(method: string, params: Record<string, any>): unknown {
    calls.push({ method, params });
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [...chats.values()].map((chat) => chat.session) };
      case "_acpmux/harnesses":
        return HARNESSES;
      case "_acpmux/models":
        return MODELS;
      case "_acpmux/attach": {
        const chat = chats.get(String(params.sessionId));
        if (!chat) return null;
        return { session: withOptions(chat), lastSeq: chat.events.length, events: chat.events };
      }
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: chats.get(String(params.sessionId))?.events.length ?? 0 };
      case "session/new": {
        const harness = String(params._meta?.acpmux?.harness ?? params.harness ?? "claude");
        const sessionId = `0190a000-0000-7000-8000-0000000003${String(++started).padStart(2, "0")}`;
        const chat: Chat = { session: summary(sessionId, harness, { cwd: params.cwd ?? CWD }), events: [] };
        chats.set(sessionId, chat);
        setTimeout(() => changed(chat, "created"), 0);
        return {
          sessionId,
          models: { currentModelId: chat.session.model, availableModels: modelsFor(harness) },
          configOptions: configOptions(chat),
        };
      }
      case "session/set_model": {
        const chat = chats.get(String(params.sessionId));
        if (chat) {
          chat.session = { ...chat.session, model: String(params.modelId) };
          changed(chat, "model");
        }
        return {};
      }
      case "session/set_config_option": {
        const chat = chats.get(String(params.sessionId));
        if (chat) {
          if (params.configId === "model") chat.session = { ...chat.session, model: String(params.value) };
          else chat.session = { ...chat.session, effort: String(params.value) };
          changed(chat, "config");
          return { configOptions: configOptions(chat) };
        }
        return {};
      }
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
  const url = (hash: string) => {
    const { port } = vite!.httpServer!.address() as { port: number };
    const endpoint = `ws://127.0.0.1:${daemon!.port}/`;
    return `http://127.0.0.1:${port}/#endpoint=${encodeURIComponent(endpoint)}&token=t&cwd=${encodeURIComponent(CWD)}&${hash}`;
  };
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
          const message = JSON.parse(String(raw)) as { id?: number; method: string; params?: Record<string, any> };
          if (message.id === undefined) return;
          const result = answer(message.method, message.params ?? {});
          ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result: result ?? null }));
          for (const check of checks) check();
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
    void daemon?.stop(true);
  });

  const COMPOSER = ".acpmux-composer [contenteditable], .acpmux-composer textarea";
  const SCROLL = ".acpmux-scroll";
  const STAGE = ".acpmux-stage";
  const DRAFT = "Keep this draft across every pick";

  /// Counts every time the page adds a composer editor, a transcript scroller or a chat stage, and
  /// holds the nodes on screen now, so a later check can say whether each is still that node.
  async function startCounting(page: Page) {
    await page.evaluate(
      ({ COMPOSER, SCROLL, STAGE }) => {
        const state = window as unknown as {
          mounts: Record<string, number>;
          held: Record<string, Element | null>;
        };
        const selectors = { composer: COMPOSER, scroll: SCROLL, stage: STAGE } as Record<string, string>;
        state.mounts = { composer: 0, scroll: 0, stage: 0 };
        state.held = {};
        for (const [name, selector] of Object.entries(selectors)) state.held[name] = document.querySelector(selector);
        new MutationObserver((records) => {
          for (const record of records)
            for (const node of record.addedNodes) {
              if (!(node instanceof Element)) continue;
              for (const [name, selector] of Object.entries(selectors))
                if (node.matches(selector) || node.querySelector(selector)) state.mounts[name]! += 1;
            }
        }).observe(document.body, { childList: true, subtree: true });
      },
      { COMPOSER, SCROLL, STAGE },
    );
  }

  type Check = {
    mounts: Record<string, number>;
    same: Record<string, boolean>;
    draft: string;
    scrollTop: number | undefined;
    sessionId: string | undefined;
  };
  async function check(page: Page): Promise<Check> {
    for (let frame = 0; frame < 3; frame++) await page.evaluate(() => window.cmuxPaintFrame());
    return page.evaluate(
      ({ COMPOSER, SCROLL, STAGE }) => {
        const state = window as unknown as {
          mounts: Record<string, number>;
          held: Record<string, Element | null>;
          cmuxAcpmuxDebug?: { chatState(): { selected?: string } };
        };
        const now = { composer: COMPOSER, scroll: SCROLL, stage: STAGE } as Record<string, string>;
        const same: Record<string, boolean> = {};
        for (const [name, selector] of Object.entries(now)) {
          const held = state.held[name];
          same[name] = !!held && held.isConnected && document.querySelector(selector) === held;
        }
        const editor = document.querySelector(COMPOSER) as HTMLElement | null;
        const scroll = document.querySelector(SCROLL) as HTMLElement | null;
        return {
          mounts: { ...state.mounts },
          same,
          draft:
            (editor && ("value" in editor ? String((editor as HTMLTextAreaElement).value) : editor.innerText)) ?? "",
          scrollTop: scroll?.scrollTop,
          sessionId: undefined,
        };
      },
      { COMPOSER, SCROLL, STAGE },
    );
  }

  /// Runs a pane action as the host does, then waits until acpmux took what it asks (`settled`, given
  /// the request count before it) and the page painted.
  async function act(
    page: Page,
    action: string,
    params: Record<string, unknown>,
    settled: (mark: number) => () => boolean = () => () => true,
  ) {
    const mark = calls.length;
    await page.evaluate(
      ({ action, params }) => {
        const actions = (window as unknown as { cmuxAcpmuxActions: Record<string, (p: object) => Promise<unknown>> })
          .cmuxAcpmuxActions;
        void Promise.resolve(actions[action]?.(params)).catch(() => undefined);
      },
      { action, params },
    );
    await until(`${action} settled`, settled(mark));
    await paint(page);
  }

  async function paint(page: Page, frames = 4) {
    for (let frame = 0; frame < frames; frame++) await page.evaluate(() => window.cmuxPaintFrame());
  }

  async function openWithDraft(page: Page, hash: string, ready: () => Promise<void>) {
    await installPaintedFrames(page);
    await page.goto(url(hash));
    await ready();
    await page.locator(COMPOSER).first().click();
    await page.keyboard.type(DRAFT);
    await page.waitForFunction(
      ({ COMPOSER, DRAFT }) => (document.querySelector(COMPOSER) as HTMLElement | null)?.innerText.includes(DRAFT),
      { COMPOSER, DRAFT },
    );
    await paint(page);
  }

  /// Every trigger's result, logged as one table, so a red run names each case.
  const report: { trigger: string; result: Check }[] = [];
  test("an empty chat keeps one composer and one view across model, reasoning, harness and account picks", async () => {
    const sessionId = "0190a000-0000-7000-8000-0000000004f1";
    chats.set(sessionId, { session: summary(sessionId, "claude"), events: [] });
    const context = await browser!.newContext({ viewport: { width: 1000, height: 760 } });
    const page = await context.newPage();
    await openWithDraft(page, `session=${sessionId}`, async () => {
      await page.locator(COMPOSER).first().waitFor();
      await page.locator(STAGE).first().waitFor();
    });
    await startCounting(page);
    const triggers: [string, string, Record<string, unknown>, (mark: number) => () => boolean][] = [
      [
        "model pick (same harness)",
        "chat.model",
        { modelId: "claude-sonnet-5-5" },
        (mark) => asked(mark, "session/set_model"),
      ],
      [
        "reasoning pick",
        "chat.effort",
        { configId: "reasoning_effort", value: "high" },
        (mark) => asked(mark, "session/set_config_option"),
      ],
      ["harness pick (claude -> codex)", "chat.new", { harness: "codex" }, (mark) => openedOn(mark, "codex")],
      [
        "account pick (codex -> claude-work)",
        "chat.new",
        { harness: "claude-work" },
        (mark) => openedOn(mark, "claude-work"),
      ],
      [
        "account pick back (claude-work -> claude)",
        "chat.new",
        { harness: "claude" },
        (mark) => openedOn(mark, "claude"),
      ],
    ];
    const failures: string[] = [];
    for (const [trigger, action, params, settled] of triggers) {
      try {
        await act(page, action, params, settled);
      } catch (error) {
        failures.push(`${trigger} (threw: ${String(error).slice(0, 200)})`);
        continue;
      }
      const result = await check(page);
      report.push({ trigger: `empty chat: ${trigger}`, result });
      console.log(`one-mount: empty chat: ${trigger}: ${JSON.stringify(result)}`);
      const stable =
        result.mounts.composer === 0 &&
        result.mounts.stage === 0 &&
        result.same.composer &&
        result.same.stage &&
        result.draft.trim() === DRAFT;
      if (!stable) failures.push(trigger);
    }
    await context.close();
    expect(failures).toEqual([]);
  });

  test("a chat with history keeps one composer, transcript and scroll across picks, reports and a reconnect", async () => {
    const sessionId = "0190a000-0000-7000-8000-0000000005f1";
    const chat = seeded(sessionId, "Uploader retry", 24);
    const context = await browser!.newContext({ viewport: { width: 1000, height: 760 } });
    const page = await context.newPage();
    await openWithDraft(page, `session=${sessionId}`, async () => {
      await page.getByText("Answer 23.").first().waitFor();
    });
    // Scrolled up into the middle: a remount or a reload would put it back at the newest turn.
    await page.evaluate((SCROLL) => {
      const scroll = document.querySelector(SCROLL) as HTMLElement;
      scroll.scrollTop = Math.max(0, scroll.scrollHeight / 3);
      scroll.dispatchEvent(new Event("scroll"));
    }, SCROLL);
    await paint(page, 8);
    await startCounting(page);
    const before = await check(page);
    const triggers: [string, () => Promise<void>][] = [
      [
        "model pick",
        () => act(page, "chat.model", { modelId: "claude-sonnet-5-5" }, (mark) => asked(mark, "session/set_model")),
      ],
      [
        "reasoning pick",
        () =>
          act(page, "chat.effort", { configId: "reasoning_effort", value: "high" }, (mark) =>
            asked(mark, "session/set_config_option"),
          ),
      ],
      [
        "acpmux reports the chat again",
        async () => {
          chat.session = { ...chat.session, updatedAt: START + 999_999 };
          changed(chat, "status");
          await paint(page);
        },
      ],
      [
        "harness list changes (late discovery, sign-in done)",
        async () => {
          const mark = calls.length;
          broadcast("_acpmux/harnesses_changed", { harnesses: Object.keys(HARNESSES.harnesses) });
          await until("the harness list read again", asked(mark, "_acpmux/harnesses"));
          await paint(page);
        },
      ],
      [
        "the Harnesses page (a picker's Install or Sign in) opens over the chat and closes",
        async () => {
          await page.evaluate(() =>
            (window as unknown as { cmuxAcpmuxBridge?: { command?(name: string): void } }).cmuxAcpmuxBridge?.command?.(
              "showHarnesses",
            ),
          );
          await page.locator(".acpmux-harnesses").waitFor({ timeout: 10_000 });
          await page.locator(".acpmux-harnesses-close").click();
          await page.locator(".acpmux-harnesses").waitFor({ state: "detached", timeout: 10_000 });
          await paint(page);
        },
      ],
      [
        "connection drops and comes back",
        async () => {
          const mark = calls.length;
          for (const socket of Array.from(sockets)) socket.close();
          // The pane connects again and attaches the chat it shows.
          await until("the reconnect's attach", () =>
            since(mark).some((call) => call.method === "_acpmux/attach" && call.params.sessionId === sessionId),
          );
          await paint(page, 8);
        },
      ],
    ];
    const failures: string[] = [];
    for (const [trigger, run] of triggers) {
      try {
        await run();
      } catch (error) {
        failures.push(`${trigger} (threw: ${String(error).slice(0, 200)})`);
        console.log(`one-mount: history chat: ${trigger}: threw ${String(error).slice(0, 200)}`);
        continue;
      }
      const result = await check(page);
      report.push({ trigger: `history chat: ${trigger}`, result });
      console.log(`one-mount: history chat: ${trigger}: ${JSON.stringify(result)}`);
      const stable =
        result.mounts.composer === 0 &&
        result.mounts.scroll === 0 &&
        result.mounts.stage === 0 &&
        result.same.composer &&
        result.same.scroll &&
        result.same.stage &&
        result.draft.trim() === DRAFT &&
        Math.abs((result.scrollTop ?? -1) - (before.scrollTop ?? -1)) < 2;
      if (!stable) failures.push(trigger);
    }
    await context.close();
    expect(failures).toEqual([]);
  });
});
