// What a Listbox draws from: the drawn-output compare and the self-windowed list's row math. A sibling
// .ts so Listbox.tsx exports only components (Fast Refresh).

import { MeasuredFenwickHeightIndex } from "./fenwickHeightIndex";

/** A row's height before any is measured. */
export const ESTIMATED_ROW_PX = 28;

/** Past this depth of nested elements, drawn output counts as changed. */
const SAME_DRAWN_DEPTH = 12;

/** Whether two drawn outputs (React nodes) draw the same: equal primitives, or elements of the same
 * kind, type and key whose props are each `Object.is`-equal or, for elements and arrays, the same
 * drawn output again. A function compares by identity, so an inline handler counts as a change. */
export function sameDrawn(a: unknown, b: unknown, depth = 0): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (depth >= SAME_DRAWN_DEPTH) return false;
  if (Array.isArray(a) || Array.isArray(b)) {
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i += 1) {
      if (!sameDrawn(a[i], b[i], depth + 1)) return false;
    }
    return true;
  }
  const x = a as {
    $$typeof?: unknown;
    type?: unknown;
    key?: unknown;
    props?: Record<string, unknown>;
  };
  const y = b as typeof x;
  if (typeof x.$$typeof !== "symbol" || x.$$typeof !== y.$$typeof) return false;
  if (x.type !== y.type || x.key !== y.key || !x.props || !y.props) return false;
  const xProps = x.props;
  const yProps = y.props;
  let countX = 0;
  for (const key in xProps) {
    if (!Object.hasOwn(xProps, key)) continue;
    countX += 1;
    if (!Object.hasOwn(yProps, key) || !sameDrawn(xProps[key], yProps[key], depth + 1)) return false;
  }
  let countY = 0;
  for (const key in yProps) {
    if (Object.hasOwn(yProps, key)) countY += 1;
  }
  return countX === countY;
}

/** One measured row update for `ListboxHeightIndex`. */
export interface ListboxHeightUpdate {
  readonly index: number;
  readonly key: string;
  readonly height: number;
}

/** Shared measured-height cache kept across `items` rebinds so known rows keep their measured height. */
interface MeasuredCache {
  readonly map: Map<string, number>;
  sum: number;
}

/**
 * Fenwick-tree-backed height index for a self-windowed `Listbox`.
 *
 * Replaces O(N) prefix-sum `Float64Array` rebuilds on every mounted-row measurement with:
 * - O(k log N) incremental updates for `k` changed rows (zero heap allocations);
 * - O(1) mean-estimate updates for all unmeasured rows simultaneously;
 * - O(log N) binary-lifting `findIndexAtOffset` and prefix-sum `offsetAt` queries.
 */
export class ListboxHeightIndex<T> {
  private readonly fenwick: MeasuredFenwickHeightIndex;
  private readonly cache: MeasuredCache;

  constructor(items: readonly T[], getKey: (item: T) => string, cache?: MeasuredCache) {
    this.cache = cache ?? { map: new Map<string, number>(), sum: 0 };
    const estimate = this.cache.map.size > 0 ? this.cache.sum / this.cache.map.size : ESTIMATED_ROW_PX;
    this.fenwick = new MeasuredFenwickHeightIndex(items.length, estimate);
    if (this.cache.map.size > 0 && items.length > 0) {
      const map = this.cache.map;
      this.fenwick.reset(items.length, estimate, (index) => map.get(getKey(items[index]!)));
    }
  }

  /** Creates a new index bound to `nextItems` / `nextGetKey` while reusing known measured heights. */
  rebind(nextItems: readonly T[], nextGetKey: (item: T) => string): ListboxHeightIndex<T> {
    return new ListboxHeightIndex(nextItems, nextGetKey, this.cache);
  }

  get length(): number {
    return this.fenwick.length;
  }

  get totalHeight(): number {
    return this.fenwick.totalHeight;
  }

  get measuredSize(): number {
    return this.cache.map.size;
  }

  get defaultEstimate(): number {
    return this.fenwick.defaultEstimate;
  }

  getMeasured(key: string): number | undefined {
    return this.cache.map.get(key);
  }

  offsetAt(index: number): number {
    return this.fenwick.prefixSum(index);
  }

  findIndexAtOffset(px: number): number {
    return this.fenwick.findIndexAtOffset(px);
  }

  /** Applies `k` measured row heights in O(k log N) with zero typed-array allocations. */
  applyUpdates(updates: readonly ListboxHeightUpdate[]): boolean {
    if (updates.length === 0) return false;
    let dirty = false;
    const map = this.cache.map;
    for (let i = 0; i < updates.length; i++) {
      const { index, key, height } = updates[i]!;
      if (!Number.isFinite(height) || height <= 0) continue;
      const prev = map.get(key);
      if (prev !== height) {
        if (prev !== undefined) this.cache.sum -= prev;
        this.cache.sum += height;
        map.set(key, height);
        dirty = true;
      }
      if (this.fenwick.setMeasured(index, height)) dirty = true;
    }
    if (dirty) {
      const estimate = map.size > 0 ? this.cache.sum / map.size : ESTIMATED_ROW_PX;
      this.fenwick.setDefaultEstimate(estimate);
    }
    return dirty;
  }

  /** Drops all off-screen measured heights (e.g. after a global font/scale change) and keeps only `mounted`. */
  resetMeasured(mounted: readonly ListboxHeightUpdate[]): void {
    this.cache.map.clear();
    this.cache.sum = 0;
    this.fenwick.clearAllMeasured(ESTIMATED_ROW_PX);
    this.applyUpdates(mounted);
  }
}

/** Each row's top in a self-windowed list, and the list's height as the last entry: a row's measured
 * height by its key, else the measured rows' mean (ESTIMATED_ROW_PX before any is measured). */
export function listboxOffsets<T>(
  items: readonly T[],
  getKey: (item: T) => string,
  heights: ReadonlyMap<string, number>,
): Float64Array {
  let sum = 0;
  for (const px of heights.values()) sum += px;
  const estimate = heights.size > 0 ? sum / heights.size : ESTIMATED_ROW_PX;
  const offsets = new Float64Array(items.length + 1);
  for (let index = 0; index < items.length; index++)
    offsets[index + 1] = offsets[index] + (heights.get(getKey(items[index])) ?? estimate);
  return offsets;
}

/** The row whose box holds `px` (the last row past the end), by binary search over the offsets. */
function rowAt(offsets: Float64Array, px: number): number {
  const count = offsets.length - 1;
  let low = 0;
  let high = count;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (offsets[middle + 1] <= px) low = middle + 1;
    else high = middle;
  }
  return Math.min(low, Math.max(0, count - 1));
}

/** The row ranges a self-windowed list mounts, each with the spacer height before it: the rows in
 * view with one viewport of overscan each side, and the highlighted row when it is outside them (so
 * aria-activedescendant names a mounted row), in list order. `offsets` is listboxOffsets' (each row's
 * top, then the total). Before the viewport is measured (no layout yet) a viewport is taken as 400 px. */
export function listboxSegments(
  offsets: Float64Array,
  highlighted: number,
  scrollTop: number,
  viewportPx: number,
): { start: number; end: number; before: number }[] {
  const count = offsets.length - 1;
  if (count <= 0) return [{ start: 0, end: 0, before: 0 }];
  const height = viewportPx > 0 ? viewportPx : 400;
  const start = rowAt(offsets, Math.max(0, scrollTop - height));
  const end = Math.min(count, rowAt(offsets, scrollTop + 2 * height) + 1);
  if (highlighted < 0 || (highlighted >= start && highlighted < end)) return [{ start, end, before: offsets[start] }];
  if (highlighted < start)
    return [
      {
        start: highlighted,
        end: highlighted + 1,
        before: offsets[highlighted],
      },
      { start, end, before: offsets[start] - offsets[highlighted + 1] },
    ];
  return [
    { start, end, before: offsets[start] },
    {
      start: highlighted,
      end: highlighted + 1,
      before: offsets[highlighted] - offsets[end],
    },
  ];
}

/** Same segment calculation as `listboxSegments`, computed in O(log N) via `ListboxHeightIndex`. */
export function listboxSegmentsFromIndex(
  index: Pick<ListboxHeightIndex<never>, "length" | "offsetAt" | "findIndexAtOffset">,
  highlighted: number,
  scrollTop: number,
  viewportPx: number,
): { start: number; end: number; before: number }[] {
  const count = index.length;
  if (count <= 0) return [{ start: 0, end: 0, before: 0 }];
  const height = viewportPx > 0 ? viewportPx : 400;
  const start = index.findIndexAtOffset(Math.max(0, scrollTop - height));
  const end = Math.min(count, index.findIndexAtOffset(scrollTop + 2 * height) + 1);
  const startOffset = index.offsetAt(start);
  if (highlighted < 0 || (highlighted >= start && highlighted < end)) return [{ start, end, before: startOffset }];
  if (highlighted < start) {
    const highlightedOffset = index.offsetAt(highlighted);
    const highlightedEndOffset = index.offsetAt(highlighted + 1);
    return [
      {
        start: highlighted,
        end: highlighted + 1,
        before: highlightedOffset,
      },
      { start, end, before: startOffset - highlightedEndOffset },
    ];
  }
  const endOffset = index.offsetAt(end);
  const highlightedOffset = index.offsetAt(highlighted);
  return [
    { start, end, before: startOffset },
    {
      start: highlighted,
      end: highlighted + 1,
      before: highlightedOffset - endOffset,
    },
  ];
}
