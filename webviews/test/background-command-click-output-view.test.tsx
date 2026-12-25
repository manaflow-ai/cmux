// l10n-allow-file: test fixture commands and outputs, not shipped UI.
// Clicking a background shell command in the Composer Hat opens the single deduped Background tasks
// pane directly in the Background Task Output view (header, syntax-highlighted command + copy,
// status/elapsed badge, live line-numbered output) — never spawning blank terminal tabs.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
replacements.CSS = { escape: (value: string) => value };
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 800 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 680 });

const { act, createElement, useState } = await import("react");
const { createRoot } = await import("react-dom/client");
const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
const { SubagentTray } = await import("../src/agent-session/acpmux/subagents/SubagentTray");
const { trayItems } = await import("../src/agent-session/acpmux/subagents/runningTray");
const { resetTrayOpenMemory } = await import("../src/agent-session/acpmux/subagents/trayFoldMemory");
const { BackgroundTasksPanel } = await import("../src/agent-session/acpmux/backgroundTasks/BackgroundTasksPanel");
const { backgroundGroups } = await import("../src/agent-session/acpmux/backgroundTasks/backgroundTasks");
const { openBackgroundPane, BACKGROUND_PANE } =
  await import("../src/agent-session/acpmux/backgroundTasks/backgroundPane");
const { requestBackgroundFocus, useBackgroundFocus, matchesBackgroundFocus } =
  await import("../src/agent-session/acpmux/backgroundTasks/openBackgroundTasks");
const { BackgroundTaskOutputContext } = await import("../src/agent-session/acpmux/conversation/backgroundTaskOutput");
type BackgroundCommand = import("../src/agent-session/acpmux/session-info/processes").BackgroundCommand;
type BackgroundTaskOutputReader =
  import("../src/agent-session/acpmux/conversation/backgroundTaskOutput").BackgroundTaskOutputReader;

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});
setPaneLanguage("en");

const encode = (text: string) => btoa(String.fromCharCode(...new TextEncoder().encode(text)));

const SESSION = "chat-bg-click-test";

const CMD_A: BackgroundCommand = {
  id: "proc-a",
  command: "cmux-gh wait run manaflow-ai/cmux 49727711296 --timeout 3600",
  description: "Wait for release workflow",
  state: "running",
  toolCallId: "call-a",
  processId: "proc-a",
  startedAt: Date.now() - 125_000,
};

const CMD_B: BackgroundCommand = {
  id: "proc-b",
  command: "cargo test -p acpmux --lib",
  description: "Run daemon unit tests",
  state: "running",
  processId: "proc-b",
  startedAt: Date.now() - 42_000,
};

const OUTPUT_A = [
  "cmux-gh: ran as `cmux-gh wait run manaflow-ai/cmux 49727711296 --timeout 3600`",
  "cmux-gh: waiting on run:manaflow-ai/cmux/49727711296 until green",
  "cmux-gh: still waiting: in_progress attempt 1",
].join("\n");

const OUTPUT_B = ["running 12 tests", "test result: ok. 12 passed; 0 failed"].join("\n");

function makeReader(): BackgroundTaskOutputReader {
  return {
    sessionId: SESSION,
    source: {
      listProcesses: async () => ({
        processes: [
          { id: "proc-a", toolCallId: "call-a", state: "running", harness: "claude" },
          { id: "proc-b", state: "running", harness: "claude" },
        ],
      }),
      tailProcess: async (processId: string) => ({
        data: encode((processId === "proc-b" ? OUTPUT_B : OUTPUT_A) + "\n"),
        fromByte: 0,
      }),
    },
  };
}

async function waitForCondition(check: () => boolean, label: string, maxTurns = 100): Promise<void> {
  for (let turn = 0; turn < maxTurns; turn += 1) {
    if (check()) return;
    await act(async () => {
      await new Promise((resolve) => setTimeout(resolve, 0));
    });
  }
  throw new Error(`Timed out waiting for condition: ${label}`);
}

describe("background shell command clicks open Background Task Output (no blank terminals)", () => {
  test("matchesBackgroundFocus resolves commands by toolCallId, processId, or taskId", () => {
    expect(
      matchesBackgroundFocus({ id: "proc-a", toolCallId: "call-a", processId: "proc-a" }, { toolCallId: "call-a" }),
    ).toBe(true);
    expect(matchesBackgroundFocus({ id: "proc-b", processId: "proc-b" }, { processId: "proc-b" })).toBe(true);
    expect(matchesBackgroundFocus({ id: "proc-b" }, { taskId: "proc-b" })).toBe(true);
    expect(matchesBackgroundFocus({ id: "proc-a", toolCallId: "call-a" }, { toolCallId: "call-z" })).toBe(false);
  });

  test("clicking a background command in the Composer Hat opens the deduped Background tasks view and renders live line-numbered output", async () => {
    resetTrayOpenMemory();
    const host = dom.window.document.getElementById("root")!;
    const root = createRoot(host);
    const nativeCalls: { method: string; params: Record<string, unknown> }[] = [];
    const terminalOpens: string[] = [];

    const openBackgroundTask = (command: BackgroundCommand) => {
      requestBackgroundFocus(SESSION, {
        toolCallId: command.toolCallId,
        processId: command.processId,
        id: command.id,
      });
      void openBackgroundPane(async (method, params) => {
        nativeCalls.push({ method, params });
        return { opened: true };
      }, "Background tasks");
    };

    const groups = backgroundGroups({
      rows: [],
      commands: [CMD_A, CMD_B],
      sessions: [],
      chatName: "This chat",
      sessionId: SESSION,
    });
    const items = trayItems([], [CMD_A, CMD_B], [], true);

    function Harness() {
      const focus = useBackgroundFocus(SESSION);
      return createElement(
        BackgroundTaskOutputContext.Provider,
        { value: makeReader() },
        createElement(
          "div",
          null,
          createElement(SubagentTray, {
            items,
            working: true,
            waiting: new Set<string>(),
            onOpen: () => {},
            onOpenCommand: openBackgroundTask,
            canOpenTerminal: true,
            canReadTail: true,
            onOpenPanel: () => {},
          }),
          createElement(BackgroundTasksPanel, {
            groups,
            focus,
            onStop: async () => undefined,
            onClearFinished: () => undefined,
            onOpenCommand: (task) => terminalOpens.push(task.id),
          }),
        ),
      );
    }

    await act(async () => root.render(createElement(Harness)));

    // Expand the Composer Hat crown list and click the first background command twice.
    const head = host.querySelector<HTMLButtonElement>(".acpmux-running-tray__head")!;
    await act(async () => head.click());
    const cmdButtons = [
      ...host.querySelectorAll<HTMLButtonElement>(".acpmux-crown__row-btn, .acpmux-agent-line__open"),
    ];
    const firstCmdBtn = cmdButtons.find((btn) => btn.textContent?.includes("Wait for release workflow"));
    expect(firstCmdBtn).toBeTruthy();

    await act(async () => firstCmdBtn!.click());
    await act(async () => firstCmdBtn!.click());
    await waitForCondition(
      () => host.querySelectorAll(".acpmux-bg-output__ln").length === 3,
      "first command live output lines",
    );

    // Zero blank terminal tabs were spawned; every click targeted the single deduped Background tasks pane.
    expect(nativeCalls.filter((call) => call.method === "chat.processTerminal")).toEqual([]);
    expect(nativeCalls.length).toBeGreaterThanOrEqual(2);
    expect(
      nativeCalls.every((call) => call.method === "chat.subagentPane" && call.params.subagent === BACKGROUND_PANE),
    ).toBe(true);
    expect(terminalOpens).toEqual([]);

    // The panel renders the clean Background Task Output view with header, command bar + copy, and line-numbered output.
    expect(host.querySelector(".acpmux-bg__title")?.textContent).toBe("Background Task Output");
    expect(host.querySelector(".acpmux-bg__facts")?.textContent).toContain("Running");
    expect(host.querySelector(".acpmux-bg-output__cmd-text")?.textContent).toContain("cmux-gh wait run");
    expect(host.querySelector(".acpmux-bg-output__copy")).toBeTruthy();

    const lineNumbers = [...host.querySelectorAll(".acpmux-bg-output__ln")].map((el) => el.textContent);
    const lineTexts = [...host.querySelectorAll(".acpmux-bg-output__text")].map((el) => el.textContent);
    expect(lineNumbers).toEqual(["1", "2", "3"]);
    expect(lineTexts[0]).toContain("cmux-gh: ran as");
    expect(lineTexts[2]).toContain("in_progress attempt 1");

    // Clicking a second command (even one without a toolCallId!) switches the same output view in place.
    const secondCmdBtn = cmdButtons.find((btn) => btn.textContent?.includes("Run daemon unit tests"));
    expect(secondCmdBtn).toBeTruthy();
    await act(async () => secondCmdBtn!.click());
    await waitForCondition(
      () =>
        Boolean(
          host.querySelector(".acpmux-bg-output__cmd-text")?.textContent?.includes("cargo test -p acpmux --lib"),
        ) && host.querySelectorAll(".acpmux-bg-output__ln").length === 2,
      "second command output view switch",
    );
    expect(host.querySelector(".acpmux-bg-output__cmd-text")?.textContent).toContain("cargo test -p acpmux --lib");
    expect([...host.querySelectorAll(".acpmux-bg-output__ln")].map((el) => el.textContent)).toEqual(["1", "2"]);
    expect(nativeCalls.filter((call) => call.method === "chat.processTerminal")).toEqual([]);

    // Clicking the list icon returns to the Background tasks list.
    const listButton = host.querySelector<HTMLButtonElement>('.acpmux-bg__head button[aria-label="Background tasks"]')!;
    expect(listButton).toBeTruthy();
    await act(async () => listButton.click());
    expect(host.querySelector(".acpmux-bg-output")).toBeNull();
    expect(host.querySelector(".acpmux-bg__list")?.hasAttribute("hidden")).toBe(false);

    await act(async () => root.unmount());
  });

  test("prewarmed spare and re-reveal sync background command focus from localStorage without storage events", async () => {
    const { syncBackgroundFocus } = await import("../src/agent-session/acpmux/backgroundTasks/openBackgroundTasks");

    const sessionId = "session-spare-bg";
    const groups = backgroundGroups({
      rows: [],
      commands: [CMD_A, CMD_B],
      sessions: [],
      chatName: "This chat",
      sessionId,
    });

    let setSession!: (next: string | undefined) => void;
    function SparePane() {
      const [session, setSessionState] = useState<string | undefined>(undefined);
      setSession = setSessionState;
      const focus = useBackgroundFocus(session);
      if (!session) return createElement("div", { className: "spare-new-tab" }, "New Tab");
      return createElement(
        BackgroundTaskOutputContext.Provider,
        { value: makeReader() },
        createElement(BackgroundTasksPanel, {
          groups,
          focus,
          onStop: async () => undefined,
          onClearFinished: () => undefined,
        }),
      );
    }

    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    // Mount as a prewarmed spare while sessionId is still undefined.
    await act(async () => root.render(createElement(SparePane)));
    expect(host.querySelector(".spare-new-tab")).toBeTruthy();

    // Another webview writes a focus request to localStorage without dispatching a storage event (WebKit).
    const firstAt = Date.now() + 10_000;
    localStorage.setItem(
      "cmux.acpmux.backgroundFocus",
      JSON.stringify({
        sessionId,
        toolCallId: CMD_A.toolCallId,
        processId: CMD_A.processId,
        taskId: CMD_A.id,
        at: firstAt,
      }),
    );

    // Adopting the session binds the panel; BackgroundTaskOutputView opens immediately on CMD_A.
    await act(async () => setSession(sessionId));
    await waitForCondition(
      () => Boolean(host.querySelector(".acpmux-bg-output__cmd-text")?.textContent?.includes("cmux-gh wait run")),
      "spare adopted background task output view",
    );
    expect(host.querySelector(".acpmux-bg__title")?.textContent).toBe("Background Task Output");

    // Clicking a second command in the parent writes localStorage without a storage event; re-reveal syncs it.
    localStorage.setItem(
      "cmux.acpmux.backgroundFocus",
      JSON.stringify({ sessionId, processId: CMD_B.processId, taskId: CMD_B.id, at: firstAt + 10 }),
    );
    await act(async () => {
      syncBackgroundFocus();
    });
    await waitForCondition(
      () =>
        Boolean(host.querySelector(".acpmux-bg-output__cmd-text")?.textContent?.includes("cargo test -p acpmux --lib")),
      "re-reveal switched background task output view",
    );

    await act(async () => root.unmount());
    host.remove();
  });
});
