// Helper for TanStack Virtual `rangeExtractor` callbacks that keep extra rows
// (selected, focused, open menu, Tab stops) mounted alongside the visible window.
// `defaultRangeExtractor` returns strictly ascending indices: binary search locates
// the insertion point in O(log N), and in-place shifting inserts without allocating
// the empty array returned by `Array.prototype.splice` or calling `.sort()`.
// Insertion shifting is O(N) over the visible window; already-present indices exit
// in O(log N) with zero writes or allocations.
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
  indexes.push(index);
  for (let i = indexes.length - 1; i > lo; i -= 1) {
    indexes[i] = indexes[i - 1]!;
  }
  indexes[lo] = index;
}
