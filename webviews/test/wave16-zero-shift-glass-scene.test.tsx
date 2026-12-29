// l10n-allow-file: test fixtures.
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

type CapturedResize = {
  observe(target: Element): void;
  unobserve(target: Element): void;
  disconnect(): void;
  trigger(targets: Element[]): void;
};

let cleanup: (() => void) | undefined;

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
    IntersectionObserver: globalThis.IntersectionObserver,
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
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  });
  Object.assign(dom.window, {
    IntersectionObserver: globalThis.IntersectionObserver,
    requestAnimationFrame: globalThis.requestAnimationFrame,
    cancelAnimationFrame: globalThis.cancelAnimationFrame,
  });
  return {
    dom,
    restore() {
      void settleReact();
      Object.assign(globalThis, prev);
      dom.window.close();
    },
  };
}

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

describe("Wave 16 zero-shift seeThroughBlur and Scene panels/particles/renderer", () => {
  test("seeThroughBlur defers DOM/SVG filter mutations to Phase 2 on resize", async () => {
    const env = installJsdomDom(`<div id="backdrop"></div><div id="surface"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { attachSeeThroughBlur, OVER_ATTRIBUTE } = await import("../src/ui/glass/seeThroughBlur");

    // Force drawsBackdropOver + seeThroughBlurApplies to return true in jsdom.
    (window as unknown as { CSS: { supports: () => boolean } }).CSS = { supports: () => false };
    document.documentElement.setAttribute("data-cmux-see-through", "");
    const surface = document.getElementById("surface")!;
    const backdrop = document.getElementById("backdrop")!;
    const probe = document.createElement("div");
    document.body.appendChild(probe);

    let surfaceRect = makeRect(20, 20, 200, 100);
    let backdropRect = makeRect(0, 0, 400, 300);
    let hasBackdrop = false;

    surface.getBoundingClientRect = () => surfaceRect;
    backdrop.getBoundingClientRect = () => backdropRect;

    const origRaf = window.requestAnimationFrame;
    const rafQueue: FrameRequestCallback[] = [];
    window.requestAnimationFrame = (cb: FrameRequestCallback) => {
      rafQueue.push(cb);
      return rafQueue.length;
    };
    const flushRafs = () => {
      for (let guard = 0; guard < 10 && rafQueue.length > 0; guard += 1) {
        const batch = rafQueue.splice(0, rafQueue.length);
        for (const cb of batch) cb(Date.now());
      }
    };

    const stop = attachSeeThroughBlur(surface, () => (hasBackdrop ? [backdrop] : []), { owner: "card" });
    cleanup = () => {
      window.requestAnimationFrame = origRaf;
      stop();
      env.restore();
    };
    flushRafs();
    expect(surface.hasAttribute(OVER_ATTRIBUTE)).toBe(false);

    let overDuringPhase1 = false;
    const stopProbe = observeElementResize(probe, () => {
      overDuringPhase1 = surface.hasAttribute(OVER_ATTRIBUTE);
    });

    // Now a blurrable backdrop appears and surface resizes -> OVER_ATTRIBUTE must NOT mutate in Phase 1!
    hasBackdrop = true;
    surfaceRect = makeRect(20, 20, 240, 120);
    harness.trigger([surface, probe]);
    expect(overDuringPhase1).toBe(false);
    expect(surface.hasAttribute(OVER_ATTRIBUTE)).toBe(true);

    stopProbe();
  });

  test("SceneParticles defers canvas resize writes to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { SceneParticles } = await import("../src/apps/scene/SceneParticles");

    let canvasRect = makeRect(0, 0, 320, 180);
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.tagName === "CANVAS") return canvasRect;
      return origRect.call(this);
    };
    const origGetContext = window.HTMLCanvasElement.prototype.getContext;
    window.HTMLCanvasElement.prototype.getContext = (() => ({
      setTransform() {},
      clearRect() {},
      beginPath() {},
      arc() {},
      fill() {},
      fillRect() {},
      save() {},
      restore() {},
    })) as unknown as typeof HTMLCanvasElement.prototype.getContext;

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      window.HTMLCanvasElement.prototype.getContext = origGetContext;
      env.restore();
    };

    act(() => {
      root = createRoot(mount);
      root.render(<SceneParticles node={{ id: "p1", type: "Particles", props: { preset: "confetti" } } as never} />);
    });

    const canvas = mount.querySelector("canvas")!;
    expect(canvas.width).toBe(320);
    expect(canvas.height).toBe(180);

    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let widthDuringPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      widthDuringPhase1 = canvas.width;
    });

    // Resize canvas -> must NOT write canvas.width in Phase 1!
    canvasRect = makeRect(0, 0, 480, 240);
    harness.trigger([canvas, probe]);
    expect(widthDuringPhase1).toBe(320);
    expect(canvas.width).toBe(480);
    expect(canvas.height).toBe(240);

    // Hidden-tab 0x0 collapse must NOT clobber canvas to 1x1!
    canvasRect = makeRect(0, 0, 0, 0);
    harness.trigger([canvas]);
    expect(canvas.width).toBe(480);
    expect(canvas.height).toBe(240);

    stopProbe();
  });

  test("SceneMount reports height pre-paint in useLayoutEffect, defers resize layout() to Phase 2, and ignores hidden 0px collapse", async () => {
    const env = installJsdomDom(`<div id="root"></div>`);
    const harness = installResizeHarness();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { SceneMount } = await import("../src/apps/scene/panels");
    const { SceneStore } = await import("../src/apps/scene/store");

    let boxHeight = 140;
    const origRect = HTMLElement.prototype.getBoundingClientRect;
    HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("cmux-app-scene-mount")) return makeRect(0, 0, 300, boxHeight);
      return origRect.call(this);
    };

    const reported: number[] = [];
    const store = new SceneStore();
    store.setStatus({ state: "ready" });
    const mounted = {
      panel: { id: "p", title: "P" },
      store,
      dispatch: () => {},
      reload: () => {},
      layout: (h: number) => reported.push(h),
      resolveAsset: () => undefined,
    };

    const mount = document.getElementById("root")!;
    let root: Root | undefined;
    cleanup = () => {
      if (root) act(() => root!.unmount());
      HTMLElement.prototype.getBoundingClientRect = origRect;
      env.restore();
    };

    act(() => {
      root = createRoot(mount);
      root.render(<SceneMount mounted={mounted as never} />);
    });

    const boxEl = mount.querySelector(".cmux-app-scene-mount")!;
    expect(reported).toEqual([140]);

    const probe = document.createElement("div");
    document.body.appendChild(probe);
    let reportedCountInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      reportedCountInPhase1 = reported.length;
    });

    // Resize to 220 -> layout() must NOT fire during Phase 1!
    boxHeight = 220;
    harness.trigger([boxEl, probe]);
    expect(reportedCountInPhase1).toBe(1);
    expect(reported).toEqual([140, 220]);

    // Hidden-page 0-height collapse must be ignored while hidden and caught up on reveal.
    Object.defineProperty(document, "hidden", { value: true, configurable: true });
    Object.defineProperty(document, "visibilityState", { value: "hidden", configurable: true });
    document.dispatchEvent(new window.Event("visibilitychange"));
    boxHeight = 0;
    harness.trigger([boxEl]);
    expect(reported).toEqual([140, 220]);

    Object.defineProperty(document, "hidden", { value: false, configurable: true });
    Object.defineProperty(document, "visibilityState", { value: "visible", configurable: true });
    boxHeight = 260;
    document.dispatchEvent(new window.Event("visibilitychange"));
    expect(reported).toEqual([140, 220, 260]);

    // Genuine visible 0-height (e.g. scene reset to empty) MUST reach layout(0).
    boxHeight = 0;
    harness.trigger([boxEl]);
    expect(reported).toEqual([140, 220, 260, 0]);

    stopProbe();
  });
});
