// The picker grid's layout as plain data: sections cut into header rows and item rows of
// `columns` cells, row offsets for virtualization (only rows in the viewport mount), and
// keyboard moves over the flat item order. No DOM here, so the window math and the moves are
// unit tested and cost O(log rows) per scroll frame.

export interface GridSection<T> {
  readonly id: string;
  readonly title: string;
  readonly items: readonly T[];
}

/** A section header row: its title and how many items the section has (shown beside it). */

export type GridRow<T> =
  | {
      readonly kind: "header";
      readonly key: string;
      readonly title: string;
      readonly count: number;
      readonly top: number;
    }
  | {
      readonly kind: "items";
      readonly key: string;
      /** Index in `GridLayout.items` of the first cell. */
      readonly first: number;
      readonly items: readonly T[];
      readonly top: number;
    };

export interface GridMetrics {
  readonly cell: number;
  readonly header: number;
}

/** A titled section's header: its offset (for the sticky label) and its first item index (for jumps). */
export interface GridSectionAnchor {
  readonly id: string;
  readonly title: string;
  readonly top: number;
  readonly first: number;
}

export interface GridLayout<T> {
  readonly columns: number;
  /** Non-empty titled sections, in order. */
  readonly sections: readonly GridSectionAnchor[];
  readonly rows: readonly GridRow<T>[];
  /** Every cell in reading order; keyboard focus indexes this array. */
  readonly items: readonly T[];
  /** For each index in `items`, the index in `rows` that renders it. */
  readonly rowOfItem: readonly number[];
  readonly height: number;
  readonly metrics: GridMetrics;
}

export function layoutGrid<T>(
  sections: readonly GridSection<T>[],
  columns: number,
  metrics: GridMetrics,
): GridLayout<T> {
  const cols = Math.max(1, Math.floor(columns));
  const sectionCount = sections.length;

  let totalItems = 0;
  let totalRows = 0;
  let totalAnchors = 0;
  for (let s = 0; s < sectionCount; s += 1) {
    const section = sections[s]!;
    const len = section.items.length;
    if (len === 0) continue;
    totalItems += len;
    if (section.title) {
      totalAnchors += 1;
      totalRows += 1;
    }
    totalRows += Math.ceil(len / cols);
  }

  const rows: GridRow<T>[] = [];
  rows.length = totalRows;
  const items: T[] = [];
  items.length = totalItems;
  const rowOfItem: number[] = [];
  rowOfItem.length = totalItems;
  const anchors: GridSectionAnchor[] = [];
  anchors.length = totalAnchors;

  let top = 0;
  let rowIdx = 0;
  let itemIdx = 0;
  let anchorIdx = 0;
  const cellHeight = metrics.cell;
  const headerHeight = metrics.header;

  for (let s = 0; s < sectionCount; s += 1) {
    const section = sections[s]!;
    const sectionItems = section.items;
    const len = sectionItems.length;
    if (len === 0) continue;
    const id = section.id;
    if (section.title) {
      anchors[anchorIdx++] = { id, title: section.title, top, first: itemIdx };
      rows[rowIdx++] = { kind: "header", key: `h:${id}`, title: section.title, count: len, top };
      top += headerHeight;
    }
    for (let start = 0; start < len; start += cols) {
      const end = start + cols < len ? start + cols : len;
      const sliceLen = end - start;
      const slice: T[] = [];
      slice.length = sliceLen;
      const first = itemIdx;
      for (let i = 0; i < sliceLen; i += 1) {
        const cell = sectionItems[start + i]!;
        slice[i] = cell;
        items[itemIdx] = cell;
        rowOfItem[itemIdx] = rowIdx;
        itemIdx += 1;
      }
      rows[rowIdx++] = { kind: "items", key: `r:${id}:${start}`, first, items: slice, top };
      top += cellHeight;
    }
  }
  return { columns: cols, sections: anchors, rows, items, rowOfItem, height: top, metrics };
}

/** The id of the section at scroll offset `top` (the last header at or above it), or null. */
export function sectionAt<T>(layout: GridLayout<T>, top: number): string | null {
  const { sections } = layout;
  const len = sections.length;
  if (len === 0) return null;
  if (sections[0]!.top > top) return sections[0]!.id;
  let lo = 0;
  let hi = len - 1;
  while (lo < hi) {
    const mid = (lo + hi + 1) >> 1;
    if (sections[mid]!.top <= top) lo = mid;
    else hi = mid - 1;
  }
  return sections[lo]!.id;
}

function rowHeight<T>(layout: GridLayout<T>, row: GridRow<T>): number {
  return row.kind === "header" ? layout.metrics.header : layout.metrics.cell;
}

/** The first row whose bottom is below `y` (binary search over row tops). */
export function rowAt<T>(layout: GridLayout<T>, y: number): number {
  let lo = 0;
  let hi = layout.rows.length - 1;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    const row = layout.rows[mid]!;
    if (row.top + rowHeight(layout, row) <= y) lo = mid + 1;
    else hi = mid;
  }
  return Math.max(0, lo);
}

/** Rows to mount for a viewport, with `overscan` extra rows on each side. */
export function visibleRows<T>(
  layout: GridLayout<T>,
  scrollTop: number,
  viewport: number,
  overscan = 4,
): { start: number; end: number } {
  if (layout.rows.length === 0) return { start: 0, end: 0 };
  const start = Math.max(0, rowAt(layout, scrollTop) - overscan);
  const end = Math.min(layout.rows.length, rowAt(layout, scrollTop + viewport) + 1 + overscan);
  return { start, end };
}

export type GridMove = "left" | "right" | "up" | "down" | "pageUp" | "pageDown" | "home" | "end";

/** The item index after a keyboard move from `current` (-1 when nothing is active). */
export function moveActive<T>(layout: GridLayout<T>, current: number, move: GridMove, pageRows = 6): number {
  const count = layout.items.length;
  if (count === 0) return -1;
  if (current < 0 || current >= count) return 0;
  switch (move) {
    case "left":
      return Math.max(0, current - 1);
    case "right":
      return Math.min(count - 1, current + 1);
    case "home":
      return 0;
    case "end":
      return count - 1;
    default: {
      const steps = move === "pageUp" || move === "pageDown" ? pageRows : 1;
      const dir = move === "up" || move === "pageUp" ? -1 : 1;
      return verticalMove(layout, current, dir, steps);
    }
  }
}

function verticalMove<T>(layout: GridLayout<T>, current: number, dir: number, steps: number): number {
  const fromRow = layout.rows[layout.rowOfItem[current]!]!;
  if (fromRow.kind !== "items") return current;
  const column = current - fromRow.first;
  let rowIndex = layout.rowOfItem[current]!;
  let target = current;
  for (let moved = 0; moved < steps;) {
    rowIndex += dir;
    if (rowIndex < 0 || rowIndex >= layout.rows.length) break;
    const row = layout.rows[rowIndex]!;
    if (row.kind !== "items") continue;
    target = row.first + Math.min(column, row.items.length - 1);
    moved++;
  }
  return target;
}

/** The scrollTop that brings `item`'s row fully into view, or null when it is visible. */
export function scrollToReveal<T>(
  layout: GridLayout<T>,
  item: number,
  scrollTop: number,
  viewport: number,
): number | null {
  const rowIndex = layout.rowOfItem[item];
  if (rowIndex === undefined) return null;
  const row = layout.rows[rowIndex]!;
  // Keep the section header above the first row visible.
  const previous = layout.rows[rowIndex - 1];
  const top = previous?.kind === "header" ? previous.top : row.top;
  const bottom = row.top + layout.metrics.cell;
  if (top < scrollTop) return top;
  if (bottom > scrollTop + viewport) return bottom - viewport;
  return null;
}
