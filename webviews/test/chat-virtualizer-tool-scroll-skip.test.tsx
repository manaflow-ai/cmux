import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act, useImperativeHandle, useRef, type Ref } from "react";
import { createRoot, type Root } from "react-dom/client";
import { resizeObservers } from "./support/resizeObservers";
import { installJsdomScroller } from "./support/jsdomScroller";
import { teardownDom } from "./support/domTeardown";
import { useChatVirtualizer, type ChatVirtualizerHandle } from "../src/ui/useChatVirtualizer";
import type { AcpmuxActivity, AcpmuxRow } from "../src/agent-session/acpmux/model";

type Probe = { handle: ChatVirtualizerHandle; scroller: HTMLDivElement | null; rows: HTMLElement[] };

function Harness({
  probe,
  drawn,
  estimates,
  gaps,
  height = 180,
}: {
  probe: Ref<Probe>;
  drawn: number[];
  estimates: number[];
  gaps?: number[];
  height?: number;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const rows = useRef<HTMLElement[]>([]);
  const handle = useChatVirtualizer({
    count: drawn.length,
    getScrollElement: () => scroller.current,
    estimateSize: (index) => estimates[index] ?? 60,
    getItemGap: gaps ? (index) => gaps[index] ?? 0 : undefined,
    itemGapToken: gaps,
    getItemKey: (index) => `row-${index}`,
    measureElement: (element) => drawn[Number(element.getAttribute("data-index"))] ?? 60,
    followOnAppend: false,
    scrollEndThreshold: -1,
    overscan: 2,
    paddingStart: 0,
    paddingEnd: 0,
    initialRect: { width: 600, height },
  });
  useImperativeHandle(probe, () => ({ handle, scroller: scroller.current, rows: rows.current }));
  return (
    <div ref={scroller} style={{ height, overflow: "auto" }}>
      <div style={{ height: handle.totalSize, position: "relative" }}>
        {drawn.map((_, index) => (
          <article
            key={index}
            data-index={index}
            ref={(node) => {
              if (node) rows.current[index] = node;
            }}
          />
        ))}
      </div>
    </div>
  );
}

describe("useChatVirtualizer.invalidateItemEstimates", () => {
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "IS_REACT_ACT_ENVIRONMENT",
    "HTMLElement",
    "Element",
    "Node",
    "Event",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ] as const;
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
  let dom: JSDOM;
  let root: Root | undefined;

  beforeAll(() => {
    dom = new JSDOM("<!doctype html><div id=root></div>", { pretendToBeVisual: true, url: "https://cmux.test/" });
    Object.assign(scope, {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      IS_REACT_ACT_ENVIRONMENT: true,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      Node: dom.window.Node,
      Event: dom.window.Event,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
      cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    });
  });

  afterAll(async () => {
    act(() => root?.unmount());
    root = undefined;
    await teardownDom(saved, { window: dom.window });
  });

  test("refreshes uncached offscreen estimates without poisoning itemSizeCache so first-time trackpad scroll compensates", () => {
    const estimates = [60, 60, 60, 60, 60, 60, 60, 60];
    const drawn = [220, 60, 60, 60, 60, 60, 60, 60];
    const probe: { current: Probe | null } = { current: null };
    const { ResizeObserver, observers } = resizeObservers();
    const original = Object.getOwnPropertyDescriptor(window, "ResizeObserver");
    Object.defineProperty(window, "ResizeObserver", { configurable: true, value: ResizeObserver });
    try {
      root = createRoot(document.getElementById("root")!);
      act(() => root!.render(<Harness probe={probe} drawn={drawn} estimates={estimates} />));
      const { handle, scroller, rows } = probe.current!;
      const element = scroller!;
      Object.defineProperties(element, { clientHeight: { value: 180 }, scrollHeight: { value: 1200 } });

      // Measure rows 1..7, leaving row 0 offscreen/unmeasured at its initial estimate (60px).
      act(() => {
        for (let i = 1; i < rows.length; i += 1) handle.api.measureElement(rows[i]!);
        element.scrollTop = 260;
        element.dispatchEvent(new window.Event("scroll"));
        handle.api.syncOffset(260);
      });
      expect(handle.api.hasCachedSize(0)).toBe(false);

      // Simulate roughAbove refine or offscreen tool-call estimate update: row 0 estimate 60 -> 90.
      estimates[0] = 90;
      act(() => {
        handle.api.invalidateItemEstimates([{ index: 0, evict: true }]);
      });
      // Layout sees the refined 90px estimate, while itemSizeCache remains unpoisoned!
      expect(handle.api.getMeasurements()[0]!.size).toBe(90);
      expect(handle.api.hasCachedSize(0)).toBe(false);

      // Start active trackpad scroll upward (260 -> 210), mount row 0 into overscan above viewport.
      act(() => {
        element.dispatchEvent(new window.Event("wheel"));
        element.scrollTop = 210;
        element.dispatchEvent(new window.Event("scroll"));
      });
      act(() => {
        handle.api.measureElement(rows[0]!);
      });
      const deliver = observers.get(rows[0]!);
      expect(deliver).toBeDefined();

      // Momentum ticks scrollTop to 180 before ResizeObserver delivers row 0's real 220px height (+130px).
      element.scrollTop = 180;
      act(() => {
        deliver!([{ target: rows[0]! }]);
      });

      expect(handle.api.getMeasurements()[0]!.size).toBe(220);
      // Compensated from live momentum offset 180 + (220 - 90) = 310 (zero 130px skip!).
      expect(element.scrollTop).toBe(310);
    } finally {
      act(() => root?.unmount());
      root = undefined;
      if (original) Object.defineProperty(window, "ResizeObserver", original);
      else Reflect.deleteProperty(window, "ResizeObserver");
    }
  });

  test("evict=true clears stale offscreen DOM size while evict=false preserves GapSyncHolder-updated DOM size", () => {
    const estimates = [60, 60, 60, 60];
    const drawn = [140, 60, 60, 60];
    let gaps = [0, 0, 0, 0];
    const probe: { current: Probe | null } = { current: null };
    root = createRoot(document.getElementById("root")!);
    try {
      act(() => root!.render(<Harness probe={probe} drawn={drawn} estimates={estimates} gaps={gaps} />));
      const { handle } = probe.current!;
      // Seed row 0 as a previously measured offscreen row (body 140 + gap 0 = 140).
      act(() => {
        handle.api.refreshItemSizes([{ index: 0, size: 140 }]);
      });
      expect(handle.api.hasCachedSize(0)).toBe(true);
      expect(handle.api.getMeasurements()[0]!.size).toBe(140);

      // Gap-only update (0 -> 20) with evict=false must preserve the measured 140px body (140 + 20 = 160).
      gaps = [20, 0, 0, 0];
      act(() => root!.render(<Harness probe={probe} drawn={drawn} estimates={estimates} gaps={gaps} />));
      act(() => {
        handle.api.invalidateItemEstimates([{ index: 0, evict: false }]);
      });
      expect(handle.api.hasCachedSize(0)).toBe(true);
      expect(handle.api.getMeasurements()[0]!.size).toBe(160);

      // Body estimate change (60 -> 110) with evict=true must evict stale 160 and use estimate+gap (130).
      estimates[0] = 110;
      act(() => {
        handle.api.invalidateItemEstimates([{ index: 0, evict: true }]);
      });
      expect(handle.api.hasCachedSize(0)).toBe(false);
      expect(handle.api.getMeasurements()[0]!.size).toBe(130);
    } finally {
      act(() => root?.unmount());
      root = undefined;
    }
  });
});

function placedTopOf(node: HTMLElement): number {
  const m = /translateY\(([0-9.-]+)px\)/.exec(node.style.transform);
  if (m) return Number(m[1]);
  const top = Number.parseFloat(node.style.top);
  return Number.isFinite(top) ? top : Number.NaN;
}

function makeToolCall(id: string, title: string): AcpmuxActivity {
  return {
    kind: "tool",
    text: title,
    tool: {
      id,
      kind: "execute",
      title,
      status: "completed",
      command: `echo ${title}`,
    },
  };
}

function makeActivityRow(id: string, count: number, version = 1): AcpmuxRow {
  return {
    id,
    kind: "activity",
    version,
    foldRun: true,
    runOpen: true,
    items: Array.from({ length: count }, (_, i) => makeToolCall(`${id}-c-${i}`, `cmd ${i}`)),
  } as AcpmuxRow;
}

function makeReplyRow(id: string, text: string, version = 1): AcpmuxRow {
  return { id, kind: "assistant", text, version } as AcpmuxRow;
}

describe("TanStackTranscript offscreen tool-call recalculation and trackpad scroll stability", () => {
  async function mountTranscriptHarness(initialRows: AcpmuxRow[], realHeightByRowId: Map<string, number>) {
    const dom = new JSDOM("<!doctype html><body></body>", {
      url: "http://localhost/",
      pretendToBeVisual: true,
      virtualConsole: new VirtualConsole(),
    });
    const scope = globalThis as Record<string, unknown>;
    const { ResizeObserver, observers } = resizeObservers();
    Object.defineProperty(dom.window, "ResizeObserver", { configurable: true, value: ResizeObserver });
    let rafSeq = 0;
    const rafQueue = new Map<number, FrameRequestCallback>();
    const requestFrame = (cb: FrameRequestCallback) => {
      const id = ++rafSeq;
      rafQueue.set(id, cb);
      return id;
    };
    const cancelFrame = (id: number) => {
      rafQueue.delete(id);
    };
    dom.window.requestAnimationFrame = requestFrame;
    dom.window.cancelAnimationFrame = cancelFrame;

    // Intercept timers inside the harness so scroll-end debounces and post-paint refines settle
    // deterministically with zero wall-clock sleeps (passes check:fixed-waits).
    let timerSeq = 0;
    const pendingTimers = new Map<number, () => void>();
    const realSetTimeout = globalThis.setTimeout;
    const scheduleTimer = ((cb: TimerHandler, _ms?: number, ...args: unknown[]) => {
      const id = ++timerSeq;
      pendingTimers.set(id, () => {
        if (typeof cb === "function") cb(...args);
      });
      return id;
    }) as unknown as typeof setTimeout;
    const cancelTimer = ((id: number) => {
      pendingTimers.delete(id);
    }) as unknown as typeof clearTimeout;
    dom.window.setTimeout = scheduleTimer;
    dom.window.clearTimeout = cancelTimer;

    const replacements: Record<string, unknown> = {
      window: dom.window,
      document: dom.window.document,
      navigator: dom.window.navigator,
      localStorage: dom.window.localStorage,
      HTMLElement: dom.window.HTMLElement,
      Element: dom.window.Element,
      customElements: dom.window.customElements,
      Node: dom.window.Node,
      MutationObserver: dom.window.MutationObserver,
      IntersectionObserver: class {
        observe() {}
        unobserve() {}
        disconnect() {}
      },
      ResizeObserver,
      getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
      requestAnimationFrame: requestFrame,
      cancelAnimationFrame: cancelFrame,
      setTimeout: scheduleTimer,
      clearTimeout: cancelTimer,
      IS_REACT_ACT_ENVIRONMENT: true,
    };
    for (const key of Object.getOwnPropertyNames(dom.window)) {
      if (/^(HTML|SVG|CSS|Shadow|Document|Mutation|WheelEvent|KeyboardEvent)/.test(key) && !(key in scope)) {
        replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
      }
    }
    const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
    Object.assign(scope, replacements);

    const VIEWPORT = 400;
    const proto = dom.window.HTMLElement.prototype;
    Object.defineProperty(proto, "clientWidth", { configurable: true, get: () => 760 });
    installJsdomScroller(dom.window as never, () => VIEWPORT);

    const box = (h: number) =>
      ({ left: 0, top: 0, width: 760, height: h, right: 760, bottom: h, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
    proto.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-scroll")) return box(VIEWPORT);
      if (this.classList.contains("acpmux-row")) {
        const rowId = this.getAttribute("data-row-id") ?? "";
        return box(realHeightByRowId.get(rowId) ?? 48);
      }
      return box(0);
    };
    proto.getClientRects = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-row")) {
        const rowId = this.getAttribute("data-row-id") ?? "";
        return [box(realHeightByRowId.get(rowId) ?? 48)] as unknown as DOMRectList;
      }
      return [] as unknown as DOMRectList;
    };

    const { VirtualTranscript } = await import("../src/agent-session/acpmux/VirtualTranscript");
    const stage = dom.window.document.createElement("div");
    dom.window.document.body.append(stage);
    const root = createRoot(stage);
    const expanded = new Set<string>();
    const sid = `agy-scroll-skip-${Math.random().toString(36).slice(2)}`;
    const render = async (rows: AcpmuxRow[]) => {
      await act(async () => {
        root.render(
          <VirtualTranscript
            rows={rows}
            sessionId={sid}
            expanded={expanded}
            onToggleActivity={() => {}}
            working={false}
          />,
        );
      });
    };

    const settle = async () => {
      for (let pass = 0; pass < 8; pass += 1) {
        const frames = [...rafQueue.entries()];
        rafQueue.clear();
        const timers = [...pendingTimers.entries()];
        pendingTimers.clear();
        if (frames.length === 0 && timers.length === 0) break;
        await act(async () => {
          for (const [, cb] of frames) cb(performance.now());
          for (const [, cb] of timers) cb();
          await new Promise<void>((resolve) => realSetTimeout(resolve, 0));
        });
      }
    };

    await render(initialRows);
    await settle();

    const scroller = stage.querySelector<HTMLDivElement>(".acpmux-scroll")!;
    expect(scroller).not.toBeNull();

    return {
      dom,
      stage,
      root,
      scroller,
      observers,
      render,
      settle,
      cleanup: async () => {
        await act(async () => {
          root.unmount();
        });
        await teardownDom(saved, { window: dom.window });
      },
    };
  }

  test("offscreen tool-call recalculation above the viewport shifts scrollTop once, never twice", async () => {
    const realHeights = new Map<string, number>();
    const rows: AcpmuxRow[] = Array.from({ length: 60 }, (_, i) => {
      const id = `r-${i}`;
      realHeights.set(id, 60);
      if (i === 5) return makeActivityRow(id, 1, 1);
      return makeReplyRow(id, `Reply row ${i}`);
    });

    const h = await mountTranscriptHarness(rows, realHeights);
    try {
      const { scroller, render } = h;
      const midTop = Math.floor(scroller.scrollTop * 0.55);
      await act(async () => {
        scroller.dispatchEvent(new h.dom.window.WheelEvent("wheel", { deltaY: -200, bubbles: true }));
        scroller.scrollTop = midTop;
        scroller.dispatchEvent(new h.dom.window.Event("scroll"));
      });
      await h.settle();
      expect(scroller.querySelector(`[data-row-id="r-5"]`) === null).toBe(true);

      const visibleBefore = [...scroller.querySelectorAll<HTMLElement>("article.acpmux-row")].find((node) => {
        const top = placedTopOf(node);
        return Number.isFinite(top) && top >= scroller.scrollTop;
      });
      expect(visibleBefore).toBeDefined();
      const anchorId = visibleBefore!.getAttribute("data-row-id")!;
      const startOf = (id: string) => {
        const node = scroller.querySelector<HTMLElement>(`article.acpmux-row[data-row-id="${id}"]`);
        return node ? placedTopOf(node) : Number.NaN;
      };
      const screenYBefore = startOf(anchorId) - scroller.scrollTop;

      // Offscreen tool row r-5 recalculates (grows from 1 call to 6 calls -> estimated height grows).
      const nextRows = rows.slice();
      nextRows[5] = makeActivityRow("r-5", 6, 2);
      await render(nextRows);
      await h.settle();

      const screenYAfter = startOf(anchorId) - scroller.scrollTop;
      // The anchor row must stay at the exact same visual screen Y (0px double-shift drift!).
      expect(Math.abs(screenYAfter - screenYBefore)).toBeLessThanOrEqual(2);
    } finally {
      await h.cleanup();
    }
  });

  test("offscreen tool-call recalculation does not poison itemSizeCache when later scrolling up to it", async () => {
    const realHeights = new Map<string, number>();
    const rows: AcpmuxRow[] = Array.from({ length: 60 }, (_, i) => {
      const id = `r-${i}`;
      realHeights.set(id, i === 18 ? 48 : 60);
      if (i === 18) return makeActivityRow(id, 1, 1);
      return makeReplyRow(id, `Reply row ${i}`);
    });

    const h = await mountTranscriptHarness(rows, realHeights);
    try {
      const { scroller, render } = h;
      // 1. Scroll up so r-18 mounts and gets DOM-measured into itemSizeCache at 48px.
      await act(async () => {
        scroller.dispatchEvent(new h.dom.window.WheelEvent("wheel", { deltaY: -400, bubbles: true }));
        scroller.scrollTop = 900;
        scroller.dispatchEvent(new h.dom.window.Event("scroll"));
      });
      await h.settle();
      expect(scroller.querySelector(`[data-row-id="r-18"]`) !== null).toBe(true);

      // 2. Scroll down to the bottom so r-18 unmounts (offscreen).
      await act(async () => {
        scroller.dispatchEvent(new h.dom.window.WheelEvent("wheel", { deltaY: 800, bubbles: true }));
        scroller.scrollTop = scroller.scrollHeight;
        scroller.dispatchEvent(new h.dom.window.Event("scroll"));
      });
      await h.settle();
      expect(scroller.querySelector(`[data-row-id="r-18"]`) === null).toBe(true);

      // 3. While r-18 is offscreen, r-18 recalculates (1 -> 6 calls, real DOM height 360px)
      //    in the SAME commit as a tail append (rows.length 60 -> 61).
      realHeights.set("r-18", 360);
      const nextRows = rows.slice();
      nextRows[18] = makeActivityRow("r-18", 6, 2);
      nextRows.push(makeReplyRow("r-60", "New tail reply", 1));
      await render(nextRows);
      await h.settle();

      // 4. Step upward until right before r-18 enters overscan, settle, then trackpad-scroll up
      //    so r-18 enters overscan above the viewport while isScrolling=true.
      let probeTop = Math.max(0, scroller.scrollHeight - 600);
      while (probeTop > 400) {
        await act(async () => {
          scroller.dispatchEvent(new h.dom.window.WheelEvent("wheel", { deltaY: -120, bubbles: true }));
          scroller.scrollTop = probeTop;
          scroller.dispatchEvent(new h.dom.window.Event("scroll"));
        });
        await h.settle();
        const firstIdx = Number(
          scroller.querySelector<HTMLElement>("article.acpmux-row")?.getAttribute("data-index") ?? "999",
        );
        if (firstIdx <= 21) break;
        probeTop -= 200;
      }
      expect(scroller.querySelector(`[data-row-id="r-18"]`) === null).toBe(true);

      const writes: Array<{ top: number; src: string }> = [];
      const desc = Object.getOwnPropertyDescriptor(h.dom.window.HTMLElement.prototype, "scrollTop")!;
      Object.defineProperty(scroller, "scrollTop", {
        configurable: true,
        get: () => desc.get!.call(scroller),
        set: (v: number) => {
          writes.push({
            top: v,
            src: (new Error().stack ?? "")
              .split("\n")
              .slice(2, 5)
              .map((l) => l.trim())
              .join(" <- "),
          });
          desc.set!.call(scroller, v);
        },
      });

      const wheelStep = 280;
      await act(async () => {
        scroller.dispatchEvent(new h.dom.window.WheelEvent("wheel", { deltaY: -wheelStep, bubbles: true }));
        scroller.scrollTop = Math.max(0, scroller.scrollTop - wheelStep);
        scroller.dispatchEvent(new h.dom.window.Event("scroll"));
      });
      await act(async () => {
        await Promise.resolve();
        await Promise.resolve();
      });

      const r18 = scroller.querySelector<HTMLElement>(`[data-row-id="r-18"]`);
      expect(r18 !== null).toBe(true);
      expect(placedTopOf(r18!)).toBeLessThan(scroller.scrollTop);
      // Because r-18's stale 48px entry was evicted (not kept or overwritten with an estimate),
      // useChatVirtualizer's first-time above-fold rule MUST compensate synchronously on mount!
      const virtualizerWrites = writes.filter((w) => w.src.includes("useChatVirtualizer.ts"));
      expect(virtualizerWrites.length).toBeGreaterThan(0);
    } finally {
      await h.cleanup();
    }
  });
});
