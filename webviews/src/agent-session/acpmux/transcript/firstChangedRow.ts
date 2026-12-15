/// Render may have compared a snapshot React later dropped. Only reuse its
/// first changed index when both arrays belong to this commit's comparison.
export function firstChangedRow(
  previous: readonly unknown[],
  rows: readonly unknown[],
  change?: { base: readonly unknown[]; rows: readonly unknown[]; from: number },
): number {
  if (previous === rows) return rows.length;
  if (change?.base === previous && change.rows === rows) return change.from;
  let from = 0;
  while (from < rows.length && from < previous.length && rows[from] === previous[from]) from++;
  return from;
}
