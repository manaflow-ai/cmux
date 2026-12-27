// l10n-allow-file: unit test fixtures for runtime webview rAF & forced-layout optimizations.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  Event: dom.window.Event,
  MutationObserver: dom.window.MutationObserver,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { act } = await import("react");
const { createRoot } = await import("react-dom/client");
const { useBesideStack } = await import("../src/agent-session/acpmux/conversation/useBesideStack");
const {
  SCROLLER_FADE_ATTRIBUTE,
  SCROLLING_ATTRIBUTE,
  SHOWN_SCROLLER_ATTRIBUTE,
  followShownScrollerFade,
  installScrollerProximity,
} = await import("../src/scrollers");
const { PAGE_HIDDEN_ATTRIBUTE, installSpinnerClock, setLoopPhase } = await import("../src/ui/spinnerClock");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

describe("Runtime perf: useBesideStack, scrollers, and spinnerClock", () => {
  test("useBesideStack coalesces streaming dock mutations to 1 rAF, ignores non-layout ancestor attrs, and pauses while hidden", async () => {
    const rafQueue = new Map<number, FrameRequestCallback>();
    let nextRafId = 1;
    let rafCalls = 0;
    const origRaf = scope.requestAnimationFrame;
    const origCancelRaf = scope.cancelAnimationFrame;
    const origGetCS = scope.getComputedStyle;
    const origWinRaf = dom.window.requestAnimationFrame;
    const origWinCancelRaf = dom.window.cancelAnimationFrame;

    const fakeRaf = (cb: FrameRequestCallback) => {
      rafCalls += 1;
      const id = nextRafId++;
      rafQueue.set(id, cb);
      return id;
    };
    const fakeCancelRaf = (id: number) => {
      rafQueue.delete(id);
    };
    const flushRaf = (now = performance.now()) => {
      const entries = [...rafQueue.entries()];
      rafQueue.clear();
      for (const [, cb] of entries) cb(now);
    };

    let computedStyleCalls = 0;
    const countingGetCS = ((el: Element, pseudo?: string | null) => {
      computedStyleCalls += 1;
      return (origGetCS as typeof window.getComputedStyle)(el, pseudo);
    }) as typeof window.getComputedStyle;

    scope.requestAnimationFrame = fakeRaf;
    scope.cancelAnimationFrame = fakeCancelRaf;
    scope.getComputedStyle = countingGetCS;
    dom.window.requestAnimationFrame = fakeRaf;
    dom.window.cancelAnimationFrame = fakeCancelRaf;

    const shell = dom.window.document.createElement("div");
    const scroller = dom.window.document.createElement("div");
    const dock = dom.window.document.createElement("div");
    const composerBox = dom.window.document.createElement("div");
    composerBox.className = "acpmux-composer-box";
    const tray = dom.window.document.createElement("div");
    tray.className = "acpmux-running-tray";
    dock.append(tray, composerBox);
    shell.append(scroller, dock);
    dom.window.document.body.append(shell);

    const makeRect = (top: number, height: number): DOMRect =>
      ({
        left: 16,
        top,
        right: 684,
        bottom: top + height,
        width: 668,
        height,
        x: 16,
        y: top,
        toJSON() {},
      }) as DOMRect;
    scroller.getBoundingClientRect = () => makeRect(0, 600);
    dock.getBoundingClientRect = () => makeRect(460, 140);
    composerBox.getBoundingClientRect = () => makeRect(500, 96);
    tray.getBoundingClientRect = () => makeRect(460, 36);

    const host = dom.window.document.createElement("div");
    dom.window.document.body.append(host);
    const root = createRoot(host);
    const Harness = () => {
      useBesideStack(dock, { current: scroller }, "is-ghost");
      return null;
    };

    try {
      await act(async () => {
        root.render(<Harness />);
      });
      // Reset counters after initial synchronous layout-effect paint.
      computedStyleCalls = 0;
      rafCalls = 0;

      // Burst of 20 streaming dock child mutations + data-card mutations + transitionend events.
      for (let i = 0; i < 20; i += 1) {
        const badge = dom.window.document.createElement("div");
        badge.className = "acpmux-notice";
        dock.append(badge);
        badge.remove();
        tray.setAttribute("data-card", i % 2 === 0 ? "1" : "0");
        tray.dispatchEvent(new dom.window.Event("transitionend", { bubbles: true }));
      }
      await Promise.resolve();

      // Zero synchronous forced style reads inside MutationObserver microtasks; all coalesced to 1 rAF!
      expect(computedStyleCalls).toBe(0);
      expect(rafCalls).toBe(1);
      flushRaf();
      expect(computedStyleCalls).toBeGreaterThan(0);

      // Non-layout ancestor attributes (scrollbar thumb state, aria-busy) schedule 0 rAFs.
      rafCalls = 0;
      computedStyleCalls = 0;
      dom.window.document.documentElement.setAttribute("data-cmux-scrolling", "");
      dom.window.document.documentElement.setAttribute("data-cmux-scroller-fade", "");
      shell.setAttribute("aria-busy", "true");
      await Promise.resolve();
      expect(rafCalls).toBe(0);
      expect(computedStyleCalls).toBe(0);

      // Hidden page (data-cmux-page-hidden): mutations schedule 0 rAFs and 0 style reads,
      // then repaint once when shown again.
      dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      rafCalls = 0;
      computedStyleCalls = 0;
      for (let i = 0; i < 10; i += 1) {
        tray.setAttribute("data-card", `hidden-${i}`);
        shell.setAttribute("data-panel", `s-${i}`);
      }
      await Promise.resolve();
      expect(rafCalls).toBe(0);
      expect(computedStyleCalls).toBe(0);

      // Showing the page triggers a single catch-up rAF repaint.
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(rafCalls).toBe(1);
      flushRaf();
      expect(computedStyleCalls).toBeGreaterThan(0);
    } finally {
      dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      dom.window.document.documentElement.removeAttribute("data-cmux-scrolling");
      dom.window.document.documentElement.removeAttribute("data-cmux-scroller-fade");
      scope.requestAnimationFrame = origRaf;
      scope.cancelAnimationFrame = origCancelRaf;
      scope.getComputedStyle = origGetCS;
      dom.window.requestAnimationFrame = origWinRaf;
      dom.window.cancelAnimationFrame = origWinCancelRaf;
      await act(async () => root.unmount());
      host.remove();
      shell.remove();
    }
  });

  test("followShownScrollerFade skips rAF loops while hidden and avoids redundant --cmux-shown-scroller-near writes during scroll fades", async () => {
    const localDom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    try {
      const win = localDom.window;
      const doc = win.document;
      const rafQueue: FrameRequestCallback[] = [];
      let rafScheduled = 0;
      (win as any).requestAnimationFrame = (cb: FrameRequestCallback) => {
        rafScheduled += 1;
        rafQueue.push(cb);
        return rafScheduled;
      };
      (win as any).cancelAnimationFrame = () => {};
      const origGetCS = win.getComputedStyle.bind(win);
      (win as any).getComputedStyle = (el: Element) => {
        const base = origGetCS(el);
        return new Proxy(base, {
          get(target, prop) {
            if (prop === "getPropertyValue") {
              return (name: string) => {
                // motion-allow: synthetic test fixture CSS durations for followShownScrollerFade
                if (name === "--cmux-scroller-fade-in") return "120ms";
                // motion-allow: synthetic test fixture CSS durations for followShownScrollerFade
                if (name === "--cmux-scroller-fade-out") return "240ms";
                return target.getPropertyValue(name);
              };
            }
            return Reflect.get(target, prop);
          },
        });
      };

      doc.documentElement.setAttribute(SCROLLER_FADE_ATTRIBUTE, "");
      const scroller = doc.createElement("div");
      scroller.setAttribute(SHOWN_SCROLLER_ATTRIBUTE, "");
      doc.body.append(scroller);

      const writes: string[] = [];
      const origSetProp = scroller.style.setProperty.bind(scroller.style);
      scroller.style.setProperty = (name: string, value: string | null, priority?: string) => {
        writes.push(name);
        return origSetProp(name, value, priority);
      };

      const stop = followShownScrollerFade(scroller);

      // Hidden page: toggling SCROLLING_ATTRIBUTE settles immediately with 0 rAFs.
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      scroller.setAttribute(SCROLLING_ATTRIBUTE, "");
      await Promise.resolve();
      expect(rafScheduled).toBe(0);
      scroller.removeAttribute(SCROLLING_ATTRIBUTE);
      await Promise.resolve();
      expect(rafScheduled).toBe(0);

      // Visible page: scroll fade-in pins both channels once at fade start (so stylesheet resting rules
      // cannot bleed through on the non-animating channel), then only animates ink across rAF frames.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      writes.length = 0;
      scroller.setAttribute(SCROLLING_ATTRIBUTE, "");
      await Promise.resolve();
      expect(rafScheduled).toBe(1);
      // Step through 3 frames of the fade.
      rafQueue.shift()!(100);
      rafQueue.shift()!(140);
      rafQueue.shift()!(180);
      rafQueue.shift()!(250);
      expect(writes.filter((p) => p === "--cmux-shown-scroller-ink").length).toBeGreaterThan(1);
      expect(writes.filter((p) => p === "--cmux-shown-scroller-near").length).toBe(1);

      stop();
    } finally {
      localDom.window.close();
    }
  });

  test("installScrollerProximity skips rAF on hidden page and ignores unrelated observed descendants during scroll", () => {
    const localDom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    try {
      const win = localDom.window;
      const doc = win.document;
      const rafQueue: FrameRequestCallback[] = [];
      let rafScheduled = 0;
      (win as any).requestAnimationFrame = (cb: FrameRequestCallback) => {
        rafScheduled += 1;
        rafQueue.push(cb);
        return rafScheduled;
      };
      (win as any).cancelAnimationFrame = () => {};
      (win as any).MessageChannel = undefined;
      (win as any).ResizeObserver = class {
        observe() {}
        unobserve() {}
        disconnect() {}
      };

      const outer = doc.createElement("div");
      outer.setAttribute(SHOWN_SCROLLER_ATTRIBUTE, "");
      const codeBox = doc.createElement("div");
      codeBox.setAttribute(SHOWN_SCROLLER_ATTRIBUTE, "");
      const otherRow = doc.createElement("div");
      outer.append(codeBox, otherRow);
      doc.body.append(outer);

      for (const el of [outer, codeBox]) {
        Object.defineProperties(el, {
          scrollHeight: { configurable: true, get: () => 2000 },
          clientHeight: { configurable: true, get: () => 400 },
          scrollWidth: { configurable: true, get: () => 800 },
          clientWidth: { configurable: true, get: () => 800 },
          offsetWidth: { configurable: true, get: () => 808 },
          offsetHeight: { configurable: true, get: () => 400 },
        });
        el.getBoundingClientRect = () =>
          ({ left: 0, top: 0, right: 808, bottom: 400, width: 808, height: 400 }) as DOMRect;
      }
      const origGetCS = win.getComputedStyle.bind(win);
      (win as any).getComputedStyle = (el: Element) => {
        if (el === outer || el === codeBox) {
          return {
            overflowY: "scroll",
            overflowX: "hidden",
            borderLeftWidth: "0px",
            borderRightWidth: "0px",
            borderTopWidth: "0px",
            borderBottomWidth: "0px",
          } as unknown as CSSStyleDeclaration;
        }
        return origGetCS(el);
      };

      installScrollerProximity(doc as unknown as Document);

      // 1. Hover over codeBox so it enters `observed`.
      const moveCode = new win.Event("pointermove", { bubbles: true }) as any;
      moveCode.clientX = 200;
      moveCode.clientY = 100;
      moveCode.buttons = 0;
      moveCode.composedPath = () => [codeBox, outer, doc.body, doc.documentElement];
      codeBox.dispatchEvent(moveCode);
      while (rafQueue.length) rafQueue.shift()!(performance.now());

      // 2. Move pointer to otherRow (NOT over codeBox).
      const moveRow = new win.Event("pointermove", { bubbles: true }) as any;
      moveRow.clientX = 200;
      moveRow.clientY = 200;
      moveRow.buttons = 0;
      moveRow.composedPath = () => [otherRow, outer, doc.body, doc.documentElement];
      otherRow.dispatchEvent(moveRow);
      while (rafQueue.length) rafQueue.shift()!(performance.now());

      // 3. Streaming scrolls `outer`: `codeBox` is invalidated from laneCache, but it is NOT on pointer.path -> 0 rAFs!
      rafScheduled = 0;
      outer.dispatchEvent(new win.Event("scroll"));
      expect(rafScheduled).toBe(0);

      // 4. Hidden page: pointermove schedules 0 rAFs.
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const moveHidden = new win.Event("pointermove", { bubbles: true }) as any;
      moveHidden.clientX = 210;
      moveHidden.clientY = 210;
      moveHidden.buttons = 0;
      moveHidden.composedPath = () => [otherRow, outer, doc.body, doc.documentElement];
      otherRow.dispatchEvent(moveHidden);
      expect(rafScheduled).toBe(0);
    } finally {
      localDom.window.close();
    }
  });

  test("spinnerClock.setLoopPhase schedules 0 rAFs while page is hidden", () => {
    const localDom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    try {
      const win = localDom.window;
      const doc = win.document;
      let rafScheduled = 0;
      (win as any).requestAnimationFrame = () => {
        rafScheduled += 1;
        return rafScheduled;
      };
      doc.documentElement.style.setProperty("--cmux-shimmer-period", "2800ms");
      installSpinnerClock(doc as unknown as Document);

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const row = doc.createElement("div");
      doc.body.append(row);
      setLoopPhase(row);
      expect(rafScheduled).toBe(0);

      // Visible page schedules 1 rAF for alignment.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      setLoopPhase(row);
      expect(rafScheduled).toBe(1);
    } finally {
      localDom.window.close();
    }
  });

  test("installSpinnerClock realigns spinners when visibilityState returns from hidden to visible and guards PAGE_HIDDEN_ATTRIBUTE", async () => {
    const localDom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    try {
      const win = localDom.window;
      const doc = win.document;
      let visState: DocumentVisibilityState = "hidden";
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => visState });
      Object.defineProperty(doc, "hidden", { configurable: true, get: () => visState === "hidden" });

      let rafScheduled = 0;
      (win as any).requestAnimationFrame = () => {
        rafScheduled += 1;
        return rafScheduled;
      };
      const fakeAnimation = {
        animationName: "cmux-spin",
        startTime: 0 as number | null,
        effect: { getTiming: () => ({ duration: 2000, delay: 0 }), target: doc.body },
      };
      (doc as any).timeline = { currentTime: 5000 };
      Object.defineProperty(win.performance, "timeOrigin", { configurable: true, value: 1_700_000_000_250 });
      let getAnimationsCalls = 0;
      (doc as any).getAnimations = () => {
        getAnimationsCalls += 1;
        return [fakeAnimation];
      };

      doc.documentElement.style.setProperty("--cmux-shimmer-period", "2800ms");
      installSpinnerClock(doc as unknown as Document);

      // Mounted while visibilityState === "hidden": skips queueAlign rAF.
      const row = doc.createElement("div");
      doc.body.append(row);
      setLoopPhase(row);
      expect(rafScheduled).toBe(0);

      // Removing PAGE_HIDDEN_ATTRIBUTE while visibilityState is still "hidden" must NOT realign prematurely.
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(getAnimationsCalls).toBe(0);

      // Returning visibilityState to "visible" realigns spinners onto the shared clock.
      visState = "visible";
      doc.dispatchEvent(new win.Event("visibilitychange"));
      expect(getAnimationsCalls).toBe(1);
      // unixNow = 1_700_000_005_250; phase = 1250ms; startTime = 5000 - 1250 = 3750.
      expect(fakeAnimation.startTime).toBe(3750);
    } finally {
      localDom.window.close();
    }
  });
});
