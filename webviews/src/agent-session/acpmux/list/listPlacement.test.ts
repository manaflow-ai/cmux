import { describe, expect, test } from "bun:test";
import { geometryFromHeights } from "../conversationGeometry";
import {
  anchorAt,
  contentHeight,
  footOrigin,
  indexOfId,
  measureHolds,
  placeList,
  roomAround,
  rowsAcross,
  scrollWarmWindow,
  topFor,
  windowFor,
} from "./listPlacement";
import { estimateOf, makeRows } from "./listTestRig";

// 100 rows of 50 px, no gaps: row `i` spans [50 i, 50 i + 50).
const flat = geometryFromHeights(new Float64Array(100).fill(50));

describe("windowFor", () => {
  test("mounts the view, five viewports of history over it and a viewport and a half under it", () => {
    // View [3000, 3400): [1000, 4000) is rows 20 to 79.
    expect(windowFor(flat, 3000, 400)).toEqual({ first: 20, last: 81 });
  });

  test("with no step, keeps the mounted rows and adds only the ones the view needs at once", () => {
    const mounted = { first: 36, last: 53 };
    // View [2000, 2400) and half a viewport each side, [1800, 2600], is rows 36 to 52.
    expect(windowFor(flat, 2000, 400, mounted, 0, 0)).toBe(mounted);
    // 300 px up: [1500, 2300] needs rows 30 to 35 too.
    expect(windowFor(flat, 1700, 400, mounted, 0, 0)).toEqual({ first: 30, last: 53 });
  });

  test("grows toward the margin by the step a side, then holds", () => {
    let mounted = windowFor(flat, 2000, 400, undefined, 0, 0);
    expect(mounted).toEqual({ first: 36, last: 53 });
    mounted = windowFor(flat, 2000, 400, mounted, 0, 3);
    expect(mounted).toEqual({ first: 33, last: 56 });
    for (let frame = 0; frame < 12; frame += 1) mounted = windowFor(flat, 2000, 400, mounted, 0, 3);
    // The history reaches past the first row: [0, 3000).
    expect(mounted).toEqual({ first: 0, last: 61 });
    expect(windowFor(flat, 2000, 400, mounted, 0, 3)).toBe(mounted);
  });

  test("lets go of rows far from the view by the step, and starts again at the view after a jump", () => {
    // View [3000, 3400). A viewport past the history and past the margin stays: [600, 4400). Rows
    // before 12 go, 3 a call.
    expect(windowFor(flat, 3000, 400, { first: 0, last: 81 }, 0, 3)).toEqual({ first: 3, last: 81 });
    // The view jumped away from every mounted row.
    expect(windowFor(flat, 4000, 400, { first: 0, last: 61 }, 0, 3)).toEqual({ first: 73, last: 96 });
  });

  test("a moving view mounts further ahead of itself, never behind", () => {
    const still = windowFor(flat, 3000, 400);
    // On the way up the lead counts from the margin: a slow view has the history over it already.
    expect(windowFor(flat, 3000, 400, undefined, -100)).toEqual(still);
    const up = windowFor(flat, 3000, 400, undefined, -400);
    expect(up.first).toBeLessThan(still.first);
    expect(up.last).toBe(still.last);
    const down = windowFor(flat, 3000, 400, undefined, 100);
    expect(down.first).toBe(still.first);
    expect(down.last).toBeGreaterThan(still.last);
  });

  test("mounts nothing for no rows or a view with no height", () => {
    expect(windowFor(geometryFromHeights([]), 0, 400)).toEqual({ first: 0, last: 0 });
    expect(windowFor(flat, 0, 0)).toEqual({ first: 0, last: 0 });
  });

  test("with nothing to mount and nothing mounted, hands back the same window: no change to draw", () => {
    const none = windowFor(geometryFromHeights([]), 0, 400);
    expect(windowFor(geometryFromHeights([]), 0, 400, none)).toBe(none);
    expect(windowFor(flat, 0, 0, none)).toBe(none);
  });

  test("a row taken from the end leaves the other mounted rows in place", () => {
    // 99 rows, the view at the end [4550, 4950): it needs rows 87 to 98, and rows 64 to 86 stay.
    const shorter = geometryFromHeights(new Float64Array(99).fill(50));
    expect(windowFor(shorter, 4550, 400, { first: 64, last: 100 }, 0, 0)).toEqual({ first: 64, last: 99 });
  });

  test("rows mounted before a let-go are grown back to a step at a time, and kept though they lie far out", () => {
    // View [3000, 3400): the rows it needs at once are 56 to 72, its history and margin are rows 20 to
    // 80, and rows 12 to 88 are kept. Rows 2 to 91 were mounted before.
    const back = { first: 2, last: 92 };
    let mounted = windowFor(flat, 3000, 400, undefined, 0, 0, back);
    expect(mounted).toEqual({ first: 56, last: 73 });
    mounted = windowFor(flat, 3000, 400, mounted, 0, 3, back);
    expect(mounted).toEqual({ first: 53, last: 76 });
    for (let frame = 0; frame < 20; frame += 1) mounted = windowFor(flat, 3000, 400, mounted, 0, 3, back);
    expect(mounted).toEqual(back);
    expect(windowFor(flat, 3000, 400, mounted, 0, 3, back)).toBe(mounted);
    // With no rows to grow back to, the ones far out are let go again.
    for (let frame = 0; frame < 20; frame += 1) mounted = windowFor(flat, 3000, 400, mounted, 0, 3);
    expect(mounted).toEqual({ first: 12, last: 89 });
  });

  test("rows mounted before a let-go that lie inside the margin change nothing", () => {
    expect(windowFor(flat, 2000, 400, undefined, 0, Infinity, { first: 40, last: 50 })).toEqual(
      windowFor(flat, 2000, 400),
    );
  });

  test("a mounted window past the rows' end is drawn again", () => {
    expect(windowFor(geometryFromHeights(new Float64Array(10).fill(50)), 0, 400, { first: 0, last: 30 })).toEqual({
      first: 0,
      last: 10,
    });
  });
});

describe("scrollWarmWindow", () => {
  test("keeps a viewport of trail and leads in the direction of motion", () => {
    const still = scrollWarmWindow(flat, 3000, 400);
    const up = scrollWarmWindow(flat, 3000, 400, -1000, still);
    const down = scrollWarmWindow(flat, 3000, 400, 1000, still);

    expect(up.first).toBeLessThan(still.first);
    expect(up.last - still.last).toBeLessThanOrEqual(3);
    expect(still.first - down.first).toBeLessThanOrEqual(3);
    expect(down.last).toBeGreaterThan(still.last);
  });

  test("caps a large fling at four viewports of directional lead", () => {
    expect(scrollWarmWindow(flat, 3000, 400, 1000)).toEqual(scrollWarmWindow(flat, 3000, 400, 10000));
  });

  test("grows a directional lead incrementally after the first mounted window", () => {
    const initial = scrollWarmWindow(flat, 3000, 400);
    const next = scrollWarmWindow(flat, 3000, 400, 10000, initial);

    expect(initial.first - next.first).toBeLessThanOrEqual(3);
    expect(next.last).toBeGreaterThan(initial.last);
    expect(next.last - initial.last).toBeLessThanOrEqual(3);
  });

  test("seeds a bounded warm window before growing toward the full history trail", () => {
    const initial = scrollWarmWindow(flat, 3000, 400);
    const seeded = rowsAcross(flat, 2600, 3800);

    expect(initial.first).toBeGreaterThanOrEqual(seeded.first - 3);
    expect(initial.last).toBeLessThanOrEqual(seeded.last + 3);
    expect(initial.last - initial.first).toBeLessThanOrEqual(seeded.last - seeded.first + 6);
  });

  test("mounts nothing without rows or a viewport", () => {
    expect(scrollWarmWindow(geometryFromHeights([]), 0, 400)).toEqual({ first: 0, last: 0 });
    expect(scrollWarmWindow(flat, 0, 0)).toEqual({ first: 0, last: 0 });
  });
});

describe("the anchor", () => {
  const rows = makeRows(100);

  test("is the first row that ends under the view's top, with the offset into it", () => {
    expect(anchorAt(flat, rows, 2020)).toEqual({ id: "row-40", offset: 20, index: 40 });
    expect(anchorAt(flat, rows, 2000)).toEqual({ id: "row-40", offset: 0, index: 40 });
  });

  test("skips a row that draws nothing", () => {
    const heights = new Float64Array(10).fill(50);
    heights[4] = 0;
    // Rows 0 to 3 end at 200; row 4 is empty there; row 5 starts at 200.
    expect(anchorAt(geometryFromHeights(heights), rows.slice(0, 10), 200)?.id).toBe("row-5");
  });

  test("gives the view's top back, wherever its row moved", () => {
    const anchor = anchorAt(flat, rows, 2020)!;
    expect(topFor(flat, rows, anchor)).toBe(2020);
    // Twenty older rows arrive above: the row is 20 places and 1000 px further down.
    const older = [...makeRows(20, 1000), ...rows];
    const taller = geometryFromHeights(new Float64Array(120).fill(50));
    expect(topFor(taller, older, anchor)).toBe(3020);
    expect(anchor.index).toBe(60);
  });

  test("is gone when its row left", () => {
    expect(topFor(flat, rows.slice(0, 10), { id: "row-40", offset: 0, index: 40 })).toBeUndefined();
    expect(indexOfId(rows, "nope", 3)).toBe(-1);
  });
});

describe("room", () => {
  const layout = { tailGap: 24, restBand: 8 };

  test("under the last row is the composer gap, or over a floating stack its reach plus the rest gap", () => {
    expect(roomAround(layout, { topInset: 0, threadTop: 16, dockSpace: 0, restExtra: 56 })).toEqual({
      above: 16,
      below: 24,
    });
    expect(roomAround(layout, { topInset: 40, threadTop: 16, dockSpace: 88, restExtra: 56 })).toEqual({
      above: 56,
      below: 8 + 88 + 56,
    });
  });

  test("the content is the rows and their room", () => {
    expect(contentHeight(1000, { above: 16, below: 24 })).toBe(1040);
  });

  test("a short chat that can load older history starts at the view's foot", () => {
    const room = { above: 16, below: 24 };
    expect(footOrigin(100, room, 400, true)).toBe(260);
    expect(footOrigin(100, room, 400, false)).toBe(0);
    expect(footOrigin(900, room, 400, true)).toBe(0);
  });
});

describe("placeList", () => {
  const tops = (placement: ReturnType<typeof placeList>) =>
    Array.from({ length: placement.rows.length }, (_, index) => placement.layout.geometry.topAt(index));

  test("places by the drawn height where known, the estimate elsewhere", () => {
    const rows = makeRows(4);
    const placed = placeList(rows, estimateOf(rows), 600, 0, (index) => (index === 1 ? 100 : undefined));
    // 50, gap 8, 100, gap 8, 50, gap 8, 50.
    expect(tops(placed)).toEqual([0, 58, 166, 224]);
    expect(placed.layout.totalHeight).toBe(274);
  });

  test("a changed height places the same as a whole new placement", () => {
    const rows = makeRows(200);
    const estimate = estimateOf(rows);
    const drawn = new Map<number, number>();
    const heightAt = (index: number) => drawn.get(index);
    let placed = placeList(rows, estimate, 600, 0, heightAt);
    for (const [index, height] of [
      [150, 90],
      [3, 0],
      [199, 120],
      [0, 75],
    ] as const) {
      drawn.set(index, height);
      placed = placeList(rows, estimate, 600, 0, heightAt, placed, [index]);
      expect(tops(placed)).toEqual(tops(placeList(rows, estimate, 600, 0, heightAt)));
    }
  });

  test("the same rows with nothing read are the same placement", () => {
    const rows = makeRows(10);
    const placed = placeList(rows, estimateOf(rows), 600, 0, () => undefined);
    expect(placeList(rows, placed.estimate, 600, 0, () => undefined, placed)).toBe(placed);
  });

  test("appended and prepended rows place the same as a whole new placement", () => {
    const rows = makeRows(50);
    const heightAt = (rowsNow: readonly { id: string }[]) => (index: number) =>
      rowsNow[index]!.id === "row-10" ? 200 : undefined;
    const placed = placeList(rows, estimateOf(rows), 600, 0, heightAt(rows));
    const longer = [...rows, ...makeRows(5, 50)];
    expect(tops(placeList(longer, estimateOf(longer), 600, 0, heightAt(longer), placed))).toEqual(
      tops(placeList(longer, estimateOf(longer), 600, 0, heightAt(longer))),
    );
    const older = [...makeRows(5, 500), ...rows];
    expect(tops(placeList(older, estimateOf(older), 600, 0, heightAt(older), placed))).toEqual(
      tops(placeList(older, estimateOf(older), 600, 0, heightAt(older))),
    );
  });

  test("a kept row whose height was read since is placed again with the new rows", () => {
    const rows = makeRows(50);
    const drawn = new Map<string, number>();
    const heightAt = (rowsNow: readonly { id: string }[]) => (index: number) => drawn.get(rowsNow[index]!.id);
    const placed = placeList(rows, estimateOf(rows), 600, 0, heightAt(rows));
    // Row 5 was read at 300 px after `placed`, and rows arrived at the end before the next placement.
    drawn.set("row-5", 300);
    const longer = [...rows, ...makeRows(5, 50)];
    const next = placeList(longer, estimateOf(longer), 600, 0, heightAt(longer), placed, [5]);
    expect(next.layout.geometry.heightAt(5)).toBe(300);
    expect(tops(next)).toEqual(tops(placeList(longer, estimateOf(longer), 600, 0, heightAt(longer))));
  });

  test("another width places every row again", () => {
    const rows = makeRows(10);
    const placed = placeList(rows, estimateOf(rows), 600, 0, () => 80);
    const narrow = placeList(rows, estimateOf(rows, 70), 400, 0, () => undefined, placed);
    expect(narrow.layout.geometry.heightAt(0)).toBe(70);
  });
});

describe("measureHolds", () => {
  const rows = makeRows(3);
  const LOOK = { density: "comfortable" };
  const measure = { height: 80, width: 600, version: 1, actions: false, status: "", open: "", look: LOOK };

  test("a kept height places a row drawn the same: version, width and look", () => {
    expect(measureHolds(measure, rows, 1, 600, "chat", LOOK)).toBe(true);
  });

  test("another width, version or look drops it", () => {
    expect(measureHolds(measure, rows, 1, 500, "chat", LOOK)).toBe(false);
    expect(measureHolds({ ...measure, version: 2 }, rows, 1, 600, "chat", LOOK)).toBe(false);
    // The same width at another density or text size: the row is drawn anew.
    expect(measureHolds(measure, rows, 1, 600, "chat", { density: "compact" })).toBe(false);
    // An equal look that is another object is another look: the caller keeps one per look.
    expect(measureHolds(measure, rows, 1, 600, "chat", { density: "comfortable" })).toBe(false);
  });

  test("a list that tells no look compares none", () => {
    const { look: _look, ...plain } = measure;
    expect(measureHolds(plain, rows, 1, 600, "chat")).toBe(true);
  });
});
