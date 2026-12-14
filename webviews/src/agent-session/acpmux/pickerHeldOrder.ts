// The model picker holds still while it is open (Leo 2026-12-08: "does this also fix the ... weird
// shuffle aniation behaviour?"). A tab's rows depend on the running model (relevantModels.ts keeps an
// older running model among the top rows, ModelPicker.tsx `shownSections` lifts a folded one) and on
// data that lands after the menu opened (the session's model option, the harness's own menu). Each of
// those re-sorted the open list: a click moved the clicked row and slid its neighbours, so the next
// click hit another model, and the slide drew two rows in one slot. The order a tab first drew in an
// opening is the order it keeps until the menu closes; the next opening sorts afresh.

/** Each row's place in the order a tab first drew in this opening. */
export function heldRanks<T>(rows: readonly T[], keyOf: (row: T) => string): Map<string, number> {
  const ranks = new Map<string, number>();
  rows.forEach((row, index) => {
    if (!ranks.has(keyOf(row))) ranks.set(keyOf(row), index);
  });
  return ranks;
}

/**
 * `rows` in the held order: a row the opening already drew keeps its place; a row new since then
 * (data that landed late) goes right after the held row it follows in the fresh list, so no held row
 * moves past another. Rows gone since then simply leave.
 */
export function inHeldOrder<T>(rows: readonly T[], held: ReadonlyMap<string, number>, keyOf: (row: T) => string): T[] {
  if (held.size === 0) return [...rows];
  let after = -1;
  const placed = rows.map((row, index) => {
    const rank = held.get(keyOf(row));
    if (rank !== undefined) after = rank;
    return { row, rank: rank ?? after + 0.5, index };
  });
  placed.sort((a, b) => a.rank - b.rank || a.index - b.index);
  return placed.map((entry) => entry.row);
}

/**
 * Every level any of `ladders` lists, each ladder's order kept (Low to Max, then Ultra or Ultracode):
 * the Reasoning column lists these for every row of a tab, a level the shown model lacks disabled, so
 * the column never gains or loses rows as the highlight moves (Max and Ultra came and went).
 */
export function mergedLadder<C extends { id: string }>(ladders: readonly (readonly C[])[]): C[] {
  const merged: C[] = [];
  for (const ladder of ladders) {
    let at = -1;
    for (const choice of ladder) {
      const found = merged.findIndex((other) => other.id === choice.id);
      if (found >= 0) {
        at = found;
        continue;
      }
      merged.splice(at + 1, 0, choice);
      at += 1;
    }
  }
  return merged;
}
