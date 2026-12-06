// Pure keyboard navigation, DOM IDs, & multi-row range selection state for the chat timeline.
import type { AcpmuxRow } from "../model";

export const rowDomId = (id: string) => `acpmux-row-${encodeURIComponent(id)}`;

export type RowSelectionState = Readonly<{
  activeId: string | null;
  anchorId: string | null;
  selectedIds: ReadonlySet<string>;
}>;

export const EMPTY_ROW_SELECTION: RowSelectionState = Object.freeze({
  activeId: null,
  anchorId: null,
  selectedIds: new Set<string>(),
});

function rangeSet(rows: readonly AcpmuxRow[], aIdx: number, bIdx: number): Set<string> {
  const lo = Math.max(0, Math.min(aIdx, bIdx));
  const hi = Math.min(rows.length - 1, Math.max(aIdx, bIdx));
  const set = new Set<string>();
  for (let i = lo; i <= hi; i += 1) {
    const row = rows[i];
    if (row) set.add(row.id);
  }
  return set;
}

export function stepRowSelection(
  state: RowSelectionState,
  rows: readonly AcpmuxRow[],
  direction: "up" | "down" | "home" | "end",
  extend: boolean,
): { next: RowSelectionState; targetIndex: number } {
  if (rows.length === 0) return { next: EMPTY_ROW_SELECTION, targetIndex: -1 };
  const currentIdx = state.activeId ? rows.findIndex((r) => r.id === state.activeId) : -1;
  let targetIndex: number;
  if (direction === "home") {
    targetIndex = 0;
  } else if (direction === "end") {
    targetIndex = rows.length - 1;
  } else if (direction === "up") {
    targetIndex = currentIdx < 0 ? rows.length - 1 : Math.max(0, currentIdx - 1);
  } else {
    targetIndex = currentIdx < 0 ? 0 : Math.min(rows.length - 1, currentIdx + 1);
  }
  const targetRow = rows[targetIndex];
  if (!targetRow) return { next: state, targetIndex: -1 };

  if (!extend) {
    return {
      targetIndex,
      next: {
        activeId: targetRow.id,
        anchorId: targetRow.id,
        selectedIds: new Set<string>(),
      },
    };
  }
  const anchorIdx = state.anchorId ? rows.findIndex((r) => r.id === state.anchorId) : currentIdx;
  const resolvedAnchorIdx = anchorIdx >= 0 ? anchorIdx : targetIndex;
  const anchorId = rows[resolvedAnchorIdx]?.id ?? targetRow.id;
  return {
    targetIndex,
    next: {
      activeId: targetRow.id,
      anchorId,
      selectedIds: rangeSet(rows, resolvedAnchorIdx, targetIndex),
    },
  };
}

/** Collects plain-text representation of selected rows for Cmd+C when no native text selection exists. */
export function selectedRowsCopyText(rows: readonly AcpmuxRow[], selectedIds: ReadonlySet<string>): string {
  if (selectedIds.size === 0) return "";
  const parts: string[] = [];
  for (const row of rows) {
    if (!selectedIds.has(row.id)) continue;
    const text = row.text?.trim();
    if (text) parts.push(text);
  }
  return parts.join("\n\n");
}
