import { describe, expect, test } from "bun:test";
import { OlderAhead } from "../src/agent-session/acpmux/conversation/olderAhead";
import { olderReserve } from "../src/agent-session/acpmux/conversation/olderReserve";
import { OlderAsk } from "../src/agent-session/acpmux/list/listOlderAsk";
import { ReservePlanner } from "../src/agent-session/acpmux/list/reservePlanner";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { createScrollQuiet } from "../src/agent-session/acpmux/scrollQuiet";

function makeRng(seed: number) {
  let state = BigInt(seed) & 0xffffffffffffffffn;
  return () => {
    state = (state + 0x9e3779b97f4a7c15n) & 0xffffffffffffffffn;
    let z = state;
    z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & 0xffffffffffffffffn;
    z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & 0xffffffffffffffffn;
    z = z ^ (z >> 31n);
    return Number(z & 0x1fffffffffffffn) / 0x20000000000000;
  };
}

type SimRow = {
  row: AcpmuxRow;
  estHeight: number;
  actualHeight: number;
};

type Page = {
  index: number;
  rows: SimRow[];
  promptCount: number;
};

function buildMultiPageSession(seed: number, pageCount = 35, rowsPerPage = 430): Page[] {
  const rand = makeRng(seed);
  const pages: Page[] = [];
  let rowNum = 0;
  for (let p = 0; p < pageCount; p += 1) {
    const rows: SimRow[] = [];
    let promptCount = 0;
    // Tail pages (32..34) have heavy tool runs / diffs (tall avg); older pages vary wildly 40..1800px
    const isTail = p >= pageCount - 3;
    for (let r = 0; r < rowsPerPage; r += 1) {
      const isUser = r % 10 === 0;
      if (isUser) promptCount += 1;
      const u = rand();
      let actualHeight: number;
      if (isUser) {
        actualHeight = Math.round(48 + u * 110);
      } else if (isTail) {
        actualHeight = u > 0.72 ? Math.round(450 + rand() * 1350) : Math.round(80 + u * 280);
      } else {
        // Wildly varying historical rows: 40px collapsed notes up to 1800px diffs/outputs
        if (u < 0.55) actualHeight = Math.round(40 + rand() * 70);
        else if (u < 0.88) actualHeight = Math.round(110 + rand() * 240);
        else actualHeight = Math.round(400 + rand() * 1400);
      }
      // Estimate can be off by +/- 40% (typical unmeasured markdown/diff estimate error)
      const estFactor = 0.65 + rand() * 0.7;
      const estHeight = Math.max(40, Math.round(actualHeight * estFactor));
      const id = isUser ? `u-${rowNum}` : `r-${rowNum}`;
      rows.push({
        row: { id, kind: isUser ? "user" : "assistant", text: `row ${rowNum}` } as unknown as AcpmuxRow,
        estHeight,
        actualHeight,
      });
      rowNum += 1;
    }
    pages.push({ index: p, rows, promptCount });
  }
  return pages;
}

describe("BEFORE baseline reproduction (120Hz upward scroll under duress)", () => {
  test("measures baseline OlderAhead 120Hz velocity, reserve refinement shifts, and top-wall slams", () => {
    const pages = buildMultiPageSession(0x120a11, 35, 430);
    const totalRows = pages.reduce((acc, p) => acc + p.rows.length, 0);
    expect(totalRows).toBe(15050);

    // 1. Probe OlderAhead at 120Hz (8.333ms frames, 41.67px/frame = 5000 px/s) with 40ms -> 200ms IPC jitter
    const ahead = new OlderAhead();
    let now = 1000;
    const DT = 1000 / 120;
    const STEP_5000 = 5000 / 120; // 41.667 px per 120Hz frame
    // Feed 10 wheel events at 120Hz
    for (let i = 0; i < 10; i += 1) {
      ahead.wheeledUp(now, STEP_5000);
      now += DT;
    }
    // Simulate a fast 40ms warm page read followed by a 1-frame zero-move hiccup
    ahead.read(40);
    const leadAfterWarm = ahead.ahead(4800, 800, now);
    // True 5000 px/s * 200ms jitter * 2 = 2000px per page; let us see what OlderAhead reports
    ahead.scrolled(50000, now);
    now += DT;
    ahead.scrolled(50000 - STEP_5000, now);
    now += DT;
    const leadMoving = ahead.ahead(0, 800, now);
    // One 120Hz frame with 0 scroll delta (e.g. main-thread jitter / coalesced frame)
    ahead.scrolled(50000 - STEP_5000, now + DT);
    const leadAfterZeroFrame = ahead.ahead(0, 800, now + DT);

    // 2. Simulate full 120Hz upward fling across 15+ async pages with 40..200ms IPC jitter
    const rand = makeRng(0xbeef120);
    const viewH = 800;
    const planner = new ReservePlanner();
    let loadedFirstPage = pages.length - 2; // start with last 2 pages loaded (860 rows)
    let loadedRows: SimRow[] = [...pages[loadedFirstPage]!.rows, ...pages[loadedFirstPage + 1]!.rows];

    const buildArrays = (list: SimRow[]) => {
      const heights = new Float64Array(list.length);
      const gaps = new Float64Array(list.length);
      let total = 0;
      for (let i = 0; i < list.length; i += 1) {
        heights[i] = list[i]!.estHeight;
        total += heights[i]!;
      }
      return { heights, gaps, total };
    };

    const rowIndexOf = (rows: readonly AcpmuxRow[], id: string) => {
      for (let i = 0; i < rows.length; i += 1) if (rows[i]!.id === id) return i;
      return undefined;
    };

    const earlierPrompts = (firstPage: number) => {
      let sum = 0;
      for (let p = 0; p < firstPage; p += 1) sum += pages[p]!.promptCount;
      return sum;
    };
    const totalPrompts = pages.reduce((s, p) => s + p.promptCount, 0);

    let simNow = 0;
    const timers: { id: number; at: number; run: () => void }[] = [];
    let nextTimerId = 1;
    const clock = {
      now: () => simNow,
      frame: (run: () => void) => {
        const id = nextTimerId++;
        timers.push({ id, at: simNow + DT, run });
        return id;
      },
      timer: (run: () => void, ms: number) => {
        const id = nextTimerId++;
        timers.push({ id, at: simNow + ms, run });
        return id;
      },
      cancelTimer: (id: unknown) => {
        const idx = timers.findIndex((t) => t.id === id);
        if (idx >= 0) timers.splice(idx, 1);
      },
    };

    let arr = buildArrays(loadedRows);
    let plan = planner.plan({
      sessionId: "s1",
      rows: loadedRows.map((r) => r.row),
      firstGap: 0,
      estimateHeights: arr.heights,
      estimateGaps: arr.gaps,
      estimateTotalHeight: arr.total,
      contentStart: 0,
      baseBottomPadding: 0,
      footRoom: 0,
      boxHeight: viewH,
      rowWidth: 720,
      loadsOlder: loadedFirstPage > 0,
      canLoadNewer: false,
      earlierCount: earlierPrompts(loadedFirstPage),
      promptCount: totalPrompts,
      openAt: null,
      pendingScroll: false,
      rowIndexOf,
    });
    planner.commit(
      plan,
      [],
      loadedRows.map((r) => r.row),
      arr.heights,
      arr.gaps,
      720,
    );

    let olderRoom = plan.older;
    let scrollTop = olderRoom + arr.total - viewH;
    let topWallSlams = 0;
    let refinementShifts = 0;
    let maxRefinementShiftPx = 0;
    let staleAnchorSnapBacks = 0;
    let maxStaleSnapBackPx = 0;
    let pagesLoaded = 0;
    let pendingPage: { landAt: number; resolve: () => void } | null = null;

    const ask = new OlderAsk(clock, () => {
      ask.check(
        {
          ask: loadedFirstPage > 0 ? requestOlder : undefined,
          under: Math.max(0, scrollTop - olderRoom),
          viewHeight: viewH,
          fill: false,
          key: `${loadedRows[0]!.row.id}:${loadedFirstPage}`,
        },
        false,
        true,
      );
    });

    function requestOlder(): Promise<void> {
      const ipcMs = 40 + rand() * 160; // 40..200 ms jitter
      return new Promise<void>((resolve) => {
        pendingPage = { landAt: simNow + ipcMs, resolve };
      });
    }

    // Run 600 frames (5 seconds at 120Hz) of 4,500 px/s upward fling
    let lastScrollEventTop = scrollTop;
    for (let frame = 0; frame < 600 && loadedFirstPage > 0; frame += 1) {
      simNow += DT;
      // Fire due timers
      for (let i = timers.length - 1; i >= 0; i -= 1) {
        if (timers[i]!.at <= simNow) {
          const t = timers.splice(i, 1)[0]!;
          t.run();
        }
      }

      // Continuous upward fling 3000..5000 px/s (25..41.7 px/frame)
      const velocityPxPerSec = 3500 + 1500 * Math.sin(frame * 0.04);
      const stepPx = velocityPxPerSec / 120;
      const prevTop = scrollTop;
      scrollTop -= stepPx;
      ask.wheeledUp(stepPx, scrollTop <= olderRoom + 1);
      if (scrollTop < olderRoom) {
        topWallSlams += 1;
        scrollTop = olderRoom;
      }
      const delta = scrollTop - prevTop;
      if (Math.abs(delta) > 0.5) ask.scrolled(delta);

      // Suppose a wheel step moved scrollTop 2 frames ahead of lastScrollEventTop during busy commit
      const interveningWheelDelta = frame % 3 === 0 ? stepPx * 2 : stepPx;
      lastScrollEventTop = scrollTop + interveningWheelDelta;

      ask.check(
        {
          ask: loadedFirstPage > 0 ? requestOlder : undefined,
          under: Math.max(0, scrollTop - olderRoom),
          viewHeight: viewH,
          fill: false,
          key: `${loadedRows[0]!.row.id}:${loadedFirstPage}`,
        },
        true,
        true,
      );

      // Land pending older page if IPC finished
      if (pendingPage && simNow >= pendingPage.landAt) {
        const done = pendingPage.resolve;
        pendingPage = null;
        const nextPageIdx = loadedFirstPage - 1;
        const prepended = pages[nextPageIdx]!.rows;
        const prependedEstHeight = prepended.reduce((s, r) => s + r.estHeight, 0);
        const anchorRowId = loadedRows[0]!.row.id;
        const prevAnchorTop = olderRoom; // old row 0 was at olderRoom

        loadedFirstPage = nextPageIdx;
        loadedRows = [...prepended, ...loadedRows];
        arr = buildArrays(loadedRows);
        const rowModels = loadedRows.map((r) => r.row);
        plan = planner.plan({
          sessionId: "s1",
          rows: rowModels,
          firstGap: 0,
          estimateHeights: arr.heights,
          estimateGaps: arr.gaps,
          estimateTotalHeight: arr.total,
          contentStart: 0,
          baseBottomPadding: 0,
          footRoom: 0,
          boxHeight: viewH,
          rowWidth: 720,
          loadsOlder: loadedFirstPage > 0,
          canLoadNewer: false,
          earlierCount: earlierPrompts(loadedFirstPage),
          promptCount: totalPrompts,
          openAt: null,
          pendingScroll: false,
          rowIndexOf,
        });
        planner.commit(plan, [], rowModels, arr.heights, arr.gaps, 720);
        olderRoom = plan.older;
        const newAnchorTop = olderRoom + prependedEstHeight;
        const layoutShift = newAnchorTop - prevAnchorTop;
        if (Math.abs(layoutShift) > 0.5) {
          refinementShifts += 1;
          maxRefinementShiftPx = Math.max(maxRefinementShiftPx, Math.abs(layoutShift));
        }

        // Reproduce current TanStackTranscript.tsx:1779 stale-anchor clobber:
        // staleScreenY = prevAnchorTop - lastScrollEventTop
        // nextTop = newAnchorTop - staleScreenY = lastScrollEventTop + layoutShift
        const staleNextTop = Math.max(olderRoom, lastScrollEventTop + layoutShift);
        const trueNextTop = Math.max(olderRoom, scrollTop + layoutShift);
        const snapBackPx = Math.max(0, staleNextTop - trueNextTop);
        if (snapBackPx > 0.5) {
          staleAnchorSnapBacks += 1;
          maxStaleSnapBackPx = Math.max(maxStaleSnapBackPx, snapBackPx);
        }
        scrollTop = trueNextTop;
        pagesLoaded += 1;
        done();
      }
    }

    console.log(
      JSON.stringify({
        phase: "BEFORE",
        leadAfterWarm: Math.round(leadAfterWarm),
        leadMoving: Math.round(leadMoving),
        leadAfterZeroFrame: Math.round(leadAfterZeroFrame),
        pagesLoaded,
        topWallSlams,
        refinementShifts,
        maxRefinementShiftPx: Math.round(maxRefinementShiftPx),
        staleAnchorSnapBacks,
        maxStaleSnapBackPx: Math.round(maxStaleSnapBackPx * 10) / 10,
      }),
    );
    expect(pagesLoaded).toBeGreaterThanOrEqual(1);
    void olderReserve;
    void createScrollQuiet;
  });
});
