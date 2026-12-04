import { expect, test } from "bun:test";
import { placeRowsIndexed, type PlacedLayout, visibleLayoutRange } from "../model";
import { standInRanges, standInRun } from "./standIns";

test("the overscan's rows no mounted range holds, in order", () => {
  expect(standInRanges({ first: 10, last: 40 }, [{ first: 18, last: 30 }])).toEqual([
    { first: 10, last: 18 },
    { first: 30, last: 40 },
  ]);
  expect(
    standInRanges({ first: 10, last: 40 }, [
      { first: 0, last: 12 },
      { first: 20, last: 22 },
      { first: 35, last: 90 },
    ]),
  ).toEqual([
    { first: 12, last: 20 },
    { first: 22, last: 35 },
  ]);
});

test("none where the mounted rows cover the overscan, all of it where none are mounted there", () => {
  expect(standInRanges({ first: 10, last: 40 }, [{ first: 5, last: 50 }])).toEqual([]);
  expect(standInRanges({ first: 10, last: 40 }, [])).toEqual([{ first: 10, last: 40 }]);
  expect(standInRanges({ first: 10, last: 40 }, [{ first: 50, last: 60 }])).toEqual([{ first: 10, last: 40 }]);
  expect(standInRanges({ first: 0, last: 0 }, [{ first: 0, last: 5 }])).toEqual([]);
});

/// 400 rows of 28 px placed one after another, as a long run of tool steps.
function stepRows(count = 400, height = 28): PlacedLayout {
  const estimate = {
    tops: new Float64Array(count),
    heights: new Float64Array(count).fill(height),
    totalHeight: 0,
    gaps: new Float64Array(count),
    tailGap: 0,
    restBand: 0,
    scale: 1,
  };
  return placeRowsIndexed(estimate, () => undefined);
}

test("the stand-in run holds the unsnapped one at every offset", () => {
  const layout = stepRows();
  const height = 800;
  const step = height / 2;
  for (let shown = 0; shown < layout.totalHeight - height; shown += 7) {
    const snapped = standInRun(layout, shown, height, step);
    const exact = visibleLayoutRange(layout, shown - height, height * 3, 0);
    expect(snapped.first).toBeLessThanOrEqual(exact.first);
    expect(snapped.last).toBeGreaterThanOrEqual(exact.last);
  }
});

test("the stand-in run moves once a warm step, not once a row", () => {
  const layout = stepRows();
  const height = 800;
  const step = height / 2;
  const runs = new Set<string>();
  // One warm step of offsets, all rounding to the same snapped offset: 14 rows cross the view's edge.
  for (let shown = 1200 - step / 2 + 1; shown < 1200 + step / 2; shown += 4) {
    const run = standInRun(layout, shown, height, step);
    runs.add(`${run.first}:${run.last}`);
  }
  expect(runs.size).toBe(1);
});
