// The row that holds the view stays mounted until the page has drawn it once.
//
// The reader's place is a row and an offset into it. A place that comes from outside the page (the
// place a chat opens at, a place lost to a reconnect and found again) names a row no pass has read:
// the row is placed by its estimate. An offset deeper than that estimate puts the view past the row,
// among the rows after it, and the mounted window, the rows around the view, leaves the row out. No
// pass then reads its drawn height, and the view stays that many rows later in the chat. Mounted, the
// row is read by the commit that draws it, and that commit's pass puts the view at the offset in the
// row as it is drawn.

/// A row mounted outside the window, and where it was last found (`ListEngine.keep`).
export type KeptRow = { id: string; index: number };

/// `kept` and the row that holds the view (`held`), while the page has drawn no height of that row
/// (`read`). The same array when nothing is added.
export function withHeldRow(
  kept: readonly KeptRow[],
  held: KeptRow | undefined,
  read: (id: string) => boolean,
): readonly KeptRow[] {
  if (!held || read(held.id) || kept.some((each) => each.id === held.id)) return kept;
  return [...kept, { id: held.id, index: held.index }];
}
