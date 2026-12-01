// l10n-allow-file: test fixtures.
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
  // A hold made outside a composer (the send's own tests) goes with the test.
  (await import("../src/agent-session/acpmux/forkHold")).clearHeldFork("s1");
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
const doc = () => dom.window.document;
const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
const menu = () => doc().querySelector<HTMLElement>(".acpmux-cols");
const railTabs = () => [...(menu()?.querySelectorAll<HTMLElement>('.acpmux-cols-rail [role="tab"]') ?? [])];
const selectedTab = () =>
  railTabs()
    .find((tab) => tab.getAttribute("aria-selected") === "true")
    ?.getAttribute("aria-label");
const nameOf = (row: Element) => row.querySelector(".acpmux-cols-name")?.textContent ?? "";
const rows = () => [...(menu()?.querySelectorAll<HTMLElement>('[role="listbox"] [role="option"]') ?? [])];
const rowNames = () => rows().map(nameOf);
const checked = () =>
  rows()
    .filter((row) => row.getAttribute("aria-selected") === "true")
    .map(nameOf);
const chip = () => host.querySelector<HTMLElement>('[data-menu="Model"]');

const catalog = [
  {
    id: "claude",
    name: "Claude Code",
    family: "claude",
    models: [
      { id: "claude-opus-5-5", name: "Claude Opus 5.5" },
      { id: "claude-sonnet-5-5", name: "Claude Sonnet 5.5" },
    ],
  },
  { id: "codex", name: "Codex", family: "codex", models: [{ id: "gpt-6", name: "GPT-6" }] },
  {
    id: "opencode",
    name: "OpenCode",
    family: "opencode",
    models: [
      { id: "opencode/beam-free", name: "Beam Free" },
      { id: "opencode/big-pickle", name: "Big Pickle" },
    ],
  },
] as unknown as Snapshot["catalog"];

/// A started chat on `harness` running `model`, with a switch to another harness under way when
/// `switching` names one (a pick of another harness the chat starts now, or holds for its next prompt).
async function mount(harness: string, model: string, switching?: { harness: string; name: string; phase: string }) {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  const snapshot = {
    type: "snapshot",
    protocolVersion: 1,
    rows: [],
    sessions: [],
    connection: "test",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    catalog,
    summary: {
      sessionId: "s1",
      harness,
      model,
      turnCount: 2,
      configOptions: [
        {
          id: "effort",
          name: "Effort",
          category: "thought_level",
          currentValue: "medium",
          options: ["low", "medium", "high"].map((value) => ({ value, name: value })),
        },
      ],
    },
    ...(switching ? { switching } : {}),
  } as unknown as Snapshot;
  function Host() {
    const picker = usePickerCatalog(snapshot.catalog, { harness }, snapshot.sessions);
    return (
      <ComposerPickers
        snapshot={snapshot}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        onHarness={() => undefined}
        fork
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
  await settle();
  await act(async () => chip()!.click());
  await settle();
}

// The chat runs OpenCode; the chip, the rail's tab and the checked row all say so.
test("a chat's menu opens on the harness and model its chip names", async () => {
  await mount("opencode", "opencode/beam-free");
  expect(chip()!.getAttribute("title")).toBe("Beam Free");
  expect(selectedTab()).toBe("OpenCode");
  expect(checked()).toEqual(["Beam Free"]);
});

// cmux#66540: a switch from OpenCode to Claude Code drew "Claude Code" on the chip while the menu
// opened on OpenCode's tab with Beam Free checked. The menu now opens on the harness the chip
// names, lists its models, and checks none of the harness being left.
for (const phase of ["starting", "deferred"])
  test(`a ${phase} switch to another harness opens the menu on the harness the chip names`, async () => {
    await mount("opencode", "opencode/beam-free", { harness: "claude", name: "Claude Code", phase });
    expect(chip()!.getAttribute("title")).toBe("Claude Code");
    expect(selectedTab()).toBe("Claude Code");
    expect(rowNames()).toContain("Opus 5.5");
    expect(rowNames()).not.toContain("Beam Free");
    expect(checked()).toEqual([]);
    expect(menu()!.textContent).not.toContain("Beam Free");
  });

// A failed switch leaves the chat on the harness it runs: chip and menu stay on it.
test("a failed switch keeps chip and menu on the running harness", async () => {
  await mount("opencode", "opencode/beam-free", { harness: "claude", name: "Claude Code", phase: "failed" });
  expect(chip()!.getAttribute("title")).toBe("Beam Free");
  expect(selectedTab()).toBe("OpenCode");
  expect(checked()).toEqual(["Beam Free"]);
});
