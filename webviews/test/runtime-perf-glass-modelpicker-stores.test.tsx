// l10n-allow-file: unit test fixtures for shared ResizeObserver consolidation and parked-tab wake parity.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { subscribePageVisibilityWake } = await importWithDom(() => import("../src/ui/pageVisibilityWake"));
const { pageFocused } = await importWithDom(() => import("../src/ui/featureTips/controller"));
const { attachSeeThroughBlur } = await importWithDom(() => import("../src/ui/glass/seeThroughBlur"));

describe("subscribePageVisibilityWake and parked-tab parity", () => {
  test("fires on raw visibilitychange wakes (even while visible) and on data-cmux-page-hidden toggles without double-firing", async () => {
    const dom = new JSDOM("<!doctype html>");
    const { window } = dom;
    const doc = window.document;
    try {
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      let wakes = 0;
      const stop = subscribePageVisibilityWake(() => {
        wakes += 1;
      }, doc);

      // Raw visibilitychange wake while visibilityState stays "visible" fires once.
      doc.dispatchEvent(new window.Event("visibilitychange"));
      expect(wakes).toBe(1);

      // Parking via data-cmux-page-hidden fires once.
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      expect(wakes).toBe(2);

      // Unparking via attribute removal fires once.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(wakes).toBe(3);

      stop();
      doc.dispatchEvent(new window.Event("visibilitychange"));
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      expect(wakes).toBe(3);
    } finally {
      window.close();
    }
  });

  test("featureTips pageFocused returns false when parked via data-cmux-page-hidden even if focused", () => {
    const dom = new JSDOM("<!doctype html>");
    const { window } = dom;
    const doc = window.document;
    try {
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      doc.hasFocus = () => true;
      expect(pageFocused(doc)).toBe(true);

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      expect(pageFocused(doc)).toBe(false);

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      expect(pageFocused(doc)).toBe(true);
    } finally {
      window.close();
    }
  });
});

describe("seeThroughBlur shares one per-window ResizeObserver across multiple glass surfaces", () => {
  test("mounting two frosted surfaces allocates only 1 ResizeObserver and releases all targets on cleanup", async () => {
    const dom = new JSDOM("<!doctype html><html data-cmux-see-through><body></body></html>", {
      pretendToBeVisual: true,
    });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    let roInstances = 0;
    const observed = new Set<Element>();
    class CountingRO {
      constructor(readonly cb: ResizeObserverCallback) {
        roInstances += 1;
      }
      observe(target: Element) {
        observed.add(target);
      }
      unobserve(target: Element) {
        observed.delete(target);
      }
      disconnect() {
        observed.clear();
      }
    }
    Object.defineProperty(window, "CSS", { value: { supports: () => false }, configurable: true });
    (window as unknown as { ResizeObserver: unknown }).ResizeObserver = CountingRO;
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Node: window.Node,
      Element: window.Element,
      MutationObserver: window.MutationObserver,
      ResizeObserver: CountingRO,
      getComputedStyle: window.getComputedStyle.bind(window),
      requestAnimationFrame: (cb: FrameRequestCallback) => window.setTimeout(() => cb(0), 0),
      cancelAnimationFrame: (id: number) => window.clearTimeout(id),
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);
    try {
      const parent = window.document.createElement("div");
      const surfA = window.document.createElement("div");
      const surfB = window.document.createElement("div");
      parent.append(surfA, surfB);
      window.document.body.append(parent);

      const stopA = attachSeeThroughBlur(surfA, () => []);
      const stopB = attachSeeThroughBlur(surfB, () => []);

      expect(roInstances).toBe(1);
      expect(observed.has(surfA)).toBe(true);
      expect(observed.has(surfB)).toBe(true);

      stopA();
      stopB();
      expect(observed.size).toBe(0);
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });
});
