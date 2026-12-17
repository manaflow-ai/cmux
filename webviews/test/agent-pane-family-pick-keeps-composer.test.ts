// l10n-allow-file: test fixture prompts, replies and model names, not shipped UI.
// Leo 2026-12-08: "the composer and new tab page keeps unloading when i pick between different
// model families in cmux." Picking a model of another family (Claude to GPT and back) is a harness
// switch: the pane starts a session on the other harness. Through several such picks the page under
// the person stays: the New Tab page keeps its field (the same element) and the words typed in it,
// and a chat keeps its composer and its draft. The page is the pane's dev entry with its browser
// host, talking JSON-RPC to a stand-in acpmux daemon with a Claude and a Codex harness.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
// Locally: CMUX_BROWSER_TESTS=1 bun test test/agent-pane-family-pick-keeps-composer.test.ts
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { COMPACT_MODEL_MENU, MODEL_ROW_NAME } from "./support/compactModelMenu";
import { installPaintedFrames } from "./support/paintedFrames";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { MODEL_PICKER } from "../src/agent-session/acpmux/composerSelectors";

await requireBrowserLane("agent-pane-family-pick-keeps-composer.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-family-pick-keeps-composer: skipping (run `bunx playwright install chromium`)");
    describe.skip("family pick keeps composer", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const START = Date.UTC(2026, 11, 8, 9, 0, 0);
  const CWD = "/home/dev/uploader";
  const claudeModels = [
    { id: "claude-opus-5-5", name: "Claude Opus 5.5", shortName: "Opus 5.5" },
    { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5", shortName: "Sonnet 5.5" },
  ];
  const codexModels = [
    { id: "gpt-6", name: "GPT-6", shortName: "GPT-6" },
    { id: "gpt-6-mini", name: "GPT-6 mini", shortName: "GPT-6 mini" },
  ];
  const defaults: Record<string, string> = { claude: "claude-opus-5-5", codex: "gpt-6" };
  const harnesses = {
    harnesses: {
      claude: { kind: "claude-stdio", description: "found on PATH", family: "claude" },
      codex: { kind: "acp", description: "found on PATH", family: "codex" },
    },
    families: { claude: ["claude"], codex: ["codex"] },
    defaultHarness: "claude",
  };
  const models = {
    harnesses: [
      { harness: "claude", kind: "claude-stdio", isDefault: true, models: claudeModels },
      { harness: "codex", kind: "acp", models: codexModels },
    ],
  };

  type Session = Record<string, any> & { sessionId: string; model: string };
  type Chat = { session: Session; events: Record<string, unknown>[] };
  const chats = new Map<string, Chat>();
  const calls: { method: string; params: Record<string, any> }[] = [];
  const sockets = new Set<Bun.ServerWebSocket<unknown>>();
  let started = 0;

  const broadcast = (method: string, params: unknown) => {
    const text = JSON.stringify({ jsonrpc: "2.0", method, params });
    for (const socket of sockets) socket.send(text);
  };
  const changed = (chat: Chat, kind: string) =>
    broadcast("_acpmux/session_changed", { sessionId: chat.session.sessionId, session: chat.session, kind });
  const record = (chat: Chat, kind: string, msg: Record<string, unknown>) => {
    const event = {
      sessionId: chat.session.sessionId,
      seq: chat.events.length + 1,
      at: START + chat.events.length * 1000,
      dir: kind === "agent_message_chunk" ? "in" : "mux",
      kind,
      msg,
    };
    chat.events.push(event);
    broadcast("_acpmux/event", event);
  };
  const summary = (sessionId: string, harness: string, extra: Record<string, unknown> = {}): Session => ({
    sessionId,
    cwd: CWD,
    title: "",
    harness,
    family: harness,
    model: defaults[harness] ?? defaults.claude!,
    status: "idle",
    turnCount: 0,
    updatedAt: START,
    ...extra,
  });

  function prompted(params: Record<string, any>) {
    const chat = chats.get(String(params.sessionId))!;
    const meta = params._meta?.acpmux ?? {};
    const text = (params.prompt ?? []).map((block: { text?: string }) => block.text ?? "").join("");
    record(chat, "user_message", { text, promptId: meta.promptId, turnId: `turn-${meta.promptId}` });
    record(chat, "turn_started", { prompt: text, promptId: meta.promptId, turnId: `turn-${meta.promptId}` });
    chat.session = { ...chat.session, status: "running" };
    changed(chat, "config");
    setTimeout(() => {
      record(chat, "agent_message_chunk", {
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text: "Retry added." } },
        },
      });
      record(chat, "turn_result", { status: "completed" });
      chat.session = { ...chat.session, status: "idle", turnCount: chat.session.turnCount + 1, title: text };
      changed(chat, "status");
    }, 100);
  }

  function answer(method: string, params: Record<string, any>): unknown {
    calls.push({ method, params });
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [...chats.values()].map((chat) => chat.session) };
      case "_acpmux/harnesses":
        return harnesses;
      case "_acpmux/models":
        return models;
      case "_acpmux/attach": {
        const chat = chats.get(String(params.sessionId))!;
        return { session: chat.session, lastSeq: chat.events.length, events: chat.events };
      }
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: chats.get(String(params.sessionId))?.events.length ?? 0 };
      case "session/new": {
        const harness = String(params._meta?.acpmux?.harness ?? "claude");
        const sessionId = `0190a000-0000-7000-8000-0000000003${String(++started).padStart(2, "0")}`;
        const chat: Chat = { session: summary(sessionId, harness, { cwd: params.cwd ?? CWD }), events: [] };
        chats.set(sessionId, chat);
        setTimeout(() => changed(chat, "created"), 0);
        const list = harness === "codex" ? codexModels : claudeModels;
        return { sessionId, models: { currentModelId: chat.session.model, availableModels: list } };
      }
      case "session/set_model": {
        const chat = chats.get(String(params.sessionId));
        if (!chat) return {};
        chat.session = { ...chat.session, model: String(params.modelId) };
        changed(chat, "model");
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
          if (message.method === "session/prompt") {
            calls.push({ method: message.method, params: message.params ?? {} });
            prompted(message.params ?? {});
          } else if (message.id !== undefined) {
            const result = answer(message.method, message.params ?? {});
            if (result !== undefined) ws.send(JSON.stringify({ jsonrpc: "2.0", id: message.id, result }));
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

  const CHIP = ".acpmux-model-name";
  const NEW_TAB_FIELD = ".nt-field";
  const COMPOSER_FIELD = ".acpmux-composer [contenteditable], .acpmux-composer textarea";
  let probes = 0;
  /// The chip's text once the page has taken everything the daemon sent and drawn it (see
  /// agent-pane-model-sticks.test.ts).
  async function settledChip(page: Page): Promise<string | null> {
    const sessionId = `probe-${++probes}`;
    broadcast("_acpmux/session_changed", {
      sessionId,
      session: summary(sessionId, "claude", { cwd: "/elsewhere" }),
      kind: "created",
    });
    await page.waitForFunction(
      (sessionId) =>
        (window as any).cmuxAcpmuxDebug
          .chatState()
          .sessions.some((session: { sessionId: string }) => session.sessionId === sessionId),
      sessionId,
      { timeout: 15_000 },
    );
    for (let frame = 0; frame < 4; frame++) await page.evaluate(() => window.cmuxPaintFrame());
    return (await page.locator(CHIP).first().textContent()) ?? null;
  }
  async function pickModel(page: Page, name: string) {
    await page.locator(MODEL_PICKER).first().waitFor();
    await page.keyboard.press("Meta+Control+m");
    const menu = page.locator(COMPACT_MODEL_MENU).first();
    await menu.waitFor();
    await menu.getByRole("searchbox").fill(name);
    await menu
      .locator("[role=option], [role=menuitemradio]")
      .filter({ hasText: name })
      .first()
      .locator(MODEL_ROW_NAME)
      .first()
      .click();
    await menu.waitFor({ state: "detached" }).catch(() => {});
  }
  /// Marks the field the person types in and records, from then on, every frame where it is gone
  /// or replaced: an unload of the page or composer shows here even when it comes back a moment later.
  async function watchField(page: Page, selector: string) {
    await page.evaluate((selector) => {
      const field = document.querySelector(selector) as (Element & { __kept?: boolean }) | null;
      if (!field) throw new Error(`no ${selector}`);
      field.__kept = true;
      const w = window as any;
      w.__fieldLost = [] as string[];
      const check = (when: string) => {
        const now = document.querySelector(selector) as (Element & { __kept?: boolean }) | null;
        if (!now) w.__fieldLost.push(`${when}: gone`);
        else if (!now.__kept) w.__fieldLost.push(`${when}: replaced`);
      };
      w.__fieldObserver = new MutationObserver(() => check("mutation"));
      w.__fieldObserver.observe(document.body, { childList: true, subtree: true });
    }, selector);
  }
  const fieldLost = (page: Page) => page.evaluate(() => [...new Set((window as any).__fieldLost as string[])]);
  const fieldText = (page: Page, selector: string) =>
    page.evaluate((selector) => {
      const field = document.querySelector(selector) as HTMLElement | HTMLTextAreaElement | null;
      if (!field) return null;
      if ("value" in field) return field.value;
      // Only what the person typed: the editor also draws its placeholder as a node of its own.
      const copy = field.cloneNode(true) as HTMLElement;
      copy.querySelectorAll(".acpmux-md-placeholder").forEach((node) => node.remove());
      return copy.textContent ?? "";
    }, selector);

  const FAMILY_PICKS = ["GPT-6", "Opus 5.5", "GPT-6 mini", "Sonnet 5.5", "GPT-6"];

  test("the New Tab page and its words stay through picks between model families", async () => {
    calls.length = 0;
    chats.clear();
    const context = await browser!.newContext({ viewport: { width: 1000, height: 760 } });
    try {
      const page = await context.newPage();
      await installPaintedFrames(page);
      await page.goto(url("newtab"));
      await page.locator(NEW_TAB_FIELD).waitFor();
      await page.waitForFunction((selector) => !!document.querySelector(selector)?.textContent, CHIP);
      expect(await settledChip(page)).toBe("Opus 5.5");
      await page.locator(NEW_TAB_FIELD).click();
      await page.keyboard.type("Add retry to the uploader");
      await watchField(page, NEW_TAB_FIELD);
      for (const name of FAMILY_PICKS) {
        await pickModel(page, name);
        expect(await settledChip(page)).toBe(name);
        expect(await fieldLost(page)).toEqual([]);
        expect(await fieldText(page, NEW_TAB_FIELD)).toBe("Add retry to the uploader");
      }
    } finally {
      await context.close();
    }
  });

  test("a chat's composer and its draft stay through picks between model families", async () => {
    calls.length = 0;
    chats.clear();
    const context = await browser!.newContext({ viewport: { width: 1000, height: 760 } });
    try {
      const page = await context.newPage();
      await installPaintedFrames(page);
      await page.goto(url("newtab"));
      await page.locator(NEW_TAB_FIELD).waitFor();
      await page.waitForFunction((selector) => !!document.querySelector(selector)?.textContent, CHIP);
      expect(await settledChip(page)).toBe("Opus 5.5");
      await page.locator(NEW_TAB_FIELD).click();
      await page.keyboard.type("Add retry to the uploader");
      await page.keyboard.press("Enter");
      await page.getByText("Retry added.").waitFor();
      await page.locator(COMPOSER_FIELD).first().click();
      await page.keyboard.type("And log each retry");
      await watchField(page, COMPOSER_FIELD);
      for (const name of FAMILY_PICKS) {
        await pickModel(page, name);
        expect(await settledChip(page)).toBe(name);
        expect(await fieldLost(page)).toEqual([]);
        expect(await fieldText(page, COMPOSER_FIELD)).toBe("And log each retry");
      }
    } finally {
      await context.close();
    }
  });
});
