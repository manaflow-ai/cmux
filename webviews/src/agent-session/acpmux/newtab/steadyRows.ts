// The New Tab field's rows held still while the text is the same (Leo 2026-12-08: "the composer
// search area seems to sometimes have these errant suggestions flicker in and out of suggestion").
// The rows are made again on every host or acpmux update (chats, tabs, peers), and a source that
// answers one way then the other moved every row under the one that came and went, so a click or
// Return took a different row. Pure: NewTabScreen keeps the state and wakes when a held row expires.

/// How long a row stays after its source stops listing it, while the text is unchanged.
import { sameJson } from "../../../sameJson";

export const ROW_HOLD_MS = 1000;
const EMPTY_MISSING: ReadonlyMap<string, number> = new Map();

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
    return { query, rows: next, missing: EMPTY_MISSING };
  }
  const fresh = new Map<string, T>();
  const nextKeys: string[] = [];
  for (let i = 0; i < next.length; i += 1) {
    const row = next[i]!;
    const key = keyOf(row);
    nextKeys.push(key);
    if (!fresh.has(key)) fresh.set(key, row);
  }
  const prevRows = previous.rows;
  const prevKeys: string[] = [];
  const shownByKey = new Map<string, T>();
  const lit = typeof highlight === "function" ? highlight(prevRows) : highlight;
  let at = -1;
  for (let i = 0; i < prevRows.length; i += 1) {
    const row = prevRows[i]!;
    const key = keyOf(row);
    prevKeys.push(key);
    shownByKey.set(key, row);
    if (at < 0 && lit !== undefined && key === lit) at = i;
  }
  let missing: Map<string, number> | undefined;
  // A shown row: its new copy, else itself while held.
  const kept = (row: T, key: string): T | undefined => {
    const listed = fresh.get(key);
    if (listed !== undefined) return listed;
    const since = previous.missing.get(key) ?? now;
    if (now - since >= ROW_HOLD_MS) return undefined;
    if (!missing) missing = new Map<string, number>();
    missing.set(key, since);
    return row;
  };
  const head: T[] = [];
  const headKeyList: string[] = [];
  const headKeys = new Set<string>();
  const headEnd = Math.min(at + 1, prevRows.length);
  for (let i = 0; i < headEnd; i += 1) {
    const key = prevKeys[i]!;
    const shown = kept(prevRows[i]!, key);
    if (shown === undefined) continue;
    head.push(shown);
    headKeyList.push(key);
    headKeys.add(key);
  }
  // Below the highlight: `next`'s order, each held row after the shown row it followed.
  const tail: T[] = [];
  const tailKeys: string[] = [];
  const placed = new Set<string>();
  for (let i = 0; i < next.length; i += 1) {
    const key = nextKeys[i]!;
    if (headKeys.has(key)) continue;
    tail.push(next[i]!);
    tailKeys.push(key);
    placed.add(key);
  }
  let after: string | undefined;
  for (let i = at + 1; i < prevRows.length; i += 1) {
    const key = prevKeys[i]!;
    if (placed.has(key)) {
      after = key;
      continue;
    }
    if (headKeys.has(key)) continue;
    const shown = kept(prevRows[i]!, key);
    if (shown === undefined) continue;
    let index = 0;
    if (after !== undefined) {
      for (let j = 0; j < tailKeys.length; j += 1) {
        if (tailKeys[j] === after) {
          index = j + 1;
          break;
        }
      }
    }
    tail.splice(index, 0, shown);
    tailKeys.splice(index, 0, key);
    placed.add(key);
    after = key;
  }
  // A row equal to the one shown keeps the shown object, so an update that changes nothing is the same list.
  const rows: T[] = [];
  let same = head.length + tail.length === prevRows.length;
  for (let i = 0; i < head.length; i += 1) {
    const row = head[i]!;
    const shown = shownByKey.get(headKeyList[i]!);
    const settled = shown !== undefined && sameRow(shown, row) ? shown : row;
    if (same && settled !== prevRows[rows.length]) same = false;
    rows.push(settled);
  }
  for (let i = 0; i < tail.length; i += 1) {
    const row = tail[i]!;
    const shown = shownByKey.get(tailKeys[i]!);
    const settled = shown !== undefined && sameRow(shown, row) ? shown : row;
    if (same && settled !== prevRows[rows.length]) same = false;
    rows.push(settled);
  }
  // Nothing changed: the same state, so the hook that keeps it settles.
  const nextMissing: ReadonlyMap<string, number> = missing ?? EMPTY_MISSING;
  let sameMissing = nextMissing.size === previous.missing.size;
  if (sameMissing && missing) {
    for (const [key, since] of missing) {
      if (previous.missing.get(key) !== since) {
        sameMissing = false;
        break;
      }
    }
  }
  if (same && sameMissing) return previous;
  return { query, rows: same ? prevRows : rows, missing: nextMissing };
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
  if (left === right) return true;
  if (left.length !== right.length) return false;
  for (let i = 0; i < left.length; i += 1) {
    if (!sameRow(left[i]!, right[i]!)) return false;
  }
  return true;
}

/// Two rows equal by value: rows are plain data (strings, numbers, small objects).
function sameRow<T>(left: T, right: T): boolean {
  return left === right || sameJson(left, right);
}
