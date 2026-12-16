// l10n-allow-file: unit test for 120Hz TanStackTranscript wheel/scroll zero-FSL path.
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
    "CSS",
  ];
  for (const k of keys) {
    prev.set(k, Object.getOwnPropertyDescriptor(globalThis, k));
    if (k in win) {
      Object.defineProperty(globalThis, k, { configurable: true, writable: true, value: (win as any)[k] });
    }
  }
  const rafQueue: FrameRequestCallback[] = [];
  let nextRaf = 1;
  const rafMap = new Map<number, FrameRequestCallback>();
  const raf = (cb: FrameRequestCallback) => {
    const id = nextRaf++;
    rafMap.set(id, cb);
    rafQueue.push(cb);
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

function makeRows(count: number): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let i = 0; i < count; i++) {
    rows.push({
      id: `row-${i}`,
      kind: i % 2 === 0 ? "user" : "assistant",
      text: `Message body ${i}`,
      version: 1,
      at: 1_700_000_000_000 + i * 1000,
    } as AcpmuxRow);
  }
  return rows;
}

describe("TanStackTranscript 120Hz wheel/scroll zero-FSL", () => {
  test("repeated upward wheel ticks and rAF reportVisible do not force row getBoundingClientRect or rAF scrollTop reads", async () => {
    const { win, flushRaf } = setupDom();
    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const host = win.document.createElement("div") as unknown as HTMLDivElement;
    win.document.body.appendChild(host as any);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const rows = makeRows(80);
    const seen: unknown[] = [];
    void seen;
    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as any;

    await act(async () => {
      root.render(
        <TanStackTranscript
          rows={rows}
          sessionId="sess-120hz"
          expanded={new Set()}
          showMinimap={false}
          onToggleActivity={() => {}}
          onSeenRows={(range) => seen.push(range)}
          references={references}
        />,
      );
    });
    act(() => flushRaf());

    const scroller = host.querySelector(".acpmux-scroll") as HTMLDivElement | null;
    expect(scroller).not.toBeNull();
    Object.defineProperties(scroller!, {
      clientHeight: { configurable: true, get: () => 800 },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: { configurable: true, get: () => 6000 },
    });
    scroller!.scrollTop = 5200;
    await act(async () => {
      scroller!.dispatchEvent(new (win.Event as any)("scroll"));
    });
    act(() => flushRaf());

    // Instrument getBoundingClientRect on rows & scroller after initial settle.
    let rectCalls = 0;
    const origRect = (win.Element.prototype as any).getBoundingClientRect;
    (win.Element.prototype as any).getBoundingClientRect = function (...args: any[]) {
      rectCalls += 1;
      return origRect.apply(this, args as any);
    };
    cleanups.push(() => {
      (win.Element.prototype as any).getBoundingClientRect = origRect;
    });

    // Fire 40 consecutive upward wheel events + scroll events (simulating a 120Hz fling up).
    for (let i = 0; i < 40; i++) {
      await act(async () => {
        scroller!.dispatchEvent(
          new (win.WheelEvent as any)("wheel", { deltaY: -120, deltaMode: 0, bubbles: true, cancelable: true }),
        );
        scroller!.scrollTop = Math.max(0, 5200 - (i + 1) * 100);
        scroller!.dispatchEvent(new (win.Event as any)("scroll"));
      });
    }

    // Now instrument scrollTop reads specifically during rAF flush (reportVisible must use cached offset).
    let rafScrollTopReads = 0;
    let currentTop = scroller!.scrollTop;
    Object.defineProperty(scroller!, "scrollTop", {
      configurable: true,
      get() {
        rafScrollTopReads += 1;
        return currentTop;
      },
      set(v: number) {
        currentTop = v;
      },
    });
    act(() => flushRaf());

    // Zero getBoundingClientRect calls on upward wheel/stopFollowing path!
    expect(rectCalls).toBe(0);
    // Zero rAF scrollTop reads from reportVisible (pendingScrollSync check reads at most once when MessageChannel is absent).
    expect(rafScrollTopReads).toBe(0);
  });
});
