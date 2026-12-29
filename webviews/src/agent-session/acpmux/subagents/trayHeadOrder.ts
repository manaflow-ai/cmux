// The folded hat's header holds still while its work changes under it (Leo, 2026-11-11, on his
// NIGHTLY's end of a turn: "the animation system is so borked and unintegrated"). With 60 background
// commands, each new one took the header's lead: its name, its marks and the "+N more" swapped on
// every start, and its clock, the earliest start among what still ran, went back when that one ended
// ("glaeda-gh wait +60 more 1h 40m 4s", then "+54 more 1h 27m 28s", then "+61 more 1h 40m 20s").
//
// One rule: the header leads with the longest-running item, which stays the lead until it ends, and
// its clock is the time since the run began, the earliest start seen since the hat last had nothing
// running. A new item never moves the lead or the marks, and an item ending never moves the clock
// back; only the count changes. O(items) per change of the list, never per tick.
import { itemStart, type TrayItem } from "./runningTray";

const SCRATCH_CAP = 256;
const scratchStartsA = new Float64Array(SCRATCH_CAP);
const scratchStartsB = new Float64Array(SCRATCH_CAP);
const scratchItems: (TrayItem | undefined)[] = [];
scratchItems.length = SCRATCH_CAP;

function insertionSortRun(out: TrayItem[], starts: Float64Array, lo: number, hi: number): void {
  for (let i = lo + 1; i < hi; i += 1) {
    const start = starts[i]!;
    const item = out[i]!;
    let j = i - 1;
    while (j >= lo && starts[j]! > start) {
      starts[j + 1] = starts[j]!;
      out[j + 1] = out[j]!;
      j -= 1;
    }
    starts[j + 1] = start;
    out[j + 1] = item;
  }
}

/// The items longest-running first: by start, oldest first; an item with no start time last, in its
/// list order. A parent and its nested subagents keep their order (the list's own grouping).
export function longestRunningFirst(items: readonly TrayItem[]): TrayItem[] {
  const n = items.length;
  if (n === 0) return [];
  if (n === 1) return [items[0]!];
  const starts = n <= SCRATCH_CAP ? scratchStartsA : new Float64Array(n);
  let prev = Number.NEGATIVE_INFINITY;
  let inOrder = true;
  for (let i = 0; i < n; i += 1) {
    const start = itemStart(items[i]!) ?? Number.POSITIVE_INFINITY;
    starts[i] = start;
    if (start < prev) inOrder = false;
    prev = start;
  }
  if (inOrder) return items.slice();
  const out = items.slice();
  if (n <= 16) {
    insertionSortRun(out, starts, 0, n);
    return out;
  }
  const RUN = 16;
  for (let lo = 0; lo < n; lo += RUN) {
    insertionSortRun(out, starts, lo, lo + RUN < n ? lo + RUN : n);
  }
  const tmpStarts = n <= SCRATCH_CAP ? scratchStartsB : new Float64Array(n);
  let tmpItems: (TrayItem | undefined)[];
  if (n <= SCRATCH_CAP) {
    tmpItems = scratchItems;
  } else {
    tmpItems = [];
    tmpItems.length = n;
  }
  let srcItems: (TrayItem | undefined)[] = out;
  let dstItems: (TrayItem | undefined)[] = tmpItems;
  let srcStarts = starts;
  let dstStarts = tmpStarts;
  for (let width = RUN; width < n; width *= 2) {
    for (let lo = 0; lo < n; lo += width * 2) {
      const mid = lo + width < n ? lo + width : n;
      const hi = lo + width * 2 < n ? lo + width * 2 : n;
      let l = lo;
      let r = mid;
      let k = lo;
      while (l < mid && r < hi) {
        if (srcStarts[l]! <= srcStarts[r]!) {
          dstStarts[k] = srcStarts[l]!;
          dstItems[k] = srcItems[l]!;
          l += 1;
        } else {
          dstStarts[k] = srcStarts[r]!;
          dstItems[k] = srcItems[r]!;
          r += 1;
        }
        k += 1;
      }
      while (l < mid) {
        dstStarts[k] = srcStarts[l]!;
        dstItems[k] = srcItems[l]!;
        l += 1;
        k += 1;
      }
      while (r < hi) {
        dstStarts[k] = srcStarts[r]!;
        dstItems[k] = srcItems[r]!;
        r += 1;
        k += 1;
      }
    }
    const swapItems = srcItems;
    srcItems = dstItems;
    dstItems = swapItems;
    const swapStarts = srcStarts;
    srcStarts = dstStarts;
    dstStarts = swapStarts;
  }
  if (srcItems !== out) {
    for (let i = 0; i < n; i += 1) out[i] = srcItems[i]!;
  }
  if (n <= SCRATCH_CAP) {
    for (let i = 0; i < n; i += 1) scratchItems[i] = undefined;
  }
  return out;
}

/// The run's clock start: the earliest start seen since the hat last had nothing running. `before`
/// is the last value; with nothing running the run is over (undefined), and the next starts afresh.
export function runSince(before: number | undefined, items: readonly TrayItem[]): number | undefined {
  const n = items.length;
  if (n === 0) return undefined;
  let since = before ?? Number.POSITIVE_INFINITY;
  for (let i = 0; i < n; i += 1) {
    const start = itemStart(items[i]!);
    if (start !== undefined && start < since) since = start;
  }
  return Number.isFinite(since) ? since : undefined;
}
