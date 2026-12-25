// l10n-allow-file: unit test for ThreadMinimap capture-phase scrollTop handoff (zero rAF forced layout).
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { Window } from "happy-dom";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
});

function setupDom() {
  (globalThis as any).IS_REACT_ACT_ENVIRONMENT = true;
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
    "MutationObserver",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
  ];
  for (const k of keys) {
    prev.set(k, Object.getOwnPropertyDescriptor(globalThis, k));
    if (k in win) Object.defineProperty(globalThis, k, { configurable: true, writable: true, value: (win as any)[k] });
  }
  const rafMap = new Map<number, FrameRequestCallback>();
  let nextRaf = 1;
  const raf = (cb: FrameRequestCallback) => {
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
  (globalThis as any).ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  (win as any).ResizeObserver = (globalThis as any).ResizeObserver;

  cleanups.push(() => {
    for (const [k, d] of prev) {
      if (d) Object.defineProperty(globalThis, k, d);
      else delete (globalThis as any)[k];
    }
    win.close();
  });

  const flushRaf = () => {
    const pending = [...rafMap.entries()];
    rafMap.clear();
    for (const [, cb] of pending) cb(performance.now());
  };
  return { win, flushRaf };
}

describe("ThreadMinimap 120Hz scroll capture", () => {
  test("captures scrollTop once in capture-phase scroll listener and performs zero scrollTop reads inside rAF place()", async () => {
    const { win, flushRaf } = setupDom();
    const { ThreadMinimap } = await import("../src/agent-session/acpmux/threadMinimap/ThreadMinimap");

    const host = win.document.createElement("div");
    const scroller = win.document.createElement("div");
    let scrollTopValue = 4000;
    let scrollTopReads = 0;
    Object.defineProperties(scroller, {
      scrollTop: {
        configurable: true,
        get() {
          scrollTopReads += 1;
          return scrollTopValue;
        },
        set(v: number) {
          scrollTopValue = v;
        },
      },
      clientHeight: { configurable: true, get: () => 800 },
      scrollHeight: { configurable: true, get: () => 6000 },
    });
    host.appendChild(scroller);
    win.document.body.appendChild(host);
    const root = createRoot(scroller as unknown as HTMLElement);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 40; i++) {
      rows.push({
        id: `u-${i}`,
        kind: "user",
        text: `Prompt ${i}`,
        version: 1,
        at: 1_700_000_000_000 + i * 1000,
      } as AcpmuxRow);
      rows.push({
        id: `a-${i}`,
        kind: "assistant",
        text: `Reply ${i}`,
        version: 1,
        at: 1_700_000_000_500 + i * 1000,
      } as AcpmuxRow);
    }
    const geometry = {
      count: rows.length,
      topAt: (i: number) => i * 75,
      heightAt: () => 75,
      upperBoundTop: (y: number) => Math.min(rows.length, Math.max(0, Math.floor(y / 75) + 1)),
    };
    const layout = { totalHeight: rows.length * 75, origin: 0, geometry } as any;

    await act(async () => {
      root.render(
        <ThreadMinimap
          rows={rows}
          layout={layout}
          scrollTop={4000}
          scrolls={true}
          viewportHeight={800}
          width={640}
          railBox={{ height: 760, foot: 700, live: 700 }}
          scroller={{ current: scroller as unknown as HTMLDivElement }}
          sessionId="sess-minimap"
        />,
      );
    });
    act(() => flushRaf());

    // Dispatch a scroll event (capture listener captures scrollTop once).
    scrollTopValue = 1200;
    scrollTopReads = 0;
    (scroller as unknown as HTMLElement).dispatchEvent(new (win.Event as any)("scroll"));
    expect(scrollTopReads).toBe(1);

    // Flush rAF: place() must reuse the captured scrollTop without re-reading scroller.scrollTop!
    const readsBeforeRaf = scrollTopReads;
    await act(async () => {
      act(() => flushRaf());
    });
    expect(scrollTopReads).toBe(readsBeforeRaf);
  });

  test("a placement by the transcript after a scroll event wins over the offset that scroll event saved", async () => {
    const { win, flushRaf } = setupDom();
    // The band draws on the compact rail (the shipped default arm).
    const experiments = globalThis as { cmuxExperiments?: Record<string, string> };
    const priorExperiments = experiments.cmuxExperiments;
    experiments.cmuxExperiments = { ...priorExperiments, "thread-minimap-layout": "compact" };
    cleanups.push(() => {
      experiments.cmuxExperiments = priorExperiments;
    });
    const { ThreadMinimap } = await import("../src/agent-session/acpmux/threadMinimap/ThreadMinimap");
    const { drawWaitingTicksForTests } = await import("../src/agent-session/acpmux/threadMinimap/ticksFrame");

    const host = win.document.createElement("div");
    const scroller = win.document.createElement("div");
    let scrollTopValue = 0;
    Object.defineProperties(scroller, {
      scrollTop: {
        configurable: true,
        get: () => scrollTopValue,
        set(v: number) {
          scrollTopValue = v;
        },
      },
      clientHeight: { configurable: true, get: () => 800 },
      scrollHeight: { configurable: true, get: () => 6000 },
    });
    host.appendChild(scroller);
    win.document.body.appendChild(host);
    const root = createRoot(scroller as unknown as HTMLElement);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 40; i++) {
      rows.push({
        id: `u-${i}`,
        kind: "user",
        text: `Prompt ${i}`,
        version: 1,
        at: 1_700_000_000_000 + i * 1000,
      } as AcpmuxRow);
      rows.push({
        id: `a-${i}`,
        kind: "assistant",
        text: `Reply ${i}`,
        version: 1,
        at: 1_700_000_000_500 + i * 1000,
      } as AcpmuxRow);
    }
    const geometry = {
      count: rows.length,
      topAt: (i: number) => i * 75,
      heightAt: () => 75,
      upperBoundTop: (y: number) => Math.min(rows.length, Math.max(0, Math.floor(y / 75) + 1)),
    };
    const layout = { totalHeight: rows.length * 75, origin: 0, geometry } as any;
    const placed: { current: ((top?: number) => void) | undefined } = { current: undefined };

    await act(async () => {
      root.render(
        <ThreadMinimap
          rows={rows}
          layout={layout}
          scrollTop={0}
          scrolls={true}
          viewportHeight={800}
          width={640}
          railBox={{ height: 760, foot: 700, live: 700 }}
          scroller={{ current: scroller as unknown as HTMLDivElement }}
          sessionId="sess-minimap-placed"
          placed={placed}
        />,
      );
    });
    act(() => flushRaf());
    // The rail draws its ticks in the frame after the chat's first paint (test/support/railFrame.ts).
    act(() => {});
    act(() => drawWaitingTicksForTests());
    const lit = () =>
      [...(scroller as unknown as HTMLElement).querySelectorAll<HTMLElement>('[data-tick][aria-current="true"]')].map(
        (tick) => Number(tick.dataset.tick),
      );
    expect(placed.current).toBeDefined();

    // The reader scrolls to 1200: the capture listener saves that offset for the frame's placement.
    scrollTopValue = 1200;
    (scroller as unknown as HTMLElement).dispatchEvent(new (win.Event as any)("scroll"));
    // Before that frame, the transcript moves the scroll itself (a restore over older turns, a jump)
    // and places the band at the new offset.
    scrollTopValue = 3000;
    act(() => placed.current?.(3000));
    const afterPlacement = lit();
    console.log(`band after the transcript's placement: ${JSON.stringify(afterPlacement)}`);
    expect(afterPlacement).toContain(20);

    // The frame's placement must not put the band back at the scroll event's older offset.
    await act(async () => {
      act(() => flushRaf());
    });
    console.log(`band after the scroll event's frame: ${JSON.stringify(lit())}`);
    expect(lit()).toEqual(afterPlacement);
    expect(lit()).not.toContain(8);
  });

  test("placed.current cancels the redundant capture-phase scroll rAF", async () => {
    const { win } = setupDom();
    let cancelled = 0;
    const origCancel = (win as any).cancelAnimationFrame;
    const trackCancel = (id: number) => {
      cancelled += 1;
      origCancel(id);
    };
    (globalThis as any).cancelAnimationFrame = trackCancel;
    (win as any).cancelAnimationFrame = trackCancel;

    const { ThreadMinimap } = await import("../src/agent-session/acpmux/threadMinimap/ThreadMinimap");
    const host = win.document.createElement("div");
    const scroller = win.document.createElement("div");
    let scrollTopValue = 0;
    Object.defineProperties(scroller, {
      scrollTop: {
        configurable: true,
        get: () => scrollTopValue,
        set(v: number) {
          scrollTopValue = v;
        },
      },
      clientHeight: { configurable: true, get: () => 800 },
      scrollHeight: { configurable: true, get: () => 6000 },
    });
    host.appendChild(scroller);
    win.document.body.appendChild(host);
    const root = createRoot(scroller as unknown as HTMLElement);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });
    const rows: AcpmuxRow[] = [];
    for (let i = 0; i < 20; i++) {
      rows.push({
        id: `u-${i}`,
        kind: "user",
        text: `Prompt ${i}`,
        version: 1,
        at: 1_700_000_000_000 + i * 1000,
      } as AcpmuxRow);
      rows.push({
        id: `a-${i}`,
        kind: "assistant",
        text: `Reply ${i}`,
        version: 1,
        at: 1_700_000_000_500 + i * 1000,
      } as AcpmuxRow);
    }
    const geometry = {
      count: rows.length,
      topAt: (i: number) => i * 75,
      heightAt: () => 75,
      upperBoundTop: (y: number) => Math.min(rows.length, Math.max(0, Math.floor(y / 75) + 1)),
    };
    const layout = { totalHeight: rows.length * 75, origin: 0, geometry } as any;
    const placed: { current: ((top?: number) => void) | undefined } = { current: undefined };

    await act(async () => {
      root.render(
        <ThreadMinimap
          rows={rows}
          layout={layout}
          scrollTop={0}
          scrolls={true}
          viewportHeight={800}
          width={640}
          railBox={{ height: 760, foot: 700, live: 700 }}
          scroller={{ current: scroller as unknown as HTMLDivElement }}
          sessionId="sess-minimap-cancel"
          placed={placed}
        />,
      );
    });
    cancelled = 0;
    scrollTopValue = 900;
    (scroller as unknown as HTMLElement).dispatchEvent(new (win.Event as any)("scroll"));
    act(() => placed.current?.(900));
    expect(cancelled).toBeGreaterThanOrEqual(1);
  });
});
