// A flat map over transcript rows that reads again only the rows after the last one that is the same
// object as before, or before the kept suffix on an older-page prepend (for single-row callbacks).
// Rows change at their tail (a streamed token, a running call's output: the client keeps every
// unchanged row's object, direct.ts `OrderedRows`) and prepend at their head (an older history page
// landing during upward scroll), so a snapshot's derived lists cost the rows it changed or prepended,
// not the whole chat (bench/transcript-replay.bench.ts long log).
// The identity walk over the kept rows is a pointer compare each, and a pass keeps no per-row
// array: a chat of 35,000 rows copies only its items, never 35,000 row ends.

/// One pass's result: the rows it read, the items, and the index of the row each item came from
/// (non-decreasing).
export type PrefixFlat<R, T> = {
  readonly rows: readonly R[];
  readonly items: readonly T[];
  readonly from: readonly number[];
};

/// What the maker of an array said of its kept prefix or suffix (`noteKeptPrefix`, `noteKeptSuffix`):
/// the array it was made from, by number and weak reference, and how many leading/trailing rows it
/// kept. A strong predecessor reference would retain the whole snapshot chain (rowChanges.ts).
type SpanNote = { from: number; count: number; previous: WeakRef<readonly unknown[]> };
const told = new WeakMap<readonly unknown[], SpanNote>();
const suffixTold = new WeakMap<readonly unknown[], SpanNote>();
const serials = new WeakMap<readonly unknown[], number>();
let serial = 0;

/// `rows` begin with the first `count` rows of `previous`, the same objects at the same places: the
/// client says so of each snapshot (direct.ts `OrderedRows.sorted`, which knows the first slot an
/// event wrote), so `keptPrefix` answers without walking the chat. A tool call arriving in a chat
/// of 35,000 rows walked them once per pass that asked (bench/transcript-replay.bench.ts, god log).
/// `count` may be less than the true prefix, never more.
/// `chain`: `rows` and `previous` are one maker's snapshots of the same list (direct.ts
/// `OrderedRows.sorted`), so notes several apart compose (`chained`); a pass's items noted against
/// another list's rows do not.
export function noteKeptPrefix(
  rows: readonly unknown[],
  previous: readonly unknown[],
  count: number,
  chain = false,
): void {
  if (rows === previous) return;
  let from = serials.get(previous);
  if (from === undefined) serials.set(previous, (from = serial += 1));
  const said = {
    from,
    count: Math.max(0, Math.min(count, rows.length, previous.length)),
    previous: new WeakRef(previous),
  };
  told.set(rows, said);
  if (!chain) return;
  let own = serials.get(rows);
  if (own === undefined) serials.set(rows, (own = serial += 1));
  hops.delete(own);
  hops.set(own, said);
  if (hops.size > CHAIN_KEPT) hops.delete(hops.keys().next().value!);
}

/// `rows` end with the last `count` rows of `previous`, the same objects in the same order: the
/// client says so after an older-page prepend (`OrderedRows.sorted`), so `keptSuffix` answers in
/// O(1) without walking the retained chat. `count` may be less than the true suffix, never more.
export function noteKeptSuffix(
  rows: readonly unknown[],
  previous: readonly unknown[],
  count: number,
  chain = false,
): void {
  if (rows === previous) return;
  let from = serials.get(previous);
  if (from === undefined) serials.set(previous, (from = serial += 1));
  const said = {
    from,
    count: Math.max(0, Math.min(count, rows.length, previous.length)),
    previous: new WeakRef(previous),
  };
  suffixTold.set(rows, said);
  if (!chain) return;
  let own = serials.get(rows);
  if (own === undefined) serials.set(rows, (own = serial += 1));
  suffixHops.delete(own);
  suffixHops.set(own, said);
  if (suffixHops.size > CHAIN_KEPT) suffixHops.delete(suffixHops.keys().next().value!);
}

/// What each noted array's maker said, by the array's number, for the newest CHAIN_KEPT arrays: so
/// `keptPrefix` / `keptSuffix` can answer for two snapshots a few apart by the notes between them,
/// the least count along the way, not by walking the chat. No row or array is held strongly.
const hops = new Map<number, { from: number; count: number }>();
const suffixHops = new Map<number, { from: number; count: number }>();
const CHAIN_KEPT = 256;
/// The most notes `keptPrefix` / `keptSuffix` follows back from `rows` to `previous`.
const CHAIN_HOPS = 64;

/// The kept span the notes say from `previous` to `rows` along the chain between them, or -1.
function chainedFrom(
  table: WeakMap<readonly unknown[], SpanNote>,
  ring: Map<number, { from: number; count: number }>,
  previous: readonly unknown[],
  rows: readonly unknown[],
): number {
  const own = serials.get(rows);
  let at = own === undefined ? undefined : ring.get(own);
  const target = serials.get(previous);
  if (!at || at !== table.get(rows) || target === undefined) return -1;
  let count = at.count;
  for (let hop = 0; at.from !== target; hop += 1) {
    if (hop >= CHAIN_HOPS) return -1;
    at = ring.get(at.from);
    if (!at) return -1;
    count = Math.min(count, at.count);
  }
  return Math.min(count, rows.length, previous.length);
}

/// The rows `keptPrefix` has walked since the page loaded: a test reads it to see that an update's
/// passes start at the change, not at the chat's first row (test/tool-call-kept-prefix.test.ts).
export const prefixWalks = { rows: 0 };

/// The rows `keptSuffix` has walked since the page loaded (0 when noted via `noteKeptSuffix`).
export const suffixWalks = { rows: 0 };

/// How many leading rows of `rows` are the same objects at the same places in `previous`. The pane
/// asks this of the same two snapshots once per pass (composer, tray, plan, Find, ...), so answers
/// are kept: each pair is walked once. They are kept by the arrays themselves (weakly), so a chat
/// that closed leaves none of its rows here.
/// (Snapshots are never written after they are made; the lengths are checked all the same.)
const kept = new WeakMap<readonly unknown[], WeakMap<readonly unknown[], { lengths: number; count: number }>>();
/// O(1) kept prefix from `noteKeptPrefix` notes alone (direct or chained), or -1 when unnoted.
/// Never walks elements or increments `prefixWalks`.
export function notedKeptPrefix(previous: readonly unknown[], rows: readonly unknown[]): number {
  if (previous === rows) return rows.length;
  const said = told.get(rows);
  if (said && serials.get(previous) === said.from) return Math.min(said.count, rows.length, previous.length);
  return chainedFrom(told, hops, previous, rows);
}

export function keptPrefix(previous: readonly unknown[], rows: readonly unknown[]): number {
  const noted = notedKeptPrefix(previous, rows);
  if (noted >= 0) return noted;
  const lengths = previous.length * 2 ** 26 + rows.length;
  let after = kept.get(rows);
  const known = after?.get(previous);
  if (known?.lengths === lengths) return known.count;
  const limit = Math.min(rows.length, previous.length);
  let count = 0;
  while (count < limit && rows[count] === previous[count]) count += 1;
  prefixWalks.rows += count;
  if (!after) kept.set(rows, (after = new WeakMap()));
  after.set(previous, { lengths, count });
  return count;
}

/// Placement needs the exact boundary for the preceding reply's action row.
/// A snapshot note can understate the prefix, so finish from its lower bound.
export function exactKeptPrefix(previous: readonly unknown[], rows: readonly unknown[]): number {
  let count = keptPrefix(previous, rows);
  const limit = Math.min(previous.length, rows.length);
  while (count < limit && previous[count] === rows[count]) count++;
  return count;
}

/// How many trailing rows of `rows` are the same objects in the same order at the end of `previous`.
/// Answers in O(1) when noted via `noteKeptSuffix`, rejects in O(1) when the last elements differ,
/// and caches any fallback walk weakly by array pair.
const keptSuffixCache = new WeakMap<
  readonly unknown[],
  WeakMap<readonly unknown[], { lengths: number; count: number }>
>();
export function keptSuffix(previous: readonly unknown[], rows: readonly unknown[]): number {
  if (previous === rows) return rows.length;
  const prevLen = previous.length;
  const rowsLen = rows.length;
  if (prevLen === 0 || rowsLen === 0) return 0;
  const said = suffixTold.get(rows);
  if (said && serials.get(previous) === said.from) return Math.min(said.count, rowsLen, prevLen);
  const noted = chainedFrom(suffixTold, suffixHops, previous, rows);
  if (noted >= 0) return noted;
  if (rows[rowsLen - 1] !== previous[prevLen - 1]) return 0;
  const lengths = prevLen * 2 ** 26 + rowsLen;
  let after = keptSuffixCache.get(rows);
  const known = after?.get(previous);
  if (known?.lengths === lengths) return known.count;
  const limit = Math.min(rowsLen, prevLen);
  let count = 1;
  while (count < limit && rows[rowsLen - 1 - count] === previous[prevLen - 1 - count]) count += 1;
  suffixWalks.rows += count;
  if (!after) keptSuffixCache.set(rows, (after = new WeakMap()));
  after.set(previous, { lengths, count });
  return count;
}

/// The first `keep` items of `previous`, then `tail`, as one new array of exactly that length. A kept
/// prefix copied with `slice` and then grown with `push` is copied twice: the slice has no room to
/// grow, so the first push copies it again into a store half as large again. In a chat of 35,000
/// rows that was every thought update's largest garbage (bench/transcript-replay.bench.ts god,
/// ALLOC=1).
export function keptWith<T>(previous: readonly T[], keep: number, tail: readonly T[]): T[] {
  // As `slice(0, keep)` would: never more than `previous` holds.
  keep = Math.max(0, Math.min(keep, previous.length));
  const length = keep + tail.length;
  // `previous` already holds `length` items or more: copy them and write the tail over the end.
  // Otherwise its whole length and the part of the tail past it, in one concat.
  const out =
    length <= previous.length ? previous.slice(0, length) : previous.concat(tail.slice(previous.length - keep));
  const over = Math.min(tail.length, previous.length - keep);
  for (let at = 0; at < over; at += 1) out[keep + at] = tail[at]!;
  return out;
}

/// First index in non-decreasing `from` whose value is `>= target` (`from.length` if none).
function lowerBound(from: readonly number[], target: number): number {
  let low = 0;
  let high = from.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (from[middle]! < target) low = middle + 1;
    else high = middle;
  }
  return low;
}

/// Minimum changed tail rows before consulting `keptSuffix` on a non-zero kept prefix.
const SUFFIX_REUSE_THRESHOLD = 16;

/// `rows.flatMap(each)`, with `previous` (the last pass of the same `each`) reused for the rows it
/// read that are still the same objects at the same places. When `rowOnly` is true (default when
/// `each.length <= 1`, so `each` depends only on its single row), a kept suffix (e.g. an older-page
/// prepend) is reused too so only the prepended/changed rows run `each`.
/// `each` may read the rows before its own (`rows[index - 1]`), never after: a kept row's items
/// stay its items only while what it read is kept too.
export function prefixFlatMap<R, T>(
  rows: readonly R[],
  each: (row: R, index: number, rows: readonly R[]) => readonly T[],
  previous?: PrefixFlat<R, T>,
  rowOnly = each.length <= 1,
): PrefixFlat<R, T> {
  const start = previous ? keptPrefix(previous.rows, rows) : 0;
  if (previous && start === rows.length && rows.length === previous.rows.length) return previous;
  let suffix = 0;
  if (
    rowOnly &&
    previous &&
    previous.rows.length > start &&
    rows.length > start &&
    (start === 0 || previous.rows.length - start > SUFFIX_REUSE_THRESHOLD)
  ) {
    const raw = keptSuffix(previous.rows, rows);
    suffix = Math.min(raw, rows.length - start, previous.rows.length - start);
  }
  if (suffix > 0 && previous) {
    const oldSuffixStart = previous.rows.length - suffix;
    const newSuffixStart = rows.length - suffix;
    const delta = newSuffixStart - oldSuffixStart;
    const keepPrefixItems = start > 0 ? lowerBound(previous.from, start) : 0;
    const keepSuffixItemStart = oldSuffixStart === 0 ? 0 : lowerBound(previous.from, oldSuffixStart);
    const mid: T[] = [];
    const midFrom: number[] = [];
    for (let index = start; index < newSuffixStart; index += 1)
      for (const item of each(rows[index]!, index, rows)) {
        mid.push(item);
        midFrom.push(index);
      }
    const suffixItemCount = previous.items.length - keepSuffixItemStart;
    // Prepended/changed rows yielded no items and removed no items: reuse `previous.items` as-is
    // so downstream `PrefixFold` caches hit in O(1) without re-folding.
    if (mid.length === 0 && keepPrefixItems === keepSuffixItemStart) {
      if (delta === 0 || suffixItemCount === 0) return { rows, items: previous.items, from: previous.from };
      const shiftedFrom: number[] = previous.from.slice();
      for (let i = keepSuffixItemStart; i < shiftedFrom.length; i += 1) shiftedFrom[i] = previous.from[i]! + delta;
      return { rows, items: previous.items, from: shiftedFrom };
    }
    const items: T[] = keepPrefixItems > 0 ? previous.items.slice(0, keepPrefixItems) : [];
    const from: number[] = keepPrefixItems > 0 ? previous.from.slice(0, keepPrefixItems) : [];
    for (let i = 0; i < mid.length; i += 1) {
      items.push(mid[i]!);
      from.push(midFrom[i]!);
    }
    for (let i = keepSuffixItemStart; i < previous.items.length; i += 1) {
      items.push(previous.items[i]!);
      from.push(previous.from[i]! + delta);
    }
    if (keepPrefixItems > 0) noteKeptPrefix(items, previous.items, keepPrefixItems);
    if (suffixItemCount > 0) noteKeptSuffix(items, previous.items, suffixItemCount);
    return { rows, items, from };
  }
  let keep = 0;
  if (start > 0) {
    // The items of the kept rows: those before the first item of a row at or past `start`. Rows
    // change at the tail, so this walks back over the few items of the rows that changed.
    keep = previous!.from.length;
    while (keep > 0 && previous!.from[keep - 1]! >= start) keep -= 1;
  }
  // The changed rows' items first, then one copy of the kept ones with them (keptWith).
  const tail: T[] = [];
  const tailFrom: number[] = [];
  for (let index = start; index < rows.length; index += 1)
    for (const item of each(rows[index]!, index, rows)) {
      tail.push(item);
      tailFrom.push(index);
    }
  // No row that changed yields an item, nor did it last pass (a streamed update to a row a filter
  // drops): the same items from the same rows, so the last pass's lists, not copies of them.
  if (previous && tail.length === 0 && keep === previous.items.length)
    return { rows, items: previous.items, from: previous.from };
  const items = keep > 0 ? keptWith(previous!.items, keep, tail) : tail;
  const from = keep > 0 ? keptWith(previous!.from, keep, tailFrom) : tailFrom;
  // A pass over these items (the next shaping step) starts after the kept ones too.
  if (previous) noteKeptPrefix(items, previous.items, keep);
  return { rows, items, from };
}

/// About how many steps of a walk (one identity compare each) one row's read costs.
const WALK_PER_READ = 64;

/// The last few passes of one `each`, for a function several views call with their own rows (the
/// pane's and Session Info's): each call starts from the pass that kept the most of its rows.
export class PrefixFlatCache<R, T> {
  /// The rows of the last few passes, newest first, held weakly: a pass lives only as long as the
  /// rows it read (`passes`), so a chat that closed leaves no rows or items here.
  private refs: WeakRef<readonly R[]>[] = [];
  private readonly passes = new WeakMap<readonly R[], PrefixFlat<R, T>>();
  private readonly rowOnly: boolean;
  constructor(
    private readonly each: (row: R, index: number, rows: readonly R[]) => readonly T[],
    private readonly size = 4,
    rowOnly = each.length <= 1,
  ) {
    this.rowOnly = rowOnly;
  }

  read(rows: readonly R[]): PrefixFlat<R, T> {
    const known = this.passes.get(rows);
    if (known) return known;
    // The producer can name a still-live predecessor (prefix or suffix) even if other views
    // displaced it from the small fallback search list. The weak-key pass cache still has its
    // result. Follow that exact predecessor without widening the recent list or retaining closed chats.
    const predecessor = (told.get(rows) ?? (this.rowOnly ? suffixTold.get(rows) : undefined))?.previous.deref() as
      | readonly R[]
      | undefined;
    const direct = predecessor && this.passes.get(predecessor);
    let best: { ref?: WeakRef<readonly R[]>; pass: PrefixFlat<R, T> } | undefined = direct
      ? { pass: direct }
      : undefined;
    let bestKept = 0;
    const live: WeakRef<readonly R[]>[] = [];
    let held: { ref: WeakRef<readonly R[]>; pass: PrefixFlat<R, T>; bound: number }[] | undefined;
    for (let i = 0; i < this.refs.length; i += 1) {
      const ref = this.refs[i]!;
      const read = ref.deref();
      const pass = read && this.passes.get(read);
      if (!pass) continue;
      live.push(ref);
      if (read === predecessor) best = { ref, pass };
      else if (!direct) {
        (held ??= []).push({ ref, pass, bound: Math.min(rows.length, pass.rows.length) });
      }
    }
    // No pass can keep more than both arrays hold, so the longest go first: this view's last pass,
    // which kept all but the rows the update changed. Once the best leaves few rows to gain against
    // a walk (a row's read costs about WALK_PER_READ steps of one), reading them again costs less
    // than walking the chat against another view's pass.
    if (!best && held) {
      held.sort((a, b) => b.bound - a.bound);
      for (let i = 0; i < held.length; i += 1) {
        const { ref, pass, bound } = held[i]!;
        if (best && (bound - bestKept) * WALK_PER_READ <= bound) break;
        const prefix = keptPrefix(pass.rows, rows);
        const suffix = this.rowOnly && prefix < bound ? keptSuffix(pass.rows, rows) : 0;
        const count = Math.min(bound, prefix + suffix);
        if (count > bestKept) {
          best = { ref, pass };
          bestKept = count;
        }
      }
    }
    const next = prefixFlatMap(rows, this.each, best?.pass, this.rowOnly);
    this.passes.set(rows, next);
    // A pass at least as long as the one it started from takes its place (the same view's next
    // snapshot); a shorter one is another view's, and both stay.
    const replaced = best && rows.length >= best.pass.rows.length ? best.ref : undefined;
    const nextRefs: WeakRef<readonly R[]>[] = this.size > 0 ? [new WeakRef(rows)] : [];
    for (let i = 0; i < live.length && nextRefs.length < this.size; i += 1) {
      const ref = live[i]!;
      if (ref !== replaced) nextRefs.push(ref);
    }
    this.refs = nextRefs;
    return next;
  }
}

/// `fold` of the items a PrefixFlatCache of `each` makes, given back while the items are the same: an
/// update whose changed rows add or drop no item (a streamed token in a reply that yields none, the
/// most common update) gives the last result back without a pass over the chat's items. A list that
/// dedupes or merges what every row found (Session Info's links, outputs, produced links) reads each
/// row once and folds again only when what the rows found changed.
export class PrefixFold<R, T, V> {
  private readonly cache: PrefixFlatCache<R, T>;
  private readonly results = new WeakMap<readonly T[], { value: V }>();
  /// The items of the last few folds, newest first, held weakly as PrefixFlatCache holds its rows.
  private refs: WeakRef<readonly T[]>[] = [];
  constructor(
    each: (row: R, index: number, rows: readonly R[]) => readonly T[],
    private readonly fold: (items: readonly T[]) => V,
    private readonly size = 4,
  ) {
    this.cache = new PrefixFlatCache(each, size);
  }

  read(rows: readonly R[]): V {
    const { items } = this.cache.read(rows);
    const known = this.results.get(items);
    if (known) return known.value;
    const nextRefs: WeakRef<readonly T[]>[] = this.size > 0 ? [new WeakRef(items)] : [];
    let same: { value: V } | undefined;
    for (let i = 0; i < this.refs.length; i += 1) {
      const ref = this.refs[i]!;
      const before = ref.deref();
      const result = before && this.results.get(before);
      if (!result) continue;
      if (nextRefs.length < this.size) nextRefs.push(ref);
      // The pass's own items say how many they kept of the last pass's (noteKeptPrefix/Suffix): no walk.
      if (
        !same &&
        before.length === items.length &&
        (keptPrefix(before, items) === items.length || keptSuffix(before, items) === items.length)
      )
        same = result;
    }
    const result = same ?? { value: this.fold(items) };
    this.results.set(items, result);
    this.refs = nextRefs;
    return result.value;
  }
}

/// The rows `keep` says yes to, in order, read again only past the kept prefix or before the kept suffix (PrefixFlatCache).
export class PrefixFilter<R> {
  private readonly cache: PrefixFlatCache<R, R>;
  constructor(keep: (row: R, index: number, rows: readonly R[]) => boolean, size = 4) {
    this.cache = new PrefixFlatCache(
      (row, index, rows) => (keep(row, index, rows) ? [row] : NONE),
      size,
      keep.length <= 1,
    );
  }

  /// The pass: `items` the rows kept, `from` their indexes in `rows`.
  read(rows: readonly R[]): PrefixFlat<R, R> {
    return this.cache.read(rows);
  }
}
const NONE: readonly never[] = [];
