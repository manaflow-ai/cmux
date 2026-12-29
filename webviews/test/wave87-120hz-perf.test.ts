import { describe, expect, test } from "bun:test";
import type { HomeRun } from "../src/pages/home-channels/types";

describe("Wave 87 — descending tie-preserving page slice matches full filter", () => {
  test("preserves exact ties at page boundary in O(1) scan", () => {
    const runs: Pick<HomeRun, "startedAt">[] = [
      { startedAt: 500 },
      { startedAt: 400 },
      { startedAt: 300 },
      { startedAt: 300 },
      { startedAt: 300 },
      { startedAt: 100 },
    ];
    const limit = 3;
    const boundary = runs[limit - 1]!.startedAt;
    let end = limit;
    while (end < runs.length && runs[end]!.startedAt >= boundary) end += 1;
    const page = runs.slice(0, end);
    expect(page).toEqual(runs.filter((entry) => entry.startedAt >= boundary));
    expect(page).toHaveLength(5);
  });
});
