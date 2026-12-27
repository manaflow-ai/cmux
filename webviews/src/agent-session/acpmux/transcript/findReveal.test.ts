import { describe, expect, test } from "bun:test";
import { scrollRangeIn } from "./findReveal";

function mockRect(top: number, bottom: number): DOMRect {
  return {
    top,
    bottom,
    left: 0,
    right: 400,
    width: 400,
    height: bottom - top,
    x: 0,
    y: top,
    toJSON: () => ({}),
  } as DOMRect;
}

function makeScroller(top: number, height: number): HTMLElement {
  return {
    clientHeight: height,
    getBoundingClientRect: () => mockRect(top, top + height),
  } as unknown as HTMLElement;
}

function makeRange(top: number, bottom: number): Range {
  return {
    getBoundingClientRect: () => mockRect(top, bottom),
  } as unknown as Range;
}

describe("scrollRangeIn", () => {
  test("scrolls a match obscured behind topInset into the upper third of the visible band", () => {
    const deltas: number[] = [];
    // Viewport [0, 600], topInset=60, bottomInset=120 -> visible band [60, 480], height=420.
    // Match at [20, 40] is hidden behind the floating top chrome -> target top = 60 + 420 / 3 = 200 -> delta = -180.
    scrollRangeIn(makeScroller(0, 600), makeRange(20, 40), 120, 60, (d) => deltas.push(d));
    expect(deltas).toEqual([-180]);
  });

  test("scrolls a match partially overlapping topInset", () => {
    const deltas: number[] = [];
    // Viewport [100, 700], topInset=80, bottomInset=100 -> visibleTop=180, visibleHeight=420.
    // Match [170, 195] starts 10px under the floating tab row -> delta = 170 - 180 - 140 = -150.
    scrollRangeIn(makeScroller(100, 600), makeRange(170, 195), 100, 80, (d) => deltas.push(d));
    expect(deltas).toEqual([-150]);
  });

  test("does not scroll when the match is already fully inside the visible band", () => {
    const deltas: number[] = [];
    // Visible band [60, 480]; match [60, 80] and [460, 480] are both completely visible.
    scrollRangeIn(makeScroller(0, 600), makeRange(60, 80), 120, 60, (d) => deltas.push(d));
    scrollRangeIn(makeScroller(0, 600), makeRange(460, 480), 120, 60, (d) => deltas.push(d));
    expect(deltas).toEqual([]);
  });

  test("scrolls a match obscured behind the bottom inset relative to visibleTop and visibleHeight", () => {
    const deltas: number[] = [];
    // Visible band [60, 480], visibleHeight=420 -> third is 140 below visibleTop (200).
    // Match [500, 520] -> delta = 500 - 60 - 140 = 300.
    scrollRangeIn(makeScroller(0, 600), makeRange(500, 520), 120, 60, (d) => deltas.push(d));
    expect(deltas).toEqual([300]);
  });

  test("clamps visibleHeight to 0 when insets exceed clientHeight", () => {
    const deltas: number[] = [];
    // Viewport [0, 100], topInset=80, bottomInset=60 -> visibleHeight clamped to 0, visibleTop=80.
    scrollRangeIn(makeScroller(0, 100), makeRange(20, 40), 60, 80, (d) => deltas.push(d));
    expect(deltas).toEqual([-60]);
  });

  test("defaults topInset to 0 when omitted", () => {
    const deltas: number[] = [];
    // Viewport [0, 600], bottomInset=0, topInset=0 -> visibleHeight=600, third=200.
    scrollRangeIn(makeScroller(0, 600), makeRange(-20, 0), 0, 0, (d) => deltas.push(d));
    expect(deltas).toEqual([-220]);
  });
});
