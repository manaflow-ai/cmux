// Deterministic 120Hz scroll & pointer smoothness tests for global capture listeners and
// see-through blur surfaces (Round 2A):
// 1. titleTooltips.ts: 240 scroll events at 120Hz must not churn setTimeout/clearTimeout per tick.
// 2. anchor.ts (useUiAnchor): scrolling an unrelated sibling scroller must not call
//    getBoundingClientRect or re-render the anchored popup.
// 3. useOptionHeld.ts: 240 pointermove events with unchanged altKey must not trigger React updates.
// 4. seeThroughBlur.ts: unchanged frames must not dirty surface attributes (toggleAttribute) or
//    serialize keys via JSON.stringify.
import { afterEach, expect, jest, setDefaultTimeout, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

setDefaultTimeout(30_000);

const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "SVGElement",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let saved: readonly (readonly [string, boolean, unknown])[] | undefined;
let dom: JSDOM | undefined;
let root: Root | undefined;

function mountDom(html: string) {
  saved = KEYS.map((key) => [key, key in scope, scope[key]] as const);
  dom = new JSDOM(`<!doctype html><body>${html}</body>`, { pretendToBeVisual: true });
  const win = dom.window as unknown as Window & typeof globalThis & Record<string, unknown>;
  Object.defineProperty(win, "innerWidth", { configurable: true, value: 1200 });
  Object.defineProperty(win, "innerHeight", { configurable: true, value: 800 });
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    MutationObserver: win.MutationObserver,
    ResizeObserver: win.ResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return { win, doc: win.document };
}

afterEach(async () => {
  if (root) {
    act(() => root!.unmount());
    root = undefined;
  }
  if (saved) {
    await teardownDom(saved, { scope });
    saved = undefined;
  }
  dom?.window.close();
  dom = undefined;
});

const rect = (left: number, top: number, width: number, height: number) =>
  ({
    left,
    top,
    right: left + width,
    bottom: top + height,
    width,
    height,
    x: left,
    y: top,
    toJSON() {},
  }) as DOMRect;

test("titleTooltips: 240-tick 120Hz scroll storm does not churn setTimeout/clearTimeout per tick", async () => {
  const { win, doc } = mountDom(`<div id="scroller"></div><div id="a" title="Alpha">a</div>`);
  const { installTooltips } = await import("../src/ui/titleTooltips");

  jest.useFakeTimers();
  const realSetTimeout = globalThis.setTimeout;
  const realClearTimeout = globalThis.clearTimeout;
  let setCalls = 0;
  let clearCalls = 0;
  globalThis.setTimeout = ((...args: Parameters<typeof setTimeout>) => {
    setCalls += 1;
    return realSetTimeout(...args);
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((...args: Parameters<typeof clearTimeout>) => {
    clearCalls += 1;
    return realClearTimeout(...args);
  }) as typeof clearTimeout;

  const uninstall = installTooltips(doc, { delay: 0 });
  try {
    const scroller = doc.getElementById("scroller")!;
    setCalls = 0;
    clearCalls = 0;
    const t0 = performance.now();
    // Simulate 2 seconds of 120Hz scrolling (240 scroll events, ~8.33ms apart).
    for (let i = 0; i < 240; i += 1) {
      scroller.dispatchEvent(new win.Event("scroll"));
      jest.advanceTimersByTime(8);
    }
    jest.advanceTimersByTime(200);
    const elapsedMs = performance.now() - t0;
    console.log(
      `[bench:2A-tooltips] 240 scroll ticks -> setTimeout=${setCalls} clearTimeout=${clearCalls} elapsed=${elapsedMs.toFixed(2)}ms`,
    );
    expect(setCalls).toBeLessThanOrEqual(20);
    expect(clearCalls).toBeLessThanOrEqual(2);
  } finally {
    uninstall();
    globalThis.setTimeout = realSetTimeout;
    globalThis.clearTimeout = realClearTimeout;
    jest.useRealTimers();
  }
});

test("useUiAnchor: 240 scroll events on an unrelated sibling scroller cause zero layout reads and zero re-renders", async () => {
  const { win, doc } = mountDom(`<div id="root"></div><div id="unrelated-scroller"></div>`);
  const { useUiAnchor } = await import("../src/ui/anchor");

  let anchorRectReads = 0;
  let popupRectReads = 0;
  let renders = 0;

  function AnchoredMenu() {
    renders += 1;
    const trigger = useRef<HTMLButtonElement>(null);
    const menu = useRef<HTMLDivElement>(null);
    const style = useUiAnchor(trigger, menu, true, { side: "above" });
    return (
      <>
        <button ref={trigger} id="anchor-trigger">
          Model
        </button>
        <div ref={menu} id="anchor-popup" style={style} />
      </>
    );
  }

  const proto = win.HTMLElement.prototype;
  const origRect = proto.getBoundingClientRect;
  proto.getBoundingClientRect = function (this: HTMLElement) {
    if (this.id === "anchor-trigger") {
      anchorRectReads += 1;
      return rect(100, 500, 120, 28);
    }
    if (this.id === "anchor-popup") {
      popupRectReads += 1;
      return rect(0, 0, 280, 180);
    }
    return rect(0, 0, 0, 0);
  };

  try {
    root = createRoot(doc.getElementById("root")!);
    act(() => root!.render(<AnchoredMenu />));
    anchorRectReads = 0;
    popupRectReads = 0;
    renders = 0;

    const unrelated = doc.getElementById("unrelated-scroller")!;
    const t0 = performance.now();
    act(() => {
      for (let i = 0; i < 240; i += 1) {
        unrelated.dispatchEvent(new win.Event("scroll", { bubbles: false }));
      }
    });
    const elapsedMs = performance.now() - t0;
    console.log(
      `[bench:2A-anchor] 240 unrelated scroll ticks -> anchorRectReads=${anchorRectReads} popupRectReads=${popupRectReads} renders=${renders} elapsed=${elapsedMs.toFixed(2)}ms`,
    );
    expect(anchorRectReads).toBe(0);
    expect(popupRectReads).toBe(0);
    expect(renders).toBe(0);
  } finally {
    proto.getBoundingClientRect = origRect;
  }
});

test("useOptionHeld: 240 pointermove events with unchanged altKey cause zero React re-renders", async () => {
  const { win, doc } = mountDom(`<div id="root"></div>`);
  const { useOptionHeld } = await import("../src/agent-session/acpmux/useOptionHeld");
  let renders = 0;
  function Probe() {
    renders += 1;
    const held = useOptionHeld();
    return <span data-held={held ? "1" : "0"} />;
  }
  root = createRoot(doc.getElementById("root")!);
  act(() => root!.render(<Probe />));
  renders = 0;

  act(() => {
    for (let i = 0; i < 240; i += 1) {
      win.dispatchEvent(new win.MouseEvent("pointermove", { altKey: false, clientX: i, clientY: i }));
    }
  });
  expect(renders).toBe(0);
  expect(doc.querySelector("[data-held]")?.getAttribute("data-held")).toBe("0");

  // Pressing Option still flips immediately.
  act(() => {
    win.dispatchEvent(new win.MouseEvent("pointermove", { altKey: true, clientX: 241, clientY: 241 }));
  });
  expect(renders).toBe(1);
  expect(doc.querySelector("[data-held]")?.getAttribute("data-held")).toBe("1");
});

test("seeThroughBlur: steady-state frames avoid redundant toggleAttribute DOM writes and JSON.stringify allocations", async () => {
  const { win, doc } = mountDom(`<div id="layer"><div id="rows"></div><div id="card"></div></div>`);
  doc.documentElement.setAttribute("data-cmux-see-through", "");
  const queued = new Map<number, FrameRequestCallback>();
  let nextFrame = 0;
  Object.assign(win, {
    CSS: { supports: (property: string) => property !== "-webkit-backdrop-filter" },
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      queued.set(++nextFrame, cb);
      return nextFrame;
    },
    cancelAnimationFrame: (id: number) => void queued.delete(id),
  });

  const rows = doc.getElementById("rows")!;
  const card = doc.getElementById("card")!;
  rows.getBoundingClientRect = () => rect(0, 0, 800, 600);
  card.getBoundingClientRect = () => rect(40, 80, 300, 120);

  const { attachSeeThroughBlur } = await import("../src/ui/glass/seeThroughBlur");
  const detach = attachSeeThroughBlur(card, () => [rows]);
  try {
    // Drain initial attach frames to reach steady state.
    for (let i = 0; i < 5 && queued.size > 0; i += 1) {
      const due = [...queued.values()];
      queued.clear();
      for (const cb of due) cb(0);
    }

    let toggleCalls = 0;
    const origToggle = card.toggleAttribute.bind(card);
    card.toggleAttribute = ((name: string, force?: boolean) => {
      toggleCalls += 1;
      return origToggle(name, force);
    }) as typeof card.toggleAttribute;

    let jsonStringifyCalls = 0;
    const origStringify = JSON.stringify;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      jsonStringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;

    try {
      // Trigger 10 steady-state transitionrun ticks (30 measure frames).
      for (let burst = 0; burst < 10; burst += 1) {
        card.dispatchEvent(new win.Event("transitionrun"));
        for (let f = 0; f < 5 && queued.size > 0; f += 1) {
          const due = [...queued.values()];
          queued.clear();
          for (const cb of due) cb(0);
        }
      }
      console.log(
        `[bench:2A-seeThroughBlur] 30 steady measure frames -> toggleAttributeCalls=${toggleCalls} jsonStringifyCalls=${jsonStringifyCalls}`,
      );
      expect(toggleCalls).toBe(0);
      expect(jsonStringifyCalls).toBe(0);
    } finally {
      card.toggleAttribute = origToggle;
      JSON.stringify = origStringify;
    }
  } finally {
    detach();
  }
});
