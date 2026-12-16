import { keptPrefix, keptSuffix } from "../conversation/prefixFlatMap";

/// Render may have compared a snapshot React later dropped. Only reuse its
/// first changed index when both arrays belong to this commit's comparison.
export function firstChangedRow(
  previous: readonly unknown[],
  rows: readonly unknown[],
  change?: { base: readonly unknown[]; rows: readonly unknown[]; from: number },
): number {
  if (previous === rows) return rows.length;
  if (change?.base === previous && change.rows === rows) return change.from;
  // Producer notes and other consumers' walks give a lower bound. Extend it to the exact
  // boundary because entrance tracking and the drawn prefix need the same answer as a full walk.
  let from = keptPrefix(previous, rows);
  while (from < rows.length && from < previous.length && rows[from] === previous[from]) from++;
  return from;
}

/// The exact common suffix outside the unchanged prefix. Older-page prepends often keep every
/// loaded row at the end; the producer already recorded that span. A conservative note is
/// extended by identity so the caller's changed middle remains identical to the full walk.
export function unchangedRowSuffix(
  previous: readonly unknown[],
  rows: readonly unknown[],
  from: number,
): number {
  const limit = Math.min(previous.length, rows.length) - from;
  if (limit <= 0) return 0;
  let count = Math.min(limit, keptSuffix(previous, rows));
  while (count < limit && rows[rows.length - 1 - count] === previous[previous.length - 1 - count]) count++;
  return count;
}
