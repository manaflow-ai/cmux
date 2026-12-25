// l10n-allow-file: test fixture strings, not shipped UI.
// Wave 36 120Hz frame-time & allocation regression tests covering:
// - Shared ResizeObserver hub consolidation across scrollMotion, composerScrollLane.flashThumbOnLength,
//   useMoreBelow, useHeaderFold, useTimelineWindow, and useCardSize (with zero leaked targets on cleanup)
// - glass-host self-contained single ResizeObserver across N attached surfaces (O(N) -> 1) + zero JSON.stringify per frame
// - useTimelineWindow O(log N) binary-search windowing accuracy on 2,000 rows
// - flashThumbOnLength & useHeaderFold initial-delivery correctness when elements are already on the shared hub
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import type { GlassSurface } from "../src/glass-host/index";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

let dom: JSDOM;
let win: JSDOM["window"];
let saved: Array<readonly [string, boolean, unknown]>;
let activeRoot: Root | undefined;

let nextFrameId = 1;
const queuedFrames = new Map<number, FrameRequestCallback>();

function flushFrames(now = 16): number {
  const batch = [...queuedFrames.entries()];
  queuedFrames.clear();
  for (const [, cb] of batch) cb(now);
  return batch.length;
}

interface CountingROInstance {
  readonly observed: Set<Element>;
  readonly callback: ResizeObserverCallback;
  disconnected: boolean;
  fire(entries: ResizeObserverEntry[]): void;
}

function installCountingResizeObserver() {
  const active: CountingROInstance[] = [];
  class TestResizeObserver {
    readonly observed = new Set<Element>();
    readonly callback: ResizeObserverCallback;
    disconnected = false;

    constructor(callback: ResizeObserverCallback) {
      this.callback = callback;
      active.push(this);
    }

    observe(target: Element) {
      this.observed.add(target);
    }

    unobserve(target: Element) {
      this.observed.delete(target);
    }

    disconnect() {
      this.disconnected = true;
      this.observed.clear();
    }

    fire(entries: ResizeObserverEntry[]) {
      this.callback(entries, this as unknown as ResizeObserver);
    }
  }
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: TestResizeObserver });
  scope.ResizeObserver = TestResizeObserver;
  return {
    ctor: TestResizeObserver as unknown as typeof ResizeObserver,
    active,
    get instances() {
      return active.length;
    },
  };
}

function makeResizeEntry(target: Element, width: number, height: number): ResizeObserverEntry {
  return {
    target,
    contentRect: {
      x: 0,
      y: 0,
      width,
      height,
      top: 0,
      right: width,
      bottom: height,
      left: 0,
      toJSON: () => ({}),
    } as DOMRectReadOnly,
    borderBoxSize: [{ inlineSize: width, blockSize: height }],
    contentBoxSize: [{ inlineSize: width, blockSize: height }],
    devicePixelContentBoxSize: [{ inlineSize: width, blockSize: height }],
  };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
  win = dom.window;
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [win.Range.prototype, win.Element.prototype] as unknown as Array<Record<string, unknown>>) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  const elProto = win.Element.prototype as unknown as Record<string, unknown>;
  elProto.scrollIntoView ??= () => {};
  elProto.getAnimations ??= () => [];

  const raf = (cb: FrameRequestCallback) => {
    const id = nextFrameId++;
    queuedFrames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    queuedFrames.delete(id);
  };
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, value: raf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, value: caf });

  const DefaultRO = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: DefaultRO });

  const domKeys = [
    "customElements",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLButtonElement",
    "Element",
    "Node",
    "Text",
    "Event",
    "CustomEvent",
    "MouseEvent",
    "KeyboardEvent",
    "FocusEvent",
    "Range",
    "MutationObserver",
    "DOMRect",
    "DOMRectReadOnly",
  ] as const;
  const globals: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    ResizeObserver: DefaultRO,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
  };
  for (const key of domKeys) {
    const val = (win as unknown as Record<string, unknown>)[key];
    if (val !== undefined) globals[key] = val;
  }
  saved = Object.keys(globals).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, globals);
});

afterEach(() => {
  if (activeRoot) {
    act(() => {
      activeRoot!.unmount();
    });
    activeRoot = undefined;
  }
  queuedFrames.clear();
  win.document.body.innerHTML = "<div id=root></div>";
});

afterAll(async () => {
  await teardownDom(saved, { window: win });
});

describe("Wave 36 120Hz perf & allocation regressions", () => {
  test("6 Wave 36 ResizeObserver surfaces share 1 native hub and release every target on cleanup", async () => {
    const ro = installCountingResizeObserver();
    const { sharedResizeObserverTargetCount } = await import("../src/ui/sharedResizeObserver");
    const { animateScroll, stopScroll } = await import("../src/agent-session/acpmux/threadMinimap/scrollMotion");
    const { flashThumbOnLength } = await import("../src/agent-session/acpmux/composerScrollLane");
    const { useMoreBelow } = await import("../src/agent-session/acpmux/conversation/moreBelow");
    const { useHeaderFold } = await import("../src/agent-session/acpmux/header/headerOverflow");
    const { useTimelineWindow } = await import("../src/pages/home-channels/useTimelineWindow");
    const { useCardSize } = await import("../src/pages/server-cards/host");

    // 1. threadMinimap/scrollMotion glideTo
    const scroller = win.document.createElement("div");
    Object.defineProperties(scroller, {
      clientHeight: { configurable: true, get: () => 400 },
      scrollHeight: { configurable: true, get: () => 2000 },
    });
    win.document.body.appendChild(scroller);
    animateScroll(scroller, () => 600, 180, [0.2, 0, 0, 1]);
    const stopGlide = () => stopScroll(scroller);

    // 2. composerScrollLane.flashThumbOnLength
    const field = win.document.createElement("div");
    const inner = win.document.createElement("div");
    field.appendChild(inner);
    win.document.body.appendChild(field);
    const stopThumb = flashThumbOnLength(field);

    // 3, 4, 5, 6: useMoreBelow + useHeaderFold + useTimelineWindow + useCardSize
    const fakeClient = {
      call: async () => undefined,
      subscribe: async () => () => {},
    };
    const rows = [
      { key: "r1", estimate: 50 },
      { key: "r2", estimate: 50 },
    ];
    function Harness() {
      const moreRef = useMoreBelow<HTMLDivElement>("content");
      const toolsRef = useRef<HTMLDivElement | null>(null);
      useHeaderFold(toolsRef, ["terminal", "browser"]);
      const timeline = useTimelineWindow(rows, "c1");
      const cardRef = useRef<HTMLDivElement | null>(null);
      useCardSize(fakeClient as never, "server-panel", cardRef);
      return createElement(
        "div",
        null,
        createElement("div", { ref: moreRef }, createElement("code", null, "output")),
        createElement(
          "div",
          { className: "acpmux-header" },
          createElement("div", { className: "acpmux-header-row" }, createElement("div", { ref: toolsRef })),
        ),
        createElement(
          "div",
          { ref: timeline.scroller },
          timeline.items.map((item) =>
            createElement("div", { key: item.key, "data-key": item.key, ref: timeline.measure }, item.key),
          ),
        ),
        createElement("div", { ref: cardRef }, "card"),
      );
    }

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    try {
      act(() => {
        activeRoot!.render(createElement(Harness));
      });

      // All 6 surfaces share 1 native ResizeObserver hub.
      expect(ro.instances).toBe(1);
      expect(sharedResizeObserverTargetCount(ro.ctor)).toBeGreaterThanOrEqual(8);
    } finally {
      stopGlide();
      stopThumb();
      if (activeRoot) {
        act(() => {
          activeRoot!.unmount();
        });
        activeRoot = undefined;
      }
    }

    // Every single target (including scrollMotion & useTimelineWindow) is released on cleanup.
    expect(sharedResizeObserverTargetCount(ro.ctor)).toBe(0);
    expect(ro.active[0]?.disconnected).toBe(true);
  });

  test("glass-host consolidates N attached surfaces onto 1 ResizeObserver and performs 0 JSON.stringify calls", async () => {
    const ro = installCountingResizeObserver();
    const { createGlassHost } = await import("../src/glass-host/index");

    const reports: Array<Array<{ id: string; left: number; right: number }>> = [];
    const origStringify = JSON.stringify;
    let stringifyCalls = 0;
    JSON.stringify = ((...args: Parameters<typeof JSON.stringify>) => {
      stringifyCalls += 1;
      return origStringify(...args);
    }) as typeof JSON.stringify;

    const host = createGlassHost({
      view: win as never,
      transport: async (surfaces) => {
        reports.push(surfaces.map((s) => ({ id: s.id, left: s.left, right: s.right })));
      },
    });

    try {
      let shift = 0;
      const elements: HTMLElement[] = [];
      const surfaces: GlassSurface[] = [];
      for (let i = 0; i < 5; i += 1) {
        const el = win.document.createElement("div");
        const base = i * 40;
        el.getBoundingClientRect = () =>
          ({
            left: base + shift,
            top: 10,
            right: base + shift + 80,
            bottom: 50,
            width: 80,
            height: 40,
            x: base + shift,
            y: 10,
            toJSON: () => ({}),
          }) as DOMRect;
        win.document.body.appendChild(el);
        elements.push(el);
        surfaces.push(host.attach(el, { level: "popover" }));
      }
      // Also attach a second surface to elements[0] to verify element refcounting.
      const duplicateSurface = host.attach(elements[0]!, { level: "menu" });

      // Flush initial microtask + steady-state frames.
      await Promise.resolve();
      for (let i = 0; i < 5; i += 1) flushFrames();

      // Before Wave 36: 6 separate ResizeObserver instances (1 per attach()).
      // After Wave 36: 1 shared ResizeObserver on the GlassHost!
      expect(ro.instances).toBe(1);
      expect(ro.active[0]!.observed.size).toBe(5);
      expect(reports.length).toBe(1);
      expect(reports[0]!.length).toBe(6);

      // Closing duplicateSurface keeps elements[0] observed because surfaces[0] still references it.
      duplicateSurface.close();
      expect(ro.active[0]!.observed.has(elements[0]!)).toBe(true);

      // Move all surfaces and notify the single observer.
      shift = 25;
      ro.active[0]!.fire([makeResizeEntry(elements[0]!, 80, 40)]);
      for (let i = 0; i < 5; i += 1) flushFrames();
      expect(reports.at(-1)![0]!.left).toBe(25);

      // Close all remaining surfaces -> observer disconnects cleanly.
      for (const s of surfaces) s.close();
      expect(ro.active[0]!.observed.size).toBe(0);
      expect(ro.active[0]!.disconnected).toBe(true);

      // Zero JSON.stringify allocations across all reports & steady-state frames.
      expect(stringifyCalls).toBe(0);
    } finally {
      host.destroy();
      JSON.stringify = origStringify;
    }
  });

  test("useTimelineWindow binary-searches 2,000 rows accurately and updates totals on shared resize", async () => {
    const ro = installCountingResizeObserver();
    const { useTimelineWindow } = await import("../src/pages/home-channels/useTimelineWindow");

    const rows = Array.from({ length: 2000 }, (_, i) => ({
      key: `row-${i}`,
      estimate: 40 + (i % 5) * 10,
    }));
    let latestItems: Array<{ index: number; key: string; start: number }> = [];
    let latestTotal = 0;
    let scrollerEl: HTMLDivElement | null = null;

    function TimelineHarness() {
      const tw = useTimelineWindow(rows, "conv-big");
      latestItems = tw.items;
      latestTotal = tw.total;
      return createElement(
        "div",
        {
          onScroll: () => {
            tw.onScroll();
          },
          ref: (el: HTMLDivElement | null) => {
            tw.scroller.current = el;
            scrollerEl = el;
            if (el) {
              Object.defineProperty(el, "clientHeight", { configurable: true, value: 600 });
            }
          },
        },
        tw.items.map((item) =>
          createElement(
            "div",
            {
              key: item.key,
              "data-key": item.key,
              ref: tw.measure,
            },
            item.key,
          ),
        ),
      );
    }

    const host = win.document.getElementById("root")!;
    activeRoot = createRoot(host);
    act(() => {
      activeRoot!.render(createElement(TimelineHarness));
    });

    // Scroll into the middle of the 2,000-row list.
    expect(scrollerEl).not.toBeNull();
    scrollerEl!.scrollTop = 45000;
    act(() => {
      scrollerEl!.dispatchEvent(new win.Event("scroll"));
      flushFrames();
    });

    // Verify binary-searched window matches exact linear bounds [scrollTop - 800, scrollTop + 600 + 800].
    const from = 45000 - 800;
    const to = 45000 + 600 + 800;
    let y = 0;
    const expectedKeys: string[] = [];
    for (const r of rows) {
      const end = y + r.estimate;
      if (end >= from && y <= to) expectedKeys.push(r.key);
      y = end;
    }
    expect(latestItems.map((i) => i.key)).toEqual(expectedKeys);
    expect(latestItems[0]!.index).toBeGreaterThan(700);
    const liveObservers = ro.active.filter((inst) => !inst.disconnected);
    expect(liveObservers.length).toBe(1);

    // Resize the first visible row via the shared hub and verify total updates by the delta.
    const totalBefore = latestTotal;
    const firstVisibleRowEl = host.querySelector(`[data-key="${latestItems[0]!.key}"]`);
    expect(firstVisibleRowEl).not.toBeNull();
    const firstRowEstimate = rows[latestItems[0]!.index]!.estimate;
    act(() => {
      liveObservers[0]!.fire([makeResizeEntry(firstVisibleRowEl!, 500, firstRowEstimate + 35)]);
    });
    expect(latestTotal).toBe(totalBefore + 35);
  });

  test("flashThumbOnLength does not swallow the first resize when field already delivered initial resize on the shared hub", async () => {
    const ro = installCountingResizeObserver();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { flashThumbOnLength } = await import("../src/agent-session/acpmux/composerScrollLane");
    const { SCROLLING_ATTRIBUTE } = await import("../src/scrollers");

    const field = win.document.createElement("div");
    let scrollHeight = 40;
    Object.defineProperties(field, {
      scrollHeight: { configurable: true, get: () => scrollHeight },
      clientHeight: { configurable: true, get: () => 40 },
    });
    win.document.body.appendChild(field);

    // Another subscriber (e.g. fieldGrowth) already observed `field` and received its initial delivery.
    const stopOther = observeElementResize(field, () => {});
    ro.active[0]!.fire([makeResizeEntry(field, 400, 40)]);

    const stopThumb = flashThumbOnLength(field);
    try {
      expect(ro.instances).toBe(1);
      expect(field.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(false);

      // First real growth past cap must immediately mark scrolling instead of being swallowed as "initial".
      scrollHeight = 120;
      ro.active[0]!.fire([makeResizeEntry(field, 400, 40)]);
      expect(field.hasAttribute(SCROLLING_ATTRIBUTE)).toBe(true);
    } finally {
      stopThumb();
      stopOther();
    }
  });

  test("useHeaderFold measures on rAF when both header and row already delivered initial resize on the shared hub", async () => {
    const ro = installCountingResizeObserver();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { useHeaderFold } = await import("../src/agent-session/acpmux/header/headerOverflow");

    const header = win.document.createElement("div");
    header.className = "acpmux-header";
    Object.defineProperty(header, "clientWidth", { configurable: true, get: () => 180 });
    const row = win.document.createElement("div");
    row.className = "acpmux-header-row";
    row.getBoundingClientRect = () => new win.DOMRect(0, 0, 260, 32);
    header.appendChild(row);
    win.document.body.appendChild(header);

    // Both header and row already received initial deliveries on the shared hub.
    const stopHeader = observeElementResize(header, () => {});
    const stopRow = observeElementResize(row, () => {});
    ro.active[0]!.fire([makeResizeEntry(header, 180, 32), makeResizeEntry(row, 260, 32)]);

    const folds: number[] = [];
    function FoldHarness() {
      const toolsRef = useRef<HTMLDivElement | null>(null);
      const folded = useHeaderFold(toolsRef, ["terminal", "browser", "splitDown", "more"]);
      folds.push(folded);
      return createElement("div", { ref: toolsRef });
    }

    activeRoot = createRoot(row);
    try {
      act(() => {
        activeRoot!.render(createElement(FoldHarness));
      });
      // No synchronous layout read on mount; rAF fallback runs measure() without waiting for another RO event.
      expect(queuedFrames.size).toBeGreaterThanOrEqual(1);
      act(() => {
        flushFrames();
      });
      expect(folds.at(-1)).toBeGreaterThan(0);
      expect(ro.instances).toBe(1);
    } finally {
      act(() => {
        activeRoot!.unmount();
      });
      activeRoot = undefined;
      stopHeader();
      stopRow();
    }
  });
});
