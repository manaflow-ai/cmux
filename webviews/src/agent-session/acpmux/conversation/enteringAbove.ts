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

/// More rows than this, not mounted in the last commit, coming in above the view in one commit wait
/// a frame. A followed reply that grows lets one or two in at a time; those still mount at once.
export const ENTERING_ABOVE_MAX = 8;

/// `ranges` (sorted, not overlapping: mergeRowRanges) with the rows above `viewFirst` that `mounted`
/// does not hold taken out, when more than `max` of them would come in; else undefined (mount all).
export function clipEnteringAbove(
  ranges: readonly RowRange[],
  viewFirst: number,
  idAt: (index: number) => string | undefined,
  mounted: ReadonlySet<string>,
  max = ENTERING_ABOVE_MAX,
): RowRange[] | undefined {
  let entering = 0;
  for (const { first, last } of ranges) {
    for (let index = first; index < Math.min(last, viewFirst); index += 1) {
      const id = idAt(index);
      if (id === undefined || !mounted.has(id)) entering += 1;
    }
  }
  if (entering <= max) return undefined;
  const out: RowRange[] = [];
  for (const { first, last } of ranges) {
    for (let index = first; index < Math.min(last, viewFirst); index += 1) {
      const id = idAt(index);
      if (id === undefined || !mounted.has(id)) continue;
      const run = out.at(-1);
      if (run && run.last === index) run.last = index + 1;
      else out.push({ first: index, last: index + 1 });
    }
    if (last > viewFirst) {
      const from = Math.max(first, viewFirst);
      const run = out.at(-1);
      if (run && run.last === from) run.last = last;
      else out.push({ first: from, last });
    }
  }
  return out;
}
