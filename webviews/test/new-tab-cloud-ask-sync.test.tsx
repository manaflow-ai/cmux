// l10n-allow-file: test fixtures.
// Switching the Runs On picker to Cloud or Auto shows Cloud's own agent and model on the composer chip
// (cloudAgentPick.ts). The New Tab composer menu's "Ask <agent>" row must stay in sync with that active
// Cloud pick rather than showing This Mac's local model picker selection.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import type { MarkdownFieldElement } from "../src/agent-session/acpmux/MarkdownField";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "HTMLElement",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "localStorage",
  "customElements",
  "MutationObserver",
  "ResizeObserver",
  "getSelection",
  "KeyboardEvent",
  "MouseEvent",
  "InputEvent",
  "FocusEvent",
] as const;
const added: string[] = [];
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let window: JSDOM["window"];
let host: HTMLElement;

beforeAll(() => {
  window = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "http://localhost/" })
    .window;
  Object.assign(window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window,
    document: window.document,
    navigator: window.navigator,
    HTMLElement: window.HTMLElement,
    IS_REACT_ACT_ENVIRONMENT: true,
    Element: window.Element,
    getComputedStyle: window.getComputedStyle.bind(window),
    requestAnimationFrame: (run: (time: number) => void) => setTimeout(() => run(0), 0),
    cancelAnimationFrame: (id: number) => clearTimeout(id),
    localStorage: window.localStorage,
    customElements: window.customElements,
    ResizeObserver: (window as unknown as { ResizeObserver: unknown }).ResizeObserver,
    KeyboardEvent: window.KeyboardEvent,
    MouseEvent: window.MouseEvent,
    InputEvent: window.InputEvent,
    FocusEvent: window.FocusEvent,
    ...proseMirrorGlobals(window as unknown as Window & typeof globalThis),
  });
  for (const key of Object.getOwnPropertyNames(window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (window as unknown as Record<string, unknown>)[key];
    }
  host = window.document.getElementById("root")!;
});

afterEach(async () => {
  const { forgetCloudAgentPicksForTests } = await import("../src/agent-session/acpmux/cloudAgentPick");
  forgetCloudAgentPicksForTests();
  window.localStorage.clear();
  window.document.body.querySelectorAll(".ui-popup").forEach((node) => node.remove());
  host.replaceChildren();
  delete (window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
});

afterAll(async () => {
  for (const key of added) delete scope[key];
  await teardownDom(saved, { scope });
});

const noop = () => {};

function askRow() {
  const row = window.document.querySelector<HTMLElement>('.nt-popover .nt-row[data-type="ask"]');
  return {
    row,
    title: row?.querySelector(".nt-row-title")?.textContent?.trim(),
    detail: row?.querySelector(".nt-row-detail")?.textContent?.trim(),
  };
}

test("New Tab Ask row syncs with Cloud and Auto picks and switches back cleanly to This Mac", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const { NewTabComposerChips } = await import("../src/agent-session/acpmux/App");
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");

  const claudeCatalog = BUNDLED_MODEL_CATALOG.harnesses.find((entry) => entry.id === "claude")!;
  const claudeOpus = claudeCatalog.models.find((model) => /opus/i.test(model.name))!;
  const codexCatalog = BUNDLED_MODEL_CATALOG.harnesses.find((entry) => entry.id === "codex")!;
  const codexModel = codexCatalog.models[0]!;

  // Cloud picker remembers Claude Opus; This Mac's local picker has Antigravity (Gemini 4 Neon).
  holdCloudAgentPick({ harness: "claude", model: claudeOpus.id });

  const baseSnapshot = {
    ...noChat(),
    catalog: [
      {
        id: "antigravity",
        name: "Antigravity",
        family: "antigravity",
        models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
      },
      {
        id: "claude",
        name: "Claude Code",
        family: "claude",
        models: claudeCatalog.models.map((model) => ({ id: model.id, name: model.name })),
      },
      {
        id: "codex",
        name: "Codex",
        family: "codex",
        models: codexCatalog.models.map((model) => ({ id: model.id, name: model.name })),
      },
    ],
    summary: {
      sessionId: "",
      harness: "antigravity",
      model: "gemini-4-neon",
      turnCount: 0,
      cwd: "/Users/you/src/cmuxterm-hq",
    },
  };

  const cloudCalls: unknown[][] = [];
  const queryClient = new QueryClient();
  const root: Root = createRoot(host);

  const renderWith = async (mode: "persistent" | "cloud" | "auto") => {
    const snapshot = {
      ...baseSnapshot,
      ...(mode === "cloud" ? { startsOnCloud: true as const } : {}),
      ...(mode === "auto" ? { cloudPicker: true as const } : {}),
    };
    await act(async () =>
      root.render(
        <QueryClientProvider client={queryClient}>
          <NewTabScreen
            snapshot={snapshot}
            lastAgent="antigravity"
            cwd="/Users/you/src/cmuxterm-hq"
            chips={NewTabComposerChips}
            runMode={{ mode: mode === "cloud" ? "cloud" : "persistent", onMode: noop }}
            onCloud={(...args) => {
              cloudCalls.push(args);
              return true;
            }}
            onAsk={noop}
            onOpen={noop}
            onSearch={noop}
            onShell={noop}
            onJump={noop}
            onOpenSession={noop}
            onShowAll={noop}
          />
        </QueryClientProvider>,
      ),
    );
  };

  try {
    // 1. On This Mac: Ask row shows local Antigravity / Gemini 4 Neon.
    await renderWith("persistent");
    const field = host.querySelector<MarkdownFieldElement>(".nt-field")!;
    for (let turn = 0; turn < 200 && !(field.acpmuxMarkdownField && field.querySelector("[contenteditable]")); turn++)
      await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    const handle = field.acpmuxMarkdownField!;
    await act(async () => {
      handle.focus();
      handle.type("1+1");
    });

    expect(askRow().title).toBe("Ask Antigravity");
    expect(askRow().detail).toBe("Gemini 4 Neon");

    // 2. Switch Runs On to Cloud: Ask row immediately syncs to Claude from the Cloud picker.
    await renderWith("cloud");
    expect(askRow().title).toBe("Ask Claude Code");
    expect(askRow().detail).toBe(claudeOpus.name);

    // 3. Pick another agent/model in the Cloud picker: Ask row updates live.
    await act(async () => {
      holdCloudAgentPick({ harness: "codex", model: codexModel.id });
    });
    expect(askRow().title).toBe("Ask Codex");
    expect(askRow().detail).toBe(codexModel.name);

    // 4. Switch Runs On to Auto (shares Cloud picker): Ask row stays synced with Cloud's pick.
    await renderWith("auto");
    expect(askRow().title).toBe("Ask Codex");
    expect(askRow().detail).toBe(codexModel.name);

    // 5. Switch back to This Mac: Ask row returns to local Antigravity / Gemini 4 Neon.
    await renderWith("persistent");
    expect(askRow().title).toBe("Ask Antigravity");
    expect(askRow().detail).toBe("Gemini 4 Neon");

    // 6. Switch back to Cloud and click the Ask row: sends with Cloud's Codex harness and model.
    await renderWith("cloud");
    expect(askRow().title).toBe("Ask Codex");
    await act(async () => {
      askRow().row!.dispatchEvent(new window.MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0 }));
    });
    expect(cloudCalls).toHaveLength(1);
    expect(cloudCalls[0]!.slice(0, 2)).toEqual(["codex", "1+1"]);
    expect(cloudCalls[0]![3]).toBe(codexModel.id);
  } finally {
    await act(async () => root.unmount());
  }
});

test("New Tab Ask row resolves Cloud agent and model names even when that agent is not installed locally", async () => {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { NewTabScreen } = await import("../src/agent-session/acpmux/newtab/NewTabScreen");
  const { NewTabComposerChips } = await import("../src/agent-session/acpmux/App");
  const { holdCloudAgentPick } = await import("../src/agent-session/acpmux/cloudAgentPick");
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");

  const claudeCatalog = BUNDLED_MODEL_CATALOG.harnesses.find((entry) => entry.id === "claude")!;
  const claudeOpus = claudeCatalog.models.find((model) => /opus/i.test(model.name))!;
  holdCloudAgentPick({ harness: "claude", model: claudeOpus.id });

  // Local catalog only lists Antigravity; Claude is not installed on This Mac.
  const snapshot = {
    ...noChat(),
    startsOnCloud: true as const,
    catalog: [
      {
        id: "antigravity",
        name: "Antigravity",
        family: "antigravity",
        models: [{ id: "gemini-4-neon", name: "Gemini 4 Neon" }],
      },
    ],
    summary: {
      sessionId: "",
      harness: "antigravity",
      model: "gemini-4-neon",
      turnCount: 0,
      cwd: "/Users/you/src/cmuxterm-hq",
    },
  };

  const root: Root = createRoot(host);
  try {
    await act(async () =>
      root.render(
        <QueryClientProvider client={new QueryClient()}>
          <NewTabScreen
            snapshot={snapshot}
            lastAgent="antigravity"
            cwd="/Users/you/src/cmuxterm-hq"
            chips={NewTabComposerChips}
            runMode={{ mode: "cloud", onMode: noop }}
            onCloud={() => true}
            onAsk={noop}
            onOpen={noop}
            onSearch={noop}
            onShell={noop}
            onJump={noop}
            onOpenSession={noop}
            onShowAll={noop}
          />
        </QueryClientProvider>,
      ),
    );
    const field = host.querySelector<MarkdownFieldElement>(".nt-field")!;
    for (let turn = 0; turn < 200 && !(field.acpmuxMarkdownField && field.querySelector("[contenteditable]")); turn++)
      await act(async () => new Promise((resolve) => setTimeout(resolve, 0)));
    await act(async () => {
      field.acpmuxMarkdownField!.focus();
      field.acpmuxMarkdownField!.type("1+1");
    });

    expect(askRow().title).toBe("Ask Claude Code");
    expect(askRow().detail).toBe(claudeOpus.name);
  } finally {
    await act(async () => root.unmount());
  }
});
