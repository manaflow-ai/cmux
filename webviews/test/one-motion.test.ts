import { expect, test } from "bun:test";
import { judgeOneMotion, splitsOf } from "../src/layout/oneMotion";

// src/layout/oneMotion.ts: one change, one motion (Leo, 2026-12-12: "the layout moves as one, not
// multiple motions").

test("a box that glides one way and rests once is one motion", () => {
  expect(splitsOf("box", [100, 100, 86, 79, 77.5, 77.5, 77.5])).toEqual([]);
});

test("rows that rise with the composer and glide back down split the motion (Leo's recording)", () => {
  // Measured on the TanStack list under a short reply before the fix: up 14.1+6.9+1.5, then down 10.6+5.9+...
  const rows = [400, 385.9, 379, 377.5, 377.5, 377.5, 388.1, 394, 397, 398.6, 399.5, 399.5];
  const [split] = splitsOf("row", rows);
  expect(split?.kind).toBe("reversal");
  expect(split?.frame).toBe(6);
});

test("a box that stops and moves on the same way is a restart", () => {
  const [split] = splitsOf("controls", [500, 490, 490, 480, 480, 480, 480, 480]);
  expect(split?.kind).toBe("restart");
});

test("two changes apart in time are two motions, not a split", () => {
  expect(splitsOf("box", [100, 90, 85, 85, 85, 85, 85, 95, 100, 100])).toEqual([]);
});

test("subpixel jitter is no move, and a box that leaves the view ends its track", () => {
  expect(splitsOf("box", [100, 100.3, 99.9, 100.2, undefined as unknown as number, 50, 50])).toEqual([]);
});

test("the verdict counts each split track once", () => {
  const verdict = judgeOneMotion(
    new Map([
      ["a", [0, 10, 0, 10, 0]],
      ["b", [0, 0, 0]],
    ]),
  );
  expect(verdict.split).toBe(1);
  expect(verdict.splits).toHaveLength(1);
});
