// The anchored list's height estimate: `layoutConversation` (model.ts) with the caches it reads kept
// between renders. A class held in state, not refs, so a render reads and writes no ref.

import {
  type AcpmuxRow,
  type ConversationLayout,
  type PreparedRow,
  type RowHeights,
  LayoutBuffers,
  layoutConversation,
} from "../model";
import { type NativeRegistry } from "../rows/rowProps";
import { rowKind } from "../virtualTranscriptModel";

/// What an estimate is made with besides the rows and their width: another one starts over.
type EstimateSource = { registry: NativeRegistry; sessionId: string | undefined; look: unknown; attachments: unknown };

export class ListEstimator {
  /// Prepared text by row (model.ts keeps the most recently measured).
  private prepared = new Map<string, PreparedRow>();
  /// Estimated heights by row object: a changed list measures only its changed rows.
  private heights: RowHeights = new WeakMap();
  private readonly buffers = new LayoutBuffers();
  private source: EstimateSource | undefined;
  private last: { rows: readonly AcpmuxRow[]; layout: ConversationLayout; width: number } | undefined;

  /// Each row's estimated height and gap at `width`. Rows the last estimate started with keep their places.
  estimate(rows: readonly AcpmuxRow[], width: number, source: EstimateSource): ConversationLayout {
    const before = this.source;
    if (
      !before ||
      before.registry !== source.registry ||
      before.sessionId !== source.sessionId ||
      before.look !== source.look ||
      before.attachments !== source.attachments
    ) {
      // Row ids and versions are local to a session, and a look or registry measures every row anew.
      this.prepared = new Map();
      this.heights = new WeakMap();
      this.last = undefined;
      this.source = source;
    }
    const { registry } = source;
    const last = this.last;
    const layout = layoutConversation(
      rows,
      width,
      this.prepared,
      (row, measureWidth) => registry[rowKind(row)]?.measure?.(row, measureWidth),
      this.heights,
      last && last.width === width ? { rows: last.rows, layout: last.layout } : undefined,
      source.sessionId,
      undefined,
      undefined,
      undefined,
      this.buffers,
    );
    this.last = { rows, layout, width };
    return layout;
  }
}
