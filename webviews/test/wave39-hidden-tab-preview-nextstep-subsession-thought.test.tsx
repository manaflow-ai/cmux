import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { NextStepCard } from "../src/agent-session/acpmux/conversation/NextStepCard";
import { Cut } from "../src/agent-session/acpmux/conversation/SubsessionCallCard";
import { ThoughtRow } from "../src/agent-session/acpmux/conversation/ThoughtRow";
import { thoughtLayout } from "../src/agent-session/acpmux/conversation/thoughtRowModel";
import { PreviewCard } from "../src/agent-session/acpmux/threadMinimap/PreviewCard";

type ROEntry = { target: Element; borderBoxSize?: Array<{ blockSize: number }>; contentRect?: { width: number } };
type ROCallback = (entries: ROEntry[]) => void;

class ControlledResizeObserver {
  static instances: ControlledResizeObserver[] = [];
  cb: ROCallback;
  targets = new Set<Element>();
  constructor(cb: ROCallback) {
    this.cb = cb;
    ControlledResizeObserver.instances.push(this);
  }
  observe(target: Element) {
    this.targets.add(target);
  }
  unobserve(target: Element) {
    this.targets.delete(target);
  }
  disconnect() {
    this.targets.clear();
  }
  static trigger(target: Element, opts: { blockSize?: number; width?: number } = {}) {
    for (const inst of ControlledResizeObserver.instances) {
      if (!inst.targets.has(target)) continue;
      inst.cb([
        {
          target,
          borderBoxSize: opts.blockSize !== undefined ? [{ blockSize: opts.blockSize }] : undefined,
          contentRect: opts.width !== undefined ? { width: opts.width } : undefined,
        },
      ]);
    }
  }
}

function setDocHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

const scope = globalThis as Record<string, unknown>;
let activeDom: JSDOM | null = null;
let activeRoot: Root | null = null;
let saved: Array<[string, boolean, unknown]> = [];
const origThoughtCut = thoughtLayout.cut;

function installDom() {
  ControlledResizeObserver.instances = [];
  const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  activeDom = dom;
  const win = dom.window as unknown as Window & typeof globalThis;
  (win as unknown as { ResizeObserver: unknown }).ResizeObserver = ControlledResizeObserver;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    ResizeObserver: ControlledResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((k) => [k, k in scope, scope[k]]);
  Object.assign(scope, replacements);
  return { dom, win, doc: win.document, container: win.document.getElementById("root")! };
}

afterEach(async () => {
  thoughtLayout.cut = origThoughtCut;
  if (activeRoot) {
    await act(async () => {
      activeRoot?.unmount();
    });
    activeRoot = null;
  }
  await settleReact();
  for (const [k, had, v] of saved) {
    if (had) scope[k] = v;
    else delete scope[k];
  }
  saved = [];
  activeDom?.window.close();
  activeDom = null;
  ControlledResizeObserver.instances = [];
});

test("NextStepCard defers hidden-tab clip measurement and reconciles on show", async () => {
  const { doc, container } = installDom();
  setDocHidden(doc, true);
  activeRoot = createRoot(container);
  await act(async () => {
    activeRoot!.render(
      <NextStepCard
        ask={{
          tag: "outward",
          question: "Which path should we take?",
          detail: "Long detail text that overflows when clipped.",
          options: [{ label: "Proceed" }],
          rest: "",
        }}
      />,
    );
  });

  const body = doc.querySelector(".acpmux-next-step__text") as HTMLDivElement | null;
  expect(body).not.toBeNull();
  const child = body!.firstElementChild as HTMLElement | null;
  expect(child).not.toBeNull();

  let clientHeight = 60;
  let scrollHeight = 160;
  Object.defineProperty(body!, "clientHeight", { configurable: true, get: () => clientHeight });
  Object.defineProperty(child!, "clientHeight", { configurable: true, get: () => clientHeight });
  Object.defineProperty(child!, "scrollHeight", { configurable: true, get: () => scrollHeight });

  // While hidden, ResizeObserver callbacks must not reveal the Show more toggle.
  await act(async () => {
    ControlledResizeObserver.trigger(body!);
  });
  expect(doc.querySelector(".acpmux-next-step__more")).toBeNull();

  // Becoming visible reconciles the deferred clip measurement.
  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(doc.querySelector(".acpmux-next-step__more")).not.toBeNull();

  // Hiding again and resizing does not flip state until visible.
  clientHeight = 160;
  scrollHeight = 160;
  await act(async () => {
    setDocHidden(doc, true);
    ControlledResizeObserver.trigger(body!);
  });
  expect(doc.querySelector(".acpmux-next-step__more")).not.toBeNull();

  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(doc.querySelector(".acpmux-next-step__more")).toBeNull();
});

test("SubsessionCallCard Cut defers hidden-tab overflow checks and reconciles on show", async () => {
  const { doc, container } = installDom();
  setDocHidden(doc, true);
  activeRoot = createRoot(container);
  await act(async () => {
    activeRoot!.render(
      createElement(Cut, {
        text: "Line one\nLine two\nLine three\nLine four",
        disclosureKey: "wave39-cut-test",
      }),
    );
  });

  const md = doc.querySelector(".cv-subsession__markdown") as HTMLDivElement | null;
  expect(md).not.toBeNull();

  let clientHeight = 40;
  let scrollHeight = 120;
  Object.defineProperty(md!, "clientHeight", { configurable: true, get: () => clientHeight });
  Object.defineProperty(md!, "scrollHeight", { configurable: true, get: () => scrollHeight });

  // Hidden resize must not flip overflow state.
  await act(async () => {
    ControlledResizeObserver.trigger(md!);
  });
  expect(md!.hasAttribute("data-more")).toBe(false);

  // Restoring visibility reconciles overflow state.
  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(md!.hasAttribute("data-more")).toBe(true);

  // Hidden shrink back to fitting does not update until visible again.
  clientHeight = 120;
  scrollHeight = 120;
  await act(async () => {
    setDocHidden(doc, true);
    ControlledResizeObserver.trigger(md!);
  });
  expect(md!.hasAttribute("data-more")).toBe(true);

  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(md!.hasAttribute("data-more")).toBe(false);
});

test("ThoughtRow shared observer skips hidden-tab measurement and flushSync until visible", async () => {
  const { doc, container } = installDom();
  let cutReads = 0;
  let isCut = true;
  thoughtLayout.cut = () => {
    cutReads += 1;
    return isCut;
  };

  setDocHidden(doc, true);
  activeRoot = createRoot(container);
  await act(async () => {
    activeRoot!.render(
      createElement(ThoughtRow, {
        item: { kind: "thought", text: "A single-line thought that overflows when narrow" },
        streaming: false,
      }),
    );
  });

  const line = doc.querySelector(".cv-thought__preview") as HTMLSpanElement | null;
  expect(line).not.toBeNull();

  // Hidden ResizeObserver deliveries must skip thoughtLayout.cut and flushSync.
  await act(async () => {
    ControlledResizeObserver.trigger(line!, { width: 120 });
    if (line!.parentElement) ControlledResizeObserver.trigger(line!.parentElement, { width: 120 });
  });
  expect(cutReads).toBe(0);
  expect(doc.querySelector("button.cv-thought")).toBeNull();

  // Visibility restore reconciles and flips single-line cut thought into an expandable toggle.
  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(cutReads).toBeGreaterThan(0);
  expect(doc.querySelector("button.cv-thought")).not.toBeNull();

  // Subsequent hidden resize does not read layout until visible.
  isCut = false;
  const readsBeforeHide = cutReads;
  const nextLine = doc.querySelector(".cv-thought__preview") as HTMLSpanElement;
  await act(async () => {
    setDocHidden(doc, true);
    if (nextLine.parentElement) ControlledResizeObserver.trigger(nextLine.parentElement, { width: 600 });
  });
  expect(cutReads).toBe(readsBeforeHide);

  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(cutReads).toBeGreaterThan(readsBeforeHide);
  expect(doc.querySelector("button.cv-thought")).toBeNull();
});

test("PreviewCard defers hidden-tab ResizeObserver placement and reconciles on show", async () => {
  const { doc, container } = installDom();
  const layer = doc.createElement("div");
  const scroller = doc.createElement("div");
  layer.append(scroller);
  container.append(layer);

  const mount = doc.createElement("div");
  container.append(mount);
  activeRoot = createRoot(mount);
  await act(async () => {
    activeRoot!.render(
      createElement(PreviewCard, {
        id: "turn-1",
        x: 0,
        center: 100,
        viewportHeight: 500,
        prompt: "Prompt",
        reply: [],
        row: 0,
        onPointerLeave: () => {},
        scroller,
      }),
    );
  });

  const card = doc.querySelector(".acpmux-minimap__card") as HTMLDivElement | null;
  expect(card).not.toBeNull();
  let cardHeight = 80;
  Object.defineProperty(card!, "offsetHeight", { configurable: true, get: () => cardHeight });

  // Visible resize places the card using height 80.
  await act(async () => {
    ControlledResizeObserver.trigger(card!, { blockSize: 80 });
  });
  const transformAt80 = card!.style.transform;
  expect(transformAt80).toContain("60px");

  // Hide document and deliver a new height -> placement must stay frozen while hidden.
  cardHeight = 160;
  await act(async () => {
    setDocHidden(doc, true);
    ControlledResizeObserver.trigger(card!, { blockSize: 160 });
  });
  expect(card!.style.transform).toBe(transformAt80);

  // A parent resize delivered while hidden still records the parent in `seen`.
  await act(async () => {
    ControlledResizeObserver.trigger(scroller, { blockSize: 450 });
  });

  // Restoring visibility reconciles placement using the fresh card height (160 -> top 20px).
  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(card!.style.transform).toContain("20px");
  expect(card!.style.transform).not.toBe(transformAt80);

  // Subsequent visible resize on the same parent triggers immediate re-measurement even when card height is unchanged.
  let scrollerReads = 0;
  const origLayerRect = layer.getBoundingClientRect.bind(layer);
  layer.getBoundingClientRect = () => {
    scrollerReads += 1;
    return origLayerRect();
  };
  await act(async () => {
    ControlledResizeObserver.trigger(scroller, { blockSize: 420 });
  });
  expect(scrollerReads).toBeGreaterThan(0);
});
