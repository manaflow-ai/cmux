import { describe, expect, test } from "bun:test";
import { clipEnteringAbove } from "./enteringAbove";

const ids = (count: number) => Array.from({ length: count }, (_, index) => `row-${index}`);

describe("clipEnteringAbove", () => {
  const rows = ids(100);
  const idAt = (index: number) => rows[index];

  test("a few rows coming in above the view mount at once", () => {
    const mounted = new Set(rows.slice(80, 100));
    expect(clipEnteringAbove([{ first: 75, last: 100 }], 90, idAt, mounted)).toBeUndefined();
  });

  test("a fold that lets many rows in above the view keeps only the ones it had", () => {
    const mounted = new Set([...rows.slice(60, 63), ...rows.slice(88, 100)]);
    expect(clipEnteringAbove([{ first: 20, last: 100 }], 90, idAt, mounted)).toEqual([
      { first: 60, last: 63 },
      { first: 88, last: 100 },
    ]);
  });

  test("rows in and under the view always mount", () => {
    expect(
      clipEnteringAbove(
        [
          { first: 0, last: 40 },
          { first: 50, last: 60 },
        ],
        30,
        idAt,
        new Set(),
      ),
    ).toEqual([
      { first: 30, last: 40 },
      { first: 50, last: 60 },
    ]);
  });
});
