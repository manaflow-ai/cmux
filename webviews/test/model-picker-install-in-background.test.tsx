import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "Node",
  "Element",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
const added: string[] = [];
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  Object.assign(dom.window, {
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    Node: dom.window.Node,
    Element: dom.window.Element,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  // The DOM constructors the menus and App's registered elements read at import time.
  for (const key of Object.getOwnPropertyNames(dom.window))
    if (/^(HTML|SVG|CSS|Shadow|Document)/.test(key) && !(key in scope)) {
      added.push(key);
      scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  shellCalls = [];
  (await import("../src/agent-session/acpmux/native")).setNativeHost(undefined);
  // The page-wide setup a pick started goes with the test.
  (await import("../src/agent-session/acpmux/harnessSetup").catch(() => undefined))?.resetHarnessSetupForTests();
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-cols, .acpmux-quick-menu")) popup.remove();
  delete (dom.window as unknown as { cmuxAcpmuxActions?: unknown }).cmuxAcpmuxActions;
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const key of added) delete scope[key];
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
type Call = { method: string; params: Record<string, unknown> };

/// This Mac's acpmux: Claude Code and Codex only. DeepSeek and OpenCode are not installed.
async function installedCatalog(extra: Snapshot["catalog"] = []): Promise<Snapshot["catalog"]> {
  const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
  return [
    ...BUNDLED_MODEL_CATALOG.harnesses
      .filter((harness) => harness.id === "claude" || harness.id === "codex")
      .map((harness) => ({
        id: harness.id,
        name: harness.name,
        family: harness.families[0],
        models: harness.models.map((model) => ({ id: model.id, name: model.name })),
      })),
    ...extra,
  ] as Snapshot["catalog"];
}

function newChat(catalog: Snapshot["catalog"]): Snapshot {
  return {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    summary: { sessionId: "s1", harness: "claude", model: "claude-opus-5-5", turnCount: 0 },
  } as Snapshot;
}

/// A New Tab's composer on the fake host `answer`. `relist` swaps acpmux's harness list (its
/// rescan after an install).
async function mount(answer: (call: Call, relist: (next: Snapshot["catalog"]) => void) => unknown) {
  // The page loads the bundled catalog lazily (#82895); the rail's not-installed harnesses come from it.
  const { loadBundledModelCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  await loadBundledModelCatalog();
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const { setNativeHost } = await import("../src/agent-session/acpmux/native");
  const { useState } = await import("react");
  const calls: Call[] = [];
  const switched: { harness: string; model?: string }[] = [];
  let relist: (next: Snapshot["catalog"]) => void = () => undefined;
  setNativeHost(async (method, params) => {
    calls.push({ method, params });
    // The bundled catalog stands in for the host's (an app without `models.catalog`).
    if (method === "models.catalog") return {};
    return answer({ method, params }, (next) => act(() => relist(next)));
  });
  const first = await installedCatalog();
  function Host() {
    const [catalog, setCatalog] = useState(first);
    relist = setCatalog;
    const snapshot = newChat(catalog);
    const picker = usePickerCatalog(snapshot.catalog, { harness: "claude" }, snapshot.sessions);
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        catalogRefresh={{ refresh: picker.refresh }}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        onHarness={(harness, model) => switched.push({ harness, ...(model ? { model } : {}) })}
        harnessesListed
        startsChat
        setupPollMs={5}
        showPlan={false}
      />
    );
  }
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Host />
      </QueryClientProvider>,
    ),
  );
  return { calls, switched };
}

const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const menu = () => doc().querySelector<HTMLElement>(".acpmux-cols");
const nameOf = (row: Element) => row.querySelector(".acpmux-cols-name")?.textContent ?? "";
const rows = () => [...(menu()?.querySelectorAll<HTMLElement>('[role="listbox"] [role="option"]') ?? [])];
const rowNames = () => rows().map(nameOf);
/// The search's headings: one per harness family, in the order the menu lists them.
const groupNames = () =>
  [...(menu()?.querySelectorAll<HTMLElement>(".acpmux-cols-group") ?? [])].map((group) => group.textContent ?? "");
const chip = () => host.querySelector<HTMLElement>('[data-menu="Model"]')!;

async function click(element: HTMLElement) {
  await act(async () => element.click());
  await settle();
}
const open = () => click(chip());
const field = () => menu()!.querySelector<HTMLInputElement>(".acpmux-cols-search input[type=search]")!;
async function search(text: string) {
  await act(async () => {
    const input = field();
    Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!.call(input, text);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await settle();
}

// The person, 2026-12-13 (Nightly): pressing Install… on a harness this Mac lacks closed the model
// picker; while oh-my-pi installed, the Prime Intellect tab still showed "Installing oh-my-pi…" over its
// own "not installed / Install…"; and an install held the whole menu. Installs run in the background:
// the picker stays open, each harness's progress shows under its own tab only, two harnesses install
// at once, and a model of a third harness picks and starts normally meanwhile.

/// The host's shell: each install runs until the test ends it, keyed by its command.
function hostShell() {
  const runs: { id: string; command: string; exit?: number }[] = [];
  const answer = (call: Call) => {
    if (call.method === "shell.run") {
      const id = `run-${runs.length}`;
      runs.push({ id, command: String(call.params.command) });
      return { id };
    }
    if (call.method === "shell.read") {
      const run = runs.find((candidate) => candidate.id === call.params.id)!;
      return new Promise((resolve) => {
        const tick = () =>
          run.exit === undefined
            ? setTimeout(tick, 5)
            : resolve({ output: "done\n", next: 1, exit: { code: run.exit } });
        setTimeout(() => (run.exit === undefined ? tick() : resolve({ output: "Downloading\n", next: 1 })), 5);
      });
    }
    if (call.method === "shell.stop") return {};
    return {};
  };
  return { runs, answer };
}

const isOpen = () => !!menu() && !menu()!.hasAttribute("data-closed");
const railTab = (name: string) => menu()!.querySelector<HTMLElement>(`.acpmux-cols-tab[aria-label="${name}"]`);
const actionRow = (label: string) =>
  [...(menu()?.querySelectorAll<HTMLElement>(".acpmux-cols-row") ?? [])].find((row) => nameOf(row) === label);
const setupText = () => menu()?.querySelector(".acpmux-cols-setup-text > span")?.textContent ?? undefined;

async function showTab(name: string) {
  const tab = railTab(name);
  expect(tab).not.toBeNull();
  await click(tab!);
}

test("Install keeps the picker open and shows its progress under that harness only", async () => {
  const shell = hostShell();
  await mount((call) => (shellCalls.push(call.method), shell.answer(call)));
  await open();
  await showTab("DeepSeek");
  const install = actionRow("Install…");
  expect(install).toBeDefined();
  await click(install!);
  expect(isOpen()).toBe(true);
  expect(shell.runs.length).toBe(1);
  expect(setupText()).toBe("Installing DeepSeek…");
  // Another harness's tab shows its own state, not DeepSeek's install.
  await showTab("Prime Intellect");
  expect(setupText()).toBeUndefined();
  expect(actionRow("Install…")).toBeDefined();
  // The chip names the chat's model: an Install row picked none.
  expect(chip().textContent).not.toContain("Installing");
});

test("two harnesses install at once, each with its own progress", async () => {
  const shell = hostShell();
  await mount((call) => (shellCalls.push(call.method), shell.answer(call)));
  await open();
  await showTab("DeepSeek");
  await click(actionRow("Install…")!);
  await showTab("Prime Intellect");
  await click(actionRow("Install…")!);
  expect(isOpen()).toBe(true);
  expect(shell.runs.length).toBe(2);
  expect(setupText()).toBe("Installing Prime Intellect…");
  await showTab("DeepSeek");
  // Starting Prime Intellect's install neither stopped nor replaced DeepSeek's.
  expect(setupText()).toBe("Installing DeepSeek…");
  expect(shell.runs.every((run) => run.exit === undefined)).toBe(true);
  expect(calls(shell).filter((method) => method === "shell.stop")).toEqual([]);
});

test("a model of another harness picks and starts while an install runs", async () => {
  const shell = hostShell();
  const host = await mount((call) => (shellCalls.push(call.method), shell.answer(call)));
  await open();
  await showTab("DeepSeek");
  await click(actionRow("Install…")!);
  await showTab("Codex");
  const row = rows()[0];
  expect(row).toBeDefined();
  await click(row!);
  expect(host.switched.at(-1)?.harness).toBe("codex");
  // DeepSeek keeps installing in the background, and its setup holds neither the chip nor the chat.
  expect(shell.runs.length).toBe(1);
  expect(shellCalls).not.toContain("shell.stop");
  expect(chip().textContent).not.toContain("Installing");
});

let shellCalls: string[] = [];
const calls = (_: unknown) => shellCalls;

for (const [name, id] of [
  ["Kimi Code", "kimi-code"],
  ["Qwen Code", "qwen-code"],
  ["Factory Droid", "factory-droid"],
] as const) {
  test(`${name} offers Install in a new chat when missing`, async () => {
    const shell = hostShell();
    await mount((call) => shell.answer(call));
    await open();
    await showTab(name);
    expect(menu()!.textContent).toContain(`${name} not installed`);
    expect(shell.runs).toHaveLength(0);
    await click(actionRow("Install…")!);
    expect(shell.runs).toHaveLength(1);
    if (id === "factory-droid") expect(shell.runs[0]?.command).toContain("npm install -g --engine-strict droid");
    else expect(shell.runs[0]?.command).toBe(`cmux harness add ${id} --registry`);
    expect(isOpen()).toBe(true);
  });

  test(`${name} replaces the install tab when a registry profile is listed`, async () => {
    const { BUNDLED_MODEL_CATALOG } = await import("../src/agent-session/acpmux/bundledModelCatalog");
    const { buildPickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogData");
    for (const family of [id, id.split("-")[0]]) {
      const acpmux = await installedCatalog([{ id, name, family, models: [{ id: "live", name: "Live" }] }]);
      const { harnesses } = buildPickerCatalog({ catalog: BUNDLED_MODEL_CATALOG, acpmux });
      const matches = harnesses.filter((entry) => entry.id === id || entry.acpmuxHarness === id);
      expect(matches).toHaveLength(1);
      expect(matches[0]).toMatchObject({ installed: true, family: id, acpmuxHarness: id });
    }
  });
}

// The person's picker listed only "GitHub Copilot (OpenCode)". GitHub's own CLI (`copilot --acp`,
// npm @github/copilot) is its own tab: absent here, it offers Install in place.
test("GitHub's own Copilot CLI is offered with Install when this Mac lacks it", async () => {
  const shell = hostShell();
  await mount((call) => shell.answer(call));
  await open();
  await showTab("GitHub Copilot CLI");
  expect(menu()!.textContent).toContain("GitHub Copilot CLI not installed");
  await click(actionRow("Install…")!);
  expect(isOpen()).toBe(true);
  expect(shell.runs[0]?.command).toContain("@github/copilot");
});

// The person's DeepSeek tab, 2026-12-13: its footer read "Not signed in" for a harness this Mac does
// not have. Until it installs, it has no sign-in to speak of.
test("a harness this Mac lacks reads Not installed in the footer, never Not signed in", async () => {
  await mount(() => ({}));
  await open();
  await showTab("DeepSeek");
  const footer = menu()!.querySelector(".acpmux-cols-profile-name")?.textContent;
  expect(footer).toBe("Not installed");
});
