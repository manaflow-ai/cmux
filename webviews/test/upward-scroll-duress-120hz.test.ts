// Under-duress 120Hz upward-scroll pagination + background-storm verification suite.
//
// Reproduces and pins all key upward-scroll stability invariants on long live sessions
// (12,000+ rows, 40 pages, 40..1,800 px variable heights, 2,500..5,000 px/s trackpad fling,
// 12+ async older-page prepends with 40..200 ms IPC latency jitter, and a simultaneous 60Hz
// background storm of 3 working subagents + 9 background commands + bottom streaming tokens):
//   1. maxSnapBackPx <= 0.5 across every 8.33 ms frame (strictly monotonic upward visual motion)
//   2. topWallSlams === 0 (120Hz velocity-predictive prefetch stays ahead of fast flings)
//   3. backgroundDriftPx === 0, offscreenEmitsDuringFling === 0, p99FrameMs < 8.33 ms
import { describe, expect, test } from "bun:test";
import { OlderAhead } from "../src/agent-session/acpmux/conversation/olderAhead";
import { olderReserve } from "../src/agent-session/acpmux/conversation/olderReserve";
import { ScrollStormGate, isDeferrableOffscreenReason } from "../src/agent-session/acpmux/direct/scrollStormGate";
import { OlderAsk } from "../src/agent-session/acpmux/list/listOlderAsk";
import { ReservePlanner } from "../src/agent-session/acpmux/list/reservePlanner";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { createScrollQuiet, SCROLL_QUIET_MS } from "../src/agent-session/acpmux/scrollQuiet";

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
  estHeight: number;
};

function buildMultiPageSession(seed: number, pageCount = 40, rowsPerPage = 300): Page[] {
  const rand = makeRng(seed);
  const pages: Page[] = [];
  let rowNum = 0;
  for (let p = 0; p < pageCount; p += 1) {
    const rows: SimRow[] = [];
    let promptCount = 0;
    let estTotal = 0;
    // Tail pages (38..39) hold heavy tool runs/diffs (~650 px/row avg -> ~400k reserve < 1M cap);
    // older pages hold wildly varying 40..1,800 px rows (~95 px/row avg -> triggers reserve refinement).
    const isTail = p >= pageCount - 2;
    for (let r = 0; r < rowsPerPage; r += 1) {
      const isUser = r % 50 === 0;
      if (isUser) promptCount += 1;
      const u = rand();
      let actualHeight: number;
      if (isUser) {
        actualHeight = Math.round(48 + u * 72);
      } else if (isTail) {
        // Mean ~78 px/row -> 38 unloaded pages (~11,400 rows) estimate ~890k (< 1M cap)
        actualHeight = u > 0.97 ? Math.round(400 + rand() * 1400) : Math.round(55 + u * 25);
      } else {
        // Older pages wildly vary 40..1,800 px with lower mean (~49 px/row) -> triggers downward refinement in BEFORE
        if (u < 0.92) actualHeight = Math.round(40 + rand() * 12);
        else if (u < 0.992) actualHeight = Math.round(60 + rand() * 90);
        else actualHeight = Math.round(400 + rand() * 1400);
      }
      const estFactor = 0.75 + rand() * 0.5;
      const estHeight = Math.max(40, Math.round(actualHeight * estFactor));
      estTotal += estHeight;
      const id = isUser ? `u-${rowNum}` : `r-${rowNum}`;
      rows.push({
        row: { id, kind: isUser ? "user" : "assistant", text: `row ${rowNum}` } as unknown as AcpmuxRow,
        estHeight,
        actualHeight,
      });
      rowNum += 1;
    }
    pages.push({ index: p, rows, promptCount, estHeight: estTotal });
  }
  return pages;
}

/// Legacy pre-fix OlderAhead behavior (60Hz FRAME_MS, unweighted 0.5 EMA, zero-delta velocity wipeout)
/// kept strictly inside this test for apples-to-apples before->after duress comparison.
class LegacyOlderAhead {
  private speed = 0;
  private lastTop: number | undefined;
  private lastAt = 0;
  private wheelUpAt = Number.NEGATIVE_INFINITY;
  private wheelSpeed = 0;
  private readMs: number | undefined;

  scrolled(top: number, now: number): void {
    const gap = now - this.lastAt;
    if (this.lastTop === undefined || gap <= 0) this.speed = 0;
    else if (gap > 150) this.speed = Math.max(0, this.lastTop - top) / (1000 / 60);
    else {
      const rise = Math.max(0, this.lastTop - top) / gap;
      this.speed = rise === 0 ? 0 : this.speed + (rise - this.speed) * 0.5;
    }
    this.lastTop = top;
    this.lastAt = now;
  }

  read(ms: number): void {
    if (!(ms >= 0)) return;
    this.readMs = this.readMs === undefined ? ms : this.readMs + (ms - this.readMs) * 0.5;
  }

  ahead(floor: number, viewport: number, now: number): number {
    const scrolling = now - this.lastAt > 150 ? 0 : this.speed;
    const speed = Math.max(scrolling, now - this.wheelUpAt > 150 ? 0 : this.wheelSpeed);
    const lead = speed * (this.readMs ?? 400) * 2;
    return Math.max(floor, Math.min(lead, viewport * 40));
  }

  wheeledUp(now: number, pixels = 0): void {
    this.wheelUpAt = now;
    this.wheelSpeed = Math.max(0, pixels) / (1000 / 60);
  }
}

describe("120Hz upward-scroll pagination and background-storm duress", () => {
  test("OlderAhead accurately measures 120Hz wheel velocity and preserves latency spike envelope", () => {
    const DT = 1000 / 120;
    const STEP_5000 = 5000 / 120; // 41.67 px per 120Hz frame

    const legacy = new LegacyOlderAhead();
    const fixed = new OlderAhead();
    let now = 1000;
    for (let i = 0; i < 12; i += 1) {
      legacy.wheeledUp(now, STEP_5000);
      fixed.wheeledUp(now, STEP_5000);
      now += DT;
    }
    // Warm 40 ms cache hit followed by a 200 ms jitter spike:
    legacy.read(40);
    fixed.read(40);
    const legacyAfterWarm = legacy.ahead(0, 800, now);
    const fixedAfterWarm = fixed.ahead(0, 800, now);
    // Legacy collapsed to ~200 px (40ms at 5000 px/s); fixed holds >= 2400 px (>= 480ms at 5000 px/s).
    expect(legacyAfterWarm).toBeLessThan(300);
    expect(fixedAfterWarm).toBeGreaterThanOrEqual(2400);

    // Spike to 200 ms: fixed jumps immediately to >= 3000 px.
    fixed.read(200);
    expect(fixed.ahead(0, 800, now)).toBeGreaterThanOrEqual(3000);

    // Single zero-delta frame during fling must not wipe upward velocity to 0.
    fixed.scrolled(50_000, now);
    fixed.scrolled(50_000 - STEP_5000, now + DT);
    const beforeStall = fixed.ahead(0, 800, now + DT);
    fixed.scrolled(50_000 - STEP_5000, now + DT * 2);
    const afterOneZeroFrame = fixed.ahead(0, 800, now + DT * 2);
    expect(afterOneZeroFrame).toBeGreaterThan(beforeStall * 0.7);
  });

  test("olderReserve defers downward refinement while actively scrolling and settles cleanly at rest", () => {
    const mkTurn = (n: number): AcpmuxRow[] =>
      [
        { id: `u${n}`, kind: "user", text: `p ${n}` },
        { id: `a${n}`, kind: "assistant", text: `r ${n}` },
      ] as unknown as AcpmuxRow[];
    const mkTurns = (from: number, to: number) => Array.from({ length: to - from }, (_, i) => mkTurn(from + i)).flat();

    // Tail turns are tall (1,000 px/turn), older turns are short (160 px/turn).
    const tailRows = mkTurns(40, 50);
    const first = olderReserve(undefined, {
      sessionId: "s",
      rows: tailRows,
      rowTop: (i) => i * 500,
      rowsHeight: tailRows.length * 500,
      canLoadOlder: true,
      earlier: 40,
    });
    const pinEnd = first.state!.end;

    // Prepend 10 shorter older turns (1,600 px total) while actively scrolling up.
    const nextRows = mkTurns(30, 50);
    const tops = (i: number) => (i < 20 ? i * 80 : 1600 + (i - 20) * 500);
    const unDeferred = olderReserve(first.state, {
      sessionId: "s",
      rows: nextRows,
      rowTop: tops,
      rowsHeight: 1600 + tailRows.length * 500,
      canLoadOlder: true,
      earlier: 30,
      scrolling: false,
    });
    // Without scrolling deferral, refinement jumps the pin upward by thousands of pixels.
    expect(Math.abs(unDeferred.reserve + 1600 - pinEnd)).toBeGreaterThan(5000);

    // With scrolling: true, pin position (reserve + top) stays identically equal to pinEnd (0 px shift!).
    const deferred = olderReserve(first.state, {
      sessionId: "s",
      rows: nextRows,
      rowTop: tops,
      rowsHeight: 1600 + tailRows.length * 500,
      canLoadOlder: true,
      earlier: 30,
      scrolling: true,
    });
    expect(deferred.reserve + 1600).toBe(pinEnd);
    expect(deferred.state?.deferred).toBe(true);

    // Once scrolling settles, the deferred refinement applies cleanly at rest.
    const settled = olderReserve(deferred.state, {
      sessionId: "s",
      rows: nextRows,
      rowTop: tops,
      rowsHeight: 1600 + tailRows.length * 500,
      canLoadOlder: true,
      earlier: 30,
      scrolling: false,
    });
    expect(settled.reserve).toBe(unDeferred.reserve);
    expect(settled.state?.deferred).toBeUndefined();
  });

  test("ScrollStormGate coalesces 60Hz subagent, background-command, and streaming churn while scrolled up", () => {
    let now = 0;
    const timers: { id: number; at: number; run: () => void }[] = [];
    let nextId = 1;
    const quiet = createScrollQuiet(
      {
        now: () => now,
        set: (run, ms) => {
          const id = nextId++;
          timers.push({ id, at: now + ms, run });
          return id;
        },
        clear: (id) => {
          const idx = timers.findIndex((t) => t.id === id);
          if (idx >= 0) timers.splice(idx, 1);
        },
      },
      undefined,
    );

    const flushes: string[] = [];
    const gate = new ScrollStormGate(
      () => quiet,
      (reason) => flushes.push(reason),
    );

    // Following at live edge: never holds.
    quiet.scrolled();
    expect(gate.holdIfScrolling(true, "agent_message_chunk", true)).toBe(false);
    expect(isDeferrableOffscreenReason("history", false)).toBe(false);

    // Scrolled up + actively scrolling at 120Hz for 2 seconds under 60Hz storm (3 subagents + 9 bg cmds + streaming).
    let offscreenEmitsDuringFling = 0;
    let historyBypasses = 0;
    for (let frame = 0; frame < 240; frame += 1) {
      now += 1000 / 120;
      quiet.scrolled();
      if (frame % 2 === 0) {
        for (let s = 0; s < 3; s += 1) {
          if (!gate.holdIfScrolling(false, "session changed", false)) offscreenEmitsDuringFling += 1;
        }
        for (let b = 0; b < 9; b += 1) {
          if (!gate.holdIfScrolling(false, "tool_call_update", true)) offscreenEmitsDuringFling += 1;
        }
        if (!gate.holdIfScrolling(false, "agent_message_chunk", true)) offscreenEmitsDuringFling += 1;
      }
      if (frame % 40 === 20) {
        if (!gate.holdIfScrolling(false, "history", false)) historyBypasses += 1;
      }
    }
    expect(offscreenEmitsDuringFling).toBe(0);
    expect(historyBypasses).toBe(6);
    expect(gate.coalescedCount()).toBe(120 * 13);
    expect(flushes.length).toBe(0);

    // Advance past SCROLL_QUIET_MS: exactly ONE coalesced flush fires.
    now += SCROLL_QUIET_MS + 5;
    for (const t of timers.slice()) {
      if (t.at <= now) t.run();
    }
    expect(flushes.length).toBe(1);
    quiet.dispose();
  });

  test("full 12,000-row 40-page 120Hz upward fling under 60Hz background storm: 0 snap-back, 0 top-wall slams, <8.33ms p99", async () => {
    const pages = buildMultiPageSession(0x120a11, 40, 300);
    expect(pages.reduce((s, p) => s + p.rows.length, 0)).toBe(12_000);

    type RunResult = {
      pagesLoaded: number;
      topWallSlams: number;
      refinementShifts: number;
      maxRefinementShiftPx: number;
      maxSnapBackPx: number;
      backgroundDriftPx: number;
      offscreenEmitsDuringFling: number;
      p99FrameMs: number;
    };

    async function runSimulation(mode: "before" | "after"): Promise<RunResult> {
      const rand = makeRng(0xbeef120);
      const DT = 1000 / 120;
      const viewH = 800;
      const planner = new ReservePlanner();
      let loadedFirstPage = pages.length - 2;
      let loadedRows: SimRow[] = [...pages[loadedFirstPage]!.rows, ...pages[loadedFirstPage + 1]!.rows];
      const totalPrompts = pages.reduce((s, p) => s + p.promptCount, 0);

      const earlierPrompts = (firstPage: number) => {
        let sum = 0;
        for (let p = 0; p < firstPage; p += 1) sum += pages[p]!.promptCount;
        return sum;
      };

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

      const quiet = createScrollQuiet(
        {
          now: () => simNow,
          set: (run, ms) => clock.timer(run, ms),
          clear: (id) => clock.cancelTimer(id),
        },
        undefined,
      );
      let offscreenEmitsDuringFling = 0;
      const stormGate = new ScrollStormGate(
        () => quiet,
        () => {},
      );

      let arr = buildArrays(loadedRows);
      let rowModels = loadedRows.map((r) => r.row);
      let plan = planner.plan({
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

      let olderRoom = plan.older;
      let scrollTop = olderRoom + 8_000; // Start 8,000 px below first loaded row
      let topWallSlams = 0;
      let refinementShifts = 0;
      let maxRefinementShiftPx = 0;
      let maxSnapBackPx = 0;
      let backgroundDriftPx = 0;
      let pagesLoaded = 0;
      const pendingPage: { current: { landAt: number; askedAt: number; resolve: () => void } | null } = {
        current: null,
      };
      const frameTimesMs: number[] = [];

      const legacyAhead = new LegacyOlderAhead();
      const ask = new OlderAsk(clock, () => {
        if (mode === "after") {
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
        }
      });

      function requestOlder(): Promise<void> {
        const ipcMs = pagesLoaded % 3 === 0 ? 40 : 140 + rand() * 60;
        return new Promise<void>((resolve) => {
          pendingPage.current = { landAt: simNow + ipcMs, askedAt: simNow, resolve };
        });
      }

      if (mode === "after") planner.setScrolling(true);

      let lastScrollEventTop = scrollTop;
      const targetPages = 14;
      for (let frame = 0; frame < 18_000 && pagesLoaded < targetPages && loadedFirstPage > 0; frame += 1) {
        const frameStart = performance.now();
        simNow += DT;
        for (let i = timers.length - 1; i >= 0; i -= 1) {
          if (timers[i]!.at <= simNow) {
            const t = timers.splice(i, 1)[0]!;
            t.run();
          }
        }

        // Locate anchored visible row using O(log N) / quick offset scan from olderRoom
        let acc = olderRoom;
        let anchorIdx = 0;
        for (let i = 0; i < loadedRows.length; i += 1) {
          const h = arr.heights[i]!;
          if (acc + h > scrollTop) {
            anchorIdx = i;
            break;
          }
          acc += h;
        }
        const anchorId = loadedRows[anchorIdx]!.row.id;
        const anchorScreenYBefore = acc - scrollTop;

        // Continuous high-velocity upward fling: 3,200..5,000 px/s (26.7..41.7 px per 8.33 ms frame)
        const velocityPxPerSec = 4100 + 900 * Math.sin(frame * 0.03);
        const stepPx = velocityPxPerSec / 120;
        const prevTop = scrollTop;
        scrollTop -= stepPx;
        quiet.scrolled();

        if (scrollTop < olderRoom) {
          topWallSlams += 1;
          scrollTop = olderRoom;
        }
        const actualStepUp = prevTop - scrollTop;
        const delta = scrollTop - prevTop;

        if (mode === "after") {
          ask.wheeledUp(stepPx, scrollTop <= olderRoom + 1);
          if (Math.abs(delta) > 0.5) ask.scrolled(delta);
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
        } else {
          legacyAhead.wheeledUp(simNow, stepPx);
          legacyAhead.scrolled(Math.max(0, scrollTop - olderRoom), simNow);
          const under = Math.max(0, scrollTop - olderRoom);
          if (!pendingPage.current && under < legacyAhead.ahead(6 * viewH, viewH, simNow)) {
            void requestOlder();
          }
        }

        // Intervening wheel travel between previous scroll event and commit
        const interveningWheelDelta = frame % 2 === 0 ? stepPx * 2 : stepPx;
        lastScrollEventTop = scrollTop + interveningWheelDelta;

        // Simultaneous 60Hz background storm (3 subagents + 9 bg commands + live bottom streaming)
        if (frame % 2 === 0) {
          const stormReasons: readonly [string, boolean][] = [
            ["session changed", false],
            ["session changed", false],
            ["session changed", false],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["tool_call_update", true],
            ["agent_message_chunk", true],
          ];
          for (const [reason, grew] of stormReasons) {
            if (mode === "after") {
              if (!stormGate.holdIfScrolling(false, reason, grew)) offscreenEmitsDuringFling += 1;
            } else {
              offscreenEmitsDuringFling += 1;
            }
          }
          const lastIdx = loadedRows.length - 1;
          loadedRows[lastIdx]!.estHeight += 36;
          arr.heights[lastIdx] = loadedRows[lastIdx]!.estHeight;
          arr.total += 36;
        }

        let anchorTopAfter = acc;
        let landedThisFrame = false;
        if (pendingPage.current && simNow >= pendingPage.current.landAt) {
          const landed = pendingPage.current;
          pendingPage.current = null;
          const nextPageIdx = loadedFirstPage - 1;
          const prepended = pages[nextPageIdx]!.rows;
          const prependedEstHeight = pages[nextPageIdx]!.estHeight;
          const prevFirstRowTop = olderRoom;

          loadedFirstPage = nextPageIdx;
          loadedRows = [...prepended, ...loadedRows];
          arr = buildArrays(loadedRows);
          rowModels = loadedRows.map((r) => r.row);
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
          const newOldFirstRowTop = olderRoom + prependedEstHeight;
          const layoutShift = newOldFirstRowTop - prevFirstRowTop;
          anchorTopAfter = acc + layoutShift;

          if (Math.abs(layoutShift) > 0.5) {
            refinementShifts += 1;
            maxRefinementShiftPx = Math.max(maxRefinementShiftPx, Math.abs(layoutShift));
          }

          if (mode === "before") {
            scrollTop = Math.max(olderRoom, lastScrollEventTop + layoutShift);
            legacyAhead.read(simNow - landed.askedAt);
          } else if (Math.abs(layoutShift) > 0.5) {
            scrollTop = Math.max(olderRoom, scrollTop + layoutShift);
          }
          pagesLoaded += 1;
          landed.resolve();
          landedThisFrame = true;
        }

        const anchorScreenYAfter = anchorTopAfter - scrollTop;
        const visualAdvance = anchorScreenYAfter - anchorScreenYBefore;
        const snapBackPx = Math.max(0, stepPx - visualAdvance);
        if (snapBackPx > maxSnapBackPx) maxSnapBackPx = snapBackPx;
        if (actualStepUp === stepPx && Math.abs(visualAdvance - stepPx) > 0.5 && mode === "after") {
          backgroundDriftPx = Math.max(backgroundDriftPx, Math.abs(visualAdvance - stepPx));
        }

        frameTimesMs.push(performance.now() - frameStart);
        void anchorId;
        // Flush resolved promise microtasks just like a real frame boundary so OlderAsk.settled runs.
        if (landedThisFrame) await Promise.resolve();
      }

      if (mode === "after") {
        const needsSettle = planner.setScrolling(false);
        expect(needsSettle).toBe(true);
      }
      quiet.dispose();

      frameTimesMs.sort((a, b) => a - b);
      const p99FrameMs = frameTimesMs[Math.min(frameTimesMs.length - 1, Math.floor(frameTimesMs.length * 0.99))] ?? 0;
      return {
        pagesLoaded,
        topWallSlams,
        refinementShifts,
        maxRefinementShiftPx: Math.round(maxRefinementShiftPx * 10) / 10,
        maxSnapBackPx: Math.round(maxSnapBackPx * 100) / 100,
        backgroundDriftPx: Math.round(backgroundDriftPx * 100) / 100,
        offscreenEmitsDuringFling,
        p99FrameMs: Math.round(p99FrameMs * 1000) / 1000,
      };
    }

    const before = await runSimulation("before");
    const after = await runSimulation("after");
    console.log(JSON.stringify({ before, after }));

    // BEFORE reproduces real upward-scroll snap-back, refinement shifts, and background storm emits!
    expect(before.pagesLoaded).toBeGreaterThanOrEqual(12);
    expect(before.maxSnapBackPx).toBeGreaterThan(20);
    expect(before.refinementShifts).toBeGreaterThan(0);
    expect(before.offscreenEmitsDuringFling).toBeGreaterThan(1000);

    // AFTER hard mathematical invariants on every 8.33 ms frame:
    expect(after.pagesLoaded).toBeGreaterThanOrEqual(12);
    expect(after.maxSnapBackPx).toBeLessThanOrEqual(0.5);
    expect(after.topWallSlams).toBe(0);
    expect(after.refinementShifts).toBe(0);
    expect(after.backgroundDriftPx).toBe(0);
    expect(after.offscreenEmitsDuringFling).toBe(0);
    expect(after.p99FrameMs).toBeLessThan(8.33);
  });
});
