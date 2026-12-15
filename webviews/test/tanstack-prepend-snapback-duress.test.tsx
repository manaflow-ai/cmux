// l10n-allow-file: under-duress upward-scroll prepend snap-back test for TanStackTranscript.
// Verifies:
//   1. Pure unit invariants of `prependAnchor.ts` (zero write on absorbed prepend, exact relative
//      delta on layout shift, zero snap-back of intervening upward wheel travel).
//   2. Live React + TanStackTranscript test: scrolling up with intervening wheel movement before an
//      older-page prepend commit produces ZERO backward snap-back (before: snapped back to stale
//      readingAnchorRef scrollTop by the entire intervening wheel delta!) and activates pageScrollQuiet().
import { afterEach, describe, expect, test } from "bun:test";
import { Window } from "happy-dom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import {
  captureCommittedRows,
  capturePreCommitAnchor,
  computeRelativeAnchorTarget,
} from "../src/agent-session/acpmux/list/prependAnchor";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { pageScrollQuiet, resetPageScrollQuietForTests } from "../src/agent-session/acpmux/scrollQuiet";

const cleanups: (() => void)[] = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()?.();
  resetPageScrollQuietForTests();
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
      Object.defineProperty(globalThis, k, {
        configurable: true,
        writable: true,
        value: (win as unknown as Record<string, unknown>)[k],
      });
    }
  }
  let nextRaf = 1;
  const rafMap = new Map<number, FrameRequestCallback>();
  const raf = (cb: FrameRequestCallback) => {
    const id = nextRaf++;
    rafMap.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    rafMap.delete(id);
  };
  (globalThis as Record<string, unknown>).requestAnimationFrame = raf;
  (globalThis as Record<string, unknown>).cancelAnimationFrame = caf;
  (win as unknown as Record<string, unknown>).requestAnimationFrame = raf;
  (win as unknown as Record<string, unknown>).cancelAnimationFrame = caf;
  const roCallbacks: (() => void)[] = [];
  const FakeRO = class {
    private readonly cb: ResizeObserverCallback;
    constructor(cb: ResizeObserverCallback) {
      this.cb = cb;
    }
    observe(target: Element) {
      roCallbacks.push(() => {
        const entry = {
          target,
          contentRect: { width: 900, height: 800, top: 0, left: 0, right: 900, bottom: 800, x: 0, y: 0 },
          borderBoxSize: [{ inlineSize: 900, blockSize: 800 }],
          contentBoxSize: [{ inlineSize: 900, blockSize: 800 }],
          devicePixelContentBoxSize: [{ inlineSize: 900, blockSize: 800 }],
        } as unknown as ResizeObserverEntry;
        this.cb([entry], this as unknown as ResizeObserver);
      });
    }
    unobserve() {}
    disconnect() {}
  };
  (globalThis as Record<string, unknown>).ResizeObserver = FakeRO;
  (win as unknown as Record<string, unknown>).ResizeObserver = FakeRO;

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
  const flushRO = () => {
    const pending = roCallbacks.splice(0, roCallbacks.length);
    for (const run of pending) run();
  };
  return { win, flushRaf, flushRO };
}

function makeRangeRows(from: number, to: number): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let i = from; i < to; i += 1) {
    rows.push({
      id: i % 2 === 0 ? `u-${i}` : `a-${i}`,
      kind: i % 2 === 0 ? "user" : "assistant",
      text: `Message body ${i} with representative content length`,
      version: 1,
      at: 1_700_000_000_000 + i * 1000,
    } as AcpmuxRow);
  }
  return rows;
}

describe("TanStackTranscript atomic pre-commit prepend anchor (zero snap-back)", () => {
  test("prependAnchor performs zero scrollTop writes on absorbed prepend and preserves intervening upward wheel travel", () => {
    const rows = Array.from({ length: 10 }, (_, i) => ({ id: `r-${i}` }));
    const virtualItems = rows.map((_, i) => ({
      index: i,
      key: `s:r-${i}`,
      start: 8000 + i * 100,
      end: 8000 + (i + 1) * 100,
      size: 100,
      lane: 0,
    }));
    const committed = captureCommittedRows(virtualItems, rows, 0);

    // Reader scrolled up from 8200 to 8110 (-90 px wheel delta) right before prepend commits.
    const snapshot = capturePreCommitAnchor("s", 8110, 0, committed);
    expect(snapshot).not.toBeNull();
    expect(snapshot!.rowId).toBe("r-1");
    expect(snapshot!.preCommitStart).toBe(8100);
    expect(snapshot!.preCommitScrollTop).toBe(8110);

    // Case 1: olderRoom absorbed the prepended page (postCommitStart === 8100, layoutShift === 0).
    // Must return undefined (ZERO scrollTop write -> ZERO snap-back to stale 8200!).
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapshot!,
        postCommitStart: 8100,
        liveScrollTop: 8110,
        olderRoomPx: 5000,
        ceiling: 20_000,
      }),
    ).toBeUndefined();

    // Case 2: olderRoom shifted by -240 px (postCommitStart === 7860, layoutShift === -240).
    // Must target live 8110 - 240 = 7870 (preserving 100% of the -90 px upward wheel delta!).
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapshot!,
        postCommitStart: 7860,
        liveScrollTop: 8110,
        olderRoomPx: 4760,
        ceiling: 20_000,
      }),
    ).toBe(7870);

    // Case 3: newly mounted historical row above viewport measured 220 px shorter than estimate
    // (postCommitStart === 7880, layoutShift === -220). Must target 8110 - 220 = 7890 -> 0 px snap-back!
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapshot!,
        postCommitStart: 7880,
        liveScrollTop: 8110,
        olderRoomPx: 5000,
        ceiling: 20_000,
      }),
    ).toBe(7890);
  });

  test("live TanStackTranscript preserves upward wheel travel across 10 async older-page prepends with 0 px snap-back and activates pageScrollQuiet", async () => {
    const { win, flushRaf, flushRO } = setupDom();
    let clockNow = 1000;
    resetPageScrollQuietForTests({
      now: () => clockNow,
      set: () => 0,
      clear: () => {},
    });

    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const hostEl = win.document.createElement("div");
    win.document.body.appendChild(hostEl);
    const host = hostEl as unknown as HTMLDivElement;
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    let firstRowIdx = 400;
    const lastRowIdx = 480;
    let rows = makeRangeRows(firstRowIdx, lastRowIdx);
    const totalPrompts = 240;
    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as never;

    const renderTranscript = async (currentRows: AcpmuxRow[], earlierCount: number) => {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={currentRows}
            sessionId="sess-prepend-duress"
            expanded={new Set()}
            showMinimap={false}
            canLoadOlder={earlierCount > 0}
            promptCount={totalPrompts}
            onToggleActivity={() => {}}
            references={references}
          />,
        );
      });
      act(() => flushRaf());
    };

    await renderTranscript(rows, firstRowIdx / 2);

    const scroller = host.querySelector(".acpmux-scroll") as HTMLDivElement | null;
    expect(scroller).not.toBeNull();
    let virtualScrollH = 80_000;
    Object.defineProperties(scroller!, {
      clientHeight: { configurable: true, get: () => 800 },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: { configurable: true, get: () => virtualScrollH },
    });
    // Deliver initial ResizeObserver measurement so TanStackTranscript finishes cold-open positioning.
    await act(async () => {
      flushRO();
      flushRaf();
    });
    await renderTranscript(rows, firstRowIdx / 2);

    // Position well inside the loaded rows (below olderRoom) and break following via wheel + scroll.
    const initialTop = Math.max(scroller!.scrollTop, 40_000);
    scroller!.scrollTop = initialTop;
    await act(async () => {
      scroller!.dispatchEvent(
        new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", {
          deltaY: -120,
          deltaMode: 0,
          bubbles: true,
          cancelable: true,
        }),
      );
      scroller!.scrollTop = initialTop - 120;
      scroller!.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
    });
    act(() => flushRaf());

    // Confirm TanStackTranscript now notifies pageScrollQuiet() on reader scroll/wheel!
    expect(pageScrollQuiet()?.scrolling()).toBe(true);

    const readRowTranslateY = (rowId: string): number | undefined => {
      const node = host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${rowId}"]`);
      if (!node) return undefined;
      const m = /translate3d\([^,]+,\s*([-\d.]+)px|translateY\(([-\d.]+)px/.exec(node.style.transform || "");
      const raw = m?.[1] ?? m?.[2];
      if (raw !== undefined) return Number(raw);
      const top = Number.parseFloat(node.style.top || "");
      return Number.isFinite(top) ? top : undefined;
    };

    const pickVisibleRow = (scrollTop: number): { id: string; y: number } | undefined => {
      const nodes = [...host.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")];
      let picked: { id: string; y: number } | undefined;
      for (const node of nodes) {
        const id = node.getAttribute("data-row-id");
        if (!id) continue;
        const y = readRowTranslateY(id);
        if (y === undefined) continue;
        if (y + 40 > scrollTop) {
          picked = { id, y };
          break;
        }
        picked = { id, y };
      }
      return picked;
    };

    // Drive 10 consecutive older-page prepends where the user wheels UP by 80 px *after* the last
    // scroll event and *before* React commits the prepended page!
    // Previously, TanStackTranscript.tsx:1779 read stale readingAnchorRef and snapped el.scrollTop
    // BACKWARDS by +80 px on every prepend (visual screen Y jumped by -80 px).
    let maxVisualSnapBackPx = 0;
    let verifiedPages = 0;
    for (let page = 0; page < 10; page += 1) {
      clockNow += 50;
      const beforeScrollTop = scroller!.scrollTop;
      // 1. Reader scroll event settles readingAnchorRef at beforeScrollTop - 40
      const scrollEventTop = Math.max(0, beforeScrollTop - 40);
      await act(async () => {
        scroller!.scrollTop = scrollEventTop;
        scroller!.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
      });
      // 2. Intervening upward wheel/momentum moves el.scrollTop another -80 px BEFORE prepend commits
      //    (no scroll event delivered yet, matching browser compositor wheel-before-commit timing!)
      const preCommitTop = Math.max(0, scrollEventTop - 80);
      scroller!.scrollTop = preCommitTop;
      const anchorBefore = pickVisibleRow(preCommitTop);
      const visualYBefore = anchorBefore ? anchorBefore.y - preCommitTop : undefined;

      // 3. Prepend 20 older rows (10 turns)
      firstRowIdx -= 20;
      rows = [...makeRangeRows(firstRowIdx, firstRowIdx + 20), ...rows];
      virtualScrollH += 1600;
      await renderTranscript(rows, firstRowIdx / 2);

      // 4. Verify the anchored visible DOM row's exact visual screen Y (translateY - scrollTop)
      //    stayed rock-steady (0 px visual snap-back — never snapped back by +80 px!).
      const afterCommitTop = scroller!.scrollTop;
      if (anchorBefore && visualYBefore !== undefined) {
        const yAfter = readRowTranslateY(anchorBefore.id);
        if (yAfter !== undefined) {
          verifiedPages += 1;
          const visualYAfter = yAfter - afterCommitTop;
          const visualSnapBackPx = Math.abs(visualYAfter - visualYBefore);
          if (visualSnapBackPx > maxVisualSnapBackPx) maxVisualSnapBackPx = visualSnapBackPx;
        }
      }
    }

    console.log(JSON.stringify({ verifiedPages, maxVisualSnapBackPx }));
    expect(verifiedPages).toBeGreaterThanOrEqual(8);
    expect(maxVisualSnapBackPx).toBeLessThanOrEqual(0.5);
  });
});
