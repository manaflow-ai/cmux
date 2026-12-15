/// Find the first occurrence of each endpoint, even if a row ID appears again.
/// Once either end is found, only the other ID can extend the selection.
export function selectionBounds(rows: readonly { id: string }[], anchor: string, focus: string) {
  for (let first = 0; first < rows.length; first++) {
    const id = rows[first]!.id;
    if (id !== anchor && id !== focus) continue;
    if (anchor === focus) return { first, last: first };
    const other = id === anchor ? focus : anchor;
    for (let last = first + 1; last < rows.length; last++) {
      if (rows[last]!.id === other) return { first, last };
    }
    return undefined;
  }
  return undefined;
}
