// Rows that come in above a followed view all at once (VirtualTranscript `enteringAbove`;
// cmuxterm-hq docs/design/transcript-animation-rules.md rule 6, a fold no one sees applies at once).
// A turn that ends folds its steps into one summary row: the stack under the view shrinks by tens of
// rows, and the history kept above the view (HISTORY_VIEWPORTS, the warm rows) reaches that much
// further up, into rows the stream had let go. Mounted in the commit that folds, 69 rows above the
// view (1,766 elements at 6,000 rows) were built and styled in the same task as the fold, though no
// frame showed them: the turn's end was the longest task of the stream (bench/composer-typing.bench.ts
// --modes stream --frames --tail-ms). That commit now keeps the rows above the view it already had
// and the stand-ins cover the rest (standIns.ts); the rest mount in full a frame later.

import type { RowRange } from "../model";

/// At most this many rows not mounted in the last commit come in above a followed view in one commit:
/// the ones nearest the view first, the rest in the next frames, this many a frame. A followed reply
/// that grows lets one or two in at a time; those mount at once. About 0.8 ms of build and style a row
/// at 6,000 rows, so a frame's share stays well under a long task.
export const ENTERING_ABOVE_MAX = 8;

/// `ranges` (sorted, not overlapping: mergeRowRanges) with the rows above `viewFirst` that `mounted`
/// does not hold taken out past the `max` nearest the view, when more than `max` would come in; else
/// undefined (mount all).
export function clipEnteringAbove(
  ranges: readonly RowRange[],
  viewFirst: number,
  idAt: (index: number) => string | undefined,
  mounted: ReadonlySet<string>,
  max = ENTERING_ABOVE_MAX,
): RowRange[] | undefined {
  const isNew = (index: number) => {
    const id = idAt(index);
    return id === undefined || !mounted.has(id);
  };
  // The entering rows nearest the view that this commit takes: from the view up.
  let allowed = max;
  let reach = viewFirst;
  let clipped = false;
  for (let at = ranges.length - 1; at >= 0 && !clipped; at -= 1) {
    const { first, last } = ranges[at]!;
    for (let index = Math.min(last, viewFirst) - 1; index >= first; index -= 1) {
      if (!isNew(index)) continue;
      if (allowed === 0) {
        clipped = true;
        break;
      }
      allowed -= 1;
      reach = index;
    }
  }
  if (!clipped) return undefined;
  const out: RowRange[] = [];
  const add = (first: number, last: number) => {
    const run = out.at(-1);
    if (run && run.last === first) run.last = last;
    else out.push({ first, last });
  };
  for (const { first, last } of ranges) {
    for (let index = first; index < Math.min(last, viewFirst); index += 1)
      if (index >= reach || !isNew(index)) add(index, index + 1);
    if (last > viewFirst) add(Math.max(first, viewFirst), last);
  }
  return out;
}
