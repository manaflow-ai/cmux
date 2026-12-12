// The New Tab field's rows held still while the text is the same (Leo 2026-12-08: "the composer
// search area seems to sometimes have these errant suggestions flicker in and out of suggestion").
// The rows are made again on every host or acpmux update (chats, tabs, peers), and a source that
// answers one way then the other moved every row under the one that came and went, so a click or
// Return took a different row. Pure: NewTabScreen keeps the state and wakes when a held row expires.

/// How long a row stays after its source stops listing it, while the text is unchanged.
export const ROW_HOLD_MS = 1000;

export type SteadyState<T> = {
  /// The text (and mode) the rows are for; another resets them.
  query: string;
  /// The rows shown, in their shown order.
  rows: readonly T[];
  /// Since when each shown row's source no longer lists it (by key).
  missing: ReadonlyMap<string, number>;
};

/// The rows to show for `next`, the rows just made for `query`, after `previous` showed others.
/// With the same query:
/// - a shown row its source stops listing stays where it is for `ROW_HOLD_MS`, then goes;
/// - rows above and at the highlighted row (`highlight`, a key) keep their order; a new row comes
///   in below it, never above, so the highlighted row never moves down under the pointer;
/// - rows below the highlight follow `next`'s order, with a held row after the row it followed.
/// A row still listed shows `next`'s copy (a changed title or detail updates in place).
/// Another query, or none shown before, shows `next` as it is.
export function steadyRows<T>(
  previous: SteadyState<T> | undefined,
  next: readonly T[],
  query: string,
  now: number,
  keyOf: (row: T) => string,
  highlight?: string | ((shown: readonly T[]) => string | undefined),
): SteadyState<T> {
  if (!previous || previous.query !== query || previous.rows.length === 0) {
    // The page makes its rows again on every render: rows equal to those shown keep the shown list.
    if (previous && previous.query === query && previous.missing.size === 0 && sameRows(previous.rows, next))
      return previous;
    return { query, rows: next, missing: new Map() };
  }
  const fresh = new Map<string, T>();
  for (const row of next) if (!fresh.has(keyOf(row))) fresh.set(keyOf(row), row);
  const missing = new Map<string, number>();
  // A shown row: its new copy, else itself while held.
  const kept = (row: T): T | undefined => {
    const key = keyOf(row);
    const listed = fresh.get(key);
    if (listed !== undefined) return listed;
    const since = previous.missing.get(key) ?? now;
    if (now - since >= ROW_HOLD_MS) return undefined;
    missing.set(key, since);
    return row;
  };
  // The highlighted row's key, or a function naming the row Return takes among the shown rows.
  const lit = typeof highlight === "function" ? highlight(previous.rows) : highlight;
  const at = lit === undefined ? -1 : previous.rows.findIndex((row) => keyOf(row) === lit);
  const head: T[] = [];
  const headKeys = new Set<string>();
  for (const row of previous.rows.slice(0, at + 1)) {
    const shown = kept(row);
    if (shown === undefined) continue;
    head.push(shown);
    headKeys.add(keyOf(shown));
  }
  // Below the highlight: `next`'s order, each held row after the shown row it followed.
  const tail: T[] = next.filter((row) => !headKeys.has(keyOf(row)));
  const placed = new Set(tail.map(keyOf));
  let after: string | undefined;
  for (const row of previous.rows.slice(at + 1)) {
    const key = keyOf(row);
    if (placed.has(key)) {
      after = key;
      continue;
    }
    if (headKeys.has(key)) continue;
    const shown = kept(row);
    if (shown === undefined) continue;
    const index = after === undefined ? 0 : tail.findIndex((other) => keyOf(other) === after) + 1;
    tail.splice(index, 0, shown);
    placed.add(key);
    after = key;
  }
  // A row equal to the one shown keeps the shown object, so an update that changes nothing is the same list.
  const shownByKey = new Map(previous.rows.map((row) => [keyOf(row), row] as const));
  const rows = [...head, ...tail].map((row) => {
    const shown = shownByKey.get(keyOf(row));
    return shown !== undefined && sameRow(shown, row) ? shown : row;
  });
  const same = rows.length === previous.rows.length && rows.every((row, index) => row === previous.rows[index]);
  // Nothing changed: the same state, so the hook that keeps it settles.
  const sameMissing =
    missing.size === previous.missing.size && [...missing].every(([key, since]) => previous.missing.get(key) === since);
  if (same && sameMissing) return previous;
  return { query, rows: same ? previous.rows : rows, missing };
}

/// When the next held row expires (ms from `now`), or undefined when none is held.
export function nextExpiry<T>(state: SteadyState<T>, now: number): number | undefined {
  let soonest: number | undefined;
  for (const since of state.missing.values()) {
    const left = Math.max(0, since + ROW_HOLD_MS - now);
    soonest = soonest === undefined ? left : Math.min(soonest, left);
  }
  return soonest;
}

/// Two lists of rows equal by value, in order.
function sameRows<T>(left: readonly T[], right: readonly T[]): boolean {
  return left === right || (left.length === right.length && left.every((row, index) => sameRow(row, right[index]!)));
}

/// Two rows equal by value: rows are plain data (strings, numbers, small objects).
function sameRow<T>(left: T, right: T): boolean {
  return left === right || JSON.stringify(left) === JSON.stringify(right);
}
