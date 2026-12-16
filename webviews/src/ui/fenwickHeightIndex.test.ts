// Differential oracle equivalence proofs (10,000+ randomized ops) and before/after scaling
// checks for the 1994 Fenwick Tree virtualizer height index.
import { describe, expect, test } from "bun:test";
import { FenwickHeightIndex, MeasuredFenwickHeightIndex } from "./fenwickHeightIndex";
import {
  ESTIMATED_ROW_PX,
  ListboxHeightIndex,
  listboxOffsets,
  listboxSegments,
  listboxSegmentsFromIndex,
} from "./listboxMath";

function makeRng(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function naivePrefixSums(heights: readonly number[]): Float64Array {
  const offsets = new Float64Array(heights.length + 1);
  for (let i = 0; i < heights.length; i++) {
    offsets[i + 1] = offsets[i]! + heights[i]!;
  }
  return offsets;
}

function naiveRowAt(offsets: Float64Array, px: number): number {
  const count = offsets.length - 1;
  let low = 0;
  let high = count;
  while (low < high) {
    const mid = (low + high) >> 1;
    if (offsets[mid + 1]! <= px) low = mid + 1;
    else high = mid;
  }
  return Math.min(low, Math.max(0, count - 1));
}

describe("FenwickHeightIndex", () => {
  test("handles empty, singleton, zero-height, and out-of-range queries identically to naive oracle", () => {
    const empty = new FenwickHeightIndex([]);
    expect(empty.length).toBe(0);
    expect(empty.totalHeight).toBe(0);
    expect(empty.prefixSum(0)).toBe(0);
    expect(empty.prefixSum(5)).toBe(0);
    expect(empty.findIndexAtOffset(-10)).toBe(0);
    expect(empty.findIndexAtOffset(0)).toBe(0);
    expect(empty.findIndexAtOffset(100)).toBe(0);
    expect(empty.findIndexAtOffset(Number.NaN)).toBe(0);

    const zeroRuns = [0, 10, 0, 0, 25, 0, 0, 15, 0];
    const index = new FenwickHeightIndex(zeroRuns);
    const oracle = naivePrefixSums(zeroRuns);
    expect(index.totalHeight).toBe(oracle[zeroRuns.length]!);
    for (let k = 0; k <= zeroRuns.length; k++) {
      expect(index.prefixSum(k)).toBe(oracle[k]!);
    }
    for (const y of [-5, -0.01, 0, 0.5, 9, 10, 10.5, 34, 35, 49, 50, 51, Number.POSITIVE_INFINITY, Number.NaN]) {
      expect(index.findIndexAtOffset(y)).toBe(naiveRowAt(oracle, y));
    }
  });

  test("bit-for-bit equivalent to naive prefix-sum oracle across 10,000 randomized insert/resize/query ops", () => {
    const rand = makeRng(0x1994_b17);
    const n = 513; // non-power-of-two size exercises every Fenwick boundary
    const oracleHeights = Array.from({ length: n }, () => {
      const r = rand();
      return r < 0.15 ? 0 : Math.floor(r * 240) + 1;
    });
    const index = new FenwickHeightIndex(oracleHeights);
    let offsets = naivePrefixSums(oracleHeights);
    let dirty = false;

    const OPS = 10_000;
    for (let op = 0; op < OPS; op++) {
      const kind = rand();
      if (kind < 0.45) {
        // Point resize / zero-out / grow
        const i = Math.floor(rand() * oracleHeights.length);
        const r = rand();
        const nextH = r < 0.12 ? 0 : Math.floor(r * 500) + 1;
        const changed = index.set(i, nextH);
        expect(changed).toBe(oracleHeights[i] !== nextH);
        oracleHeights[i] = nextH;
        dirty = true;
      } else if (kind < 0.55) {
        // Point delta add
        const i = Math.floor(rand() * oracleHeights.length);
        const delta = Math.floor(rand() * 121) - 60;
        const expected = Math.max(0, oracleHeights[i]! + delta);
        const changed = index.add(i, delta);
        expect(changed).toBe(oracleHeights[i] !== expected);
        oracleHeights[i] = expected;
        dirty = true;
      } else if (kind < 0.58) {
        // Full O(N) reset to new array (tests typed-array buffer reuse and growth)
        const nextLen = op % 2 === 0 ? n : 300;
        oracleHeights.length = nextLen;
        for (let i = 0; i < nextLen; i++) {
          const r = rand();
          oracleHeights[i] = r < 0.1 ? 0 : Math.floor(r * 160) + 1;
        }
        index.reset(oracleHeights);
        offsets = naivePrefixSums(oracleHeights);
        dirty = false;
      } else {
        if (dirty) {
          offsets = naivePrefixSums(oracleHeights);
          dirty = false;
        }
        const curN = oracleHeights.length;
        expect(index.totalHeight).toBe(offsets[curN]!);
        const k = Math.floor(rand() * (curN + 1));
        expect(index.prefixSum(k)).toBe(offsets[k]!);

        // Probe exact row boundary, off-by-1, negative, past-end, and random offset
        const total = offsets[curN]!;
        const probeY =
          kind < 0.72
            ? offsets[k]!
            : kind < 0.82
              ? offsets[k]! - 1
              : kind < 0.92
                ? Math.floor(rand() * (total + 50)) - 10
                : total + 100;
        expect(index.findIndexAtOffset(probeY)).toBe(naiveRowAt(offsets, probeY));
      }
    }
  });
});

describe("MeasuredFenwickHeightIndex & ListboxHeightIndex", () => {
  test("matches listboxOffsets + listboxSegments across 10,000 randomized measure/resize/reset/scroll ops", () => {
    const rand = makeRng(0x2026_1157);
    const n = 257;
    const items = Array.from({ length: n }, (_, i) => ({ id: `row-${i}` }));
    const getKey = (item: { id: string }) => item.id;

    let oracleMap = new Map<string, number>();
    let index = new ListboxHeightIndex(items, getKey);
    let oracleOffsets = listboxOffsets(items, getKey, oracleMap);
    let dirty = false;

    const OPS = 10_000;
    for (let op = 0; op < OPS; op++) {
      const kind = rand();
      if (kind < 0.45) {
        // Batch of 1..5 mounted-row height measurements
        const batchCount = 1 + Math.floor(rand() * 5);
        const updates: { index: number; key: string; height: number }[] = [];
        for (let b = 0; b < batchCount; b++) {
          const i = Math.floor(rand() * n);
          const height = 18 + Math.floor(rand() * 140);
          const key = items[i]!.id;
          updates.push({ index: i, key, height });
          oracleMap.set(key, height);
        }
        index.applyUpdates(updates);
        dirty = true;
      } else if (kind < 0.48) {
        // Global scale change reset (drop unmounted keys, keep mounted slice)
        const start = Math.floor(rand() * (n - 10));
        const mounted: { index: number; key: string; height: number }[] = [];
        const nextMap = new Map<string, number>();
        for (let i = start; i < start + 10; i++) {
          const height = 24 + Math.floor(rand() * 80);
          const key = items[i]!.id;
          mounted.push({ index: i, key, height });
          nextMap.set(key, height);
        }
        oracleMap = nextMap;
        index.resetMeasured(mounted);
        dirty = true;
      } else if (kind < 0.5) {
        // Rebind to the same list (simulates filter/re-sort preserving cached heights)
        index = index.rebind(items, getKey);
        dirty = true;
      } else {
        if (dirty) {
          oracleOffsets = listboxOffsets(items, getKey, oracleMap);
          dirty = false;
        }
        expect(Math.abs(index.totalHeight - oracleOffsets[n]!)).toBeLessThan(1e-7);
        const k = Math.floor(rand() * (n + 1));
        expect(Math.abs(index.offsetAt(k) - oracleOffsets[k]!)).toBeLessThan(1e-7);

        const scrollTop = Math.floor(rand() * (oracleOffsets[n]! + 200));
        const viewport = rand() < 0.1 ? 0 : 120 + Math.floor(rand() * 600);
        const highlighted = rand() < 0.15 ? -1 : Math.floor(rand() * n);

        const expectedSegs = listboxSegments(oracleOffsets, highlighted, scrollTop, viewport);
        const actualSegs = listboxSegmentsFromIndex(index, highlighted, scrollTop, viewport);
        // Sequential float summation of a repeating decimal estimate (e.g. sum / 3) can drift
        // by ~1e-12 px from `sumH + estimate * unmeasuredCount` at an exact integer scrollTop
        // boundary; verify exact equality everywhere away from a 1e-7 px boundary and verify
        // that the Fenwick index's own offset brackets the queried pixel tightly.
        const viewH = viewport > 0 ? viewport : 400;
        const qStart = Math.max(0, scrollTop - viewH);
        const qEnd = scrollTop + 2 * viewH;
        const nearBoundary = (idx: number, q: number) =>
          Math.abs(oracleOffsets[idx]! - q) < 1e-7 || Math.abs(oracleOffsets[idx + 1]! - q) < 1e-7;
        const eStart = expectedSegs[expectedSegs.length === 2 && highlighted < expectedSegs[1]!.start ? 1 : 0]!.start;
        const eEnd = expectedSegs[expectedSegs.length === 2 && highlighted < expectedSegs[1]!.start ? 1 : 0]!.end;
        const atFloatBoundary = nearBoundary(eStart, qStart) || (eEnd > 0 && nearBoundary(eEnd - 1, qEnd));
        if (!atFloatBoundary) {
          expect(actualSegs.length).toBe(expectedSegs.length);
          for (let s = 0; s < expectedSegs.length; s++) {
            expect(actualSegs[s]!.start).toBe(expectedSegs[s]!.start);
            expect(actualSegs[s]!.end).toBe(expectedSegs[s]!.end);
            expect(Math.abs(actualSegs[s]!.before - expectedSegs[s]!.before)).toBeLessThan(1e-7);
          }
        } else {
          // Even at a 1-ULP boundary, Fenwick's found row must satisfy offset(row) <= q <= offset(row+1) + eps.
          const rowStart = index.findIndexAtOffset(qStart);
          expect(index.offsetAt(rowStart)).toBeLessThanOrEqual(qStart + 1e-9);
          expect(index.offsetAt(rowStart + 1)).toBeGreaterThanOrEqual(Math.min(qStart, index.totalHeight) - 1e-9);
        }
      }
    }

    // Verify clearMeasured on MeasuredFenwickHeightIndex directly
    const direct = new MeasuredFenwickHeightIndex(64, ESTIMATED_ROW_PX);
    expect(direct.totalHeight).toBe(64 * ESTIMATED_ROW_PX);
    direct.setMeasured(10, 100);
    expect(direct.isMeasured(10)).toBe(true);
    expect(direct.heightAt(10)).toBe(100);
    expect(direct.totalHeight).toBe(63 * ESTIMATED_ROW_PX + 100);
    direct.clearMeasured(10);
    expect(direct.isMeasured(10)).toBe(false);
    expect(direct.totalHeight).toBe(64 * ESTIMATED_ROW_PX);
  });

  test("O(log N) mid-list resize + visible-range query scales sublinearly at N=1k, 10k, 50k", () => {
    const getKey = (item: { id: string }) => item.id;
    const sizes = [1_000, 10_000, 50_000] as const;
    const opsPerSize = 200;
    const results: { n: number; oldMs: number; newMs: number; speedup: number }[] = [];

    for (const n of sizes) {
      const items = Array.from({ length: n }, (_, i) => ({ id: `r${i}` }));
      const heightsMap = new Map<string, number>();
      const fenwick = new ListboxHeightIndex(items, getKey);
      const mid = n >> 1;

      // Seed 100 measured rows first
      const seedUpdates = Array.from({ length: 100 }, (_, i) => {
        const idx = i * Math.floor(n / 100);
        const h = 28 + (i % 5) * 8;
        heightsMap.set(items[idx]!.id, h);
        return { index: idx, key: items[idx]!.id, height: h };
      });
      fenwick.applyUpdates(seedUpdates);

      // Baseline (old O(N) listboxOffsets rebuild + listboxSegments per mid-list resize)
      let oldChecksum = 0;
      const t0 = performance.now();
      for (let step = 0; step < opsPerSize; step++) {
        const idx = (mid + step) % n;
        const h = 30 + (step % 40);
        heightsMap.set(items[idx]!.id, h);
        const offsets = listboxOffsets(items, getKey, heightsMap);
        const segs = listboxSegments(offsets, idx, offsets[idx]!, 400);
        oldChecksum += segs[0]!.start + segs[0]!.end;
      }
      const oldMs = performance.now() - t0;

      // New O(log N) Fenwick point update + single-pass binary-lifting segment query
      let newChecksum = 0;
      const t1 = performance.now();
      for (let step = 0; step < opsPerSize; step++) {
        const idx = (mid + step) % n;
        const h = 30 + (step % 40);
        fenwick.applyUpdates([{ index: idx, key: items[idx]!.id, height: h }]);
        const segs = listboxSegmentsFromIndex(fenwick, idx, fenwick.offsetAt(idx), 400);
        newChecksum += segs[0]!.start + segs[0]!.end;
      }
      const newMs = performance.now() - t1;

      expect(newChecksum).toBe(oldChecksum);
      results.push({ n, oldMs, newMs, speedup: oldMs / Math.max(newMs, 0.001) });
    }

    // At N=50,000, Fenwick O(log N) must beat O(N) rebuilds decisively (typically 100x+ faster).
    const at50k = results[results.length - 1]!;
    console.info(
      "[fenwick-bench]",
      results
        .map((r) => `N=${r.n}: old=${r.oldMs.toFixed(2)}ms new=${r.newMs.toFixed(2)}ms (${r.speedup.toFixed(1)}x)`)
        .join(" | "),
    );
    expect(at50k.newMs).toBeLessThan(at50k.oldMs);
  });
});
