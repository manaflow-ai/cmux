import { describe, expect, test } from "bun:test";
import { clipEnteringAbove } from "../../../chat/transcript/conversation/enteringAbove";

const ids = (count: number) => Array.from({ length: count }, (_, index) => `row-${index}`);

describe("clipEnteringAbove", () => {
  const rows = ids(100);
  const idAt = (index: number) => rows[index];

  test("a few rows coming in above the view mount at once", () => {
    const mounted = new Set(rows.slice(80, 100));
    expect(clipEnteringAbove([{ first: 75, last: 100 }], 90, idAt, mounted)).toBeUndefined();
  });

  test("a fold that lets many rows in above the view takes the ones nearest it, a few a frame", () => {
    const mounted = new Set([...rows.slice(60, 63), ...rows.slice(88, 100)]);
    expect(clipEnteringAbove([{ first: 20, last: 100 }], 90, idAt, mounted)).toEqual([
      { first: 60, last: 63 },
      { first: 80, last: 100 },
    ]);
  });

  test("the frames after take the next few, until every row is in", () => {
    const wanted = [{ first: 20, last: 100 }];
    const mounted = new Set(rows.slice(80, 100));
    let frames = 0;
    for (;;) {
      frames += 1;
      const ranges = clipEnteringAbove(wanted, 90, idAt, mounted) ?? wanted;
      for (const { first, last } of ranges) for (let index = first; index < last; index += 1) mounted.add(rows[index]!);
      if (ranges === wanted) break;
    }
    // 60 rows, 8 a frame: seven frames of 8, the last 4 in the eighth.
    expect(frames).toBe(8);
    expect(rows.slice(20, 100).every((id) => mounted.has(id))).toBe(true);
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
      { first: 22, last: 40 },
      { first: 50, last: 60 },
    ]);
  });
});
