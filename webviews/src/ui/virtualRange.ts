// Zero-allocation helper for TanStack Virtual `rangeExtractor` callbacks that keep extra rows
// (selected, focused, open menu, Tab stops) mounted alongside the visible window.
// `defaultRangeExtractor` returns strictly ascending indices; binary insertion preserves that
// invariant in O(log N) without per-frame `.includes()` scans or `.sort()` calls.
export function insertSortedUnique(indexes: number[], index: number, maxIndex?: number): void {
  if (index < 0) return;
  if (maxIndex !== undefined && index > maxIndex) return;
  let lo = 0;
  let hi = indexes.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    const value = indexes[mid]!;
    if (value === index) return;
    if (value < index) lo = mid + 1;
    else hi = mid;
  }
  indexes.splice(lo, 0, index);
}
