// l10n-allow-file: test fixtures.
// The person, 2026-12-14, on Claude Opus 5.5 under Grok: its Reasoning column showed Low, Medium and High,
// other models' levels dimmed and no Max, though Grok 2.0.15 offers Opus 5.5 Low to Max (live, 2026-12-14:
// its own `reasoning_effort` option after `session/set_model claude-opus-5-5` lists low, medium, high, xhigh,
// max). The column lists exactly those, whether Grok's list carries the row's levels or only the session's
// option does, and another harness's narrower Opus 5.5 row (Antigravity's Low to High) never narrows them.
import { afterAll, afterEach, beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";

setDefaultTimeout(900_000);

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  const w = dom.window;
  Object.assign(scope, {
    window: w,
    document: w.document,
    navigator: w.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: w.HTMLElement,
    Element: w.Element,
    Node: w.Node,
    ShadowRoot: w.ShadowRoot,
    MouseEvent: w.MouseEvent,
    KeyboardEvent: w.KeyboardEvent,
    Event: w.Event,
    CustomEvent: w.CustomEvent,
    customElements: w.customElements,
    MutationObserver: w.MutationObserver,
    CSSStyleSheet: w.CSSStyleSheet,
    DocumentFragment: w.DocumentFragment,
    SVGElement: w.SVGElement,
    HTMLTemplateElement: w.HTMLTemplateElement,
    localStorage: w.localStorage,
    getComputedStyle: w.getComputedStyle.bind(w),
    requestAnimationFrame: w.requestAnimationFrame.bind(w),
    cancelAnimationFrame: w.cancelAnimationFrame.bind(w),
  });
  host = w.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
});

afterAll(async () => {
  await settleReact();
  dom.window.close();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

type Snapshot = import("../src/agent-session/acpmux/model").AcpmuxSnapshot;
const GROK_OPUS = ["low", "medium", "high", "xhigh", "max"];

function snapshot(grokOpusEfforts: string[] | undefined, current: string): Snapshot {
  const opus = { id: "claude-opus-5-5", name: "Claude Opus 5.5" };
  return {
    type: "snapshot",
    protocolVersion: 1,
    rows: [{ id: "u1", kind: "user", text: "hi" }],
    sessions: [],
    sessionId: "s-1",
    connection: "connected",
    isWorking: false,
    queue: [],
    canLoadOlder: false,
    canHandoff: true,
    catalog: [
      { id: "antigravity", name: "Antigravity", models: [{ ...opus, efforts: ["low", "medium", "high"] }] },
      {
        id: "grok",
        name: "Grok Build",
        models: [
          { id: "grok-4.7", name: "Grok 4.7", efforts: ["low", "medium", "high", "xhigh"] },
          { ...opus, ...(grokOpusEfforts ? { efforts: grokOpusEfforts } : {}) },
        ],
      },
    ],
    summary: {
      sessionId: "s-1",
      harness: "grok",
      family: "grok",
      model: opus.id,
      turnCount: 1,
      configOptions: [
        {
          id: "model",
          name: "Model",
          category: "model",
          type: "select",
          currentValue: opus.id,
          options: [
            { value: "grok-4.7", name: "Grok 4.7" },
            { value: opus.id, name: opus.name },
          ],
        },
        {
          id: "reasoning_effort",
          name: "Reasoning effort",
          category: "thought_level",
          type: "select",
          currentValue: current,
          options: GROK_OPUS.map((value) => ({ value, name: value })),
        },
      ],
    },
  } as unknown as Snapshot;
}

async function levelsOffered(snap: Snapshot): Promise<string[]> {
  const { createRoot } = await import("react-dom/client");
  const { QueryClient, QueryClientProvider } = await import("@tanstack/react-query");
  const { ComposerPickers } = await import("../src/agent-session/acpmux/ComposerPickers");
  const { usePickerCatalog } = await import("../src/agent-session/acpmux/modelCatalogHost");
  function Host() {
    const picker = usePickerCatalog(snap.catalog, {});
    return (
      <ComposerPickers
        snapshot={snap}
        pickerCatalog={picker.catalog}
        onModel={() => undefined}
        onMode={() => undefined}
        onEffort={() => undefined}
        onHarness={() => undefined}
        showPlan={false}
      />
    );
  }
  if (!root) root = createRoot(host);
  await act(async () => {
    root!.render(
      <QueryClientProvider client={new QueryClient()}>
        <Host />
      </QueryClientProvider>,
    );
  });
  const chip = host.querySelector<HTMLElement>('[data-menu="Model"]');
  if (!chip) return [];
  await act(async () => chip.click());
  await act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));
  const tune = dom.window.document.querySelector(".acpmux-cols .acpmux-cols-tune");
  return [...(tune?.querySelectorAll<HTMLElement>("[role=radio]") ?? [])].map(
    (node) => node.querySelector(".acpmux-cols-name")?.textContent ?? "",
  );
}

test("Opus 5.5 under Grok offers every level Grok lists for it, Extra High and Max included", async () => {
  for (const efforts of [GROK_OPUS, undefined]) {
    const offered = await levelsOffered(snapshot(efforts, "max"));
    expect(offered, `Grok's Opus row: ${efforts?.join(",") ?? "no levels"}`).toEqual([
      "Low",
      "Medium",
      "High",
      "Extra High",
      "Max",
    ]);
    act(() => root?.unmount());
    root = undefined;
  }
});
