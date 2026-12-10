// The scroll-up bench's resize rules (useChatVirtualizer `resizeMovesScroll`, installed only under the bench's probe):
// virtual-core's own, which compensates a re-measure only when the reader is not scrolling up, and the `anchor` rule,
// which compensates a re-measured row wholly above the offset in every direction. Leo, 2026-12-10, of Lucas's screen:
// "the situation where there are a lot of tool calls in the transcript e.g. from gemini and scrolling up will cause
// hitches up and down a little bit". The bench found no re-measure above the view while scrolling up, so the app keeps
// virtual-core's rule; these pin what each rule does for the A/B the bench reruns.
import { expect, test } from "bun:test";
import { Virtualizer } from "@tanstack/virtual-core";
import { adjustsScrollOnResize, resizeMovesScroll } from "../src/ui/useChatVirtualizer";

test("the rule compensates rows wholly above the offset, first measure or not", () => {
  const item = { key: "a", start: 100, size: 50 };
  expect(adjustsScrollOnResize(item, 200, false)).toBe(true);
  expect(adjustsScrollOnResize(item, 150, false)).toBe(true);
  // Spans the top edge: its change is below the anchor, so a re-measure leaves the offset.
  expect(adjustsScrollOnResize(item, 120, false)).toBe(false);
  // A first measure of a row whose top is above the offset replaces an estimate the whole row sat above.
  expect(adjustsScrollOnResize(item, 120, true)).toBe(true);
  expect(adjustsScrollOnResize(item, 100, true)).toBe(false);
  expect(adjustsScrollOnResize(item, 50, false)).toBe(false);
});

function scrolledUpList(rule: typeof resizeMovesScroll | undefined) {
  const writes: number[] = [];
  const el = { scrollTop: 0, scrollHeight: 100_000, clientHeight: 800 } as unknown as HTMLDivElement;
  const v = new Virtualizer<HTMLDivElement, Element>({
    count: 60,
    getScrollElement: () => el,
    estimateSize: () => 100,
    getItemKey: (index) => `row-${index}`,
    scrollToFn: (offset, { adjustments = 0 }) => writes.push(offset + adjustments),
    observeElementRect: (_instance, cb) => cb({ width: 600, height: 800 }),
    observeElementOffset: () => undefined,
    initialOffset: 3000,
    initialRect: { width: 600, height: 800 },
  });
  if (rule) v.shouldAdjustScrollPositionOnItemSizeChange = rule;
  v._willUpdate();
  v.getMeasurements();
  // Row 10 (start 1000, wholly above the 3000 offset) was measured once already, off its estimate.
  v.resizeItem(10, 90);
  const before = writes.at(-1) ?? 3000;
  // The reader is wheeling up when its tool body draws and it grows by 60.
  const state = v as unknown as { isScrolling: boolean; scrollDirection: "backward" | "forward" | null };
  state.isScrolling = true;
  state.scrollDirection = "backward";
  writes.length = 0;
  v.resizeItem(10, 160);
  return writes.map((write) => write - before);
}

test("virtual-core's default leaves the offset when a row above re-measures during a scroll up", () => {
  expect(scrolledUpList(undefined)).toEqual([]);
});

test("the probe's rule is virtual-core's unless the bench asks for the anchor rule", () => {
  const probe = globalThis as { __cmuxResizeRule?: string };
  expect(scrolledUpList(resizeMovesScroll)).toEqual([]);
  probe.__cmuxResizeRule = "anchor";
  try {
    // The row grew by 70 (90 to 160), so the offset moves down by 70 and the rows in view stay still.
    expect(scrolledUpList(resizeMovesScroll)).toEqual([70]);
  } finally {
    delete probe.__cmuxResizeRule;
  }
});
