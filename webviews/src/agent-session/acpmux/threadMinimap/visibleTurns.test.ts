import { expect, test } from "bun:test";
import { type MinimapTurn, type RowTops, rowTopsOf, visibleTurns } from "./model";

// A chat of 4 turns. A turn is a prompt (a box 40 high) and, a gap of 32 under it, a reply 1,000
// high; the next prompt starts a gap of 28 under that, 1,100 under the prompt before it. A row
// draws 16 under its layout top (THREAD_PADDING_TOP). The view is 600 high.
const TURN = 1100;
const BOX = 40;
const geometry = (from = 0) => ({
  count: 8,
  topAt: (index: number) => from + Math.floor(index / 2) * TURN + (index % 2 ? BOX + 32 : 0),
  heightAt: (index: number) => (index % 2 ? 1000 : BOX),
});
const turns = Array.from({ length: 4 }, (_, turn) => ({ index: turn * 2 }) as MinimapTurn);
const TOTAL = 4 * TURN;
const VIEW = 600;
const band = (scrollTop: number, tops: RowTops = rowTopsOf(geometry()), cover = 0, seen?: number) =>
  visibleTurns(turns, tops, TOTAL, scrollTop, VIEW, 0, cover, seen);
/// The ticks the rail lights for a band.
const lit = ({ lit: from, end }: { lit: number; end: number }) =>
  Array.from({ length: Math.max(0, end - from + 1) }, (_, step) => from + step);

test("a prompt at its landing is the one lit tick", () => {
  // Prompt 1 draws 35 under the view's top.
  const at = band(TURN + 16 - 35);
  expect(at).toEqual({ first: 1, last: 1, lit: 1, end: 1 });
  expect(lit(at)).toEqual([1]);
});

test("a prompt stays lit until the last px of its box leaves the view's top", () => {
  const boxEnd = TURN + 16 + BOX;
  expect(lit(band(boxEnd - 1))).toEqual([1]);
  // The gap under the box is not the message.
  expect(lit(band(boxEnd))).toEqual([]);
});

test("a reader deep in a reply, with no prompt in the view, lights no tick and keeps the band's place", () => {
  const at = band(TURN + 400);
  expect(at.first).toBe(1);
  expect(at.last).toBe(1);
  expect(lit(at)).toEqual([]);
});

test("the next prompt lights alone once it enters under a reply", () => {
  // Prompt 2 draws 516 under the view's top; prompt 1 left the view long before.
  const at = band(2 * TURN + 16 - 516);
  expect(at.first).toBe(1);
  expect(lit(at)).toEqual([2]);
});

test("what a floating tab row covers of the view's top shows no prompt", () => {
  const boxEnd = TURN + 16 + BOX;
  expect(lit(band(boxEnd - 20))).toEqual([1]);
  expect(lit(band(boxEnd - 20, rowTopsOf(geometry()), 30))).toEqual([]);
});

test("two short prompts above the landing line are both lit", () => {
  // Prompt 0 (20 high) and, 4 under it, prompt 1 (20 high), then a reply.
  const tops = [0, 24, 44];
  const heights = [20, 20, 2000];
  const pair = [{ index: 0 }, { index: 1 }] as MinimapTurn[];
  const reader = rowTopsOf({ count: 3, topAt: (index) => tops[index]!, heightAt: (index) => heights[index]! });
  const at = (scrollTop: number) => visibleTurns(pair, reader, 2044, scrollTop, VIEW);
  // Both tops are above the landing line: the reader is in turn 1, and prompt 0 still shows.
  expect(at(0)).toEqual({ first: 1, last: 1, lit: 0, end: 1 });
  // Prompt 0's box left the view (it ends 36 down the content); prompt 1's has not.
  expect(at(36)).toEqual({ first: 1, last: 1, lit: 1, end: 1 });
});

test("with every prompt under the view no tick is lit", () => {
  // The first prompt is 5,000 down: rows that are no prompt fill the view.
  const at = visibleTurns(turns, rowTopsOf(geometry(5000)), 5000 + TOTAL, 0, VIEW);
  expect(at.first).toBe(0);
  expect(lit(at)).toEqual([]);
});

test("a reader of tops alone counts a prompt up to the next row's top", () => {
  const { topAt, count } = geometry();
  const boxEnd = TURN + 16 + BOX;
  expect(lit(band(boxEnd + 31, rowTopsOf({ topAt, count })))).toEqual([1]);
  expect(lit(band(boxEnd + 32, rowTopsOf({ topAt, count })))).toEqual([]);
});

// The scroller is 744 high: a bottom stack 88 high, and a rest gap of 56 above it. The band's view
// (VIEW) ends above the gap, the lit ticks' view at the stack's top.
const SEEN = VIEW + 56;

test("a prompt in the gap above the bottom stack is lit before the band holds it", () => {
  // Prompt 2's box starts 1 px above the stack's top: under the band's foot, in the view.
  const top = 2 * TURN + 16;
  const at = band(top - SEEN + 1, undefined, 0, SEEN);
  expect(at.first).toBe(1);
  expect(at.last).toBe(1);
  expect(lit(at)).toEqual([2]);
  // At the stack's top it is under the stack.
  expect(lit(band(top - SEEN, undefined, 0, SEEN))).toEqual([]);
  // With no foot given the band's own foot stands in.
  expect(lit(band(top - SEEN + 1))).toEqual([]);
  expect(lit(band(top - VIEW + 1))).toEqual([2]);
});

test("the reader's prompt and the next one above the stack are both lit", () => {
  // Two prompts 300 apart: the first at its landing, the second in the gap above the stack.
  const close = {
    count: 4,
    topAt: (index: number) => [0, 72, 3000, 3000 + VIEW + 20][index]!,
    heightAt: (index: number) => (index === 1 ? 2800 : BOX),
  };
  const pair = [{ index: 2 }, { index: 3 }] as MinimapTurn[];
  const at = visibleTurns(pair, rowTopsOf(close), 5000, 3000 + 16 - 35, VIEW, 0, 0, SEEN);
  expect(at).toEqual({ first: 0, last: 0, lit: 0, end: 1 });
});

test("a prompt the band holds is not lit under a stack that grew over it", () => {
  // The stack grew 200 px: its top is above the band's foot.
  const top = 2 * TURN + 16;
  const grown = VIEW - 144;
  const at = band(top - VIEW + 10, undefined, 0, grown);
  expect(at.last).toBe(2);
  expect(lit(at)).toEqual([]);
  expect(lit(band(top - grown + 1, undefined, 0, grown))).toEqual([2]);
});
