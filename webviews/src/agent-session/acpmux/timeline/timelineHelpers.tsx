// Focused helpers for ChatTimeline: read-only boundary, jump buttons, Find reveal target, and roving keyboard copy/navigation.
import type React from "react";
import { MessageScrollerButton } from "../../../ui/chat/MessageScroller";
import { findMemberRowId, findRowIndex, type ChatFind, type FindRevealTarget } from "../conversation/chatFind";
import { copyTextResult } from "../conversation/clipboard";
import { GuestActionsBoundary } from "../conversation/GuestActionsBoundary";
import { transcriptRangeText } from "../conversation/transcriptCopy";
import { rowsDrawnNow } from "../liveThought";
import type { AcpmuxRow } from "../model";
import type { TranscriptNeedsYou } from "../needsYou/JumpPill";
import type { ChatTimelineProps } from "./chatTimelineTypes";
import { JumpToLatest, JumpUp } from "./JumpButtons";
import { stepRowSelection, type RowSelectionState } from "./rowNavigation";

export function ReadOnlyBoundary({ readOnly, children }: { readOnly: boolean; children: React.ReactNode }) {
  return readOnly ? <GuestActionsBoundary>{children}</GuestActionsBoundary> : <>{children}</>;
}

export function TimelineJumpControls({
  showJumpUp,
  working,
  needsYou,
  dockSpace,
  onJumpUp,
  onJumpLatest,
}: {
  showJumpUp: boolean;
  working: boolean;
  needsYou?: TranscriptNeedsYou;
  dockSpace: number;
  onJumpUp: () => void;
  onJumpLatest: (focused: boolean) => void;
}) {
  return (
    <MessageScrollerButton>
      {({ shown }) => (
        <>
          {showJumpUp && <JumpUp shown={shown} back={false} lift={dockSpace} onJump={onJumpUp} />}
          <JumpToLatest shown={shown} working={working} needsYou={needsYou} lift={dockSpace} onJump={onJumpLatest} />
        </>
      )}
    </MessageScrollerButton>
  );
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
