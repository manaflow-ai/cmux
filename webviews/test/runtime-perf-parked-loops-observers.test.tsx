// l10n-allow-file: unit test fixtures for parked-tab loop pausing and shared observers.
import { describe, expect, setSystemTime, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { motionMode } = await importWithDom(() => import("../src/ui/motion/motionMode"));
const { DepthLayer } = await importWithDom(() => import("../src/ui/motion/DepthLayer"));
const { observeTileVisibility } = await importWithDom(() => import("../src/apps/scene/widgetVisibility"));
const { NewTabClock } = await importWithDom(() => import("../src/agent-session/acpmux/newtab/NewTabClock"));
const { toolForName } = await import("../src/agent-session/acpmux/toolNames");

describe("parked-tab data-cmux-page-hidden pauses motion, widgets, and NewTabClock timers", () => {
  test("motionMode returns none when data-cmux-page-hidden is set even while visibilityState is visible", () => {
    const dom = new JSDOM("<!doctype html>");
    const { window } = dom;
    const doc = window.document;
    try {
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      expect(motionMode(doc)).toBe("full");

      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      expect(motionMode(doc)).toBe("none");

      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      expect(motionMode(doc)).toBe("full");
    } finally {
      window.close();
    }
  });

  test("DepthLayer pauses drift on data-cmux-page-hidden and resumes on removal", async () => {
    const dom = new JSDOM("<!doctype html><body><div id=host></div></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Node: window.Node,
      Element: window.Element,
      MutationObserver: window.MutationObserver,
      getComputedStyle: window.getComputedStyle.bind(window),
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);
    try {
      Object.defineProperty(window.document, "visibilityState", { configurable: true, get: () => "visible" });
      const host = window.document.getElementById("host")!;
      const root = createRoot(host);
      await act(async () => root.render(<DepthLayer look="drift" />));
      const layer = host.querySelector<HTMLElement>(".ui-depth");
      expect(layer).not.toBeNull();
      expect(layer?.dataset.paused).toBeUndefined();

      window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await act(async () => {
        await Promise.resolve();
      });
      expect(layer?.dataset.paused).toBe("");

      window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await act(async () => {
        await Promise.resolve();
      });
      expect(layer?.dataset.paused).toBeUndefined();

      await act(async () => root.unmount());
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });

  test("observeTileVisibility shares 1 IntersectionObserver across tiles and pauses daemon ticks on data-cmux-page-hidden", async () => {
    const dom = new JSDOM("<!doctype html><body></body>");
    const { window } = dom;
    const doc = window.document;
    try {
      Object.defineProperty(doc, "visibilityState", { configurable: true, get: () => "visible" });
      let observerInstances = 0;
      const observed = new Set<Element>();
      class CountingIO {
        constructor(readonly cb: IntersectionObserverCallback) {
          observerInstances += 1;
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
        takeRecords() {
          return [];
        }
      }
      (window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = CountingIO;

      const statesA: boolean[] = [];
      const statesB: boolean[] = [];
      const elA = doc.createElement("div");
      const elB = doc.createElement("div");
      doc.body.append(elA, elB);

      const stopA = observeTileVisibility(elA, { setVisible: (v) => statesA.push(v) } as never);
      const stopB = observeTileVisibility(elB, { setVisible: (v) => statesB.push(v) } as never);

      // Shared hub: 1 IntersectionObserver across both widget tiles.
      expect(observerInstances).toBe(1);
      expect(observed.size).toBe(2);
      expect(statesA.at(-1)).toBe(true);
      expect(statesB.at(-1)).toBe(true);

      // Parking tab via data-cmux-page-hidden tells daemon both tiles are hidden.
      doc.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      expect(statesA.at(-1)).toBe(false);
      expect(statesB.at(-1)).toBe(false);

      // Returning restores visibility for both tiles.
      doc.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await Promise.resolve();
      expect(statesA.at(-1)).toBe(true);
      expect(statesB.at(-1)).toBe(true);

      stopA();
      stopB();
      expect(observed.size).toBe(0);
    } finally {
      window.close();
    }
  });

  test("NewTabClock clears its timer while parked via data-cmux-page-hidden and catches up immediately on reveal", async () => {
    const dom = new JSDOM("<!doctype html><body><div id=root></div></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    const activeTimers = new Set<ReturnType<typeof setTimeout>>();
    const origSetTimeout = globalThis.setTimeout;
    const origClearTimeout = globalThis.clearTimeout;
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Node: window.Node,
      Element: window.Element,
      MutationObserver: window.MutationObserver,
      IS_REACT_ACT_ENVIRONMENT: true,
      setTimeout: ((fn: (...args: unknown[]) => void, ms?: number, ...args: unknown[]) => {
        const id = origSetTimeout(fn, ms, ...args);
        activeTimers.add(id);
        return id;
      }) as typeof setTimeout,
      clearTimeout: ((id?: ReturnType<typeof setTimeout>) => {
        if (id !== undefined) activeTimers.delete(id);
        origClearTimeout(id);
      }) as typeof clearTimeout,
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);
    try {
      Object.defineProperty(window.document, "visibilityState", { configurable: true, get: () => "visible" });
      setSystemTime(new Date(2026, 10, 16, 9, 41, 5));
      const host = window.document.getElementById("root")!;
      const root = createRoot(host);
      await act(async () =>
        root.render(<NewTabClock font="rounded" weight="bold" color="text" date={false} locale="en-US" />),
      );
      expect(host.querySelector(".nt-clock-time")?.textContent).toBe("9:41");
      expect(activeTimers.size).toBe(1);

      // Park the New Tab page: pending minute timer is cancelled and no timer runs while parked.
      window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await act(async () => {
        await Promise.resolve();
      });
      expect(activeTimers.size).toBe(0);

      // Advance clock 12 minutes while parked, then reveal: catches up immediately and re-arms 1 timer.
      setSystemTime(new Date(2026, 10, 16, 9, 53, 5));
      window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await act(async () => {
        await Promise.resolve();
      });
      expect(host.querySelector(".nt-clock-time")?.textContent).toBe("9:53");
      expect(activeTimers.size).toBe(1);

      await act(async () => root.unmount());
      expect(activeTimers.size).toBe(0);
    } finally {
      setSystemTime();
      for (const id of activeTimers) origClearTimeout(id);
      await teardownDom(saved, { scope });
      window.close();
    }
  });

  test("toolForName static lookup tables preserve exact and case-insensitive resolution", () => {
    expect(toolForName("Read")).toBe("read");
    expect(toolForName("read")).toBe("read");
    expect(toolForName("  READ  ")).toBe("read");
    expect(toolForName("Bash")).toBe("shell");
    expect(toolForName("unknown_tool_xyz")).toBeUndefined();
  });
});
