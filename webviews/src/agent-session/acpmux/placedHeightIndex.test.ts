import { describe, expect, test } from "bun:test";
import { PlacedHeightIndex, placedIndexStats, type GapBetween } from "../../chat/transcript/placedHeightIndex";

/// placeRows' left-to-right walk: a drawn row's gap comes from the nearest drawn row above it.
function sequential(heights: readonly number[], marks: readonly number[], between: GapBetween) {
  const tops: number[] = [];
  let top = 0;
  let last = -1;
  for (let index = 0; index < heights.length; index += 1) {
    if (heights[index]! > 0) {
      if (last >= 0) top += between(marks[last]!, marks[index]!);
      last = index;
    }
    tops.push(top);
    top += heights[index]!;
  }
  return { tops, total: top };
}

function bruteTops(heights: readonly number[]): number[] {
  const tops: number[] = [];
  let top = 0;
  for (const height of heights) {
    tops.push(top);
    top += height;
  }
  return tops;
}

describe("PlacedHeightIndex", () => {
  test("matches full prefix geometry across block boundaries", () => {
    const heights = Array.from({ length: 192 }, (_, index) => (index * 7) % 23);
    const index = PlacedHeightIndex.fromHeights(heights);
    const tops = bruteTops(heights);
    expect(index.count).toBe(heights.length);
    expect(index.totalHeight).toBe(heights.reduce((sum, height) => sum + height, 0));
    expect([...index.materializeHeights()]).toEqual(heights);
    expect([...index.materializeTops()]).toEqual(tops);
    for (const at of [0, 1, 63, 64, 65, 127, 128, 191, 192])
      expect(index.topAt(at)).toBe(at === 192 ? index.totalHeight : tops[at]);
    for (const at of [0, 1, 63, 64, 65, 127, 128, 191]) expect(index.heightAt(at)).toBe(heights[at]);
  });

  test("updates one row without mutating the previous snapshot", () => {
    const before = PlacedHeightIndex.fromHeights([4, 5, 6, 7, 8, 9, 10]);
    const after = before.update(4, 30);
    expect(after).not.toBe(before);
    expect(before.heightAt(4)).toBe(8);
    expect(before.topAt(6)).toBe(39);
    expect(after.heightAt(4)).toBe(30);
    expect(after.topAt(6)).toBe(61);
    expect(after.totalHeight).toBe(71);
  });

  test("appends rows and preserves old geometry", () => {
    const before = PlacedHeightIndex.fromHeights(Array.from({ length: 70 }, () => 10));
    const after = before.append([2, 3, 4]);
    expect(before.count).toBe(70);
    expect(after.count).toBe(73);
    expect(before.totalHeight).toBe(700);
    expect(after.totalHeight).toBe(709);
    expect(after.topAt(70)).toBe(700);
    expect(after.materializeHeights().slice(68)).toEqual(new Float64Array([10, 10, 2, 3, 4]));
  });

  // `capacity <<= 1` wrapped to 0 past 2^31 leaves and doubled 0 forever: a splice past the most the tree spans
  // throws at once (scripts/check-cursor-loops.ts asks every loop here to say why it ends).
  test("a splice past the most rows the tree spans throws instead of doubling forever", () => {
    const rows = { length: 2 ** 37 } as ArrayLike<number>;
    expect(() => PlacedHeightIndex.empty().splice(0, rows)).toThrow(RangeError);
  });

  test("upper-bound lookup skips rows whose tops are equal", () => {
    const index = PlacedHeightIndex.fromHeights([0, 0, 12, 0, 8]);
    expect(index.upperBoundTop(-1)).toBe(0);
    expect(index.upperBoundTop(0)).toBe(3);
    expect(index.upperBoundTop(11)).toBe(3);
    expect(index.upperBoundTop(12)).toBe(5);
  });

  test("upper-bound descends across padded capacity leaves", () => {
    const heights = Array.from({ length: 258 }, (_, index) => (index * 17) % 5);
    const index = PlacedHeightIndex.fromHeights(heights);
    let top = 0;
    for (let target = -1; target <= index.totalHeight + 1; target += 0.5) {
      let expected = 0;
      top = 0;
      while (expected < heights.length && top <= target) {
        top += heights[expected]!;
        expected += 1;
      }
      expect(index.upperBoundTop(target)).toBe(expected);
    }
  });

  test("normalizes invalid measurements without shifting rows", () => {
    const index = PlacedHeightIndex.fromHeights([1, Number.NaN, Number.POSITIVE_INFINITY, -4, 2]);
    expect([...index.materializeHeights()]).toEqual([1, 0, 0, 0, 2]);
    expect(index.count).toBe(5);
    expect(index.totalHeight).toBe(3);
    expect(index.topAt(4)).toBe(1);
    const appended = index.append([Number.NaN, 3]);
    expect([...appended.materializeHeights()]).toEqual([1, 0, 0, 0, 2, 0, 3]);
  });

  test("re-sums fractional leaves when corrections settle to zero", () => {
    const values = [0.1, 0.2, ...Array.from({ length: 63 }, () => 0)];
    const index = PlacedHeightIndex.fromHeights(values).update(0, 0).update(1, 0);
    expect(index.totalHeight).toBe(0);
    expect(index.topAt(64)).toBe(0);
    expect(index.upperBoundTop(0)).toBe(65);
  });

  test("updates stay logarithmic in the number of rows", () => {
    const small = PlacedHeightIndex.fromHeights(new Float64Array(4_096).fill(20));
    const large = PlacedHeightIndex.fromHeights(new Float64Array(262_144).fill(20));
    const smallStart = performance.now();
    let smallNext = small;
    for (let index = 0; index < 1_000; index += 1) smallNext = smallNext.update(2_048, 21 + (index % 2));
    const smallMs = performance.now() - smallStart;
    const largeStart = performance.now();
    let largeNext = large;
    for (let index = 0; index < 1_000; index += 1) largeNext = largeNext.update(131_072, 21 + (index % 2));
    const largeMs = performance.now() - largeStart;
    expect(smallNext.totalHeight).toBe(largeNext.totalHeight - (262_144 - 4_096) * 20);
    // A generous ratio catches accidental full-array copies without making the
    // assertion depend on a particular machine's absolute clock speed.
    expect(largeMs).toBeLessThan(Math.max(50, smallMs * 8));
  });

  test("gap-aware: tops, gaps and upper bounds match the sequential walk across leaves", () => {
    const between: GapBetween = (before, next) => (before === next ? 0 : 8 + before + 2 * next);
    for (const count of [1, 63, 64, 65, 200, 700]) {
      const heights = Array.from({ length: count }, (_, index) => ((index * 37) % 7 < 3 ? 0 : ((index * 13) % 40) + 1));
      const marks = Array.from({ length: count }, (_, index) => (index * 5) % 9);
      const index = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
      const { tops, total } = sequential(heights, marks, between);
      expect(index.totalHeight).toBe(total);
      expect([...index.materializeTops()]).toEqual(tops);
      for (let at = 0; at < count; at += 1) {
        expect(index.topAt(at)).toBe(tops[at]!);
        expect(index.markAt(at)).toBe(marks[at]!);
        expect(index.gapAt(at)).toBe(at > 0 ? tops[at]! - tops[at - 1]! - heights[at - 1]! : 0);
      }
      for (let target = -1; target <= total + 1; target += 3) {
        let expected = 0;
        while (expected < count && tops[expected]! <= target) expected += 1;
        expect(index.upperBoundTop(target)).toBe(expected);
      }
    }
  });

  test("gap-aware: a row that starts or stops drawing moves its neighbours' gaps", () => {
    const between: GapBetween = (before, next) => (before === 1 ? 24 : next === 2 ? 16 : 4);
    const heights = [10, 0, 0, 30, 0, 20];
    const marks = [1, 2, 3, 2, 3, 2];
    let index = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
    const check = () => {
      const { tops, total } = sequential(heights, marks, between);
      expect([...index.materializeTops()]).toEqual(tops);
      expect(index.totalHeight).toBe(total);
    };
    check();
    for (const [at, height] of [
      [1, 5],
      [3, 0],
      [0, 0],
      [5, 0],
      [0, 7],
    ] as const) {
      const before = index;
      index = index.update(at, height);
      heights[at] = height;
      check();
      expect(before).not.toBe(index);
    }
  });

  test("gap-aware: splice keeps the prefix and replaces the tail, growing or shrinking", () => {
    const between: GapBetween = (before, next) => before * 3 + next;
    const heights = Array.from({ length: 300 }, (_, index) => (index % 4 === 0 ? 0 : index % 11));
    const marks = Array.from({ length: 300 }, (_, index) => index % 5);
    const full = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
    for (const [from, length] of [
      [0, 10],
      [64, 0],
      [100, 400],
      [299, 1],
      [300, 70],
      [130, 3],
    ] as const) {
      const tail = Array.from({ length }, (_, offset) => (offset % 3 === 0 ? 0 : 5 + (offset % 7)));
      const tailMarks = Array.from({ length }, (_, offset) => (offset * 7) % 5);
      const spliced = full.splice(from, tail, tailMarks);
      const nextHeights = [...heights.slice(0, from), ...tail];
      const nextMarks = [...marks.slice(0, from), ...tailMarks];
      const { tops, total } = sequential(nextHeights, nextMarks, between);
      expect(spliced.count).toBe(nextHeights.length);
      expect([...spliced.materializeTops()]).toEqual(tops);
      expect(spliced.totalHeight).toBe(total);
      // The source snapshot is untouched.
      expect(full.count).toBe(300);
      expect(full.topAt(299)).toBe(sequential(heights, marks, between).tops[299]!);
    }
  });

  test("gap-aware: own gaps apply between drawn rows only", () => {
    const index = PlacedHeightIndex.fromRows([0, 10, 0, 10, 10], undefined, [9, 9, 9, 3, 5]);
    expect([...index.materializeTops()]).toEqual([0, 0, 10, 13, 28]);
    expect(index.totalHeight).toBe(38);
    expect(index.lastMarks).toEqual({ last: 0, beforeLast: 0 });
  });
});

describe("PlacedHeightIndex rows in view", () => {
  const between: GapBetween = (before, next) => ((before + next) % 4) + 1;
  const count = 35_000;
  const heights = Array.from({ length: count }, (_, index) => (index % 11 === 0 ? 0 : 20 + (index % 9)));
  const marks = Array.from({ length: count }, (_, index) => (index * 7) % 5);

  test("the rows in view share one prefix walk per leaf, however long the chat", () => {
    const god = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
    const { tops } = sequential(heights, marks, between);
    // A frame draws every mounted row: its top and the gap under it (VirtualTranscript drawRowFrames).
    const first = 34_900;
    const walks = placedIndexStats.prefixWalks;
    for (let at = first; at < first + 60; at += 1) {
      expect(god.topAt(at)).toBeCloseTo(tops[at]!, 6);
      god.gapAt(at + 1);
    }
    // 60 rows span at most two leaves of 64.
    expect(placedIndexStats.prefixWalks - walks).toBeLessThanOrEqual(2);
  });

  test("a leaf's shared walk answers the same as a walk of its own, and a new snapshot walks again", () => {
    const base = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
    const asked = Array.from({ length: 200 }, (_, offset) => 20_000 + offset * 3);
    const together = asked.map((at) => [base.topAt(at), base.gapAt(at)]);
    for (const [slot, at] of asked.entries()) {
      const alone = PlacedHeightIndex.fromRows(heights, marks, undefined, { between });
      expect([alone.topAt(at), alone.gapAt(at)]).toEqual(together[slot]!);
    }
    // The next snapshot (a streamed token grows the last row) is another tree: nothing is kept from this one.
    const next = base.update(count - 1, 99, marks[count - 1]);
    const before = base.topAt(count - 1);
    const walks = placedIndexStats.prefixWalks;
    const after = next.topAt(count - 1);
    expect(after).toBeGreaterThan(before - 1);
    expect(placedIndexStats.prefixWalks - walks).toBe(1);
  });
});
