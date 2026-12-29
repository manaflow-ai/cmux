import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { foldHolding, holdFold, keepFold } from "../src/agent-session/acpmux/conversation/foldAnchor";
import { finishCarry } from "../src/agent-session/acpmux/conversation/pinnedLiveLine";
import type { HeaderQuickTool } from "../src/agent-session/acpmux/header/headerQuickTools";
import { TopRightLayouts } from "../src/agent-session/acpmux/header/TopRightLayouts";
import { drawnHeightFromEntry, drawnHeightOf } from "../src/agent-session/acpmux/transcript/drawnHeight";
import { MOTION_MS } from "../src/motion/scale.generated";
import { teardownDom } from "./support/domTeardown";

type FakeAnimation = {
  cancelled: boolean;
  finished: Promise<void>;
  resolveFinished: () => void;
  onfinish: null | (() => void);
  oncancel: null | (() => void);
  addEventListener: (type: string, fn: () => void) => void;
  removeEventListener: (type: string, fn: () => void) => void;
  cancel: () => void;
};

function makeFakeAnimation(): FakeAnimation {
  const listeners = new Map<string, Set<() => void>>();
  let resolveFinished!: () => void;
  const finished = new Promise<void>((resolve) => {
    resolveFinished = resolve;
  });
  const anim: FakeAnimation = {
    cancelled: false,
    finished,
    resolveFinished,
    onfinish: null,
    oncancel: null,
    addEventListener(type, fn) {
      let set = listeners.get(type);
      if (!set) {
        set = new Set();
        listeners.set(type, set);
      }
      set.add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
    cancel() {
      if (anim.cancelled) return;
      anim.cancelled = true;
      anim.oncancel?.();
      for (const fn of Array.from(listeners.get("cancel") ?? [])) fn();
      resolveFinished();
    },
  };
  return anim;
}

const TOOLS: readonly HeaderQuickTool[] = [
  { id: "terminal", icon: "terminal", label: "Terminal", run: () => {} },
  { id: "browser", icon: "browser", label: "Browser", run: () => {} },
];

describe("Wave 56: hidden-tab guards in TopRightLayouts, pinnedLiveLine, drawnHeight, and foldAnchor", () => {
  let dom: JSDOM;
  let saved: [string, boolean, unknown][];
  let root: Root | undefined;
  let hiddenState: boolean;

  function setHidden(hidden: boolean) {
    hiddenState = hidden;
    if (hidden) {
      dom.window.document.documentElement.setAttribute("data-cmux-page-hidden", "");
    } else {
      dom.window.document.documentElement.removeAttribute("data-cmux-page-hidden");
    }
    dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
  }

  beforeEach(() => {
    hiddenState = false;
    dom = new JSDOM("<!doctype html><html><body><div id='app'></div></body></html>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
    });
    const win = dom.window as unknown as Window & typeof globalThis;
    Object.defineProperty(dom.window.document, "visibilityState", {
      configurable: true,
      get: () => (hiddenState ? "hidden" : "visible"),
    });
    const scope = globalThis as Record<string, unknown>;
    const globals: Record<string, unknown> = {
      window: win,
      document: win.document,
      navigator: win.navigator,
      Node: win.Node,
      HTMLElement: win.HTMLElement,
      Element: win.Element,
      MutationObserver: win.MutationObserver,
      getComputedStyle: win.getComputedStyle.bind(win),
      Event: win.Event,
      MouseEvent: win.MouseEvent,
      KeyboardEvent: win.KeyboardEvent,
      matchMedia: () => ({ matches: false }),
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]]);
    Object.assign(scope, globals);
  });

  afterEach(async () => {
    if (root) {
      await act(async () => {
        root!.unmount();
      });
      root = undefined;
    }
    await teardownDom(saved, { window: dom.window as unknown as Window & typeof globalThis });
  });

  test("TopRightLayouts skips hidden FLIP rect reads, closes open morph set on hide, and cancels active glide ghost & FLIP animations on hide", async () => {
    const animations: FakeAnimation[] = [];
    let rectReads = 0;
    const positions: Record<string, number> = { terminal: 100, browser: 140 };

    const proto = dom.window.Element.prototype as unknown as Record<string, unknown>;
    proto.animate = () => {
      const anim = makeFakeAnimation();
      animations.push(anim);
      return anim;
    };
    proto.getBoundingClientRect = function (this: HTMLElement) {
      const id = this.dataset.quickAction;
      if (id) rectReads += 1;
      const left = id ? (positions[id] ?? 0) : 20;
      return {
        left,
        top: 8,
        width: 28,
        height: 28,
        right: left + 28,
        bottom: 36,
        x: left,
        y: 8,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const host = dom.window.document.getElementById("app")!;
    root = createRoot(host);

    // 1. TabStrip FLIP skips hidden getBoundingClientRect reads and launches zero animations.
    setHidden(true);
    await act(async () => {
      root!.render(<TopRightLayouts layout="tabStrip" tools={TOOLS} shortcuts={{}} />);
    });
    expect(rectReads).toBe(0);
    expect(animations).toHaveLength(0);

    // 2. Return visible: first key change establishes baseline (no FLIP from stale/0x0 hidden rects);
    // next key change launches FLIP animation, and mid-flight page hide cancels it immediately.
    setHidden(false);
    await act(async () => {
      root!.render(
        <TopRightLayouts
          layout="tabStrip"
          tools={[
            { ...TOOLS[0]!, pressed: false },
            { ...TOOLS[1]!, pressed: true },
          ]}
          shortcuts={{}}
        />,
      );
    });
    expect(animations).toHaveLength(0);

    positions.browser = 100;
    positions.terminal = 140;
    await act(async () => {
      root!.render(
        <TopRightLayouts
          layout="tabStrip"
          tools={[
            { ...TOOLS[0]!, pressed: true },
            { ...TOOLS[1]!, pressed: false },
          ]}
          shortcuts={{}}
        />,
      );
    });
    expect(animations.length).toBeGreaterThanOrEqual(1);
    expect(animations.every((a) => !a.cancelled)).toBe(true);

    setHidden(true);
    expect(animations.every((a) => a.cancelled)).toBe(true);

    // 3. Morph control closes open set on hide, and cancels floating body ghost immediately on hide.
    setHidden(false);
    await act(async () => {
      root!.render(<TopRightLayouts layout="morph" tools={TOOLS} shortcuts={{}} />);
    });
    const trigger = host.querySelector<HTMLButtonElement>(".acpmux-topright-morph-trigger")!;
    await act(async () => {
      trigger.click();
    });
    expect(trigger.getAttribute("aria-expanded")).toBe("true");

    // Focus inside the open morph set: hiding closes it and restores focus to trigger on show.
    const setBtn = host.querySelector<HTMLButtonElement>(".acpmux-topright-morph-set button")!;
    setBtn.focus();
    expect(dom.window.document.activeElement).toBe(setBtn);
    await act(async () => {
      setHidden(true);
    });
    expect(trigger.getAttribute("aria-expanded")).toBe("false");
    dom.window.document.body.focus();
    await act(async () => {
      setHidden(false);
    });
    expect(dom.window.document.activeElement).toBe(trigger);

    // Reopen while visible and pick a tool to start glide ghost; hiding cancels ghost and removes it from body.
    setHidden(false);
    await act(async () => {
      trigger.click();
    });
    const pickBtn = host.querySelector<HTMLButtonElement>(".acpmux-topright-morph-set button")!;
    const beforeCount = animations.length;
    await act(async () => {
      pickBtn.click();
    });
    expect(animations.length).toBe(beforeCount + 1);
    expect(dom.window.document.querySelector(".acpmux-topright-ghost")).not.toBeNull();

    setHidden(true);
    expect(animations[animations.length - 1]!.cancelled).toBe(true);
    expect(dom.window.document.querySelector(".acpmux-topright-ghost")).toBeNull();
  });

  test("pinnedLiveLine.finishCarry skips hidden carries and cancels active translate + clipPath animations on page hide", () => {
    const doc = dom.window.document;
    const thread = doc.createElement("div");
    const above = doc.createElement("div");
    above.className = "acpmux-row";
    above.dataset.rowId = "prev-row";
    const row = doc.createElement("div");
    row.className = "acpmux-row";
    row.dataset.rowId = "live-row";
    thread.append(above, row);
    doc.body.appendChild(thread);

    Object.defineProperty(above, "offsetTop", { configurable: true, get: () => 40 });
    Object.defineProperty(above, "offsetHeight", { configurable: true, get: () => 80 });
    Object.defineProperty(row, "offsetTop", { configurable: true, get: () => 120 });

    const animations: FakeAnimation[] = [];
    const installAnimate = (el: HTMLElement) => {
      el.animate = () => {
        const anim = makeFakeAnimation();
        animations.push(anim);
        return anim as unknown as Animation;
      };
    };
    installAnimate(above);
    installAnimate(row);

    const step = () => ({ ms: MOTION_MS.standard, easing: "ease-out" });

    // 1. Hidden carry launches zero animations.
    setHidden(true);
    finishCarry(thread, { id: "live-row", y: 36, used: false }, step);
    expect(animations).toHaveLength(0);

    // 2. Visible carry launches row translate + above clipPath; mid-flight page hide cancels both immediately.
    setHidden(false);
    finishCarry(thread, { id: "live-row", y: 36, used: false }, step);
    expect(animations).toHaveLength(2);
    expect(animations.every((a) => !a.cancelled)).toBe(true);

    setHidden(true);
    expect(animations.every((a) => a.cancelled)).toBe(true);
  });

  test("drawnHeightOf and drawnHeightFromEntry keep positive offscreen heights measurable while rejecting collapsed 0px hidden heights", () => {
    const doc = dom.window.document;
    const node = doc.createElement("div");
    doc.body.appendChild(node);

    let currentHeight = 0;
    let rectReads = 0;
    node.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        height: currentHeight,
        width: currentHeight > 0 ? 300 : 0,
        top: 0,
        left: 0,
        right: currentHeight > 0 ? 300 : 0,
        bottom: currentHeight,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    node.getClientRects = () => [{ height: currentHeight, width: 300 }] as unknown as DOMRectList;

    // 1. Collapsed 0px measurement on a hidden page returns undefined (and borderBoxSize 0 skips getBoundingClientRect).
    setHidden(true);
    expect(
      drawnHeightFromEntry({
        target: node,
        borderBoxSize: [{ blockSize: 0, inlineSize: 300 }] as unknown as readonly ResizeObserverSize[],
      }),
    ).toBeUndefined();
    expect(rectReads).toBe(0);
    expect(drawnHeightOf(node)).toBeUndefined();

    // 2. Rows kept laid out offscreen on a parked tab (positive height) remain measurable so returning has no gaps/overlap.
    currentHeight = 64;
    expect(drawnHeightOf(node)).toBe(64);
    expect(
      drawnHeightFromEntry({
        target: node,
        borderBoxSize: [{ blockSize: 80, inlineSize: 300 }] as unknown as readonly ResizeObserverSize[],
      }),
    ).toBe(80);

    // 3. Visible page still reports laid-out 0px rows normally.
    setHidden(false);
    currentHeight = 0;
    expect(drawnHeightOf(node)).toBe(0);
  });

  test("foldAnchor keepFold and foldHolding drop hidden holds without reading 0x0 rects or corrupting scrollTop", () => {
    const doc = dom.window.document;
    const scroller = doc.createElement("div");
    scroller.className = "acpmux-scroll";
    scroller.scrollTop = 500;
    const toggle = doc.createElement("button");
    toggle.setAttribute("aria-expanded", "true");
    scroller.appendChild(toggle);
    doc.body.appendChild(scroller);

    let rectTop = 260;
    let rectReads = 0;
    toggle.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: rectTop,
        bottom: rectTop + 24,
        left: 0,
        right: 200,
        width: 200,
        height: 24,
        x: 0,
        y: rectTop,
        toJSON: () => ({}),
      } as DOMRect;
    };

    const anchor = holdFold(toggle, 100);
    expect(foldHolding(anchor, 110)).toBe(true);
    expect(rectReads).toBe(1);

    // Simulate page hide (where a hidden rect would read 0): keepFold must return false without reading rect or scrolling.
    rectTop = 0;
    setHidden(true);
    expect(foldHolding(anchor, 120)).toBe(false);
    expect(keepFold(anchor, scroller, 120)).toBe(false);
    expect(rectReads).toBe(1);
    expect(scroller.scrollTop).toBe(500);

    // Visible again: keepFold adjusts scrollTop normally.
    setHidden(false);
    rectTop = 300;
    expect(foldHolding(anchor, 130)).toBe(true);
    expect(keepFold(anchor, scroller, 130)).toBe(true);
    expect(scroller.scrollTop).toBe(540);
  });
});
