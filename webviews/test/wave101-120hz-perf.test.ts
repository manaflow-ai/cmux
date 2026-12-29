import { describe, expect, test } from "bun:test";
import { insertSortedUnique } from "../src/ui/virtualRange";

describe("Wave 101 120Hz virtual rangeExtractor perf regressions", () => {
  test("insertSortedUnique preserves strict ascending order and deduplicates across all boundary positions", () => {
    // Contiguous visible window [10..15]
    const indexes = [10, 11, 12, 13, 14, 15];
    const max = 49;

    // Out-of-bounds and negative values are ignored
    insertSortedUnique(indexes, -1, max);
    insertSortedUnique(indexes, 50, max);
    insertSortedUnique(indexes, 100, max);
    expect(indexes).toEqual([10, 11, 12, 13, 14, 15]);

    // Already-present values exit without modifying
    insertSortedUnique(indexes, 10, max);
    insertSortedUnique(indexes, 13, max);
    insertSortedUnique(indexes, 15, max);
    expect(indexes).toEqual([10, 11, 12, 13, 14, 15]);

    // Tab stops / pinned endpoints before, between, and after the visible window
    insertSortedUnique(indexes, 0, max);
    insertSortedUnique(indexes, max, max);
    insertSortedUnique(indexes, 5, max);
    insertSortedUnique(indexes, 6, max);
    insertSortedUnique(indexes, 4, max);
    insertSortedUnique(indexes, 30, max);
    insertSortedUnique(indexes, 29, max);
    insertSortedUnique(indexes, 31, max);
    expect(indexes).toEqual([0, 4, 5, 6, 10, 11, 12, 13, 14, 15, 29, 30, 31, 49]);
  });

  test("insertSortedUnique handles empty lists and empty range counts safely", () => {
    const empty: number[] = [];
    insertSortedUnique(empty, 0, -1);
    expect(empty).toEqual([]);

    insertSortedUnique(empty, 7);
    insertSortedUnique(empty, 2);
    insertSortedUnique(empty, 7);
    insertSortedUnique(empty, 5);
    insertSortedUnique(empty, -3);
    expect(empty).toEqual([2, 5, 7]);
  });

  test("insertSortedUnique matches reference Set+sort semantics for randomized scroll & pin sequences", () => {
    let seed = 0x12345678;
    const rand = (n: number) => {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
      return seed % n;
    };

    for (let trial = 0; trial < 50; trial += 1) {
      const count = rand(40);
      const max = count - 1;
      const start = count > 0 ? rand(count) : 0;
      const len = count > 0 ? rand(Math.min(12, count - start + 1)) : 0;
      const base: number[] = [];
      for (let i = start; i < start + len; i += 1) base.push(i);

      const extras: number[] = [];
      for (let k = 0; k < 10; k += 1) extras.push(rand(count + 8) - 3);

      const got = base.slice();
      for (let k = 0; k < extras.length; k += 1) insertSortedUnique(got, extras[k]!, max);

      const expectedSet = new Set(base);
      for (let k = 0; k < extras.length; k += 1) {
        const v = extras[k]!;
        if (v >= 0 && v < count) expectedSet.add(v);
      }
      const expected = [...expectedSet].sort((a, b) => a - b);
      expect(got).toEqual(expected);
    }
  });
});
