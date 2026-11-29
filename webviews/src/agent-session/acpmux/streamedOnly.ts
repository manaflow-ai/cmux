import type { AcpmuxSnapshot } from "./model";
import { drawsAsIs, streamingRowBlocked, textOnlyRow } from "./streamingRow";
import { inlineThoughtRows } from "./conversation/inlineThoughts";

/// The index of the streaming reply's row when `next` differs from `drawn` only in that row's
/// text (HOT PATH AUDIT area F, row W1), else -1. Every other field compares by identity: the client
/// keeps the same objects while they do not change (direct.ts `publishedSummary`, `NO_CATALOG`,
/// subagentFold.ts `views`), so this is O(fields + rows), with no serialization. Drawn only while
/// the transcript draws that row as the client holds it (`drawsAsIs`) and no view that reads the
/// pane's rows is open (`streamingRowBlocked`), and never for text that holds the model's reasoning
/// (conversation/inlineThoughts.ts): the pane's shaping draws that as thoughts, the fast path would
/// paste it in as the reply.
///
/// `source` is the client's snapshot the pane's last redraw stood for (paneSnapshot.ts
/// `drawnReceived`). That redraw keeps the drawn object of a member whose new value holds the same
/// data (paneSnapshotLane.ts `keepDrawnMembers`), so the client's newer object never matches the
/// drawn one by identity again. A member that is still the source's object is unchanged too.
/// Before, one such member (`subagentViews`, `queue`, `permissionGroups`) made every streamed
/// chunk redraw the whole pane: 2.5 pane renders a key typed under a stream
/// (bench/composer-typing.bench.ts --modes stream, `redraw:rows(+0,1:assistant)`).
export function streamedOnly(drawn: AcpmuxSnapshot, next: AcpmuxSnapshot, source?: AcpmuxSnapshot): number {
  const before = drawn as unknown as Record<string, unknown>;
  const after = next as unknown as Record<string, unknown>;
  const stood = source as unknown as Record<string, unknown> | undefined;
  const keys = Object.keys(after);
  if (keys.length !== Object.keys(before).length) return -1;
  for (const key of keys)
    if (
      key !== "rows" &&
      !Object.is(before[key], after[key]) &&
      !(stood && key in stood && Object.is(stood[key], after[key]))
    )
      return -1;
  if (streamingRowBlocked()) return -1;
  const at = textOnlyRow(drawn.rows, next.rows);
  return at >= 0 && drawsAsIs(drawn.rows[at]!) && !inlineThoughtRows(next.rows[at]!) ? at : -1;
}
