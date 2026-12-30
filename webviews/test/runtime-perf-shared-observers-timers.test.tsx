// l10n-allow-file: unit test fixtures for shared observer consolidation and parked-tab timer/glide pausing.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { PAGE_HIDDEN_ATTRIBUTE } from "../src/ui/spinnerClock";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { AutoRetryLoop } = await importWithDom(() => import("../src/agent-session/acpmux/autoRetry"));
const { useTraySeen } = await importWithDom(() => import("../src/agent-session/acpmux/subagents/traySeen"));
const { watchToastAvoidance } = await importWithDom(() => import("../src/agent-session/acpmux/toastAvoidance"));
const { settlePopup } = await importWithDom(() => import("../src/ui/popupSettle"));
const { createNoticeQueue, NoticeStack } = await importWithDom(() => import("../src/ui/NoticeStack"));
const { animateScrollBy } = await importWithDom(() => import("../src/agent-session/acpmux/threadMinimap/scrollMotion"));

describe("shared observer consolidation and parked-tab visibility parity", () => {
  test("settlePopup and watchToastAvoidance share one per-window ResizeObserver and diff dock children without disconnect churn", async () => {
    const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    let roInstances = 0;
    let disconnectCalls = 0;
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
        disconnectCalls += 1;
        observed.clear();
      }
    }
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
      const dockParent = window.document.createElement("div");
      const dock = window.document.createElement("div");
      const childA = window.document.createElement("div");
      const childB = window.document.createElement("div");
      dock.append(childA);
      dockParent.append(dock);
      const popup = window.document.createElement("div");
      window.document.body.append(dockParent, popup);

      const stopToast = watchToastAvoidance(dock, () => {});
      const stopPopup = settlePopup(popup);

      expect(roInstances).toBe(1);
      expect(observed.has(dock)).toBe(true);
      expect(observed.has(childA)).toBe(true);
      expect(observed.has(popup)).toBe(true);

      // Adding a dock child incrementally observes it without disconnecting existing targets.
      dock.append(childB);
      await Promise.resolve();
      expect(disconnectCalls).toBe(0);
      expect(observed.has(childB)).toBe(true);

      stopToast();
      stopPopup();
      expect(observed.size).toBe(0);
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });

  test("useTraySeen shares one IntersectionObserver and reports unseen when parked via data-cmux-page-hidden", async () => {
    const dom = new JSDOM("<!doctype html><body><div id=root></div></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    let ioInstances = 0;
    class CountingIO {
      constructor(readonly cb: IntersectionObserverCallback) {
        ioInstances += 1;
      }
      observe() {}
      unobserve() {}
      disconnect() {}
      takeRecords() {
        return [];
      }
    }
    (window as unknown as { IntersectionObserver: unknown }).IntersectionObserver = CountingIO;
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Node: window.Node,
      Element: window.Element,
      MutationObserver: window.MutationObserver,
      IntersectionObserver: CountingIO,
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);
    try {
      Object.defineProperty(window.document, "visibilityState", { configurable: true, get: () => "visible" });
      window.document.hasFocus = () => true;

      const seenA: boolean[] = [];
      const seenB: boolean[] = [];
      function Probe({ onSeen }: { onSeen: (seen: boolean) => void }) {
        const ref = useRef<HTMLDivElement>(null);
        useTraySeen(ref, true, onSeen);
        return <div ref={ref} />;
      }

      const root = createRoot(window.document.getElementById("root")!);
      await act(async () =>
        root.render(
          <>
            <Probe onSeen={(v) => seenA.push(v)} />
            <Probe onSeen={(v) => seenB.push(v)} />
          </>,
        ),
      );
      expect(ioInstances).toBe(1);
      expect(seenA.at(-1)).toBe(true);
      expect(seenB.at(-1)).toBe(true);

      window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await act(async () => {
        await Promise.resolve();
      });
      expect(seenA.at(-1)).toBe(false);
      expect(seenB.at(-1)).toBe(false);

      window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await act(async () => {
        await Promise.resolve();
      });
      expect(seenA.at(-1)).toBe(true);
      expect(seenB.at(-1)).toBe(true);

      await act(async () => root.unmount());
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });

  test("AutoRetryLoop and NoticeStack pause timers while parked via data-cmux-page-hidden", async () => {
    const dom = new JSDOM("<!doctype html><body><div id=root></div></body>", { pretendToBeVisual: true });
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
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);
    try {
      Object.defineProperty(window.document, "visibilityState", { configurable: true, get: () => "visible" });

      // AutoRetryLoop: defaultVisible() returns false while data-cmux-page-hidden is set.
      window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      let retried = 0;
      let retryTimersArmed = 0;
      const realSetTimeout = globalThis.setTimeout;
      globalThis.setTimeout = ((...args: Parameters<typeof setTimeout>) => {
        retryTimersArmed += 1;
        return realSetTimeout(...args);
      }) as typeof setTimeout;
      const loop = new AutoRetryLoop(
        () => {
          retried += 1;
        },
        {
          firstMs: 1,
          maxMs: 5,
          random: () => 0.5,
          afterPaint: (run) => {
            run();
            return () => {};
          },
        },
      );
      try {
        loop.fail();
      } finally {
        globalThis.setTimeout = realSetTimeout;
      }
      expect(retryTimersArmed).toBe(0);
      expect(retried).toBe(0);

      window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      loop.wake();
      expect(retried).toBe(1);
      loop.dispose();

      // NoticeStack: arms no dismiss timer while parked, and arms once unparked.
      let armed = 0;
      const queue = createNoticeQueue();
      queue.show({ id: "saved", message: "Saved" });
      window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      const root = createRoot(window.document.getElementById("root")!);
      await act(async () =>
        root.render(
          <NoticeStack
            queue={queue}
            dismissLabel="Dismiss"
            arm={() => {
              armed += 1;
              return () => {};
            }}
          />,
        ),
      );
      expect(armed).toBe(0);

      window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
      await act(async () => {
        await Promise.resolve();
      });
      expect(armed).toBeGreaterThan(0);

      await act(async () => root.unmount());
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });

  test("animateScrollBy wheel glide cancels immediately when parked via data-cmux-page-hidden", async () => {
    const dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
    const { window } = dom;
    const scope = globalThis as Record<string, unknown>;
    const frames = new Map<number, FrameRequestCallback>();
    let nextId = 0;
    const globals = {
      window,
      document: window.document,
      navigator: window.navigator,
      HTMLElement: window.HTMLElement,
      Node: window.Node,
      Element: window.Element,
      MutationObserver: window.MutationObserver,
      requestAnimationFrame: (cb: FrameRequestCallback) => {
        const id = ++nextId;
        frames.set(id, cb);
        return id;
      },
      cancelAnimationFrame: (id: number) => {
        frames.delete(id);
      },
    };
    const saved = Object.keys(globals).map((k) => [k, k in scope, scope[k]] as const);
    Object.assign(scope, globals);
    try {
      Object.defineProperty(window.document, "visibilityState", { configurable: true, get: () => "visible" });
      const scroller = window.document.createElement("div");
      Object.defineProperties(scroller, {
        clientHeight: { value: 400 },
        scrollHeight: { value: 2000 },
      });
      window.document.body.append(scroller);

      let cancelled = false;
      animateScrollBy(scroller, 600, 200, [0, 0, 1, 1], false, () => {
        cancelled = true;
      });
      expect(frames.size).toBe(1);
      expect(cancelled).toBe(false);

      window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "");
      await Promise.resolve();
      expect(cancelled).toBe(true);
      expect(frames.size).toBe(0);
    } finally {
      await teardownDom(saved, { scope });
      window.close();
    }
  });
});
