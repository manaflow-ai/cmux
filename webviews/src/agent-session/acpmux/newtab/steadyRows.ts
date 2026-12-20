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
  const prevRows = previous.rows;
  const head: T[] = [];
  const headKeys = new Set<string>();
  const headEnd = Math.min(at + 1, prevRows.length);
  for (let i = 0; i < headEnd; i += 1) {
    const shown = kept(prevRows[i]!);
    if (shown === undefined) continue;
    head.push(shown);
    headKeys.add(keyOf(shown));
  }
  // Below the highlight: `next`'s order, each held row after the shown row it followed.
  const tail: T[] = [];
  const placed = new Set<string>();
  for (let i = 0; i < next.length; i += 1) {
    const row = next[i]!;
    const key = keyOf(row);
    if (headKeys.has(key)) continue;
    tail.push(row);
    placed.add(key);
  }
  let after: string | undefined;
  for (let i = at + 1; i < prevRows.length; i += 1) {
    const row = prevRows[i]!;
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
  const shownByKey = new Map<string, T>();
  for (let i = 0; i < prevRows.length; i += 1) {
    const row = prevRows[i]!;
    shownByKey.set(keyOf(row), row);
  }
  const rows: T[] = [];
  let same = head.length + tail.length === prevRows.length;
  for (let i = 0; i < head.length; i += 1) {
    const row = head[i]!;
    const shown = shownByKey.get(keyOf(row));
    const settled = shown !== undefined && sameRow(shown, row) ? shown : row;
    if (same && settled !== prevRows[rows.length]) same = false;
    rows.push(settled);
  }
  for (let i = 0; i < tail.length; i += 1) {
    const row = tail[i]!;
    const shown = shownByKey.get(keyOf(row));
    const settled = shown !== undefined && sameRow(shown, row) ? shown : row;
    if (same && settled !== prevRows[rows.length]) same = false;
    rows.push(settled);
  }
  // Nothing changed: the same state, so the hook that keeps it settles.
  let sameMissing = missing.size === previous.missing.size;
  if (sameMissing) {
    for (const [key, since] of missing) {
      if (previous.missing.get(key) !== since) {
        sameMissing = false;
        break;
      }
    }
  }
  if (same && sameMissing) return previous;
  return { query, rows: same ? prevRows : rows, missing };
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

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  let current = value;
  if (current !== null && (typeof current === "object" || typeof current === "bigint")) {
    const toJson = (current as { toJSON?: unknown }).toJSON;
    if (typeof toJson === "function") current = toJson.call(current, key);
  }
  if (current !== null && typeof current === "object") {
    const proto = Object.getPrototypeOf(current);
    if (proto !== Object.prototype && proto !== Array.prototype && proto !== null) {
      if (current instanceof Number) return Number(current);
      if (current instanceof String) return String(current);
      if (current instanceof Boolean) return current.valueOf();
    }
  }
  return current;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray) {
    const aOmitted = isOmittedJsonProp(a);
    const bOmitted = isOmittedJsonProp(b);
    if (aOmitted || bOmitted) return aOmitted && bOmitted;
  }
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") {
    const aNullish = a === null || (inArray && isOmittedJsonProp(a)) || (typeof a === "number" && !Number.isFinite(a));
    const bNullish = b === null || (inArray && isOmittedJsonProp(b)) || (typeof b === "number" && !Number.isFinite(b));
    return aNullish && bNullish;
  }
  const aArr = Array.isArray(a);
  if (aArr !== Array.isArray(b)) return false;
  if (aArr) {
    const left = a as readonly unknown[];
    const right = b as readonly unknown[];
    if (left.length !== right.length) return false;
    for (let i = 0; i < left.length; i += 1) {
      if (!sameJsonValue(left[i], right[i], String(i), true)) return false;
    }
    return true;
  }
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftDefined = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    const lv = normalizeJsonValue(left[key], key);
    if (isOmittedJsonProp(lv)) continue;
    leftDefined += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = normalizeJsonValue(right[key], key);
    if (isOmittedJsonProp(rv) || !sameNormalizedJsonValue(lv, rv, false)) return false;
  }
  let rightDefined = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key)) continue;
    if (!isOmittedJsonProp(normalizeJsonValue(right[key], key))) rightDefined += 1;
  }
  return leftDefined === rightDefined;
}

/// Two rows equal by value: rows are plain data (strings, numbers, small objects).
function sameRow<T>(left: T, right: T): boolean {
  return left === right || sameJsonValue(left, right);
}
