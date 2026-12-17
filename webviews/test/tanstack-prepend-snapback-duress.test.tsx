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

  test("captureCommittedRows does not double-subtract holdOffset and strips between-commit virtualizer writes (0 px double-shift)", () => {
    const rows = Array.from({ length: 10 }, (_, i) => ({ id: `r-${i}` }));
    const holdOffset = 2400;
    // @tanstack/virtual-core getVirtualItems() ALREADY subtracts holdOffset from measurementsCache[i].start.
    const virtualItems = rows.map((_, i) => ({
      index: i,
      key: `s:r-${i}`,
      start: 8000 - holdOffset + i * 100, // 5600 + i*100
      end: 8000 - holdOffset + (i + 1) * 100,
      size: 100,
      lane: 0,
    }));
    const committed = captureCommittedRows(virtualItems, rows, holdOffset);
    expect(committed[0]!.start).toBe(5600);

    // 1. Next scroll frame while holdOffset is still 2400: reader wheeled up -90 px to 5710.
    // postCommitStart = measurementsCache[1].start (8100) - holdOffset (2400) = 5700.
    const snapHeld = capturePreCommitAnchor("s", 5710, 0, committed, 0);
    expect(snapHeld!.rowId).toBe("r-1");
    expect(snapHeld!.preCommitStart).toBe(5700);
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapHeld!,
        postCommitStart: 8100 - holdOffset,
        liveScrollTop: 5710,
        olderRoomPx: Math.max(0, 6000 - holdOffset), // 3600 (NOT raw 6000!)
        ceiling: 20_000,
        structuralChange: false,
      }),
    ).toBeUndefined();

    // 2. _flushHoldIfReady(false) clears holdOffset 2400 -> 0 and writes scrollTop 5710 -> 8110
    // (+2400 delta) BEFORE <BeforeCommit> runs, while reader also wheels -40 px to 8070.
    const snapFlush = capturePreCommitAnchor("s", 8070, 0, committed, 2400);
    expect(snapFlush!.preCommitScrollTop).toBe(5670);
    expect(snapFlush!.rowId).toBe("r-0");
    // postCommitStart = measurementsCache[0].start (8000) - 0 = 8000 -> layoutShift = +2400.
    // desired = 5670 + 2400 = 8070 === liveScrollTop -> 0 writes, 0.00 px snap-back!
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapFlush!,
        postCommitStart: 8000,
        liveScrollTop: 8070,
        olderRoomPx: 6000,
        ceiling: 20_000,
        structuralChange: true,
      }),
    ).toBeUndefined();

    // 3. ResizeObserver measures an above-viewport row +180 px taller and virtual-core writes
    // scrollTop 8110 -> 8290 (+180 delta) BEFORE <BeforeCommit> runs.
    const committedZero = rows.map((_, i) => ({ rowId: `r-${i}`, start: 8000 + i * 100, end: 8100 + i * 100 }));
    const snapResize = capturePreCommitAnchor("s", 8290, 0, committedZero, 180);
    expect(snapResize!.preCommitScrollTop).toBe(8110);
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapResize!,
        postCommitStart: 8100 + 180,
        liveScrollTop: 8290,
        olderRoomPx: 5000,
        ceiling: 20_000,
        structuralChange: false,
      }),
    ).toBeUndefined();

    // 4. ResizeObserver measures a straddling top row (r-1 itself) +180 px taller (start unchanged,
    // virtual-core shifted scrollTop +180 to keep content below r-1 fixed). Must NOT undo it.
    expect(
      computeRelativeAnchorTarget({
        snapshot: snapResize!,
        postCommitStart: 8100,
        liveScrollTop: 8290,
        olderRoomPx: 5000,
        ceiling: 20_000,
        structuralChange: false,
      }),
    ).toBeUndefined();
  });

  test("live TanStackTranscript has 0 px snap-back and 0 blank frames across mid-wheel prepends (holdOffset > 0) and wheel-timer release", async () => {
    const { win, flushRaf, flushRO } = setupDom();
    const { _resetIOSDetectionForTests } = await import("@tanstack/virtual-core");
    const webkitUA =
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15";
    Object.defineProperty(win.navigator, "userAgent", { configurable: true, value: webkitUA });
    Object.defineProperty(win.navigator, "vendor", { configurable: true, value: "Apple Computer, Inc." });
    _resetIOSDetectionForTests();
    cleanups.push(() => _resetIOSDetectionForTests());
    let clockNow = 2000;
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

    let firstRowIdx = 300;
    const lastRowIdx = 380;
    let rows = makeRangeRows(firstRowIdx, lastRowIdx);
    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as never;

    const renderTranscript = async (currentRows: AcpmuxRow[], canOlder: boolean) => {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={currentRows}
            sessionId="sess-holdoffset-duress"
            expanded={new Set()}
            showMinimap={false}
            canLoadOlder={canOlder}
            onToggleActivity={() => {}}
            references={references}
          />,
        );
      });
      act(() => flushRaf());
    };

    // Deterministic window timer queue so @tanstack/virtual-core _wheelTimer (150ms) flushes
    // without wall-clock sleeps.
    let nextTimerId = 1;
    const timers = new Map<number, () => void>();
    const fakeSetTimeout = ((fn: () => void) => {
      const id = nextTimerId++;
      timers.set(id, fn);
      return id;
    }) as unknown as typeof setTimeout;
    const fakeClearTimeout = ((id: number) => {
      timers.delete(id);
    }) as unknown as typeof clearTimeout;
    (win as unknown as Record<string, unknown>).setTimeout = fakeSetTimeout;
    (win as unknown as Record<string, unknown>).clearTimeout = fakeClearTimeout;
    const flushWinTimers = () => {
      const pending = [...timers.entries()];
      timers.clear();
      for (const [, fn] of pending) fn();
    };

    await renderTranscript(rows, true);
    const scroller = host.querySelector(".acpmux-scroll") as HTMLDivElement | null;
    expect(scroller).not.toBeNull();
    const readSpacerHeight = () => {
      const spacer = host.querySelector<HTMLElement>(".acpmux-spacer");
      const parsed = spacer ? Number.parseFloat(spacer.style.height || "0") : 0;
      return parsed > 0 ? parsed : rows.length * 70;
    };
    Object.defineProperties(scroller!, {
      clientHeight: { configurable: true, get: () => 800 },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: { configurable: true, get: () => readSpacerHeight() },
    });
    await act(async () => {
      flushRO();
      flushRaf();
    });
    await renderTranscript(rows, true);

    const readVisualPos = (rowId: string): number | undefined => {
      const node = host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${rowId}"]`);
      if (!node) return undefined;
      const top = Number.parseFloat(node.style.top || "0");
      return Number.isFinite(top) ? top - scroller!.scrollTop : undefined;
    };

    const pickVisibleRowId = (): string | undefined => {
      const top = scroller!.scrollTop;
      const nodes = [...host.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")];
      let picked: { id: string; y: number } | undefined;
      for (const n of nodes) {
        const y = Number.parseFloat(n.style.top || "0");
        if (y >= top && y < top + 800 && (!picked || y < picked.y)) {
          picked = { id: n.dataset.rowId!, y };
        }
      }
      return picked?.id;
    };

    // Start scrolled up inside loaded rows (breaking follow).
    const maxStart = Math.max(0, readSpacerHeight() - 800);
    scroller!.scrollTop = Math.max(0, maxStart - 600);
    await act(async () => {
      scroller!.dispatchEvent(
        new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", { deltaY: -120, deltaMode: 0, bubbles: true }),
      );
      scroller!.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
      flushRaf();
    });

    let maxVisualSnapBackPx = 0;
    let blankFrames = 0;
    let verifiedTransitions = 0;

    // 5 rapid mid-wheel prepends (without promptCount, olderRoomPx is 0 so each prepend creates a
    // large positive anchorDelta that @tanstack/virtual-core holds in _holdOffset while _wheelTimer is active!).
    for (let page = 0; page < 5; page += 1) {
      clockNow += 16;
      const stepPx = 140;
      const targetTop = Math.max(0, scroller!.scrollTop - stepPx);
      scroller!.scrollTop = targetTop;
      await act(async () => {
        scroller!.dispatchEvent(
          new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", {
            deltaY: -stepPx,
            deltaMode: 0,
            bubbles: true,
          }),
        );
        scroller!.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
        flushRaf();
      });

      const anchorId = pickVisibleRowId();
      const anchorVisBefore = anchorId ? readVisualPos(anchorId) : undefined;

      // Prepend 30 older rows mid-wheel while _wheelTimer is active.
      firstRowIdx -= 30;
      rows = [...makeRangeRows(firstRowIdx, firstRowIdx + 30), ...rows];
      await renderTranscript(rows, firstRowIdx > 0);

      if (anchorId && anchorVisBefore !== undefined) {
        const afterPrepend = readVisualPos(anchorId);
        if (afterPrepend !== undefined) {
          maxVisualSnapBackPx = Math.max(maxVisualSnapBackPx, Math.abs(afterPrepend - anchorVisBefore));
          verifiedTransitions += 1;
        }
      }

      // Immediately perform another upward scroll frame while holdOffset is active:
      // Before our fix, captureCommittedRows double-subtracted holdOffset and snapped scrollTop
      // downward by +holdOffset (~2,000+ px) on THIS exact frame!
      const anchorBeforeNextFrame = pickVisibleRowId();
      const visBeforeNextFrame = anchorBeforeNextFrame ? readVisualPos(anchorBeforeNextFrame) : undefined;
      const wheelStep2 = 80;
      const beforeScroll2 = scroller!.scrollTop;
      const expectedScrollAfterStep2 = Math.max(0, beforeScroll2 - wheelStep2);
      const actualDelta2 = beforeScroll2 - expectedScrollAfterStep2;
      scroller!.scrollTop = expectedScrollAfterStep2;
      await act(async () => {
        scroller!.dispatchEvent(
          new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", {
            deltaY: -wheelStep2,
            deltaMode: 0,
            bubbles: true,
          }),
        );
        scroller!.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
        flushRaf();
      });
      if (anchorBeforeNextFrame && visBeforeNextFrame !== undefined && actualDelta2 > 0) {
        const afterStep2 = readVisualPos(anchorBeforeNextFrame);
        if (afterStep2 !== undefined) {
          const expectedVis = visBeforeNextFrame + actualDelta2;
          maxVisualSnapBackPx = Math.max(maxVisualSnapBackPx, Math.abs(afterStep2 - expectedVis));
          verifiedTransitions += 1;
        }
      }

      // Verify viewport is NEVER blank after any frame.
      if (!pickVisibleRowId()) blankFrames += 1;
    }

    // Fire @tanstack/virtual-core _wheelTimer -> _flushHoldIfReady(false) deterministically and
    // verify 0 px snap-back & 0 blank frames!
    const anchorBeforeFlush = pickVisibleRowId();
    const visBeforeFlush = anchorBeforeFlush ? readVisualPos(anchorBeforeFlush) : undefined;
    await act(async () => {
      flushWinTimers();
      flushRaf();
    });
    expect(anchorBeforeFlush).toBeDefined();
    if (anchorBeforeFlush && visBeforeFlush !== undefined) {
      const visAfterFlush = readVisualPos(anchorBeforeFlush);
      expect(visAfterFlush).toBeDefined();
      if (visAfterFlush !== undefined) {
        maxVisualSnapBackPx = Math.max(maxVisualSnapBackPx, Math.abs(visAfterFlush - visBeforeFlush));
        verifiedTransitions += 1;
      }
    }
    if (!pickVisibleRowId()) blankFrames += 1;

    console.info(
      JSON.stringify({
        holdOffsetDuress: { verifiedTransitions, maxVisualSnapBackPx, blankFrames },
      }),
    );
    expect(verifiedTransitions).toBeGreaterThanOrEqual(5);
    expect(blankFrames).toBe(0);
    expect(maxVisualSnapBackPx).toBeLessThanOrEqual(1);
  });
});
