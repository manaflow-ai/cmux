// A mounted chat row measured again after the size cache is cleared (a width, look or session change,
// TanStackTranscript.tsx `remeasureMounted`) takes its drawn height also while the list scrolls. TanStack's
// `measureElement` skips the resize then, and a row whose box does not change gets no ResizeObserver
// entry after it, so it kept its estimate: right after a send, an image prompt kept a far too short
// estimate and the rows after it drew over the image until the chat was opened again.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, startTransition, useImperativeHandle, useRef, type Ref } from "react";
import type { Root } from "react-dom/client";
import { resizeObservers } from "./support/resizeObservers";
import { teardownDom } from "./support/domTeardown";
import { useChatVirtualizer, type ChatVirtualizerHandle } from "../src/ui/useChatVirtualizer";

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

const ESTIMATE = 60;
/// What the page drew: the image prompt is much taller than its estimate.
const DRAWN = [420, 48];

type Probe = { handle: ChatVirtualizerHandle; scroller: HTMLDivElement | null; rows: HTMLElement[] };

function Harness({
  probe,
  drawn = DRAWN,
  height = 400,
  renderVirtualItems = false,
  getItemGap,
  suspend,
}: {
  probe: Ref<Probe>;
  drawn?: number[];
  height?: number;
  renderVirtualItems?: boolean;
  getItemGap?: (index: number) => number;
  suspend?: () => never;
}) {
  const scroller = useRef<HTMLDivElement>(null);
  const rows = useRef<HTMLElement[]>([]);
  const handle = useChatVirtualizer({
    count: drawn.length,
    getItemGap,
    getScrollElement: () => scroller.current,
    estimateSize: () => ESTIMATE,
    getItemKey: (index) => `row-${index}`,
    measureElement: (element) => drawn[Number(element.getAttribute("data-index"))] ?? ESTIMATE,
    followOnAppend: false,
    scrollEndThreshold: -1,
    overscan: 2,
    paddingStart: 0,
    paddingEnd: 0,
    initialRect: { width: 600, height },
  });
  useImperativeHandle(probe, () => ({ handle, scroller: scroller.current, rows: rows.current }));
  suspend?.();
  const rendered = renderVirtualItems ? handle.virtualItems.map(({ index }) => index) : drawn.map((_, index) => index);
  return (
    <div ref={scroller} style={{ height, overflow: "auto" }}>
      {rendered.map((index) => (
        <article
          key={index}
          data-index={index}
          ref={(node) => {
            if (node) rows.current[index] = node;
          }}
        />
      ))}
    </div>
  );
}

test("a re-measure after the size cache is cleared takes the drawn height while the list scrolls", async () => {
  const { createRoot } = await import("react-dom/client");
  const probe: { current: Probe | null } = { current: null };
  root = createRoot(document.getElementById("root")!);
  act(() => root!.render(<Harness probe={probe} />));
  const { handle, scroller, rows } = probe.current!;
  const api = handle.api;

  act(() => {
    for (const row of rows) api.measureElement(row);
  });
  expect(api.getMeasurements()[0]!.size).toBe(420);

  // The send's scroll: TanStack counts the list as scrolling until its scroll settles.
  act(() => {
    scroller!.scrollTop = 10;
    scroller!.dispatchEvent(new window.Event("scroll"));
  });

  // What the transcript did before: measureElement alone, mid-scroll, leaves the cleared row at its estimate.
  act(() => {
    api.measure();
    for (const row of rows) api.measureElement(row);
  });
  expect(api.getMeasurements()[0]!.size).toBe(ESTIMATE);

  act(() => {
    api.measure();
    for (const row of rows) api.remeasureElement(row);
  });
  const placed = api.getMeasurements();
  expect(placed[0]!.size).toBe(420);
  // The row after it starts under the whole image prompt, not inside it.
  expect(placed[1]!.start).toBe(placed[0]!.end);
});

test("jump-to-latest stays pinned when an offscreen row refreshes its size", async () => {
  const { createRoot } = await import("react-dom/client");
  const drawn = Array.from({ length: 30 }, () => 48);
  const probe: { current: Probe | null } = { current: null };
  act(() => root?.unmount());
  root = createRoot(document.getElementById("root")!);
  act(() => root!.render(<Harness probe={probe} drawn={drawn} height={120} renderVirtualItems />));
  const { handle, scroller } = probe.current!;
  const api = handle.api;
  const element = scroller!;

  act(() => {
    for (const row of probe.current!.rows.filter(Boolean)) api.measureElement(row);
    const target = Math.max(0, api.getTotalSize() - 120);
    element.scrollTop = target;
    element.dispatchEvent(new window.Event("scroll"));
    api.syncOffset(target);
  });
  const latest = element.scrollTop;
  expect(latest).toBeGreaterThan(0);
  const latestRow = element.querySelector('[data-index="29"]');
  expect(latestRow).not.toBeNull();
  expect(element.querySelector('[data-index="0"]')).toBeNull();

  // Native scroll anchoring has already carried the viewport down by the height delta. The
  // replacement must update placement without a second correction to that jump-to-latest offset.
  drawn[0] = 420;
  const nativeAdjustedLatest = latest + (drawn[0]! - 48);
  act(() => {
    element.scrollTop = nativeAdjustedLatest;
    element.dispatchEvent(new window.Event("scroll"));
    api.syncOffset(nativeAdjustedLatest);
    api.refreshItemSizes([{ index: 0, size: drawn[0]! }]);
  });

  expect(api.getMeasurements()[0]!.size).toBe(420);
  expect(api.getMeasurements()[1]!.start).toBe(420);
  expect(element.scrollTop).toBe(nativeAdjustedLatest);
  expect(element.querySelector('[data-index="29"]')).toBe(latestRow);
  expect([...element.querySelectorAll("article")].every((row) => row.getBoundingClientRect().height >= 0)).toBe(true);
});

test("a growing tool row records its size without fighting an active scroll", async () => {
  const { createRoot } = await import("react-dom/client");
  const drawn = [48, 48, 48, 48, 48, 48];
  const probe: { current: Probe | null } = { current: null };
  act(() => root?.unmount());
  root = createRoot(document.getElementById("root")!);
  act(() => root!.render(<Harness probe={probe} drawn={drawn} height={120} />));
  const { handle, scroller, rows } = probe.current!;
  const api = handle.api;

  act(() => {
    for (const row of rows) api.measureElement(row);
  });
  act(() => {
    scroller!.scrollTop = 120;
    scroller!.dispatchEvent(new window.Event("scroll"));
  });
  const before = scroller!.scrollTop;
  drawn[0] = 420;

  act(() => api.remeasureElement(rows[0]!));

  expect(scroller!.scrollTop).toBe(before);
  expect(api.getMeasurements()[0]!.size).toBe(420);
  expect(api.getMeasurements()[1]!.start).toBe(420);
});

test.each(["explicit", "observer"] as const)(
  "%s image remeasure before the wheel scroll event keeps the reader's moved offset",
  async (path) => {
    const { createRoot } = await import("react-dom/client");
    const drawn = Array.from({ length: 20 }, () => 48);
    const probe: { current: Probe | null } = { current: null };
    const { ResizeObserver, observers } = resizeObservers();
    act(() => root?.unmount());
    const original = Object.getOwnPropertyDescriptor(window, "ResizeObserver");
    Object.defineProperty(window, "ResizeObserver", { configurable: true, value: ResizeObserver });
    try {
      root = createRoot(document.getElementById("root")!);
      act(() => root!.render(<Harness probe={probe} drawn={drawn} height={120} />));
      const { handle, scroller, rows } = probe.current!;
      const api = handle.api;
      const element = scroller!;
      Object.defineProperties(element, { clientHeight: { value: 120 }, scrollHeight: { value: 3000 } });
      await act(async () => {
        for (const row of rows) api.measureElement(row);
        element.scrollTop = 120;
        api.syncOffset(120);
        await Promise.resolve();
      });
      const remeasure = () => {
        if (path === "explicit") api.remeasureElement(rows[0]!);
        else observers.get(rows[0]!)!([{ target: rows[0]! }]);
      };
      // The image becomes taller while the wheel input has moved the viewport but its scroll
      // event has yet to run. Neither explicit nor observer-driven measurement owns the wheel.
      await act(async () => {
        element.dispatchEvent(new window.WheelEvent("wheel", { deltaY: -20, bubbles: true }));
        element.scrollTop = 100;
        drawn[0] = 420;
        remeasure();
      });
      expect(element.scrollTop).toBe(100);
      expect(api.getMeasurements()[0]!.size).toBe(420);
      expect(api.getMeasurements()[1]!.start).toBe(420);
      // Even after the delayed native event, another image resize leaves the active scroll alone.
      await act(async () => {
        element.dispatchEvent(new window.Event("scroll"));
        drawn[0] = 460;
        remeasure();
      });
      expect(element.scrollTop).toBe(100);
      expect(api.getMeasurements()[1]!.start).toBe(460);
      // A decoded image can also shrink. The resized row now straddles the viewport's top.
      await act(async () => {
        drawn[0] = 380;
        remeasure();
      });
      expect(element.scrollTop).toBe(100);
      expect(api.getMeasurements()[1]!.start).toBe(380);
    } finally {
      act(() => root?.unmount());
      root = undefined;
      if (original) Object.defineProperty(window, "ResizeObserver", original);
      else Reflect.deleteProperty(window, "ResizeObserver");
    }
  },
);

test("after scrolling settles, only a resize fully above the viewport shifts the scroll position", async () => {
  const { createRoot } = await import("react-dom/client");
  const drawn = [48, 48, 48, 48, 48, 48];
  const probe: { current: Probe | null } = { current: null };
  act(() => root?.unmount());
  root = createRoot(document.getElementById("root")!);
  act(() => root!.render(<Harness probe={probe} drawn={drawn} height={120} />));
  const { handle, scroller, rows } = probe.current!;
  const api = handle.api;
  const element = scroller!;
  Object.defineProperties(element, { clientHeight: { value: 120 }, scrollHeight: { value: 600 } });

  act(() => {
    for (const row of rows) api.measureElement(row);
    element.scrollTop = 120;
    element.dispatchEvent(new window.Event("scroll"));
    api.syncOffset(120);
  });

  drawn[2] = 72;
  drawn[5] = 72;
  act(() => {
    api.remeasureElement(rows[2]!);
    api.remeasureElement(rows[5]!);
  });
  expect(element.scrollTop).toBe(120);

  drawn[0] = 72;
  act(() => api.remeasureElement(rows[0]!));
  expect(element.scrollTop).toBe(144);
});

test.each([0, 12])("visible reply growth preserves the %ipx gap before the observer returns", async (gap) => {
  const getItemGap = gap ? (index: number) => (index === 1 ? gap : 0) : undefined;
  const { createRoot } = await import("react-dom/client");
  const drawn = Array.from({ length: 8 }, () => ESTIMATE);
  const probe: { current: Probe | null } = { current: null };
  const { ResizeObserver, observers } = resizeObservers();
  act(() => root?.unmount());
  const original = Object.getOwnPropertyDescriptor(window, "ResizeObserver");
  Object.defineProperty(window, "ResizeObserver", { configurable: true, value: ResizeObserver });
  try {
    root = createRoot(document.getElementById("root")!);
    const props = { probe, drawn, height: 200, getItemGap };
    act(() => root!.render(<Harness {...props} />));
    const { handle, scroller, rows } = probe.current!;
    const element = scroller!;
    Object.defineProperties(element, { clientHeight: { value: 200 }, scrollHeight: { value: 600 } });
    await act(async () => {
      for (const row of rows) handle.api.measureElement(row);
      element.scrollTop = 50;
      element.dispatchEvent(new window.Event("scroll"));
      handle.api.syncOffset(50);
      await Promise.resolve();
    });
    const deliver = observers.get(rows[1]!)!;
    const nextTop = () => probe.current!.handle.virtualItems.find((item) => item.index === 3)!.start;
    expect(nextTop()).toBe(180 + gap);
    drawn[1] = 75;
    drawn[2] = 97;
    act(() => {
      deliver([{ target: rows[1]! }, { target: rows[2]! }]);
      // Check the committed placement before act flushes deferred renders.
      expect(nextTop()).toBe(232 + gap);
      expect(element.scrollTop).toBe(50);
    });
    // A pending render has installed new virtualizer options but cannot run its layout
    // effects. The mounted rows must still move before the browser paints.
    const pending = new Promise<never>(() => {});
    let attempted = false;
    const suspend = (): never => {
      attempted = true;
      throw pending;
    };
    await act(async () => {
      startTransition(() => root!.render(<Harness {...props} suspend={suspend} />));
    });
    expect(attempted).toBe(true);
    drawn[1] = 84;
    act(() => {
      deliver([{ target: rows[1]! }]);
      expect(nextTop()).toBe(241 + gap);
      expect(element.scrollTop).toBe(50);
    });
    drawn[7] = 102;
    act(() => {
      const before = probe.current;
      // An unchanged visible row and an offscreen resize can wait for the normal render.
      deliver([{ target: rows[1]! }, { target: rows[7]! }]);
      expect(probe.current).toBe(before);
    });
    expect(handle.api.getMeasurements()[7]!.size).toBe(102);
  } finally {
    act(() => root?.unmount());
    root = undefined;
    if (original) Object.defineProperty(window, "ResizeObserver", original);
    else Reflect.deleteProperty(window, "ResizeObserver");
  }
});

test("useChatVirtualizer forwards ResizeObserverEntry to measureElement and reuses cached size on ref re-attach", async () => {
  const { createRoot } = await import("react-dom/client");
  const { useChatVirtualizer } = await import("../src/ui/useChatVirtualizer");
  const original = Object.getOwnPropertyDescriptor(window, "ResizeObserver");
  const observersByTarget = new Map<Element, (entries: any[]) => void>();
  Object.defineProperty(window, "ResizeObserver", {
    configurable: true,
    value: class {
      private readonly cb: (entries: any[]) => void;
      constructor(cb: (entries: any[]) => void) {
        this.cb = cb;
      }
      observe(target: Element) {
        observersByTarget.set(target, this.cb);
      }
      unobserve(target: Element) {
        if (observersByTarget.get(target) === this.cb) observersByTarget.delete(target);
      }
      disconnect() {}
    },
  });
  const seenEntries: Array<ResizeObserverEntry | undefined> = [];
  let measureCalls = 0;
  let api: ReturnType<typeof useChatVirtualizer>["api"] | undefined;
  let scrollerEl: HTMLDivElement | null = null;
  let row0El: HTMLDivElement | null = null;
  function Mini() {
    const scrollerRef = useRef<HTMLDivElement | null>(null);
    const handle = useChatVirtualizer({
      count: 3,
      getScrollElement: () => scrollerRef.current,
      estimateSize: () => 48,
      getItemKey: (i) => `k-${i}`,
      measureElement: (_el, entry) => {
        measureCalls += 1;
        seenEntries.push(entry);
        return entry?.borderBoxSize?.[0]?.blockSize ?? 64;
      },
      followOnAppend: false,
      scrollEndThreshold: 32,
      overscan: 2,
      paddingStart: 0,
      paddingEnd: 0,
      initialRect: { width: 400, height: 200 },
    });
    api = handle.api;
    return (
      <div
        ref={(el) => {
          scrollerRef.current = el;
          scrollerEl = el;
        }}
      >
        <div
          data-index={0}
          ref={(el) => {
            row0El = el;
            handle.api.measureElement(el);
          }}
        />
      </div>
    );
  }
  try {
    act(() => root?.unmount());
    root = createRoot(document.getElementById("root")!);
    act(() => root!.render(<Mini />));
    expect(scrollerEl).not.toBeNull();
    expect(row0El).not.toBeNull();
    const callsAfterMount = measureCalls;
    // Re-attaching ref for an already-cached row must reuse itemSizeCache without calling measureElement.
    act(() => api!.measureElement(row0El));
    expect(measureCalls).toBe(callsAfterMount);
    // Delivering a ResizeObserver entry must forward the entry so borderBoxSize is used directly.
    const fakeEntry = { target: row0El!, borderBoxSize: [{ blockSize: 112, inlineSize: 400 }] };
    act(() => observersByTarget.get(row0El!)?.([fakeEntry]));
    expect(seenEntries.at(-1)).toBe(fakeEntry as unknown as ResizeObserverEntry);
    expect(api!.getMeasurements()[0]!.size).toBe(112);
  } finally {
    act(() => root?.unmount());
    root = undefined;
    if (original) Object.defineProperty(window, "ResizeObserver", original);
    else Reflect.deleteProperty(window, "ResizeObserver");
  }
});
