// l10n-allow-file: unit test for streaming text zero-FSL fast paths in TanStackTranscript, useChatVirtualizer, and snapshotCache.
import { afterEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { createRoot } from "react-dom/client";
import { Window } from "happy-dom";
import type { AcpmuxRow, AcpmuxSnapshot } from "../src/agent-session/acpmux/model";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

function setupDom() {
  (globalThis as Record<string, unknown>).IS_REACT_ACT_ENVIRONMENT = true;
  const win = new Window({ url: "http://localhost/" });
  const prev = new Map<string, PropertyDescriptor | undefined>();
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "HTMLDivElement",
    "Element",
    "Node",
    "Event",
    "CustomEvent",
    "WheelEvent",
    "MouseEvent",
    "PointerEvent",
    "KeyboardEvent",
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "CSS",
  ];
  for (const k of keys) {
    prev.set(k, Object.getOwnPropertyDescriptor(globalThis, k));
    if (k in win) {
      Object.defineProperty(globalThis, k, { configurable: true, writable: true, value: (win as any)[k] });
    }
  }

  let nextRaf = 1;
  let rafScheduledCount = 0;
  const rafMap = new Map<number, FrameRequestCallback>();
  const raf = (cb: FrameRequestCallback) => {
    rafScheduledCount += 1;
    const id = nextRaf++;
    rafMap.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    rafMap.delete(id);
  };
  (globalThis as any).requestAnimationFrame = raf;
  (globalThis as any).cancelAnimationFrame = caf;
  (win as any).requestAnimationFrame = raf;
  (win as any).cancelAnimationFrame = caf;

  const resizeObservers = new Map<Element, Set<(entries: any[]) => void>>();
  class FakeResizeObserver {
    private readonly cb: (entries: any[]) => void;
    constructor(cb: (entries: any[]) => void) {
      this.cb = cb;
    }
    observe(target: Element) {
      let set = resizeObservers.get(target);
      if (!set) {
        set = new Set();
        resizeObservers.set(target, set);
      }
      set.add(this.cb);
    }
    unobserve(target: Element) {
      resizeObservers.get(target)?.delete(this.cb);
    }
    disconnect() {
      for (const set of resizeObservers.values()) set.delete(this.cb);
    }
  }
  (globalThis as any).ResizeObserver = FakeResizeObserver;
  (win as any).ResizeObserver = FakeResizeObserver;

  const postPaintTasks: (() => void)[] = [];
  class FakeMessageChannel {
    port1 = { onmessage: null as (() => void) | null, close() {} };
    port2 = {
      postMessage: () => {
        const fn = this.port1.onmessage;
        if (fn) postPaintTasks.push(fn);
      },
    };
  }
  (win as any).MessageChannel = FakeMessageChannel;

  cleanups.push(() => {
    for (const [k, d] of prev) {
      if (d) Object.defineProperty(globalThis, k, d);
      else delete (globalThis as Record<string, unknown>)[k];
    }
    win.close();
  });

  const flushRaf = () => {
    const pending = [...rafMap.entries()];
    rafMap.clear();
    for (const [, cb] of pending) cb(performance.now());
  };
  const flushPostPaint = () => {
    const tasks = postPaintTasks.splice(0);
    for (const fn of tasks) fn();
  };
  const fireResize = (target: Element, blockSize: number, inlineSize = 800) => {
    const entry = {
      target,
      contentRect: { width: inlineSize, height: blockSize },
      borderBoxSize: [{ blockSize, inlineSize }],
    };
    for (const cb of [...(resizeObservers.get(target) ?? [])]) {
      cb([entry]);
    }
  };
  const resetRafCount = () => {
    rafScheduledCount = 0;
  };
  const getRafCount = () => rafScheduledCount;

  return { win, flushRaf, flushPostPaint, fireResize, resetRafCount, getRafCount };
}

function makeRows(count: number, tailText = "Streaming reply start"): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let i = 0; i < count - 1; i++) {
    rows.push({
      id: `row-${i}`,
      kind: i % 2 === 0 ? "user" : "assistant",
      text: `Message body ${i}`,
      version: 1,
      at: 1_700_000_000_000 + i * 1000,
    } as AcpmuxRow);
  }
  rows.push({
    id: `row-${count - 1}`,
    kind: "assistant",
    text: tailText,
    streaming: true,
    version: tailText.length,
    at: 1_700_000_000_000 + count * 1000,
  } as AcpmuxRow);
  return rows;
}

describe("useChatVirtualizer streaming zero-FSL fast paths", () => {
  test("skips readOffsetIn on ResizeObserver/refreshItemSizes without scroll input, runs it after wheel, and clears stuck pointerHeld on pointermove buttons=0", async () => {
    const { win, fireResize } = setupDom();
    const { useChatVirtualizer } = await import("../src/ui/useChatVirtualizer");
    const host = win.document.createElement("div") as unknown as HTMLDivElement;
    win.document.body.appendChild(host as any);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    let scrollerEl: HTMLDivElement | null = null;
    const rowEls = new Map<number, HTMLDivElement>();
    let api: ReturnType<typeof useChatVirtualizer>["api"] | undefined;

    function Harness() {
      const scrollerRef = useRef<HTMLDivElement | null>(null);
      const handle = useChatVirtualizer({
        count: 40,
        getScrollElement: () => scrollerRef.current,
        estimateSize: () => 80,
        getItemKey: (i) => `k-${i}`,
        measureElement: (_el, entry) => entry?.borderBoxSize?.[0]?.blockSize ?? 80,
        followOnAppend: false,
        scrollEndThreshold: -1,
        overscan: 2,
        paddingStart: 0,
        paddingEnd: 0,
        initialOffset: 1600,
        initialRect: { width: 600, height: 600 },
      });
      api = handle.api;
      return (
        <div
          ref={(el) => {
            scrollerRef.current = el;
            scrollerEl = el;
          }}
        >
          {handle.virtualItems.map((item) => (
            <div
              key={item.key}
              data-index={item.index}
              ref={(el) => {
                if (el) {
                  rowEls.set(item.index, el);
                  handle.api.measureElement(el);
                } else {
                  rowEls.delete(item.index);
                }
              }}
            />
          ))}
        </div>
      );
    }

    await act(async () => {
      root.render(<Harness />);
    });
    expect(scrollerEl).not.toBeNull();
    const el = scrollerEl!;

    let currentTop = 1600;
    let scrollTopReads = 0;
    let scrollHeightReads = 0;
    let clientHeightReads = 0;
    Object.defineProperties(el, {
      scrollTop: {
        configurable: true,
        get() {
          scrollTopReads += 1;
          return currentTop;
        },
        set(v: number) {
          currentTop = v;
        },
      },
      scrollHeight: {
        configurable: true,
        get() {
          scrollHeightReads += 1;
          return 3200;
        },
      },
      clientHeight: {
        configurable: true,
        get() {
          clientHeightReads += 1;
          return 600;
        },
      },
    });

    // Establish initial synced offset so `_lastElementOffset` is populated.
    await act(async () => {
      api!.syncOffset(1600);
    });
    // Pick a connected visible row (below scrollOffset=1600, i.e. index >= 20) so ResizeObserver
    // growth models a streaming tail without triggering above-viewport scroll-anchor adjustment.
    const mountedIndex = [...rowEls.keys()]
      .sort((a, b) => a - b)
      .find((idx) => idx >= 20 && rowEls.get(idx)?.isConnected)!;
    const mountedNode = rowEls.get(mountedIndex)!;
    expect(mountedNode?.isConnected).toBe(true);

    // An unchanged explicit measurement without input must also avoid a live offset read.
    scrollTopReads = 0;
    await act(async () => {
      api!.remeasureElement(mountedNode);
    });
    expect(scrollTopReads).toBe(0);

    // 1. Streaming ResizeObserver growth with NO user scroll input -> 0 scrollTop reads.
    scrollTopReads = 0;
    await act(async () => {
      fireResize(mountedNode, 100);
    });
    expect(scrollTopReads).toBe(0);

    // 2. refreshItemSizes with unchanged or offscreen sizes and NO user scroll input -> 0 scrollTop reads.
    scrollTopReads = 0;
    await act(async () => {
      api!.refreshItemSizes([{ index: 0, size: 80 }]);
      api!.refreshItemSizes([{ index: 0, size: 120 }]);
    });
    expect(scrollTopReads).toBe(0);

    // 3. Own-echo native scroll matching syncOffset with NO user scroll input -> 0 scrollHeight/clientHeight reads.
    scrollHeightReads = 0;
    clientHeightReads = 0;
    await act(async () => {
      el.dispatchEvent(new (win.Event as any)("scroll"));
    });
    expect(scrollHeightReads).toBe(0);
    expect(clientHeightReads).toBe(0);

    // 4. User wheel input moves scrollTop before its scroll event -> ResizeObserver batch reads scrollTop once.
    scrollTopReads = 0;
    await act(async () => {
      el.dispatchEvent(new (win.WheelEvent as any)("wheel", { deltaY: -80, bubbles: true }));
      currentTop = 1520;
      fireResize(mountedNode, 116);
    });
    expect(scrollTopReads).toBeGreaterThan(0);

    // Next ResizeObserver batch without new input -> 0 scrollTop reads again.
    scrollTopReads = 0;
    await act(async () => {
      fireResize(mountedNode, 132);
    });
    expect(scrollTopReads).toBe(0);

    // 5. Native scrollbar drag (pointerdown without pointerup) clears pointerHeldRef on pointermove buttons=0.
    await act(async () => {
      el.dispatchEvent(new (win.MouseEvent as any)("pointerdown", { bubbles: true, buttons: 1 }));
    });
    // While pointer is held, ResizeObserver reads scrollTop.
    scrollTopReads = 0;
    await act(async () => {
      fireResize(mountedNode, 140);
    });
    expect(scrollTopReads).toBeGreaterThan(0);

    // Release outside window -> next pointermove has buttons === 0 -> clears pointerHeldRef.
    await act(async () => {
      win.dispatchEvent(new (win.MouseEvent as any)("pointermove", { bubbles: true, buttons: 0 }));
    });
    scrollTopReads = 0;
    await act(async () => {
      fireResize(mountedNode, 148);
    });
    expect(scrollTopReads).toBe(0);
  });
});

describe("TanStackTranscript streaming zero-FSL fast paths", () => {
  test("streaming updates while following avoid forced layout in readTurnEnd, checkOlder, and initial-open effect, and own-echo scrolls skip checkAfterPaint rAF", async () => {
    const { win, flushRaf, fireResize, resetRafCount, getRafCount } = setupDom();
    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const host = win.document.createElement("div") as unknown as HTMLDivElement;
    win.document.body.appendChild(host as any);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as any;

    let olderCalls = 0;
    const onLoadOlder = async () => {
      olderCalls += 1;
    };

    const renderTranscript = async (rows: AcpmuxRow[], canLoadOlder: boolean) => {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={rows}
            sessionId="sess-stream"
            expanded={new Set()}
            showMinimap={false}
            canLoadOlder={canLoadOlder}
            historyFrom={100}
            onLoadOlder={onLoadOlder}
            onToggleActivity={() => {}}
            references={references}
          />,
        );
      });
    };

    await renderTranscript(makeRows(100, "Initial reply"), true);
    const scroller = host.querySelector(".acpmux-scroll") as HTMLDivElement | null;
    expect(scroller).not.toBeNull();
    const el = scroller!;

    let currentTop = 0;
    let clientHeightReads = 0;
    let scrollHeightReads = 0;
    let scrollTopReads = 0;
    Object.defineProperties(el, {
      clientHeight: {
        configurable: true,
        get() {
          clientHeightReads += 1;
          return 640;
        },
      },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: {
        configurable: true,
        get() {
          scrollHeightReads += 1;
          return 10000;
        },
      },
      scrollTop: {
        configurable: true,
        get() {
          scrollTopReads += 1;
          return currentTop;
        },
        set(v: number) {
          currentTop = v;
        },
      },
    });

    // Notify ResizeObserver so boxMeasured=true and initial positioning settles at bottom.
    await act(async () => {
      fireResize(el, 640, 900);
    });
    await renderTranscript(makeRows(100, "Initial reply settled"), true);
    act(() => flushRaf());

    // Stream 10 text chunks (same row count, same height, still following at bottom) with canLoadOlder=true.
    clientHeightReads = 0;
    scrollHeightReads = 0;
    scrollTopReads = 0;
    for (let i = 1; i <= 10; i++) {
      await renderTranscript(makeRows(100, `Initial reply settled token-${i}`), true);
    }
    expect(clientHeightReads).toBe(0);
    expect(scrollHeightReads).toBe(0);
    expect(scrollTopReads).toBe(0);

    // Same streaming loop with canLoadOlder=false -> 0 DOM layout reads as well.
    clientHeightReads = 0;
    scrollHeightReads = 0;
    scrollTopReads = 0;
    for (let i = 11; i <= 15; i++) {
      await renderTranscript(makeRows(100, `Initial reply settled token-${i}`), false);
    }
    expect(clientHeightReads).toBe(0);
    expect(scrollHeightReads).toBe(0);
    expect(scrollTopReads).toBe(0);

    // Own-echo scroll event (scrollTop matches last programmatic write) must NOT schedule checkAfterPaint rAF.
    resetRafCount();
    await act(async () => {
      el.dispatchEvent(new (win.Event as any)("scroll"));
    });
    expect(getRafCount()).toBe(0);

    // Genuine reader upward scroll to near top MUST still schedule checkAfterPaint rAF and call onLoadOlder.
    await renderTranscript(makeRows(100, "Initial reply settled token-15"), true);
    olderCalls = 0;
    resetRafCount();
    await act(async () => {
      el.dispatchEvent(new (win.WheelEvent as any)("wheel", { deltaY: -400, deltaMode: 0, bubbles: true }));
      currentTop = 10;
      el.dispatchEvent(new (win.Event as any)("scroll"));
    });
    expect(getRafCount()).toBeGreaterThan(0);
    expect(olderCalls).toBeGreaterThan(0);
  });

  test("late openAt still positions transcript after initial mount before reader interaction", async () => {
    const { win, flushRaf, fireResize } = setupDom();
    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const host = win.document.createElement("div") as unknown as HTMLDivElement;
    win.document.body.appendChild(host as any);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as any;
    const rows = makeRows(40, "Tail row");

    await act(async () => {
      root.render(
        <TanStackTranscript
          rows={rows}
          sessionId="sess-openat"
          expanded={new Set()}
          showMinimap={false}
          onToggleActivity={() => {}}
          references={references}
        />,
      );
    });
    const el = host.querySelector(".acpmux-scroll") as HTMLDivElement;
    expect(el).not.toBeNull();
    let currentTop = 0;
    Object.defineProperties(el, {
      clientHeight: { configurable: true, get: () => 640 },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: { configurable: true, get: () => 4000 },
      scrollTop: {
        configurable: true,
        get: () => currentTop,
        set(v: number) {
          currentTop = v;
        },
      },
    });
    await act(async () => {
      fireResize(el, 640, 900);
    });
    act(() => flushRaf());
    const topAtBottom = currentTop;
    expect(topAtBottom).toBeGreaterThan(1000);

    // Late openAt arrives after initial positioning with no reader interaction -> must move scrollTop to row-5.
    await act(async () => {
      root.render(
        <TanStackTranscript
          rows={rows}
          sessionId="sess-openat"
          openAt={{ rowId: "row-5", offset: 12 }}
          expanded={new Set()}
          showMinimap={false}
          onToggleActivity={() => {}}
          references={references}
        />,
      );
    });
    expect(currentTop).toBeLessThan(topAtBottom);
  });
});

describe("snapshotCache.savedSessions defensive guard", () => {
  test("returns empty array when sessions is missing or non-array", async () => {
    const { savedSessions } = await import("../src/agent-session/acpmux/snapshotCache");
    expect(savedSessions({ type: "snapshot", rows: [] } as unknown as AcpmuxSnapshot)).toEqual([]);
    expect(savedSessions({ type: "snapshot", rows: [], sessions: null } as unknown as AcpmuxSnapshot)).toEqual([]);
  });
});
