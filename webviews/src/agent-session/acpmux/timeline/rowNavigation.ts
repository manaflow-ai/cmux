// Pure keyboard navigation, DOM IDs, Find reveal resolution, & multi-row range selection for the chat timeline.
import type React from "react";
import { findMemberRowId, findRowIndex, type ChatFind, type FindRevealTarget } from "../conversation/chatFind";
import { copyTextResult } from "../conversation/clipboard";
import { transcriptRangeText } from "../conversation/transcriptCopy";
import { rowsDrawnNow } from "../liveThought";
import { rowFrameKey, type AcpmuxRow } from "../model";

export function indexTimelineRows(rows: readonly AcpmuxRow[]): {
  rowIndexById: ReadonlyMap<string, number>;
  tailAnchorIndex: number | undefined;
  tailAnchorKey: string | number | undefined;
} {
  const rowIndexById = new Map<string, number>();
  let tailIdx = -1;
  for (let i = 0; i < rows.length; i += 1) {
    const r = rows[i]!;
    rowIndexById.set(r.id, i);
    if (r.kind === "user") tailIdx = i;
  }
  return {
    rowIndexById,
    tailAnchorIndex: tailIdx >= 0 ? tailIdx : undefined,
    tailAnchorKey: tailIdx >= 0 ? rowFrameKey(rows[tailIdx]!) : undefined,
  };
}
import type { ChatTimelineProps } from "./chatTimelineTypes";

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

export function resolveFindRevealTarget(
  rows: readonly AcpmuxRow[],
  rowIndexById: ReadonlyMap<string, number>,
  reveal: ChatTimelineProps["reveal"],
  find: ChatFind | undefined,
  repaint: () => void,
): FindRevealTarget | undefined {
  if (reveal) {
    const idx = rowIndexById.get(reveal.rowId);
    const targetRow = idx !== undefined ? rows[idx] : undefined;
    return { rowId: reveal.rowId, card: targetRow?.ended === true, needle: "", toolId: reveal.toolId, repaint };
  }
  const activeMatch = find?.open && find.query ? find.matches[find.active] : undefined;
  if (!activeMatch || !find?.query) return undefined;
  const idx = findRowIndex(rows, activeMatch.rowId);
  const targetRow = idx >= 0 ? rows[idx] : undefined;
  return {
    rowId: targetRow ? targetRow.id : activeMatch.rowId,
    card: targetRow?.ended === true,
    needle: find.query,
    matchRowId: findMemberRowId(targetRow, activeMatch.rowId),
    repaint,
  };
}

export function handleTimelineRowKeyDown(args: {
  index: number;
  event: React.KeyboardEvent<HTMLElement>;
  rows: readonly AcpmuxRow[];
  selection: RowSelectionState;
  setSelection: React.Dispatch<React.SetStateAction<RowSelectionState>>;
  scrollToIndex: (index: number) => void;
}): void {
  const { index, event, rows, selection, setSelection, scrollToIndex } = args;
  const key = event.key;
  if ((event.metaKey || event.ctrlKey) && key.toLowerCase() === "c") {
    const nativeSelection = window.getSelection()?.toString();
    const targetIds = selection.selectedIds.size > 0 ? [...selection.selectedIds] : rows[index] ? [rows[index].id] : [];
    if (!nativeSelection && targetIds.length > 0) {
      event.preventDefault();
      void copyTextResult(transcriptRangeText(rowsDrawnNow(rows), targetIds));
    }
    return;
  }
  if (key === "Escape" && selection.selectedIds.size > 0) {
    event.preventDefault();
    setSelection((prev) => ({ ...prev, selectedIds: new Set<string>() }));
    return;
  }
  const direction =
    key === "ArrowUp" ? "up" : key === "ArrowDown" ? "down" : key === "Home" ? "home" : key === "End" ? "end" : null;
  if (!direction) return;
  event.preventDefault();
  const base: RowSelectionState = selection.activeId
    ? selection
    : { activeId: rows[index]?.id ?? null, anchorId: rows[index]?.id ?? null, selectedIds: new Set<string>() };
  const { next, targetIndex } = stepRowSelection(base, rows, direction, event.shiftKey);
  setSelection(next);
  if (targetIndex >= 0) {
    scrollToIndex(targetIndex);
  }
}
