// CMUX-2092 (Lawrence 2026-12-04): "i type stuff in input and it's not laggy, but then i open the model
// picker, and type stuff in model picker ... and then i focus back to the main typing text area content,
// and typing becomes very laggy". The composer's chips (ComposerPickers) build the picker's `catalog`,
// `signedOut` and handlers again on every render, with the same content. Once the picker had opened, each
// of those renders rebuilt every harness's sections and the search index (DevTools: about 45 ms a key,
// INP 7.9 s). The real ModelPicker in JSDOM, handed fresh but equal props the way ComposerPickers hands
// them: after the picker opened, searched and closed, parent renders rebuild nothing, and the search
// typed while it is open reuses the index it built at open.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import type { ModelPickerProps } from "../src/agent-session/acpmux/modelPickerLayout";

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
  // A checkbox indicator's last update lands a task after the final test: let it run on this window.
  await settle();
  await teardownDom(saved, { window: dom.window, scope });
});

const settle = () => act(async () => await new Promise((resolve) => setTimeout(resolve, 0)));

const MODELS = 400;
/// The catalog as ComposerPickers hands it each render: new entry objects and arrays, same content.
type Catalog = ModelPickerProps["catalog"];
function catalog(): Catalog {
  const claude = {
    id: "claude",
    name: "Claude Code",
    pickable: true,
    top: ["claude-opus-5-5"],
    models: [
      { id: "claude-opus-5-5", name: "Opus 5.5", family: "Opus" },
      { id: "claude-sonnet-5-5", name: "Sonnet 5.5", family: "Sonnet" },
      { id: "claude-opus-4-8", name: "Opus 4.8", family: "Opus" },
    ],
  };
  const router = {
    id: "opencode",
    name: "OpenCode",
    pickable: true,
    models: Array.from({ length: MODELS }, (_, index) => ({
      id: `router/vendor-${index % 9}/model-${index}`,
      name: `Vendor ${index % 9} Model ${index}`,
    })),
  };
  return [claude, router];
}
// One model list, as ComposerPickers passes the catalog's own `models` arrays through: only the
// entries around them are new each render.
const shared = catalog();
const fresh = (): Catalog => shared.map((entry) => ({ ...entry, ...(entry.top ? { top: [...entry.top] } : {}) }));

const doc = () => dom.window.document;

async function render(props: { label?: string } = {}) {
  const { ModelPicker } = await import("../src/agent-session/acpmux/ModelPicker");
  await act(async () =>
    root!.render(
      <ModelPicker
        catalog={fresh()}
        harness="claude"
        model="claude-opus-5-5"
        label={props.label ?? "Opus 5.5"}
        efforts={[]}
        recents={[]}
        signedOut={{}}
        onLand={() => {}}
        onCombo={() => {}}
        onHarness={() => {}}
        onEffort={() => {}}
        onSetUpPick={() => {}}
        quick={{}}
      />,
    ),
  );
}

async function search(text: string) {
  const input = doc().querySelector<HTMLInputElement>(".acpmux-cols input")!;
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(dom.window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, text);
    input.dispatchEvent(new dom.window.Event("input", { bubbles: true }));
  });
  await settle();
}

const toggle = async () => {
  await act(async () => host.querySelector<HTMLButtonElement>("button")!.click());
  await settle();
};

describe("model picker work on parent renders", () => {
  test("after open, search and close, a parent render with equal props rebuilds no index or sections", async () => {
    const { createRoot } = await import("react-dom/client");
    const { acpmuxPerf } = await import("../src/agent-session/acpmux/perf");
    root = createRoot(host);
    acpmuxPerf.enabled = true;
    try {
      await render();
      await toggle();
      expect(doc().querySelector(".acpmux-cols")).not.toBeNull();
      // Typing in the open picker filters with the index it built at open.
      acpmuxPerf.resetRenders();
      for (const text of ["o", "op", "opu", "opus"]) await search(text);
      expect(doc().querySelector(".acpmux-cols")?.textContent).toContain("Opus 5.5");
      expect(acpmuxPerf.renders.get("modelPicker:index") ?? 0, "index builds while typing in the picker").toBe(0);
      expect(acpmuxPerf.renders.get("modelPicker:quickIndex") ?? 0, "menu index builds while typing").toBe(0);
      // One search per typed text ("o", "op", "opu", "opus"), however often the menu renders.
      expect(acpmuxPerf.renders.get("modelPicker:quickSearch") ?? 0, "menu searches while typing").toBeLessThanOrEqual(
        4,
      );
      expect(acpmuxPerf.renders.get("modelPicker:sections") ?? 0, "section builds while typing in the picker").toBe(0);
      // The parent renders on while the picker is open (a streamed update), then after it closes (a
      // typed key in the prompt): each hands new but equal props.
      for (let index = 0; index < 5; index += 1) await render();
      await search("");
      await toggle();
      expect(doc().querySelector(".acpmux-cols")).toBeNull();
      acpmuxPerf.resetRenders();
      for (let index = 0; index < 20; index += 1) await render({ label: index % 2 ? "Opus 5.5" : "Claude Opus 5.5" });
      expect(
        acpmuxPerf.renders.get("composer:model") ?? 0,
        "the picker rendered for each parent render",
      ).toBeGreaterThanOrEqual(20);
      expect(acpmuxPerf.renders.get("modelPicker:index") ?? 0, "index builds on parent renders").toBe(0);
      expect(acpmuxPerf.renders.get("modelPicker:quickIndex") ?? 0, "menu index builds on parent renders").toBe(0);
      expect(acpmuxPerf.renders.get("modelPicker:quickSearch") ?? 0, "menu searches on parent renders").toBe(0);
      expect(acpmuxPerf.renders.get("modelPicker:sections") ?? 0, "section builds on parent renders").toBe(0);
      // A real catalog change still reaches the picker: one model more is a new index at the next open.
      shared[0]!.models = [...shared[0]!.models, { id: "claude-fable-5-2", name: "Fable 5.2", family: "Fable" }];
      await render();
      await toggle();
      await search("fable");
      expect(doc().querySelector(".acpmux-cols")?.textContent).toContain("Fable 5.2");
      expect(
        acpmuxPerf.renders.get("modelPicker:quickIndex") ?? 0,
        "menu index builds after a catalog change",
      ).toBeGreaterThan(0);
    } finally {
      acpmuxPerf.enabled = false;
      acpmuxPerf.resetRenders();
    }
  });
});
