// Regression proof for flat column model picker stability:
// Clicking an older model in the flat 3-column menu must never promote/reorder rows across an
// invisible shown/more cut, must never trigger FLIP transforms, must keep the highlight on the
// clicked model, and must keep the Reasoning column bound to the clicked model's effort state.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { teardownDom, trackReactScheduler } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";

trackReactScheduler();
const { act, useState } = await import("react");
const { createRoot } = await import("react-dom/client");
type Root = import("react-dom/client").Root;
const { ModelPicker } = await importWithDom(() => import("../src/agent-session/acpmux/ModelPicker"));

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
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(() => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  dom.window.localStorage.clear();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu, .acpmux-cols")) popup.remove();
});

afterAll(async () => {
  await settle();
  await teardownDom(saved, { window: dom.window, scope });
});

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));

const ALL_EFFORTS = ["low", "medium", "high", "xhigh", "max"];
const NO_MAX_EFFORTS = ["low", "medium", "high", "xhigh"];

const codexCatalog: ModelPickerProps["catalog"] = [
  {
    id: "codex",
    name: "Codex",
    pickable: true,
    top: [
      "gpt-6.2-sol",
      "gpt-6.2-astra",
      "gpt-6.1-terra",
      "gpt-6-luna",
      "gpt-6.1-sol",
      "gpt-6-sol",
      "gpt-6-astra",
      "gpt-5.6-luna",
    ],
    models: [
      { id: "gpt-6.2-sol", name: "GPT-6.2 Sol", family: "Sol", efforts: ALL_EFFORTS },
      { id: "gpt-6.2-astra", name: "GPT-6.2 Astra", family: "Astra", efforts: ALL_EFFORTS },
      { id: "gpt-6.1-terra", name: "GPT-6.1 Terra", family: "Terra", efforts: ALL_EFFORTS },
      { id: "gpt-6-luna", name: "GPT-6 Luna", family: "Luna", efforts: NO_MAX_EFFORTS },
      { id: "gpt-6.1-sol", name: "GPT-6.1 Sol", family: "Sol", efforts: ALL_EFFORTS },
      { id: "gpt-6-sol", name: "GPT-6 Sol", family: "Sol", efforts: ALL_EFFORTS },
      { id: "gpt-6-astra", name: "GPT-6 Astra", family: "Astra", efforts: ALL_EFFORTS },
      { id: "gpt-5.6-luna", name: "GPT-5.6 Luna", family: "Luna", efforts: ALL_EFFORTS },
    ],
  },
];

function LivePickerHarness() {
  const [model, setModel] = useState("gpt-6.2-sol");
  const [effort, setEffort] = useState("high");
  const active = codexCatalog[0]!.models.find((m) => m.id === model)!;
  const effortChoices = [
    { id: "low", name: "Low" },
    { id: "medium", name: "Medium" },
    { id: "high", name: "High" },
    { id: "xhigh", name: "Extra High" },
    { id: "max", name: "Max" },
  ];
  return (
    <ModelPicker
      catalog={codexCatalog}
      harness="codex"
      model={model}
      label={active.name ?? active.id}
      efforts={effortChoices}
      effort={effort}
      recents={[]}
      onLand={(nextModel, nextEffort) => {
        setModel(nextModel);
        if (nextEffort) setEffort(nextEffort);
      }}
      onCombo={({ model: nextModel, effort: nextEffort }) => {
        setModel(nextModel);
        if (nextEffort) setEffort(nextEffort);
      }}
      onHarness={() => {}}
      onEffort={(nextEffort) => setEffort(nextEffort)}
      quick={{
        effort: {
          levels: effortChoices,
          current: effort,
          onPick: setEffort,
        },
      }}
    />
  );
}

test("clicking older models in the column picker keeps row order, highlight, and Reasoning checkmark intact", async () => {
  root = createRoot(host);
  await act(async () => root!.render(<LivePickerHarness />));
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();

  const popup = () => dom.window.document.querySelector<HTMLElement>(".acpmux-cols")!;
  const modelRows = () => [...popup().querySelectorAll<HTMLElement>('[role="listbox"] [role="option"]')];
  const rowNames = () => modelRows().map((row) => row.querySelector(".acpmux-cols-name")?.textContent);
  const tuneRows = () => [...popup().querySelectorAll<HTMLElement>('.acpmux-cols-tune [role="radio"]')];

  const initialOrder = rowNames();
  expect(initialOrder).toEqual([
    "GPT-6.2 Sol",
    "GPT-6.2 Astra",
    "GPT-6.1 Terra",
    "GPT-6 Luna",
    "GPT-6.1 Sol",
    "GPT-6 Sol",
    "GPT-6 Astra",
    "GPT-5.6 Luna",
  ]);

  // Rapidly click older and newer models in sequence (reproducing the bug recording).
  for (const targetName of ["GPT-6 Sol", "GPT-5.6 Luna", "GPT-6.1 Sol", "GPT-6 Astra", "GPT-6.1 Terra", "GPT-6 Sol"]) {
    const targetRow = modelRows().find((row) => row.querySelector(".acpmux-cols-name")?.textContent === targetName);
    expect(targetRow).toBeDefined();
    await act(async () => targetRow!.click());
    await settle();

    // 1. Order never shifts when selecting an older model.
    expect(rowNames()).toEqual(initialOrder);
    // 2. Zero FLIP / enter animations run on selection.
    expect(popup().querySelector("[data-flipping], [data-entering]")).toBeNull();
    // 3. Highlight AND selected checkmark stay on the clicked model (never drifting to a neighbor).
    const highlighted = modelRows().filter((row) => row.hasAttribute("data-hl"));
    expect(highlighted.map((row) => row.querySelector(".acpmux-cols-name")?.textContent)).toEqual([targetName]);
    const selected = modelRows().filter((row) => row.getAttribute("aria-selected") === "true");
    expect(selected.map((row) => row.querySelector(".acpmux-cols-name")?.textContent)).toEqual([targetName]);
    // 4. Reasoning column stays bound to the clicked running model with High checked and Max present.
    const checkedLevels = tuneRows()
      .filter((row) => row.getAttribute("aria-checked") === "true")
      .map((row) => row.querySelector(".acpmux-cols-name")?.textContent);
    expect(checkedLevels).toEqual(["High"]);
    expect(tuneRows().map((row) => row.querySelector(".acpmux-cols-name")?.textContent)).toContain("Max");
  }
});
