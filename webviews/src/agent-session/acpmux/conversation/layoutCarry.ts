// What a transcript's layout at a new width may take whole from a layout it already made, so a
// resize's settle walks the rows near the view and not the chat (Leo, 2026-11-18: "It's just text.
// It's literally just text."). Before, the settle measured only the rows near the view
// (layoutConversation `near.all`) but still visited every row to learn that: its mark, its edge, its
// remembered height and its open state, about 2 µs a row, 50-70 ms of one task in a 24,000-row chat
// (bench/pane-resize-drag.bench.ts, 6000 turns).
//
// A row away from the view takes a height the layout can already know without visiting it:
// - from the last layout (any width), when that layout placed the row at its newest remembered
//   height and the row holds no height at this width: the walk would give it that height again;
// - from a copy of the last whole layout at this width (a divider dragged narrow and back), when
//   nothing recorded a height for the row since: the walk would give it the same height again.
// This file keeps the record that proves either: which rows were written since which layout (`log`),
// which rows hold a height at which width (`widths`), and, per layout, the rows it placed at
// something else than their newest height (`stale`) or than what a walk would give (`inexact`).
// Every record is a range of row indices that only ever grows too wide, never too narrow: a row in
// doubt is walked, as before. Open state is one revision for the whole store (disclosureStore.ts):
// a layout made at another revision carries nothing.
//
// One per transcript, owned by its LayoutBuffers (model.ts). No React.
import type { AcpmuxRow, ConversationLayout, RowHeights } from "../model";
import { keptPrefix } from "./prefixFlatMap";

/// Row indices `[lo, hi)`; empty when `lo >= hi`.
export type RowRange = { lo: number; hi: number };
const empty = (): RowRange => ({ lo: Number.POSITIVE_INFINITY, hi: 0 });
const everything = (): RowRange => ({ lo: 0, hi: Number.POSITIVE_INFINITY });
const widen = (range: RowRange, lo: number, hi: number): void => {
  if (lo >= hi) return;
  if (lo < range.lo) range.lo = lo;
  if (hi > range.hi) range.hi = hi;
};

/// The widths whose rows are recorded apart, the layouts whose writes are, and the widths a copy is
/// kept of. Past the first two the oldest records merge (wider, never wrong).
const WIDTHS = 32;
const WRITES = 32;
const COPIES = 4;
/// Fewer rows than this to take whole are walked instead.
const WORTH = 64;

interface Made {
  rows: readonly AcpmuxRow[];
  layout: ConversationLayout;
  width: number;
  openRev: number;
  version: number;
  /// Every row was walked or taken whole: no live-resize frame, no cold open's rough rows.
  whole: boolean;
  stale: RowRange;
  inexact: RowRange;
}

interface Copy {
  from: ConversationLayout;
  rows: readonly AcpmuxRow[];
  length: number;
  openRev: number;
  version: number;
  heights: Float64Array;
  marks: Uint8Array;
  remembered: Uint8Array;
  stale: RowRange;
  inexact: RowRange;
  used: number;
}

/// The rows `[from, to)` to walk; every other row takes `heights` and `marks`.
export interface CarryPlan {
  from: number;
  to: number;
  heights: Float64Array;
  marks: Uint8Array;
  /// Which of the rows took a remembered height (1); none given: all of them.
  remembered?: Uint8Array;
  /// The source's rows not at their newest height.
  stale?: RowRange;
}

/// What a layout tells the record once it is made.
export interface CarryMade {
  rows: readonly AcpmuxRow[];
  layout: ConversationLayout;
  width: number;
  openRev: number;
  /// The rows it kept from `kept` (the last layout at this width), 0 for none.
  start: number;
  kept?: ConversationLayout;
  /// The layout a live resize's frame took its other rows from.
  resizing?: ConversationLayout;
  rough: boolean;
  plan?: CarryPlan;
  /// The walked rows placed at a height that is not their newest.
  stale: RowRange;
  /// The rows it recorded a height for.
  wrote: RowRange;
}

export class LayoutCarry {
  private known?: RowHeights;
  private sessionId?: string;
  private env = "";
  /// The rows of the last layout begun, and whether it finished.
  private rows?: readonly AcpmuxRow[];
  private open = false;
  private last?: Made;
  private version = 0;
  private log: { version: number; lo: number; hi: number }[] = [];
  private widths = new Map<number, RowRange>();
  /// The rows written at a width `widths` no longer names.
  private otherWidths = empty();
  private copies = new Map<number, Copy>();
  private uses = 0;
  /// Per row of the last layout: 1 when it took a remembered height.
  remembered = new Uint8Array(0);

  private reset(): void {
    this.rows = undefined;
    this.last = undefined;
    this.log = [];
    this.widths.clear();
    this.otherWidths = empty();
    this.copies.clear();
  }

  /// Before a layout of `rows` at `width`: `known` its remembered heights, `env` what its marks and
  /// gaps read besides the rows.
  begin(
    known: RowHeights,
    rows: readonly AcpmuxRow[],
    width: number,
    sessionId: string | undefined,
    env: string,
  ): void {
    // Another map, chat or look, or a layout that threw after it recorded heights: nothing is known.
    if (this.known !== known || this.sessionId !== sessionId || this.env !== env || this.open) this.reset();
    this.known = known;
    this.sessionId = sessionId;
    this.env = env;
    this.open = true;
    const before = this.rows;
    if (before && before !== rows) {
      const same = keptPrefix(before, rows);
      // Rows replaced, removed or moved from `same` on: a recorded index past it may name another row.
      if (same < before.length) this.moved(same);
    }
    this.rows = rows;
    const last = this.last;
    if (last && last.whole && last.width !== width && this.copies.get(last.width)?.from !== last.layout)
      this.copy(last);
    if (this.remembered.length < rows.length) {
      const grown = new Uint8Array(Math.max(rows.length, this.remembered.length * 2, 64));
      grown.set(this.remembered);
      this.remembered = grown;
    }
  }

  private moved(from: number): void {
    const each = (range: RowRange) => {
      if (range.hi <= from) return;
      range.lo = Math.min(range.lo, from);
      range.hi = Number.POSITIVE_INFINITY;
    };
    for (const entry of this.log) each(entry);
    for (const range of this.widths.values()) each(range);
    each(this.otherWidths);
  }

  private copy(last: Made): void {
    const length = last.layout.heights.length;
    if (!last.layout.marks) return;
    let old = this.copies.get(last.width);
    if (!old && this.copies.size >= COPIES) {
      let oldest: number | undefined;
      for (const [width, each] of this.copies)
        if (oldest === undefined || each.used < this.copies.get(oldest)!.used) oldest = width;
      old = this.copies.get(oldest!);
      this.copies.delete(oldest!);
    }
    const fits = old !== undefined && old.heights.length >= length;
    const heights = fits ? old!.heights : new Float64Array(length);
    const marks = fits ? old!.marks : new Uint8Array(length);
    const remembered = fits ? old!.remembered : new Uint8Array(length);
    heights.set(last.layout.heights);
    marks.set(last.layout.marks);
    remembered.set(this.remembered.subarray(0, length));
    this.copies.set(last.width, {
      from: last.layout,
      rows: last.rows,
      length,
      openRev: last.openRev,
      version: last.version,
      heights,
      marks,
      remembered,
      stale: { ...last.stale },
      inexact: { ...last.inexact },
      used: (this.uses += 1),
    });
  }

  /// The rows to walk for a whole layout of `rows` at a new `width` whose view is rows `[from, to)`,
  /// and where the others' heights come from; undefined when every row is walked.
  plan(rows: readonly AcpmuxRow[], width: number, from: number, to: number, openRev: number): CarryPlan | undefined {
    const count = rows.length;
    const around = (): RowRange => {
      const range = empty();
      widen(range, Math.max(0, from), Math.min(to, count));
      return range;
    };
    const fit = (range: RowRange): RowRange => {
      const lo = Math.min(range.lo, count);
      return { lo, hi: Math.min(Math.max(range.hi, lo), count) };
    };
    let best: CarryPlan | undefined;
    const copy = this.copies.get(width);
    if (copy && copy.openRev === openRev) {
      const range = around();
      for (const entry of this.log) if (entry.version > copy.version) widen(range, entry.lo, entry.hi);
      widen(range, copy.inexact.lo, copy.inexact.hi);
      widen(range, Math.min(keptPrefix(copy.rows, rows), copy.length), count);
      const { lo, hi } = fit(range);
      best = { from: lo, to: hi, heights: copy.heights, marks: copy.marks, remembered: copy.remembered, stale: copy.stale };
      copy.used = this.uses += 1;
    }
    const last = this.last;
    if (last && last.openRev === openRev && last.layout.marks) {
      const range = around();
      const here = this.widths.get(width) ?? this.otherWidths;
      widen(range, here.lo, here.hi);
      widen(range, last.stale.lo, last.stale.hi);
      widen(range, Math.min(keptPrefix(last.rows, rows), last.layout.heights.length), count);
      const { lo, hi } = fit(range);
      if (!best || hi - lo < best.to - best.from)
        best = { from: lo, to: hi, heights: last.layout.heights, marks: last.layout.marks };
    }
    if (!best || count - (best.to - best.from) < WORTH) return undefined;
    return best;
  }

  /// Whether the rows from `at` on follow the walked rows as they followed the source's: the same two
  /// rows with height before them, which is all a row's mark and gap read of the rows above.
  joins(plan: CarryPlan, heights: Float64Array, at: number, previousContent: number, beforeContent: number): boolean {
    let index = at - 1;
    while (index >= 0 && plan.heights[index] === 0) index -= 1;
    if (index !== previousContent) return false;
    if (index < 0) return true;
    let before = index - 1;
    while (before >= 0 && plan.heights[before] === 0) before -= 1;
    let now = previousContent - 1;
    while (now >= 0 && heights[now] === 0) now -= 1;
    return before === now && (now < 0 || now === beforeContent);
  }

  /// A layout that finished.
  finish(made: CarryMade): void {
    this.open = false;
    const last = this.last;
    const stale = { ...made.stale };
    const inexact = empty();
    const follows = (layout: ConversationLayout | undefined) =>
      last !== undefined && layout === last.layout && last.openRev === made.openRev;
    if (made.start > 0) {
      if (follows(made.kept)) {
        widen(stale, last!.stale.lo, last!.stale.hi);
        widen(inexact, last!.inexact.lo, last!.inexact.hi);
      } else {
        widen(stale, 0, Number.POSITIVE_INFINITY);
        widen(inexact, 0, Number.POSITIVE_INFINITY);
      }
    }
    if (made.resizing) {
      widen(inexact, 0, Number.POSITIVE_INFINITY);
      if (follows(made.resizing)) widen(stale, last!.stale.lo, last!.stale.hi);
      else widen(stale, 0, Number.POSITIVE_INFINITY);
    }
    if (made.rough) {
      widen(stale, 0, Number.POSITIVE_INFINITY);
      widen(inexact, 0, Number.POSITIVE_INFINITY);
    }
    if (made.plan?.stale) widen(stale, made.plan.stale.lo, made.plan.stale.hi);
    if (made.wrote.lo < made.wrote.hi) {
      this.version += 1;
      this.log.push({ version: this.version, lo: made.wrote.lo, hi: made.wrote.hi });
      if (this.log.length > WRITES) {
        const [first, second] = this.log;
        widen(second!, first!.lo, first!.hi);
        this.log.shift();
      }
      let here = this.widths.get(made.width);
      if (!here) {
        if (this.widths.size >= WIDTHS) {
          for (const range of this.widths.values()) widen(this.otherWidths, range.lo, range.hi);
          this.widths.clear();
        }
        // A width named again after its record merged still holds the rows that record named.
        this.widths.set(made.width, (here = { ...this.otherWidths }));
      }
      widen(here, made.wrote.lo, made.wrote.hi);
    }
    this.last = {
      rows: made.rows,
      layout: made.layout,
      width: made.width,
      openRev: made.openRev,
      version: this.version,
      whole: !made.resizing && !made.rough,
      stale,
      inexact,
    };
  }
}

export const noRows = empty;
export const allRows = everything;
