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
const band = (scrollTop: number, tops: RowTops = rowTopsOf(geometry()), cover = 0) =>
  visibleTurns(turns, tops, TOTAL, scrollTop, VIEW, 0, cover);
/// The ticks the rail lights for a band.
const lit = ({ lit: from, last }: { lit: number; last: number }) =>
  Array.from({ length: Math.max(0, last - from + 1) }, (_, step) => from + step);

test("a prompt at its landing is the one lit tick", () => {
  // Prompt 1 draws 35 under the view's top.
  const at = band(TURN + 16 - 35);
  expect(at).toEqual({ first: 1, last: 1, lit: 1 });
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
  expect(at(0)).toEqual({ first: 1, last: 1, lit: 0 });
  // Prompt 0's box left the view (it ends 36 down the content); prompt 1's has not.
  expect(at(36)).toEqual({ first: 1, last: 1, lit: 1 });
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
