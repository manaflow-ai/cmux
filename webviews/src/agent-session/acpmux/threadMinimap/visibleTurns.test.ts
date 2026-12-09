import { expect, test } from "bun:test";
import { PromptHeads } from "../promptHeads";
import { keptBand, type MinimapTurn, railFade, railScrollTop, type RowTops, rowTopsOf, visibleTurns } from "./model";
import { bindBackbone, turnRows } from "./railRows";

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

test("a prompt at its landing brackets the turn below when its reply extends past the viewport", () => {
  // Prompt 1 draws 35 under the view's top; its 1,000 px reply extends past the 600 px viewport,
  // so prompt 1 (above) and prompt 2 (below) both stay lit as bracketing white anchor lines.
  const at = band(TURN + 16 - 35);
  expect(at).toEqual({ first: 1, last: 1, lit: 1, end: 2 });
  expect(lit(at)).toEqual([1, 2]);
});

test("scrolling past a prompt box into its tool calls/reply keeps 2 bracketing white lines lit", () => {
  const boxEnd = TURN + 16 + BOX;
  expect(lit(band(boxEnd - 1))).toEqual([1, 2]);
  // Past the prompt box inside the reply/tool calls: still brackets [1, 2].
  expect(lit(band(boxEnd))).toEqual([1, 2]);
});

test("a reader deep in a reply/tool calls keeps the enclosing pair lit and keeps the band's place", () => {
  const at = band(TURN + 400);
  expect(at.first).toBe(1);
  expect(at.last).toBe(1);
  expect(lit(at)).toEqual([1, 2]);
});

test("when the next prompt enters under a reply, both the enclosing turn above and next prompt stay lit", () => {
  // Prompt 2 draws 516 under the view's top; prompt 1 left the view long before.
  const at = band(2 * TURN + 16 - 516);
  expect(at.first).toBe(1);
  expect(lit(at)).toEqual([1, 2]);
});

test("what a floating tab row covers still brackets the enclosing turns", () => {
  const boxEnd = TURN + 16 + BOX;
  expect(lit(band(boxEnd - 20))).toEqual([1, 2]);
  expect(lit(band(boxEnd - 20, rowTopsOf(geometry()), 30))).toEqual([1, 2]);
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

test("with every prompt under the view, brackets the top pair (or unloaded boundary above)", () => {
  // The first prompt is 5,000 down: rows that are no prompt fill the view.
  const at = visibleTurns(turns, rowTopsOf(geometry(5000)), 5000 + TOTAL, 0, VIEW);
  expect(at.first).toBe(0);
  expect(lit(at)).toEqual([0, 1]);
  // When scrolled above firstLoaded > 0, brackets [firstLoaded - 1, firstLoaded].
  const aboveLoaded = visibleTurns(turns, rowTopsOf(geometry(5000)), 5000 + TOTAL, 0, VIEW, 2);
  expect(lit(aboveLoaded)).toEqual([1, 2]);
});

test("a reader of tops alone brackets the enclosing pair across the reply", () => {
  const { topAt, count } = geometry();
  const boxEnd = TURN + 16 + BOX;
  expect(lit(band(boxEnd + 31, rowTopsOf({ topAt, count })))).toEqual([1, 2]);
  expect(lit(band(boxEnd + 32, rowTopsOf({ topAt, count })))).toEqual([1, 2]);
});

// The scroller is 744 high: a bottom stack 88 high, and a rest gap of 56 above it. The band's view
// (VIEW) ends above the gap, the lit ticks' view at the stack's top.
const SEEN = VIEW + 56;

test("a prompt in the gap above the bottom stack stays lit alongside the enclosing turn above", () => {
  // Prompt 2's box starts 1 px above the stack's top: under the band's foot, in the view.
  const top = 2 * TURN + 16;
  const at = band(top - SEEN + 1, undefined, 0, SEEN);
  expect(at.first).toBe(1);
  expect(at.last).toBe(1);
  expect(lit(at)).toEqual([1, 2]);
  // Even under the stack, the enclosing pair [1, 2] stays lit.
  expect(lit(band(top - SEEN, undefined, 0, SEEN))).toEqual([1, 2]);
  expect(lit(band(top - VIEW + 1))).toEqual([1, 2]);
});

test("the reader's prompt and the next one above the stack are both lit", () => {
  // Two prompts 620 apart: the first at its landing, the second in the gap above the stack.
  const close = {
    count: 4,
    topAt: (index: number) => [0, 72, 3000, 3000 + VIEW + 20][index]!,
    heightAt: (index: number) => (index === 1 ? 2800 : BOX),
  };
  const pair = [{ index: 2 }, { index: 3 }] as MinimapTurn[];
  const at = visibleTurns(pair, rowTopsOf(close), 5000, 3000 + 16 - 35, VIEW, 0, 0, SEEN);
  expect(at).toEqual({ first: 0, last: 0, lit: 0, end: 1 });
});

test("a prompt under a grown stack still brackets the enclosing turns", () => {
  // The stack grew 200 px: its top is above the band's foot.
  const top = 2 * TURN + 16;
  const grown = VIEW - 144;
  const at = band(top - VIEW + 10, undefined, 0, grown);
  expect(at.last).toBe(2);
  expect(lit(at)).toEqual([1, 2]);
  expect(lit(band(top - grown + 1, undefined, 0, grown))).toEqual([1, 2]);
});

test("with no turn loaded no tick is lit", () => {
  // Every prompt is known by count or index alone: the rows hold none of them.
  expect(lit(visibleTurns(turns, rowTopsOf(geometry()), TOTAL, 0, VIEW, turns.length))).toEqual([]);
});

test("the rail's own list keeps a lit tick past the band in its view, clear of its fade", () => {
  // The band holds prompt 1 alone; prompt 2 shows above the stack and is lit.
  const top = 2 * TURN + 16;
  const at = band(top - SEEN + 1, undefined, 0, SEEN);
  expect(keptBand(at)).toEqual({ first: 1, last: 2 });
  // Deep in turn 1's reply: keeps the bracketing pair [1, 2] clear of the fade.
  expect(keptBand(band(TURN + 400))).toEqual({ first: 1, last: 2 });
  // A lit prompt before the reader's turn (two short prompts above the landing line).
  expect(keptBand({ first: 5, last: 5, lit: 4, end: 5 })).toEqual({ first: 4, last: 5 });
  // A rail of 200 ticks, 10 px each, in a list 400 px high, with tick 60 the last row clear of the
  // list's bottom fade. Tick 61 is in the fade: the list moves for a lit tick 61, not only for a band
  // that holds it.
  const rest = 61 * 10 - 400 + railFade(400);
  const held = (last: number) => railScrollTop({ first: 60, last }, 200, 400, rest, 10);
  expect(held(60)).toBe(rest);
  expect(held(61)).toBeGreaterThan(rest);
});

test("straddled tail turn with no mounted prompt row highlights the owning bottom backbone tick", () => {
  // Reproduces a long Claude adopted session where native history holds prompts [0..2] (negative
  // seqs) and the loaded bottom page (seq 760..905) contains only harness steers and the final
  // assistant answer (boundIndices = []). The rail must light the last tick (2), not tick 0.
  const backbone = PromptHeads.of([
    { seq: -300, at: 1000, text: "First native prompt" },
    { seq: -200, at: 2000, text: "Second native prompt" },
    { seq: -100, at: 3000, text: "Last native prompt opening adopted-0" },
  ]);
  const overlay = bindBackbone(backbone, [], [], "s1", { hasRows: true, firstRowSeq: 760, laterCount: 0 });
  const rows = turnRows([], 0, "s1", PromptHeads.EMPTY, PromptHeads.EMPTY, overlay.turns);
  const at = visibleTurns(rows, rowTopsOf(geometry()), TOTAL, 3000, VIEW);
  expect(at).toEqual({ first: 2, last: 2, lit: 2, end: 2 });

  // When scrolled into an earlier straddled turn whose firstRowSeq is between backbone[0] and [1],
  // lights tick 0 (the prompt that owns that turn).
  const midOverlay = bindBackbone(backbone, [], [], "s1", { hasRows: true, firstRowSeq: -150, laterCount: 1 });
  const midRows = turnRows([], 0, "s1", PromptHeads.EMPTY, PromptHeads.EMPTY, midOverlay.turns);
  expect(visibleTurns(midRows, rowTopsOf(geometry()), TOTAL, 500, VIEW)).toEqual({ first: 1, last: 1, lit: 1, end: 1 });

  // Without any loaded rows yet, no tick is lit (matches legacy empty-load behavior).
  const emptyOverlay = bindBackbone(backbone, [], [], "s1");
  const emptyRows = turnRows([], 0, "s1", PromptHeads.EMPTY, PromptHeads.EMPTY, emptyOverlay.turns);
  expect(lit(visibleTurns(emptyRows, rowTopsOf(geometry()), TOTAL, 0, VIEW))).toEqual([]);
});
