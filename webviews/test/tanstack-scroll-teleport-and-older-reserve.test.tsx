// l10n-allow-file: regression suite for TanStackTranscript (default scroller) scroll teleport,
// reserve scrolling defer/settle, and short-tail blank top gap.
import { afterEach, describe, expect, jest, test } from "bun:test";
import { Window } from "happy-dom";
import { act } from "react";
import { createRoot } from "react-dom/client";
import { olderRoom, type OlderRoomInput } from "../src/agent-session/acpmux/list/listOlderRoom";
import {
  capturePreCommitAnchor,
  computeRelativeAnchorTarget,
  computeRoomOnlyAnchorTarget,
  resolvePreCommitCandidate,
  type CommittedRow,
} from "../src/agent-session/acpmux/list/prependAnchor";
import { ReservePlanner } from "../src/agent-session/acpmux/list/reservePlanner";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { resetPageScrollQuietForTests, SCROLL_QUIET_MS } from "../src/agent-session/acpmux/scrollQuiet";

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
        // Only the viewport scroller has a synthetic 900x800 box in happy-dom; row articles have no
        // DOM layout and must report 0x0 so `drawnHeightFromEntry` falls back to row estimates.
        const isRow = target.classList?.contains("acpmux-row");
        const w = isRow ? 0 : 900;
        const h = isRow ? 0 : 800;
        const entry = {
          target,
          contentRect: { width: w, height: h, top: 0, left: 0, right: w, bottom: h, x: 0, y: 0 },
          borderBoxSize: [{ inlineSize: w, blockSize: h }],
          contentBoxSize: [{ inlineSize: w, blockSize: h }],
          devicePixelContentBoxSize: [{ inlineSize: w, blockSize: h }],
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

const makeRow = (id: string, kind: "user" | "assistant", text: string, at: number): AcpmuxRow => ({
  id,
  kind,
  text,
  version: 1,
  at,
});

function makeTurns(from: number, count: number, longBody = true): AcpmuxRow[] {
  const rows: AcpmuxRow[] = [];
  for (let i = from; i < from + count; i += 1) {
    rows.push(makeRow(`u-${i}`, "user", `Prompt ${i}`, i * 2000));
    rows.push(
      makeRow(
        `a-${i}`,
        "assistant",
        longBody ? `Reply ${i}.\n\n${"Detailed analysis line. ".repeat(12)}` : `Reply ${i}.`,
        i * 2000 + 1000,
      ),
    );
  }
  return rows;
}

describe("R1-A & R1-B: prependAnchor offscreen fling guard + multi-candidate fallback", () => {
  test("room-only compensation preserves the unreported wheel step and handles a real end clamp once", () => {
    const input = {
      liveScrollTop: 1920,
      previousScrollTop: 2000,
      domMaxTop: 5000,
      deltaOrigin: -600,
      olderRoomPx: 1000,
      ceiling: 5000,
    };
    expect(computeRoomOnlyAnchorTarget(input)).toBe(1320);
    expect(computeRoomOnlyAnchorTarget({ ...input, deltaOrigin: 600 })).toBe(2520);
    expect(computeRoomOnlyAnchorTarget({ ...input, liveScrollTop: 1400 })).toBe(1000);
    expect(
      computeRoomOnlyAnchorTarget({
        ...input,
        liveScrollTop: 1400,
        previousScrollTop: 1920, // the live pre-commit offset, including the wheel step
        domMaxTop: 1400,
        ceiling: 1400,
      }),
    ).toBe(1320);
    expect(computeRoomOnlyAnchorTarget({ ...input, deltaOrigin: 4000 })).toBe(5000);
  });

  test("a reply spanning several viewports keeps its own start as the pre-commit anchor until crossed", () => {
    const committed: CommittedRow[] = [
      { rowId: "older", start: 800, end: 1000 },
      { rowId: "oversized", start: 1000, end: 4600 },
      { rowId: "newer", start: 4600, end: 4800 },
    ];
    const inside = capturePreCommitAnchor("s", 2820, 0, committed, 0, 800)!;
    expect(inside.rowId).toBe("oversized");
    expect(
      computeRelativeAnchorTarget({
        snapshot: inside,
        postCommitStart: 1000,
        liveScrollTop: 2820,
        olderRoomPx: 0,
        ceiling: 5000,
        structuralChange: false,
      }),
    ).toBeUndefined();
    const crossed = capturePreCommitAnchor("s", 920, 0, committed, 0, 800)!;
    expect(crossed.rowId).toBe("older");
    expect(crossed.preCommitScrollTop).toBe(920);
  });

  test("never picks an offscreen committedRow thousands of px below a flung viewport", () => {
    // Committed virtual window from before a fast upward fling (rows around y=5800..6500).
    const committed: CommittedRow[] = [
      { rowId: "r-58", start: 5800, end: 5900 },
      { rowId: "r-59", start: 5900, end: 6000 },
      { rowId: "r-60", start: 6000, end: 6100 },
    ];
    // Fling moved scrollTop up to y=2000 (viewport [2000, 2700]). Without fallback, returns null (NOT r-58!).
    const none = capturePreCommitAnchor("s", 2000, 0, committed, 0, 700);
    expect(none).toBeNull();

    // With placedLayout fallback geometry covering rows 0..70 (each 100px tall, contentStart = 16),
    // r-19 spans [1916, 2016] (straddling scrollTop = 2000, threshold = 2001) — never offscreen r-58 at 5800!
    const allRows = Array.from({ length: 70 }, (_, i) => ({ id: `r-${i}` }));
    const fallback = {
      rows: allRows,
      contentStart: 16,
      geometry: {
        count: allRows.length,
        upperBoundTop: (target: number) => Math.min(allRows.length, Math.floor(target / 100) + 1),
        topAt: (i: number) => i * 100,
        heightAt: () => 100,
      },
    };
    const picked = capturePreCommitAnchor("s", 2000, 0, committed, 0, 700, fallback);
    expect(picked).not.toBeNull();
    expect(picked!.rowId).toBe("r-19");
    expect(picked!.preCommitStart).toBe(1916);
    expect(picked!.candidates?.length).toBe(16);
    expect(picked!.candidates?.[1]?.rowId).toBe("r-20");
  });

  test("resolves surviving fallback candidate when top captured row collapses and skips reordered rows", () => {
    const committed: CommittedRow[] = [
      { rowId: "pre-0", start: 1000, end: 1100 },
      { rowId: "pre-1", start: 1100, end: 1200 },
      { rowId: "moved", start: 1200, end: 1300 },
      { rowId: "surv-0", start: 1300, end: 1400 },
      { rowId: "surv-1", start: 1400, end: 1500 },
    ];
    const snap = capturePreCommitAnchor("s", 1020, 0, committed, 0, 700)!;
    expect(snap.rowId).toBe("pre-0");

    // pre-0 and pre-1 collapsed into a Worked for fold; "moved" jumped after surv-1; surv-0 & surv-1 survived in order.
    const nextRows = [{ id: "worked-pre" }, { id: "surv-0" }, { id: "surv-1" }, { id: "moved" }];
    const starts = [1000, 1040, 1140, 5000];
    const indexOf = (rows: readonly { readonly id: string }[], id: string) => {
      const idx = rows.findIndex((r) => r.id === id);
      return idx >= 0 ? idx : undefined;
    };
    const resolved = resolvePreCommitCandidate(snap, nextRows, indexOf, (idx) => starts[idx]);
    expect(resolved).toEqual({ rowId: "surv-0", preCommitStart: 1300, postCommitStart: 1040 });

    // Clamping against active olderRoom prevents driving scrollTop below olderRoom.
    const nextTop = computeRelativeAnchorTarget({
      snapshot: { ...snap, rowId: resolved!.rowId, preCommitStart: resolved!.preCommitStart },
      postCommitStart: resolved!.postCommitStart,
      liveScrollTop: 1020,
      olderRoomPx: 980,
      ceiling: 5000,
    });
    expect(nextTop).toBe(980);

    // When NO captured candidate survives, returns null so caller falls through to olderChanged/floor clamp.
    expect(resolvePreCommitCandidate(snap, [{ id: "brand-new" }], indexOf, () => 1000)).toBeNull();
  });
});

describe("R1-C & R1-D: listOlderRoom short-tail guard, gone anti-reseed, and ReservePlanner scrolling settle", () => {
  const indexOf = (rows: readonly AcpmuxRow[], id: string) => {
    const idx = rows.findIndex((r) => r.id === id);
    return idx >= 0 ? idx : undefined;
  };

  test("listOlderRoom drops unreachable reserve when loaded content < viewHeight (even while scrolling)", () => {
    const rows = makeTurns(95, 3, false); // 6 compact rows (~300px) < 800px viewport
    const input: OlderRoomInput = {
      sessionId: "s-short",
      rows,
      geometry: { topAt: (i) => i * 50 },
      rowsHeight: 300,
      loadsOlder: true,
      loadsNewer: false,
      earlier: 95,
      promptCount: 98,
      before: undefined,
      rose: 0,
      dragging: false,
      scrolling: true,
      viewHeight: 800,
      content: 340,
      under: 0,
    };
    const result = olderRoom(undefined, input);
    expect(result.room).toBe(0);
    expect(result.gone).toBe(rows[0]!.id);

    // When a rail-jump window has newer history below (`loadsNewer: true`), shortUnreachable does not drop room.
    const jumpWindow = olderRoom(undefined, { ...input, loadsNewer: true, scrolling: true });
    expect(jumpWindow.room).toBeGreaterThan(0);
  });

  test("listOlderRoom does not violently re-seed from 0 to a huge reserve when a page lands after gone during scroll", () => {
    const firstPage = makeTurns(95, 3, false);
    const gone = olderRoom(undefined, {
      sessionId: "s-reseed",
      rows: firstPage,
      geometry: { topAt: (i) => i * 50 },
      rowsHeight: 300,
      loadsOlder: true,
      loadsNewer: false,
      earlier: 95,
      promptCount: 98,
      before: undefined,
      rose: 0,
      dragging: false,
      scrolling: false,
      viewHeight: 800,
      content: 340,
      under: 0,
    });
    expect(gone.room).toBe(0);
    expect(gone.gone).toBe(firstPage[0]!.id);

    // Another short page lands while scrolling is active: must stay 0 instead of jumping from 0 -> 100k px!
    const nextRows = [...makeTurns(90, 5, false), ...firstPage];
    const duringScroll = olderRoom(gone, {
      sessionId: "s-reseed",
      rows: nextRows,
      geometry: { topAt: (i) => i * 50 },
      rowsHeight: 800,
      loadsOlder: true,
      loadsNewer: false,
      earlier: 90,
      promptCount: 98,
      before: { rows: firstPage, geometry: { topAt: (i) => i * 50 } },
      rose: 0,
      dragging: false,
      scrolling: true,
      viewHeight: 800,
      content: 840,
      under: 0,
    });
    expect(duringScroll.room).toBe(0);
    expect(duringScroll.gone).toBe(nextRows[0]!.id);
  });

  test("ReservePlanner defers downward refinement while setScrolling(true) and settles on setScrolling(false)", () => {
    const planner = new ReservePlanner();
    const tail = makeTurns(40, 10, true);
    const tailHeights = new Float64Array(tail.length).fill(220);
    const tailGaps = new Float64Array(tail.length).fill(0);
    const seed = planner.plan({
      sessionId: "s-plan",
      rows: tail,
      firstGap: 0,
      estimateHeights: tailHeights,
      estimateGaps: tailGaps,
      estimateTotalHeight: tail.length * 220,
      contentStart: 16,
      baseBottomPadding: 24,
      footRoom: 0,
      boxHeight: 800,
      rowWidth: 760,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 40,
      promptCount: 50,
      openAt: null,
      pendingScroll: false,
      tick: 0,
      rowIndexOf: indexOf,
    });
    planner.commit(seed, [], tail, tailHeights, tailGaps, 760);
    expect(seed.older).toBeGreaterThan(10_000);

    // Enter scrolling mode and prepend 15 much shorter turns.
    expect(planner.setScrolling(true)).toBe(false);
    const older = makeTurns(25, 15, false);
    const combined = [...older, ...tail];
    const combinedHeights = new Float64Array(combined.length);
    for (let i = 0; i < combined.length; i += 1) combinedHeights[i] = i < older.length ? 40 : 220;
    const combinedGaps = new Float64Array(combined.length).fill(0);
    const combinedTotal = older.length * 40 + tail.length * 220;
    const midScroll = planner.plan({
      sessionId: "s-plan",
      rows: combined,
      firstGap: 0,
      estimateHeights: combinedHeights,
      estimateGaps: combinedGaps,
      estimateTotalHeight: combinedTotal,
      contentStart: 16,
      baseBottomPadding: 24,
      footRoom: 0,
      boxHeight: 800,
      rowWidth: 760,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 25,
      promptCount: 50,
      openAt: null,
      pendingScroll: false,
      tick: 1,
      rowIndexOf: indexOf,
    });
    planner.commit(midScroll, [], combined, combinedHeights, combinedGaps, 760);
    expect(midScroll.olderState?.reserve?.deferred).toBe(true);
    // Pin position (reserve + older rows' height) held identically mid-scroll.
    expect(midScroll.older + older.length * 40).toBe(seed.older);

    // Settling scrolling signals a re-plan and refines downward cleanly.
    expect(planner.setScrolling(false)).toBe(true);
    const atRest = planner.plan({
      sessionId: "s-plan",
      rows: combined,
      firstGap: 0,
      estimateHeights: combinedHeights,
      estimateGaps: combinedGaps,
      estimateTotalHeight: combinedTotal,
      contentStart: 16,
      baseBottomPadding: 24,
      footRoom: 0,
      boxHeight: 800,
      rowWidth: 760,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 25,
      promptCount: 50,
      openAt: null,
      pendingScroll: false,
      tick: 2,
      rowIndexOf: indexOf,
    });
    expect(atRest.olderState?.reserve?.deferred).toBeUndefined();
    expect(atRest.older).toBeLessThan(midScroll.older);
  });
});

describe("Default scroller (TanStackTranscript): live DOM regression tests", () => {
  test.each([false, true])(
    "room-only commit preserves the unreported wheel step (flung into blank reserve: %s)",
    async (flungIntoReserve) => {
      const { win, flushRaf, flushRO } = setupDom();
      const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
      const host = document.createElement("div");
      document.body.appendChild(host);
      const root = createRoot(host);
      cleanups.push(() => {
        act(() => root.unmount());
        host.remove();
      });
      const rows = makeTurns(40, 25, true);
      const references = {
        cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
        scopeOf: () => undefined,
      } as never;
      const expanded = new Set<string>();
      const render = async (canLoadOlder: boolean) => {
        await act(async () => {
          root.render(
            <TanStackTranscript
              rows={rows}
              sessionId="sess-room-only"
              expanded={expanded}
              showMinimap={false}
              canLoadOlder={canLoadOlder}
              promptCount={65}
              onToggleActivity={() => {}}
              references={references}
            />,
          );
        });
        act(() => flushRaf());
      };
      await render(true);
      const scroller = host.querySelector<HTMLDivElement>(".acpmux-scroll")!;
      const spacer = () => host.querySelector<HTMLElement>(".acpmux-spacer")!;
      Object.defineProperties(scroller, {
        clientHeight: { configurable: true, get: () => 800 },
        clientWidth: { configurable: true, get: () => 900 },
        scrollHeight: { configurable: true, get: () => Number.parseFloat(spacer().style.height) || 800 },
      });
      await act(async () => {
        flushRO();
        flushRaf();
      });
      await render(true);
      const room = Number(spacer().dataset.olderRoom);
      expect(room).toBeGreaterThan(2000);

      // Capture a real reader scroll well inside the loaded rows, leaving a stale reading anchor.
      await act(async () => {
        scroller.dispatchEvent(
          new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", { deltaY: -120, bubbles: true }),
        );
        scroller.scrollTop = room + 400;
        scroller.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
      });
      await render(true);
      expect(scroller.scrollTop).toBeCloseTo(room + 400, 0);

      // Before the next scroll event, a small wheel step leaves a visible row; a longer
      // compositor fling reaches into blank reserve with no visible pre-commit candidate.
      // The last page-completion bit changes alone: identical row array, keys and versions.
      const liveTop = flungIntoReserve ? room - 1000 : room + 320;
      scroller.scrollTop = liveTop;
      await render(false);
      expect(Number(spacer().dataset.olderRoom ?? 0)).toBe(0);
      expect(scroller.scrollTop).toBeCloseTo(Math.max(0, liveTop - room), 0);
    },
  );

  test("short tail (< viewHeight) with canLoadOlder holds olderRoom = 0 so no blank top gap traps viewport", async () => {
    const { flushRaf, flushRO } = setupDom();
    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const rows = makeTurns(97, 3, false); // 6 tiny rows (~300px) < 800px viewport
    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as never;

    await act(async () => {
      root.render(
        <TanStackTranscript
          rows={rows}
          sessionId="sess-short-gap"
          expanded={new Set()}
          showMinimap={false}
          canLoadOlder
          promptCount={100}
          onToggleActivity={() => {}}
          references={references}
        />,
      );
    });
    const scroller = host.querySelector<HTMLDivElement>(".acpmux-scroll")!;
    Object.defineProperties(scroller, {
      clientHeight: { configurable: true, get: () => 800 },
      clientWidth: { configurable: true, get: () => 900 },
    });
    await act(async () => {
      flushRO();
      flushRaf();
    });
    await act(async () => {
      root.render(
        <TanStackTranscript
          rows={rows}
          sessionId="sess-short-gap"
          expanded={new Set()}
          showMinimap={false}
          canLoadOlder
          promptCount={100}
          onToggleActivity={() => {}}
          references={references}
        />,
      );
    });
    const spacer = host.querySelector<HTMLElement>(".acpmux-spacer");
    expect(Number(spacer?.dataset.olderRoom ?? "0")).toBe(0);
  });

  test("scrolling via wheel defers olderReserve refinement mid-scroll and settles cleanly once quiet", async () => {
    jest.useFakeTimers();
    cleanups.push(() => jest.useRealTimers());
    const { win, flushRaf, flushRO } = setupDom();
    let clockNow = 10_000;
    const timers = new Map<number, { at: number; run: () => void }>();
    let nextTimerId = 1;
    const origPerfNow = performance.now.bind(performance);
    performance.now = () => clockNow;
    resetPageScrollQuietForTests({
      now: () => clockNow,
      set: (run, ms) => {
        const id = nextTimerId++;
        timers.set(id, { at: clockNow + ms, run });
        return id;
      },
      clear: (id) => {
        timers.delete(id as number);
      },
    });
    cleanups.push(() => {
      performance.now = origPerfNow;
    });

    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const tail = makeTurns(40, 12, true);
    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as never;
    const renderRows = async (rows: AcpmuxRow[]) => {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={rows}
            sessionId="sess-scroll-defer"
            expanded={new Set()}
            showMinimap={false}
            canLoadOlder
            promptCount={52}
            onToggleActivity={() => {}}
            references={references}
          />,
        );
      });
      act(() => flushRaf());
    };

    await renderRows(tail);
    const scroller = host.querySelector<HTMLDivElement>(".acpmux-scroll")!;
    Object.defineProperties(scroller, {
      clientHeight: { configurable: true, get: () => 800 },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: {
        configurable: true,
        get: () => {
          const spacer = host.querySelector<HTMLElement>(".acpmux-spacer");
          return Number.parseFloat(spacer?.style.height || "800") || 800;
        },
      },
    });
    await act(async () => {
      flushRO();
      flushRaf();
    });
    await renderRows(tail);

    const readRoom = () => Number(host.querySelector<HTMLElement>(".acpmux-spacer")?.dataset.olderRoom ?? "0");
    const roomBefore = readRoom();
    expect(roomBefore).toBeGreaterThan(2_000);

    // Start scrolling up so reservePlanner enters scrolling mode.
    const startTop = roomBefore + 600;
    scroller.scrollTop = startTop;
    await act(async () => {
      scroller.dispatchEvent(
        new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", { deltaY: -120, bubbles: true }),
      );
      scroller.scrollTop = startTop - 120;
      scroller.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
    });
    act(() => flushRaf());

    // Prepend 15 much shorter turns mid-scroll: downward refinement must be deferred!
    const olderShort = makeTurns(25, 15, false);
    const combined = [...olderShort, ...tail];
    await renderRows(combined);
    const roomDuringScroll = readRoom();

    // Advance past SCROLL_QUIET_MS + USER_SCROLL_INTENT_MS so quiet callbacks fire and settle deferred refinement.
    clockNow += SCROLL_QUIET_MS + 1_500;
    await act(async () => {
      for (const [id, t] of Array.from(timers.entries())) {
        if (t.at <= clockNow) {
          timers.delete(id);
          t.run();
        }
      }
      flushRaf();
    });
    // Drain any follow-up setTimeout registered by userScrollIntent.subscribeQuiet.
    await act(async () => {
      jest.advanceTimersByTime(1_500);
      for (const [id, t] of Array.from(timers.entries())) {
        if (t.at <= clockNow) {
          timers.delete(id);
          t.run();
        }
      }
      flushRaf();
    });
    const roomAtRest = readRoom();
    expect(roomAtRest).toBeLessThan(roomDuringScroll);
  });

  test("fast upward fling past committedRows followed by row growth below does not teleport scrollTop back down", async () => {
    const { win, flushRaf, flushRO } = setupDom();
    const { TanStackTranscript } = await import("../src/agent-session/acpmux/list/TanStackTranscript");
    const host = document.createElement("div");
    document.body.appendChild(host);
    const root = createRoot(host);
    cleanups.push(() => {
      act(() => root.unmount());
      host.remove();
    });

    const rows = makeTurns(0, 80, true);
    const references = {
      cache: { generation: 0, prefixLength: 0, rowTurn: new Map(), turnScope: new Map() },
      scopeOf: () => undefined,
    } as never;
    const renderRows = async (current: AcpmuxRow[]) => {
      await act(async () => {
        root.render(
          <TanStackTranscript
            rows={current}
            sessionId="sess-fling-teleport"
            expanded={new Set()}
            showMinimap={false}
            onToggleActivity={() => {}}
            references={references}
          />,
        );
      });
      act(() => flushRaf());
    };

    await renderRows(rows);
    const scroller = host.querySelector<HTMLDivElement>(".acpmux-scroll")!;
    Object.defineProperties(scroller, {
      clientHeight: { configurable: true, get: () => 800 },
      clientWidth: { configurable: true, get: () => 900 },
      scrollHeight: {
        configurable: true,
        get: () => {
          const spacer = host.querySelector<HTMLElement>(".acpmux-spacer");
          return Number.parseFloat(spacer?.style.height || "800") || 800;
        },
      },
    });
    await act(async () => {
      flushRO();
      flushRaf();
    });
    await renderRows(rows);

    const totalH = scroller.scrollHeight;
    expect(totalH).toBeGreaterThan(8_000);

    // Park at ~70% so committedRows only covers rows near ~70%.
    const parkedTop = Math.round(totalH * 0.7);
    await act(async () => {
      scroller.dispatchEvent(
        new (win.WheelEvent as unknown as typeof WheelEvent)("wheel", { deltaY: -200, bubbles: true }),
      );
      scroller.scrollTop = parkedTop;
      scroller.dispatchEvent(new (win.Event as unknown as typeof Event)("scroll"));
    });
    act(() => flushRaf());
    await renderRows(rows);

    // Simulate a fast upward momentum fling to ~15% across a main-thread hitch (WITHOUT an
    // intervening React commit updating committedRows), while rows between 15% and 70% grow!
    const flungTop = Math.round(totalH * 0.15);
    scroller.scrollTop = flungTop;
    const grown = rows.map((row, idx) =>
      idx === 80
        ? {
            ...row,
            version: row.version + 1,
            text: `${row.text}

${"Expanded middle row content line.\n\n".repeat(25)}`,
          }
        : row,
    );
    await renderRows(grown);

    // Must stay near flungTop (~15%), NEVER teleport back down by the growth of rows below!
    expect(Math.abs(scroller.scrollTop - flungTop)).toBeLessThan(80);
  });
});
