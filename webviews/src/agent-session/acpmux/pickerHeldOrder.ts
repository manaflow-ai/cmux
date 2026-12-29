// The model picker holds still while it is open (Leo 2026-12-08: "does this also fix the ... weird
// shuffle aniation behaviour?"). A tab's rows depend on the running model (relevantModels.ts keeps an
// older running model among the top rows, ModelPicker.tsx `shownSections` lifts a folded one) and on
// data that lands after the menu opened (the session's model option, the harness's own menu). Each of
// those re-sorted the open list: a click moved the clicked row and slid its neighbours, so the next
// click hit another model, and the slide drew two rows in one slot. The order a tab first drew in an
// opening is the order it keeps until the menu closes; the next opening sorts afresh.

const SCRATCH_RANKS_CAP = 256;
const scratchRanks = new Float64Array(SCRATCH_RANKS_CAP);
const SCRATCH_COUNTS_CAP = 1024;
const scratchCounts = new Int32Array(SCRATCH_COUNTS_CAP);

/** Each row's place in the order a tab first drew in this opening. */
export function heldRanks<T>(rows: readonly T[], keyOf: (row: T) => string): Map<string, number> {
  const ranks = new Map<string, number>();
  for (let index = 0; index < rows.length; index += 1) {
    const key = keyOf(rows[index]!);
    if (!ranks.has(key)) ranks.set(key, index);
  }
  return ranks;
}

/**
 * `rows` in the held order: a row the opening already drew keeps its place; a row new since then
 * (data that landed late) goes right after the held row it follows in the fresh list, so no held row
 * moves past another. Rows gone since then simply leave.
 */
export function inHeldOrder<T>(rows: readonly T[], held: ReadonlyMap<string, number>, keyOf: (row: T) => string): T[] {
  const n = rows.length;
  if (n <= 1 || held.size === 0) return rows.slice();
  const ranks = n <= SCRATCH_RANKS_CAP ? scratchRanks : new Float64Array(n);
  let after = -1;
  let prevRank = Number.NEGATIVE_INFINITY;
  let inOrder = true;
  let allDenseInt = true;
  let maxRank = -1;
  for (let i = 0; i < n; i += 1) {
    const r = held.get(keyOf(rows[i]!));
    let rank: number;
    if (r !== undefined) {
      after = r;
      rank = r;
      if (allDenseInt) {
        if (Number.isInteger(r) && r >= 0) {
          if (r > maxRank) maxRank = r;
        } else {
          allDenseInt = false;
        }
      }
    } else {
      rank = after + 0.5;
    }
    ranks[i] = rank;
    if (rank < prevRank) inOrder = false;
    prevRank = rank;
  }
  if (inOrder) return rows.slice();
  if (allDenseInt && maxRank >= 0 && maxRank <= Math.max(n * 4, held.size * 2, 1024)) {
    const buckets = (maxRank + 1) * 2 + 1;
    let counts: Int32Array;
    if (buckets <= SCRATCH_COUNTS_CAP) {
      counts = scratchCounts;
      counts.fill(0, 0, buckets);
    } else {
      counts = new Int32Array(buckets);
    }
    for (let i = 0; i < n; i += 1) {
      counts[ranks[i]! * 2 + 1] += 1;
    }
    let sum = 0;
    for (let b = 0; b < buckets; b += 1) {
      const c = counts[b]!;
      counts[b] = sum;
      sum += c;
    }
    const out: T[] = [];
    out.length = n;
    for (let i = 0; i < n; i += 1) {
      const bucket = ranks[i]! * 2 + 1;
      const pos = counts[bucket]!;
      counts[bucket] = pos + 1;
      out[pos] = rows[i]!;
    }
    return out;
  }
  const order: number[] = [];
  order.length = n;
  for (let i = 0; i < n; i += 1) order[i] = i;
  order.sort((a, b) => ranks[a]! - ranks[b]! || a - b);
  const out: T[] = [];
  out.length = n;
  for (let i = 0; i < n; i += 1) out[i] = rows[order[i]!]!;
  return out;
}
