// What a Listbox draws from: the drawn-output compare and the self-windowed list's row math. A sibling
// .ts so Listbox.tsx exports only components (Fast Refresh).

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
    return a.every((value, index) => sameDrawn(value, b[index], depth + 1));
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
  const keys = Object.keys(x.props);
  if (keys.length !== Object.keys(y.props).length) return false;
  return keys.every((key) => Object.hasOwn(y.props!, key) && sameDrawn(x.props![key], y.props![key], depth + 1));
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
