// l10n-allow-file: test fixture prompts, replies and commands, not shipped UI.
// A chat's background shells (cx-ncc.84, Claude parity). Claude's Bash calls that run in the
// background end with acpmux's `background_task_update`. The call's own "Ran" row says how its
// shell stands (running in the background, then stopped or finished), in whichever turn it ended;
// a shell whose call is not in the transcript is noted where it ended, in a few words
// ("Running tests · Finished"). Session Info's Background tasks (Debug Settings
// `agent.sessionInfo`; with it off, the header's summary) lists the chat's background tasks with how
// each stands, the ones only the transcript knows included (this daemon keeps no process registry).
// A click on a task's row in Session Info opens the chat's Background tasks panel on that task's
// card (Leo, 2026-11-07: "only showing the terminal thing, I don't think is very useful"); one in the
// summary opens the task's terminal (`chat.processTerminal`, background-task-terminal-DESIGN.md). A
// click on a note opens it in place (the whole command, how it ended), never a terminal; only its
// Open in terminal opens one (Leo 2026-10-21). The page is the pane's dev entry with its browser
// host, talking JSON-RPC to a stand-in acpmux daemon.
//
// Real Chromium from Playwright; CI fails the file when it cannot launch (requireBrowserLane).
import { afterAll, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import path from "node:path";
import { chromium, type Browser, type Page } from "playwright";
import { requireBrowserLane } from "./support/requireBrowserLane";
import { warmViteServer } from "./support/warmDevServer";
import { SESSION_INFO_TOGGLE } from "../src/agent-session/acpmux/session-info/sessionInfoSelectors";

await requireBrowserLane("agent-pane-background-tasks.test.ts", async () => {
  setDefaultTimeout(120_000);
  try {
    await (await chromium.launch({ headless: true })).close();
  } catch {
    console.warn("agent-pane-background-tasks: skipping (run `bunx playwright install chromium`)");
    describe.skip("background tasks", () => test("chromium", () => {}));
    return;
  }
  const { createServer } = await import("vite");
  const webviews = path.resolve(import.meta.dir, "..");

  const CHAT = "0190a000-0000-7000-8000-0000000000e1";
  // Two hours before now, not a fixed date: since #69979 a running task no registry confirms reads Stopped
  // 12 h after it started (UNCONFIRMED_RUNNING_MS), so a fixed date ages these running tasks out.
  const START = Date.now() - 2 * 60 * 60 * 1000;
  const update = (update: Record<string, unknown>) => ({
    method: "session/update",
    params: { sessionId: "agent-1", update },
  });
  const say = (text: string) => update({ sessionUpdate: "agent_message_chunk", content: { type: "text", text } });
  type Step = [dir: string, kind: string, msg: Record<string, unknown>];
  /// A Bash call Claude ran in the background: its result is only the launch.
  const background = (id: string, command: string): Step[] => [
    [
      "in",
      "tool_call",
      update({
        sessionUpdate: "tool_call",
        toolCallId: id,
        title: command,
        kind: "execute",
        status: "in_progress",
        rawInput: { command, run_in_background: true },
        _meta: { claude: { tool: "Bash" } },
      }),
    ],
    [
      "in",
      "tool_call_update",
      update({
        sessionUpdate: "tool_call_update",
        toolCallId: id,
        status: "completed",
        content: [{ type: "content", content: { type: "text", text: `Command running in background with ID: ${id}` } }],
      }),
    ],
  ];
  const ended = (id: string, command: string, state: string, extra: object = {}): Step => [
    "in",
    "background_task_update",
    update({ sessionUpdate: "background_task_update", taskId: `task-${id}`, toolCallId: id, command, state, ...extra }),
  ];
  const steps: Step[] = [
    ["mux", "user_message", { text: "Start the dev server and the test watcher" }],
    ["mux", "turn_started", {}],
    ...background("bg1", "npm run dev"),
    ...background("bg2", "cargo watch -x test"),
    // acpmux reports a shell that went on in the background as running (claude_stdio `running()`).
    ended("bg2", "cargo watch -x test", "running"),
    ["in", "agent_message_chunk", say("Both are running.")],
    ["mux", "turn_result", { status: "completed" }],
    ["mux", "user_message", { text: "Stop the dev server" }],
    ["mux", "turn_started", {}],
    ended("bg1", "npm run dev", "stopped", { reason: "Stopped by the agent" }),
    // A shell whose Bash row the chat never loaded (an older page, or one Claude moved to the
    // background itself) is known only from how it ended.
    ended("bg3", "pytest -x", "completed", { summary: "Tests passed" }),
    ["in", "agent_message_chunk", say("Dev server stopped.")],
    ["mux", "turn_result", { status: "completed" }],
  ];
  const events = steps.map(([dir, kind, msg], index) => ({
    sessionId: CHAT,
    seq: index + 1,
    at: START + index * 1000,
    dir,
    kind,
    msg,
  }));
  const session = {
    sessionId: CHAT,
    cwd: "/home/dev/uploader",
    title: "Dev server",
    harness: "claude",
    family: "claude",
    status: "idle",
    turnCount: 2,
    updatedAt: START,
  };

  // A long chat, as a real one is: many turns, each starting a background shell (a few still
  // running), so the panel lists many tasks and the chat's hidden column holds many rows.
  const LONG = "0190a000-0000-7000-8000-0000000000e2";
  const TURNS = 160;
  const longSteps: Step[] = [];
  for (let turn = 0; turn < TURNS; turn++) {
    const id = `long${turn}`;
    const command = `npm run job -- ${turn}`;
    longSteps.push(
      ["mux", "user_message", { text: `Run job ${turn}` }],
      ["mux", "turn_started", {}],
      ...background(id, command),
      ended(id, command, turn >= TURNS - 4 ? "running" : "completed", turn >= TURNS - 4 ? {} : { summary: "Done" }),
      ["in", "agent_message_chunk", say(`Job ${turn} started.`)],
      ["mux", "turn_result", { status: "completed" }],
    );
  }
  const longEvents = longSteps.map(([dir, kind, msg], index) => ({
    sessionId: LONG,
    seq: index + 1,
    at: START + index * 1000,
    dir,
    kind,
    msg,
  }));
  const longSession = { ...session, sessionId: LONG, title: "Long chat", turnCount: TURNS };

  function answer(method: string, params?: Record<string, any>): unknown {
    const long = params?.sessionId === LONG;
    switch (method) {
      case "initialize":
        return { protocolVersion: 1, _meta: { acpmux: { origin: "local", extensions: [], operations: [] } } };
      case "_acpmux/watch":
        return { sessions: [session, longSession] };
      case "_acpmux/attach":
        return long
          ? { session: longSession, lastSeq: longEvents.length, events: longEvents }
          : { session, lastSeq: events.length, events };
      case "_acpmux/events":
        return { events: [], hasMore: false, lastSeq: long ? longEvents.length : events.length };
      default:
        return null;
    }
  }

  let daemon: ReturnType<typeof Bun.serve> | undefined;
  let vite: Awaited<ReturnType<typeof createServer>> | undefined;
  let browser: Browser | undefined;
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
    browser = await chromium.launch({ headless: true });
    // A cold dev server's first load can stall in CI (agent-pane-replay.test.ts): load it here,
    // again if it stalls, so the test times only the notes.
    for (let attempt = 1; ; attempt++) {
      const warm = await browser.newPage();
      try {
        await warm.goto(url(CHAT));
        await warm.getByText("Dev server stopped.").waitFor({ timeout: 25_000 });
        await warm.close();
        break;
      } catch (error) {
        await warm.close();
        if (attempt === 3) throw error;
      }
    }
  });
  afterAll(async () => {
    await browser?.close();
    await vite?.close();
    await daemon?.stop(true);
  });

  /// Opens every closed Worked for on `page`, each after the last one's motion settles.
  const openWorked = async (page: Page) => {
    const closed = page.locator('button.cv-worked[aria-expanded="false"]');
    while (await closed.count()) {
      await closed.first().click();
      await page.waitForFunction(
        () =>
          !document
            .getAnimations()
            .some(
              (each) =>
                each.playState === "running" &&
                Number.isFinite(Number(each.effect?.getComputedTiming().endTime ?? Number.POSITIVE_INFINITY)),
            ),
      );
    }
  };

  test("a background shell ends on its own Ran row; one without its call is one short line", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await page.goto(url(CHAT));
    await page.getByText("Dev server stopped.").waitFor();
    // A finished Claude turn folds its work under one Worked for (Codex parity): open both turns'.
    await openWorked(page);
    // No second row for a shell whose call is in the transcript.
    expect(await page.getByText(/Background (task|command) .*npm run dev/).count()).toBe(0);
    // The one whose call is not loaded is noted in the turn it ended, before its reply.
    const note = page.locator(".cv-bgtask .cv-tool__text", { hasText: "Running tests · Finished" });
    expect(await note.isVisible()).toBe(true);
    const top = (text: string) => page.getByText(text).evaluate((node) => node.getBoundingClientRect().top);
    const at = await note.evaluate((node) => node.getBoundingClientRect().top);
    expect(await top("Stop the dev server")).toBeLessThan(at);
    expect(at).toBeLessThan(await top("Dev server stopped."));
    // The first turn's calls: the dev server stopped (a later turn said so), the watcher still runs
    // in the background. Inside its Worked for, the turn folds its two calls under their run's line
    // (turns.ts claudeGroups): open it to their rows.
    await page.locator("button.cv-tool", { hasText: "Ran 2 commands" }).click();
    const row = (command: string) => page.locator(".cv-tool", { hasText: command }).first();
    await row("npm run dev").waitFor({ timeout: 5_000 });
    // How a background command ended draws no mark at its edge, as Codex (2026-11-11 standup).
    expect(await row("npm run dev").locator(".cv-command__meta [data-state]").count()).toBe(0);
    expect(await row("cargo watch -x test").locator(".cv-command__bg-state").getAttribute("title")).toBe(
      "Running in background",
    );
    await page.close();
  });

  test("Background tasks header keeps compact chrome in the production pane stylesheet", async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    try {
      await page.goto(url(CHAT));
      await page.getByText("Dev server stopped.").waitFor();
      await page.getByRole("button", { name: "Chat actions" }).click();
      await page.getByRole("menuitem", { name: "Background tasks", exact: true }).click();
      const head = page.locator(".acpmux-bg__head");
      await head.waitFor();
      // This uses dev.tsx's shipped stylesheet set, which deliberately excludes ui.css/controls.css.
      const buttons = head.locator("button");
      const boxes = await buttons.evaluateAll((nodes) =>
        nodes.map((button) => {
          const style = getComputedStyle(button);
          const box = button.getBoundingClientRect();
          return {
            width: box.width,
            height: box.height,
            border: style.borderTopWidth,
            background: style.backgroundColor,
            cursor: style.cursor,
          };
        }),
      );
      expect(boxes.length).toBeGreaterThan(0);
      for (const box of boxes) {
        expect(box.width).toBe(24);
        expect(box.height).toBe(24);
        expect(box.border).toBe("0px");
        expect(box.background).toBe("rgba(0, 0, 0, 0)");
        expect(box.cursor).toBe("default");
      }
      await buttons.first().hover();
      expect(await buttons.first().evaluate((button) => getComputedStyle(button).backgroundColor)).not.toBe(
        "rgba(0, 0, 0, 0)",
      );
    } finally {
      await page.close();
    }
  });

  // Background tasks opened into a split (Leo, 2026-11-22: "it gave me the agent pane could not be
  // drawn after i opedn up background tasks. i guess it sent you to that split."). The app opens the
  // chat's Background tasks tab on the chat's session with the reveal `subagent:cmux:background-tasks`
  // (backgroundPane.ts); that page hides the chat's column and the panel fills the tab. In a real
  // layout engine: the hidden column measures nothing, which is where a measuring loop would show.
  for (const [chat, session, ready, card] of [
    ["a short chat", CHAT, "Dev server stopped.", "cargo watch -x test"],
    ["a long chat", LONG, `Job ${TURNS - 1} started.`, `npm run job -- ${TURNS - 1}`],
  ] as const)
    test(`the Background tasks tab of ${chat} draws the panel, with no update loop and nothing caught`, async () => {
      const page = await browser!.newPage({ viewport: { width: 520, height: 760 } });
      const errors: string[] = [];
      page.on("console", (message) => {
        if (message.type() === "error") errors.push(message.text());
      });
      page.on("pageerror", (error) => errors.push(`${error.message}\n${error.stack ?? ""}`));
      try {
        await page.goto(url(session));
        await page.getByText(ready).waitFor({ timeout: 30_000 });
        await page.evaluate(() =>
          (window as unknown as { cmuxAcpmuxBridge: { revealTurn(value: string): void } }).cmuxAcpmuxBridge.revealTurn(
            "subagent:cmux:background-tasks",
          ),
        );
        await page.locator(".acpmux-shell[data-background-pane] > .acpmux-bg").waitFor({ timeout: 10_000 });
        // A loop that starts once the panel draws, or once its tasks' clocks tick, shows up in this time.
        // fixed-wait: this asserts an absence (no update loop) across at least two 1 s task-clock ticks;
        // no DOM state marks "no loop happened", so the window itself is the condition.
        await page.waitForTimeout(2_500);
        expect(errors.filter((error) => /Maximum update depth|Too many re-renders|#185|#301/.test(error))).toEqual([]);
        expect(await page.locator(".acpmux-pane-failed").count()).toBe(0);
        expect(await panelCard(page, card).count()).toBe(1);
      } finally {
        await page.close();
      }
    });

  /// A page whose native host records what the page asks of it (CmuxNextAgentPane's `agentSession`).
  const recordingPage = async () => {
    const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
    await page.addInitScript(() => {
      // The dev host installs its native shims on `window.webkit` (dev-host/host.ts); each one is
      // wrapped as it is installed, so the page talks to the dev host as before and every call is
      // recorded. `chat.processTerminal` is answered here, as the App answers it.
      type Call = { method: string; params: Record<string, unknown> };
      const posted: Call[] = [];
      const ask = "chat.processTerminal";
      const wrap = (handlers: Record<string, any> | undefined) => {
        const page = handlers?.cmuxPage;
        if (page && !page.recorded) {
          const post = page.postMessage.bind(page);
          page.postMessage = (message: any) => {
            if (message?.t !== "call") return post(message);
            const method = String(message.op ?? "").replace(/^cmux\.agent\./, "");
            posted.push({ method, params: message.params ?? {} });
            return method === ask
              ? Promise.resolve({ t: "ok", id: message.id, value: { opened: true } })
              : post(message);
          };
          page.recorded = true;
        }
        const session = handlers?.agentSession;
        if (session && !session.recorded) {
          const post = session.postMessage.bind(session);
          session.postMessage = (message: any) => {
            posted.push({ method: message.method, params: message.params ?? {} });
            return message.method === ask ? Promise.resolve({ ok: true, value: { opened: true } }) : post(message);
          };
          session.recorded = true;
        }
      };
      let webkit: any;
      Object.defineProperty(window, "webkit", {
        configurable: true,
        get: () => webkit,
        set: (next) => {
          wrap(next?.messageHandlers);
          webkit = next;
        },
      });
      Object.assign(window, { __posted: posted });
    });
    await page.goto(url(CHAT));
    await page.getByText("Dev server stopped.").waitFor();
    return page;
  };
  const opened = (page: Awaited<ReturnType<typeof recordingPage>>) =>
    page.evaluate(() =>
      ((window as any).__posted as { method: string; params: Record<string, unknown> }[])
        .filter((post) => post.method === "chat.processTerminal")
        .map((post) => post.params),
    );

  test("clicking a background task's end opens it in place; only Open in terminal opens its terminal", async () => {
    const page = await recordingPage();
    const note = page.getByRole("button", { name: /Running tests · Finished/ });
    // A background command that finished is the turn's work: it folds under the turn's Worked for
    // (Leo, 2026-11-11: "Background command completed. Do those not count as the f-ing works for?").
    expect(await note.count()).toBe(0);
    await openWorked(page);
    const top = await note.evaluate((node) => node.getBoundingClientRect().top);
    await note.click();
    expect(await note.getAttribute("aria-expanded")).toBe("true");
    const card = page.locator(`[id="${await note.getAttribute("aria-controls")}"]`);
    await card.waitFor({ timeout: 5_000 });
    // A task whose registry has no output stays a compact details row; opening it does not
    // manufacture an empty shell card.
    expect(await card.locator(".cv-bgtask__raw-command").textContent()).toBe("pytest -x");
    expect(await card.locator(".cv-shell").count()).toBe(0);
    // acpmux's own words on the end.
    expect(await card.locator(".cv-bgtask__detail").textContent()).toBe("Tests passed");
    // The clicked line stays where it was (foldAnchor.ts).
    expect(Math.abs((await note.evaluate((node) => node.getBoundingClientRect().top)) - top)).toBeLessThan(1);
    // Opening it asked the host for nothing.
    expect(await opened(page)).toEqual([]);
    await card.getByRole("button", { name: "Open in terminal" }).click();
    await page.waitForFunction(() =>
      ((window as any).__posted as { method: string }[]).some((post) => post.method === "chat.processTerminal"),
    );
    expect(await opened(page)).toEqual([{ toolCallId: "bg3" }]);
    await page.close();
  });

  type Page = Awaited<ReturnType<typeof recordingPage>>;
  /// Where the chat lists its background tasks: Session Info's section (the App pushes Debug
  /// Settings `agent.sessionInfo` with the header state; its toggle opens it), or, with it
  /// off, the summary card's under the header's Chat summary.
  const surfaces = {
    inspector: {
      open: async (page: Page) => {
        await page.evaluate(() =>
          (
            window as unknown as { cmuxAcpmuxBridge: { applyHeaderState(state: unknown): void } }
          ).cmuxAcpmuxBridge.applyHeaderState({ inspector: true, version: 2 }),
        );
        // A new chat starts with Session Info closed (#37576): the person opens it.
        const toggle = page.locator(SESSION_INFO_TOGGLE);
        await toggle.waitFor({ timeout: 5_000 });
        if ((await toggle.getAttribute("aria-pressed")) !== "true") await toggle.click();
        const section = page.locator('aside.acpmux-session-info section[data-section="tasks"]');
        await section.waitFor({ timeout: 5_000 });
        return section;
      },
      row: ".acpmux-session-info-task",
      text: ".acpmux-session-info-task__command",
      // A running row says its time; an ended one how it ended.
      meta: ".acpmux-session-info-task__time, .acpmux-session-info-task__state",
    },
    "summary card": {
      open: async (page: Page) => {
        await page.getByRole("button", { name: "Chat summary" }).click();
        const section = page.getByRole("region", { name: "Background tasks" });
        await section.waitFor({ timeout: 5_000 });
        return section;
      },
      row: ".acpmux-summary-task",
      text: ".acpmux-summary-text",
      meta: ".acpmux-summary-meta",
    },
  };

  /// The Background tasks panel's card of `command`, wherever the panel draws in this page.
  const panelCard = (page: Page, command: string) =>
    page.locator(".acpmux-bg__command", {
      has: page.locator(".acpmux-bg__label", { hasText: command }),
    });

  // Session Info opens a command rendered, in the chat's Background tasks panel, on its own card:
  // open, its command in the body, Open in terminal inside it; never a bare terminal tab. The dev
  // host opens no panel tab, so the panel draws in the chat's column, as the gallery's does.
  test("clicking a background task in the inspector opens the Background tasks panel on that task, not its terminal", async () => {
    const page = await recordingPage();
    const section = await surfaces.inspector.open(page);
    // A finished one: its card sits under the folded Finished heading, which the click opens.
    await section.getByRole("button", { name: "2 finished" }).click();
    await section.getByRole("button", { name: /npm run dev/ }).click();
    // The panel was asked for as the chat's tab first (the dev host declines it).
    await page.waitForFunction(() =>
      ((window as any).__posted as { method: string; params: { subagent?: string } }[]).some(
        (post) => post.method === "chat.subagentPane" && post.params.subagent === "cmux:background-tasks",
      ),
    );
    const card = panelCard(page, "npm run dev");
    await card.waitFor({ timeout: 5_000 });
    expect(
      await page
        .locator('.acpmux-bg__section[data-section="finished"] .acpmux-bg__section-head')
        .getAttribute("aria-expanded"),
    ).toBe("true");
    expect(await card.getAttribute("data-open")).toBe("true");
    expect(await card.getAttribute("data-focused")).toBe("true");
    expect(await card.locator(".acpmux-bg__row-open").getAttribute("aria-expanded")).toBe("true");
    // Only that card is the one asked for.
    expect(await page.locator(".acpmux-bg__command[data-focused]").count()).toBe(1);
    // No terminal opened.
    expect(await opened(page)).toEqual([]);
    // The running one: a second click moves the request to its card.
    await section.getByRole("button", { name: /cargo watch -x test/ }).click();
    const running = panelCard(page, "cargo watch -x test");
    await page.waitForFunction(() =>
      document.querySelector(".acpmux-bg__command[data-focused]")?.textContent?.includes("cargo watch -x test"),
    );
    expect(await running.getAttribute("data-open")).toBe("true");
    expect(await opened(page)).toEqual([]);
    // At this width Session Info overlays the card. Dismiss the inspector to use the card.
    await page.locator(SESSION_INFO_TOGGLE).click();
    await section.waitFor({ state: "hidden" });
    await running.getByRole("button", { name: "Open in terminal" }).click();
    await page.waitForFunction(() =>
      ((window as any).__posted as { method: string }[]).some((post) => post.method === "chat.processTerminal"),
    );
    expect(await opened(page)).toEqual([{ toolCallId: "bg2" }]);
    await page.close();
  });

  for (const [name, surface] of Object.entries(surfaces)) {
    if (name !== "inspector")
      test(`clicking a background task in the ${name} opens its terminal, a running one included`, async () => {
        const page = await recordingPage();
        const section = await surface.open(page);
        await section.getByRole("button", { name: /cargo watch -x test/ }).click();
        await page.waitForFunction(() =>
          ((window as any).__posted as { method: string }[]).some((post) => post.method === "chat.processTerminal"),
        );
        expect(await opened(page)).toEqual([{ toolCallId: "bg2" }]);
        await page.close();
      });

    test(`the ${name} lists the chat's background tasks: running ones first, the finished folded`, async () => {
      const page = await browser!.newPage({ viewport: { width: 900, height: 760 } });
      await page.goto(url(CHAT));
      await page.getByText("Dev server stopped.").waitFor();
      const section = await surface.open(page);
      const rows = () =>
        section
          .locator(surface.row)
          .evaluateAll(
            (items, { text, meta }) =>
              items.map((item) => [item.querySelector(text)?.textContent, item.querySelector(meta)?.textContent]),
            { text: surface.text, meta: surface.meta },
          );
      // The running one says how long it has run, with no Stop (the registry lists nothing).
      const running = await rows();
      expect(running[0]![0]).toBe("cargo watch -x test");
      expect(running[0]![1]).toMatch(/^\d+[smh]/);
      expect(await section.locator("button.acpmux-session-info-stop").count()).toBe(0);
      if (name === "summary card") {
        // The summary card keeps the finished ones as cards under it, folded only past five
        // (49acdd1d589d: a finished task never hides behind a count).
        expect(running.slice(1)).toEqual([
          ["npm run dev", "Stopped"],
          ["pytest -x", "Finished"],
        ]);
        expect(await section.locator(".acpmux-summary-finished").count()).toBe(0);
        await page.close();
        return;
      }
      // Session Info's ended ones wait behind one row.
      expect(running.length).toBe(1);
      const finished = section.getByRole("button", { name: "2 finished" });
      await finished.click();
      expect(await finished.getAttribute("aria-expanded")).toBe("true");
      expect((await rows()).slice(1)).toEqual([
        ["npm run dev", "Stopped"],
        ["pytest -x", "Finished"],
      ]);
      await page.close();
    });
  }
});
