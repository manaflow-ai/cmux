import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { useRef } from "react";
// l10n-allow-file: test fixtures.
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

function installJsdomDom(html: string) {
  const dom = new JSDOM(`<!doctype html><html><body>${html}</body></html>`, { url: "http://localhost/" });
  const prev = {
    window: globalThis.window,
    document: globalThis.document,
    HTMLElement: globalThis.HTMLElement,
    Element: globalThis.Element,
    Node: globalThis.Node,
    MutationObserver: globalThis.MutationObserver,
    getComputedStyle: globalThis.getComputedStyle,
    requestAnimationFrame: globalThis.requestAnimationFrame,
    cancelAnimationFrame: globalThis.cancelAnimationFrame,
    ResizeObserver: globalThis.ResizeObserver,
  };
  (globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;
  Object.assign(globalThis, {
    window: dom.window,
    document: dom.window.document,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 16) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
  });
  return {
    restore() {
      void settleReact();
      Object.assign(globalThis, prev);
      dom.window.close();
    },
  };
}
function resetSharedResizeObserverForTests() {}

type CapturedResize = {
  observe(target: Element): void;
  unobserve(target: Element): void;
  disconnect(): void;
  trigger(targets: Element[]): void;
};

let cleanup: (() => void) | undefined;

function installResizeHarness() {
  const observers: CapturedResize[] = [];
  class FakeResizeObserver {
    targets = new Set<Element>();
    cb: ResizeObserverCallback;
    constructor(cb: ResizeObserverCallback) {
      this.cb = cb;
      observers.push(this);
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
    trigger(targets: Element[]) {
      const matched = targets.filter((t) => this.targets.has(t));
      if (matched.length === 0) return;
      const entries = matched.map(
        (target) =>
          ({
            target,
            contentRect: target.getBoundingClientRect(),
            borderBoxSize: [],
            contentBoxSize: [],
            devicePixelContentBoxSize: [],
          }) as unknown as ResizeObserverEntry,
      );
      this.cb(entries, this as unknown as ResizeObserver);
    }
  }
  const win = window as unknown as { ResizeObserver: typeof ResizeObserver };
  win.ResizeObserver = FakeResizeObserver as unknown as typeof ResizeObserver;
  (globalThis as unknown as { ResizeObserver: typeof ResizeObserver }).ResizeObserver =
    FakeResizeObserver as unknown as typeof ResizeObserver;
  resetSharedResizeObserverForTests();
  return {
    trigger(targets: Element[]) {
      for (const obs of observers.slice()) obs.trigger(targets);
    },
  };
}

function makeRect(x: number, y: number, w: number, h: number): DOMRect {
  return {
    x,
    y,
    width: w,
    height: h,
    top: y,
    left: x,
    right: x + w,
    bottom: y + h,
    toJSON() {
      return {};
    },
  };
}

afterEach(() => {
  cleanup?.();
  cleanup = undefined;
});

describe("Wave 15 zero-shift chat/composer/dock resize observers", () => {
  test("trayGlide defers animations to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const dom = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { useGlide } = await import("../src/agent-session/acpmux/subagents/trayGlide");

    let rowRect = makeRect(0, 0, 300, 24);
    let partLeft = 40;
    let animateCalls = 0;

    function Probe() {
      const ref = useRef<HTMLDivElement | null>(null);
      useGlide(ref, ".glide-part");
      return (
        <div ref={ref} id="row">
          <span className="child" id="child">
            a
          </span>
          <span className="glide-part" id="part">
            +2 more
          </span>
        </div>
      );
    }

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = () => {
      if (root) act(() => root!.unmount());
      resetSharedResizeObserverForTests();
      dom.restore();
    };

    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.id === "row") return rowRect;
      if (this.id === "part") return makeRect(partLeft, 0, 50, 20);
      return origRect.call(this);
    };
    (HTMLElement.prototype as unknown as { getAnimations: () => Animation[] }).getAnimations = () => [];
    (HTMLElement.prototype as unknown as { animate: () => Animation }).animate = () => {
      animateCalls += 1;
      return { id: "", cancel() {} } as unknown as Animation;
    };

    try {
      act(() => {
        root = createRoot(mount);
        root.render(<Probe />);
      });
      const row = document.getElementById("row")!;
      const child = document.getElementById("child")!;
      const probe = document.createElement("div");
      document.body.appendChild(probe);

      // Register sibling probe AFTER trayGlide so sibling Phase 1 observes any premature Phase-1 mutation.
      let animateCountDuringSiblingPhase1 = -1;
      const stopProbe = observeElementResize(probe, () => {
        animateCountDuringSiblingPhase1 = animateCalls;
      });

      // Move part horizontally (child resized) -> must NOT animate during Phase 1!
      partLeft = 70;
      harness.trigger([child, probe]);
      expect(animateCountDuringSiblingPhase1).toBe(0);
      expect(animateCalls).toBe(1);

      // Hidden-tab 0x0 collapse must not overwrite laid-out positions or trigger a glide.
      rowRect = makeRect(0, 0, 0, 0);
      partLeft = 0;
      harness.trigger([child]);
      expect(animateCalls).toBe(1);

      // Returning to the same visible geometry after hide must NOT falsely glide from 0 -> 70!
      rowRect = makeRect(0, 0, 300, 24);
      partLeft = 70;
      harness.trigger([child]);
      expect(animateCalls).toBe(1);

      stopProbe();
      expect(row).toBeTruthy();
    } finally {
      HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("composerScrollLane defers DOM writes to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const dom = installJsdomDom(
      `<div class="acpmux-composer-box" id="box">
        <div id="field"></div>
        <div class="acpmux-chrome-area"><div class="acpmux-composer-actions" id="actions"></div></div>
      </div>`,
    );
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { followActionsWidth, flashThumbOnLength } = await import("../src/agent-session/acpmux/composerScrollLane");

    const box = document.getElementById("box")!;
    const field = document.getElementById("field")!;
    const actions = document.getElementById("actions")!;
    const probe = document.createElement("div");
    document.body.appendChild(probe);

    let actionsWidth = 84;
    let fieldScrollH = 120;
    let fieldClientH = 80;
    let fieldClientW = 300;
    Object.defineProperty(field, "scrollHeight", { configurable: true, get: () => fieldScrollH });
    Object.defineProperty(field, "clientHeight", { configurable: true, get: () => fieldClientH });
    Object.defineProperty(field, "clientWidth", { configurable: true, get: () => fieldClientW });
    actions.getBoundingClientRect = () => makeRect(0, 0, actionsWidth, 30);

    const stopActions = followActionsWidth(field)!;
    const stopThumb = flashThumbOnLength(field);
    cleanup = () => {
      stopActions();
      stopThumb();
      resetSharedResizeObserverForTests();
      dom.restore();
    };

    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("84px");
    // Deliver initial resize for flashThumbOnLength baseline.
    harness.trigger([field]);
    field.removeAttribute("data-cmux-scrolling");

    let widthDuringPhase1 = "";
    let scrollingDuringPhase1 = false;
    const stopProbe = observeElementResize(probe, () => {
      widthDuringPhase1 = box.style.getPropertyValue("--acpmux-actions-width");
      scrollingDuringPhase1 = field.hasAttribute("data-cmux-scrolling");
    });

    // Resize both actions width and field overflow length -> neither may write DOM in Phase 1!
    actionsWidth = 112;
    fieldScrollH = 180;
    harness.trigger([actions, field, probe]);
    expect(widthDuringPhase1).toBe("84px");
    expect(scrollingDuringPhase1).toBe(false);
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("112px");
    expect(field.hasAttribute("data-cmux-scrolling")).toBe(true);

    // Hidden-tab 0x0 collapse must preserve --acpmux-actions-width and NOT reset length baseline.
    field.removeAttribute("data-cmux-scrolling");
    actionsWidth = 0;
    fieldScrollH = 0;
    fieldClientH = 0;
    fieldClientW = 0;
    harness.trigger([actions, field]);
    expect(box.style.getPropertyValue("--acpmux-actions-width")).toBe("112px");
    expect(field.hasAttribute("data-cmux-scrolling")).toBe(false);

    // Restoring the exact same visible dimensions after tab return must NOT flash scrollbar thumb.
    actionsWidth = 112;
    fieldScrollH = 180;
    fieldClientH = 80;
    fieldClientW = 300;
    harness.trigger([actions, field]);
    expect(field.hasAttribute("data-cmux-scrolling")).toBe(false);

    stopProbe();
  });

  test("composerRowFit useRowFit & useRowWrap defer attribute writes to Phase 2 and ignore hidden 0px collapse", async () => {
    const dom = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { useRowFit, useRowWrap } = await import("../src/agent-session/acpmux/composerRowFit");

    let rowWidth = 520;
    let hostWidth = 520;
    let chipWidth = 220;

    function Probe() {
      const ref = useRef<HTMLDivElement | null>(null);
      useRowFit(ref, "main");
      useRowWrap(
        ref,
        (bar) => bar.closest<HTMLElement>(".nt-card"),
        () => hostWidth - 100,
        "main",
      );
      return (
        <div className="nt-screen" id="screen">
          <div className="nt-card nt-composer" id="card">
            <div ref={ref} id="bar">
              <div className="acpmux-chips">
                <button data-fit-unit="model" data-fit-forms="Full Long Model Name|Short">
                  <span className="label">Full Long Model Name</span>
                </button>
              </div>
              <div className="acpmux-composer-actions">
                <button>Send</button>
              </div>
            </div>
          </div>
        </div>
      );
    }

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = () => {
      if (root) act(() => root!.unmount());
      resetSharedResizeObserverForTests();
      dom.restore();
    };

    const origClientWidth = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientWidth");
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get() {
        if (this.id === "bar") return rowWidth;
        if (this.id === "card") return hostWidth;
        return 100;
      },
    });
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.id === "bar") return makeRect(0, 0, rowWidth, 32);
      if (this.id === "card") return makeRect(0, 0, hostWidth, 64);
      if (this.hasAttribute("data-fit-unit")) return makeRect(0, 0, chipWidth, 28);
      if (this.tagName === "BUTTON") return makeRect(0, 0, 60, 28);
      return makeRect(0, 0, 100, 28);
    };

    try {
      act(() => {
        root = createRoot(mount);
        root.render(<Probe />);
      });
      const bar = document.getElementById("bar")!;
      const card = document.getElementById("card")!;
      const screen = document.getElementById("screen")!;
      const probe = document.createElement("div");
      document.body.appendChild(probe);

      const initialModelFit = bar.getAttribute("data-fit-model") ?? "";
      const initialWrap = card.hasAttribute("data-row-wrap");
      expect(initialWrap).toBe(false);

      let modelFitDuringPhase1 = "";
      let wrapDuringPhase1 = false;
      const stopProbe = observeElementResize(probe, () => {
        modelFitDuringPhase1 = bar.getAttribute("data-fit-model") ?? "";
        wrapDuringPhase1 = card.hasAttribute("data-row-wrap");
      });

      // Shrink to narrow width so BOTH rowFit and rowWrap must change -> neither may mutate DOM in Phase 1!
      rowWidth = 140;
      hostWidth = 140;
      harness.trigger([bar, screen, probe]);
      expect(modelFitDuringPhase1).toBe(initialModelFit);
      expect(wrapDuringPhase1).toBe(initialWrap);
      expect(card.hasAttribute("data-row-wrap")).toBe(true);
      const narrowModelFit = bar.getAttribute("data-fit-model") ?? "";
      expect(narrowModelFit).not.toBe(initialModelFit);

      // Hidden-tab 0px collapse must NOT overwrite data-fit-model or data-row-wrap!
      rowWidth = 0;
      hostWidth = 0;
      harness.trigger([bar, screen]);
      expect(bar.getAttribute("data-fit-model") ?? "").toBe(narrowModelFit);
      expect(card.hasAttribute("data-row-wrap")).toBe(true);

      stopProbe();
    } finally {
      if (origClientWidth) Object.defineProperty(HTMLElement.prototype, "clientWidth", origClientWidth);
      HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });

  test("useBesideStack defers mask CSS variable writes to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const dom = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { useBesideStack } = await import("../src/agent-session/acpmux/conversation/useBesideStack");

    let viewRect = makeRect(0, 0, 600, 500);
    let dockRect = makeRect(80, 400, 440, 100);
    let boxRect = makeRect(80, 400, 440, 100);

    function Probe() {
      const scrollerRef = useRef<HTMLDivElement | null>(null);
      const dockEl = useRef<HTMLDivElement | null>(null);
      return <Inner scrollerRef={scrollerRef} dockRef={dockEl} />;
    }

    function Inner({
      scrollerRef,
      dockRef,
    }: {
      scrollerRef: React.RefObject<HTMLDivElement | null>;
      dockRef: React.RefObject<HTMLDivElement | null>;
    }) {
      const [dockNode, setDockNode] = React.useState<HTMLDivElement | null>(null);
      useBesideStack(dockNode, scrollerRef, "ghost");
      return (
        <div>
          <div ref={scrollerRef} id="scroller" />
          <div
            ref={(el) => {
              dockRef.current = el;
              setDockNode(el);
            }}
            id="dock"
          >
            <div className="acpmux-composer-box" id="composer-box" />
          </div>
        </div>
      );
    }

    const React = await import("react");
    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = () => {
      if (root) act(() => root!.unmount());
      resetSharedResizeObserverForTests();
      dom.restore();
    };

    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.id === "scroller") return viewRect;
      if (this.id === "dock") return dockRect;
      if (this.id === "composer-box") return boxRect;
      return origRect.call(this);
    };

    try {
      act(() => {
        root = createRoot(mount);
        root.render(<Probe />);
      });
      const scroller = document.getElementById("scroller")!;
      const dock = document.getElementById("dock")!;
      const probe = document.createElement("div");
      document.body.appendChild(probe);

      const initialSizes = scroller.style.getPropertyValue("--acpmux-beside-sizes");
      expect(initialSizes.length).toBeGreaterThan(0);

      let sizesDuringPhase1 = "";
      const stopProbe = observeElementResize(probe, () => {
        sizesDuringPhase1 = scroller.style.getPropertyValue("--acpmux-beside-sizes");
      });

      // Resize composer box height -> must NOT mutate --acpmux-beside-sizes during Phase 1!
      dockRect = makeRect(60, 340, 480, 160);
      boxRect = makeRect(60, 340, 480, 160);
      harness.trigger([dock, probe]);
      const resizedSizes = scroller.style.getPropertyValue("--acpmux-beside-sizes");
      expect(sizesDuringPhase1).toBe(initialSizes);
      expect(resizedSizes).not.toBe(initialSizes);
      expect(resizedSizes.length).toBeGreaterThan(0);

      // Hidden-tab 0x0 collapse must preserve existing mask variables instead of clearing them!
      viewRect = makeRect(0, 0, 0, 0);
      dockRect = makeRect(0, 0, 0, 0);
      boxRect = makeRect(0, 0, 0, 0);
      harness.trigger([scroller, dock]);
      expect(scroller.style.getPropertyValue("--acpmux-beside-sizes")).toBe(resizedSizes);

      stopProbe();
    } finally {
      HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });
});
