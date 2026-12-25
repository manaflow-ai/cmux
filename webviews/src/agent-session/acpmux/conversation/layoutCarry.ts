// What a transcript's next layout may take from its last one without visiting the row, so a resize
// costs the rows near the view and not the chat (Leo, 2026-11-18: "It's just text. It's literally
// just text."). A live resize's frame and its settle measured only the rows near the view
// (layoutConversation `resizing`, `near.all`), but still visited every other row to learn that it
// keeps its height: its mark, its edge, its remembered height and its open state, about 2.5 µs a
// row, 45-70 ms of one task in a 24,000-row chat (bench/pane-resize-drag.bench.ts, 6000 turns).
//
// The record is one number a row of the last layout (`at`): the width of the row's remembered
// height (model.ts `RowHeight.width`) when all of this holds, else 0:
// - the last layout placed the row at exactly that height;
// - the row remembers no height at any other width (`RowHeight.older`);
// - the height is for the row's edge, scale and open state as they are.
// For such a row, away from the view, a visit can only answer that height again: at the width it
// was measured at it is the kept one, and at any other it is the row's last height. So the next
// layout copies its height and mark from the last and moves on.
//
// What ends a record: the row's object or a neighbour its edge reads changed (`begin` answers how
// many leading rows are still the last layout's, by object), any open state in the page changed
// (disclosureStore.ts's one revision), the scale or gap look changed, another chat or heights map,
// or a layout that threw. A row in doubt is visited, as before.
//
// One per transcript, owned by its LayoutBuffers (model.ts). No React.
import type { AcpmuxRow, ConversationLayout, RowHeights } from "../model";
import { keptPrefix } from "./prefixFlatMap";

export class LayoutCarry {
  /// Per row of `rows` (see above). Entries from `valid` on mean nothing.
  at = new Float64Array(0);
  /// The last layout that finished and its rows.
  layout?: ConversationLayout;
  rows?: readonly AcpmuxRow[];
  private valid = 0;
  private known?: RowHeights;
  private sessionId?: string;
  private env = "";
  private openRev = -1;
  private busy = false;

  /// Before a layout of `rows`: how many leading entries of `at` still hold for them. `known` is the
  /// layout's remembered heights, `env` what its marks and gaps read besides the rows, `openRev` the
  /// open-state store's revision. A row whose edge the first changed row can change (the last row
  /// before it that draws) is not counted.
  begin(
    known: RowHeights | undefined,
    rows: readonly AcpmuxRow[],
    sessionId: string | undefined,
    env: string,
    openRev: number,
    drawsNothing: (row: AcpmuxRow) => boolean,
    knownPrefix?: number,
    knownDrawnBeforePrefix?: number,
  ): number {
    const before = this.rows;
    const same =
      known !== undefined &&
      before !== undefined &&
      !this.busy &&
      this.known === known &&
      this.sessionId === sessionId &&
      this.env === env &&
      this.openRev === openRev;
    this.known = known;
    this.sessionId = sessionId;
    this.env = env;
    this.openRev = openRev;
    this.busy = true;
    if (this.at.length < rows.length) {
      const grown = new Float64Array(Math.max(rows.length, this.at.length * 2, 64));
      if (same) grown.set(this.at.subarray(0, this.valid));
      this.at = grown;
    }
    if (!same) {
      this.valid = 0;
      this.layout = undefined;
      this.rows = undefined;
      return 0;
    }
    const prefix = knownPrefix !== undefined ? knownPrefix : keptPrefix(before, rows);
    let limit = Math.min(prefix, this.valid);
    if (limit < rows.length || limit < before.length) {
      if (knownDrawnBeforePrefix !== undefined && prefix <= this.valid) {
        limit = Math.max(knownDrawnBeforePrefix, 0);
      } else {
        let drawn = limit - 1;
        while (drawn >= 0 && drawsNothing(rows[drawn]!)) drawn -= 1;
        limit = Math.max(drawn, 0);
      }
    }
    return limit;
  }

  /// The layout of `rows` finished: every entry of `at` is this layout's.
  finish(rows: readonly AcpmuxRow[], layout: ConversationLayout): void {
    this.busy = false;
    this.rows = rows;
    this.layout = layout;
    this.valid = rows.length;
  }
}

/// Rows a layout visited (`walked`) and rows it took from the last layout unvisited (`carried`),
/// summed over every layout: what the resize tests count.
export const layoutWork = { walked: 0, carried: 0 };
