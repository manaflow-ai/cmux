import { describe, expect, test } from "bun:test";
import type { VirtualItem } from "@tanstack/react-virtual";
import { geometryFromHeights } from "../conversationGeometry";
import type { AcpmuxRow } from "../model";
import { rowsAcross, scrollWarmWindow } from "./listPlacement";
import { ReservePlanner } from "./reservePlanner";
import { snapshotGeometryFromMeasurements } from "./tanStackRooms";

function makeRow(id: string, kind: AcpmuxRow["kind"] = "assistant"): AcpmuxRow {
  return { id, version: 1, at: 1000, kind, text: id };
}

function makeMeasurements(
  count: number,
  rowHeight = 50,
  gap = 10,
): {
  rows: AcpmuxRow[];
  measurements: VirtualItem[];
  estimateHeights: Float64Array;
  estimateGaps: Float64Array;
} {
  const rows: AcpmuxRow[] = [];
  const measurements: VirtualItem[] = [];
  const estimateHeights = new Float64Array(count);
  const estimateGaps = new Float64Array(count);
  let cursor = 0;
  for (let i = 0; i < count; i += 1) {
    rows.push(makeRow(i === count - 10 ? `user-${i}` : `row-${i}`, i === count - 10 ? "user" : "assistant"));
    estimateHeights[i] = rowHeight;
    estimateGaps[i] = i === 0 ? 0 : gap;
    const gapBelow = i + 1 < count ? gap : 0;
    const size = rowHeight + gapBelow;
    measurements.push({
      key: `s:${rows[i]!.id}`,
      index: i,
      start: cursor,
      end: cursor + size,
      size,
      lane: 0,
    });
    cursor += size;
  }
  return { rows, measurements, estimateHeights, estimateGaps };
}

describe("scrollWarmWindow fast-fling and prepend bounds", () => {
  test("hard-bounds trailing rows during a sustained fast fling instead of leaking hundreds of mounted rows", () => {
    // 3,000 rows x 60 px = 180,000 px, 900 px viewport (15 rows/viewport).
    const geometry = geometryFromHeights(new Float64Array(3000).fill(60));
    const viewHeight = 900;
    let top = 179_000;
    let window = scrollWarmWindow(geometry, top, viewHeight, 0, undefined);
    let maxMounted = window.last - window.first;

    // Simulate a 60-frame fast upward fling at 1,800 px/frame (30 rows/frame).
    for (let frame = 0; frame < 60; frame += 1) {
      top = Math.max(0, top - 1800);
      window = scrollWarmWindow(geometry, top, viewHeight, -1800, window);
      const mounted = window.last - window.first;
      if (mounted > maxMounted) maxMounted = mounted;
      // Viewport + 0.5 viewport safety band must always stay covered.
      const must = rowsAcross(geometry, top - 0.5 * viewHeight, top + 1.5 * viewHeight);
      expect(window.first).toBeLessThanOrEqual(must.first);
      expect(window.last).toBeGreaterThanOrEqual(must.last);
    }

    // Before the trailing `keep` clamp and 1.5-viewport lead cap, a 60-frame fling at 30
    // rows/frame vs 3 rows/frame trim leaked 500-618 simultaneously mounted rows.
    expect(maxMounted).toBeLessThanOrEqual(80);
  });

  test("never evicts and remounts leading-edge rows across uneven upward or downward trackpad wheel steps", () => {
    const geometry = geometryFromHeights(new Float64Array(1000).fill(50));
    const viewHeight = 800;
    const uneven = [62, 129, 73, 102, 40];

    // Upward trackpad scroll: leading edge (`first`) must be monotonically non-increasing.
    let top = 45_000;
    let win = scrollWarmWindow(geometry, top, viewHeight, 0, undefined);
    let prevFirst = win.first;
    for (let i = 0; i < 60; i += 1) {
      const step = uneven[i % uneven.length]!;
      top = Math.max(0, top - step);
      win = scrollWarmWindow(geometry, top, viewHeight, -step, win);
      expect(win.first).toBeLessThanOrEqual(prevFirst);
      prevFirst = win.first;
    }

    // Downward trackpad scroll: leading edge (`last`) must be monotonically non-decreasing.
    let prevLast = win.last;
    for (let i = 0; i < 60; i += 1) {
      const step = uneven[i % uneven.length]!;
      top += step;
      win = scrollWarmWindow(geometry, top, viewHeight, step, win);
      expect(win.last).toBeGreaterThanOrEqual(prevLast);
      prevLast = win.last;
    }
  });

  test("resets cleanly to must + incremental warm step on a far jump (apart) without mounting 3+ viewports at once", () => {
    const geometry = geometryFromHeights(new Float64Array(600).fill(50));
    const viewHeight = 800;
    const beforeJump = { first: 0, last: 52 };
    const topAfterJump = 180 * 50;
    const next = scrollWarmWindow(geometry, topAfterJump, viewHeight, -1800, beforeJump);
    const must = rowsAcross(geometry, topAfterJump - 0.5 * viewHeight, topAfterJump + 1.5 * viewHeight);

    expect(next.first).toBeLessThanOrEqual(must.first);
    expect(next.last).toBeGreaterThanOrEqual(must.last);
    expect(must.first - next.first).toBeLessThanOrEqual(3);
    expect(next.last - must.last).toBeLessThanOrEqual(3);
  });
});

describe("snapshotGeometryFromMeasurements O(1) sparse snapshot", () => {
  test("captures view, prompt, and tail rows accurately on a 5,000-row chat and stays immutable after buffer mutation", async () => {
    const count = 5000;
    const { rows, measurements, estimateHeights, estimateGaps } = makeMeasurements(count, 50, 10);
    const viewIdx = 40;
    const viewTop = measurements[viewIdx]!.start + 12;

    const snap1 = snapshotGeometryFromMeasurements(rows, measurements, estimateHeights, estimateGaps, 0, viewTop);
    // Synchronous back-to-back call (stackTracker.commit + tailTracker.commit) reuses the same snapshot.
    const snap2 = snapshotGeometryFromMeasurements(rows, measurements, estimateHeights, estimateGaps, 0, viewTop);
    expect(snap2).toBe(snap1);

    // Exact view, prompt, and tail coordinates.
    expect(snap1.upperBoundTop(viewTop)).toBe(viewIdx + 1);
    expect(snap1.topAt(viewIdx)).toBe(measurements[viewIdx]!.start);
    expect(snap1.heightAt(viewIdx)).toBe(50);
    expect(snap1.topAt(count - 10)).toBe(measurements[count - 10]!.start);
    expect(snap1.topAt(count - 1)).toBe(measurements[count - 1]!.start);
    expect(snap1.heightAt(count - 1)).toBe(50);
    expect(snap1.totalHeight).toBe(measurements[count - 1]!.start + 50);

    // Mutate underlying virtualizer measurements in place (as @tanstack/virtual-core does).
    const origViewStart = measurements[viewIdx]!.start;
    const origTailStart = measurements[count - 1]!.start;
    measurements[viewIdx]!.start += 999;
    measurements[count - 1]!.start += 999;

    // Committed baseline remains immutable.
    expect(snap1.topAt(viewIdx)).toBe(origViewStart);
    expect(snap1.topAt(count - 1)).toBe(origTailStart);

    // After a microtask, the same-turn cache clears so the next commit sees fresh measurements.
    await Promise.resolve();
    const snap3 = snapshotGeometryFromMeasurements(rows, measurements, estimateHeights, estimateGaps, 0, viewTop);
    expect(snap3).not.toBe(snap1);
    expect(snap3.topAt(count - 1)).toBe(origTailStart + 999);
  });
});

describe("ReservePlanner O(1) scroll fast paths", () => {
  test("skips O(N) tops allocation once olderRoom is gone for the current first row", () => {
    const planner = new ReservePlanner();
    // Short tail (2 rows) with loadsOlder=true drops olderRoom immediately (`gone === rows[0].id`).
    const { rows, measurements, estimateHeights, estimateGaps } = makeMeasurements(4, 50, 10);
    const total = measurements[3]!.end;
    const input = {
      sessionId: "s-gone",
      rows,
      firstGap: 0,
      estimateHeights,
      estimateGaps,
      estimateTotalHeight: total,
      contentStart: 32,
      baseBottomPadding: 120,
      footRoom: 0,
      boxHeight: 800,
      rowWidth: 700,
      loadsOlder: true,
      canLoadNewer: false,
      earlierCount: 20,
      promptCount: 24,
      openAt: null,
      pendingScroll: false,
      rowIndexOf: (list: readonly AcpmuxRow[], id: string) => {
        const idx = list.findIndex((r) => r.id === id);
        return idx >= 0 ? idx : undefined;
      },
    };
    const first = planner.plan(input);
    expect(first.older).toBe(0);
    expect(first.olderState?.gone).toBe(rows[0]!.id);
    planner.commit(first, measurements, rows, estimateHeights, estimateGaps, 700);

    // Next render while scrolling keeps the exact same gone state without allocating a new `prevRows.tops`.
    const second = planner.plan(input);
    expect(second.older).toBe(0);
    expect(second.olderState).toBe(first.olderState);
    expect(second.prevRows).toBe(first.prevRows);

    // Committing a measured row taller than estimate must still reflect in bareContent, and the
    // subsequent pure-scroll render reuses that exact bareContent in O(1) without reallocating tops.
    const taller = measurements.map((m, idx) => (idx === 0 ? { ...m, size: m.size + 40, end: m.end + 40 } : m));
    planner.commit(second, taller, rows, estimateHeights, estimateGaps, 700);
    const afterMeasure = planner.plan(input);
    expect(afterMeasure.bareContent).toBe(first.bareContent + 40);
    planner.commit(afterMeasure, taller, rows, estimateHeights, estimateGaps, 700);
    const afterCommitScroll = planner.plan(input);
    expect(afterCommitScroll.bareContent).toBe(afterMeasure.bareContent);
    expect(afterCommitScroll.prevRows).toBe(afterMeasure.prevRows);
  });
});
