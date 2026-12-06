// Pure helpers and React hooks for ChatTimeline: chrome derivation, viewport attributes,
// turn hover reveal, and referentially stable row interaction callbacks.
import type React from "react";
import {
  useCallback,
  useLayoutEffect,
  useRef,
  type Dispatch,
  type KeyboardEvent,
  type PointerEvent,
  type SetStateAction,
} from "react";
import type { VirtualItem } from "@tanstack/react-virtual";
import { SHOWN_SCROLLER_ATTRIBUTE } from "../../../scrollers";
import { WEB_SWAP_KEPT_SCROLL } from "../../../pages/shared/webSwap";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import { foldCovers } from "../conversation/turns";
import { isLiveLine, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { handleTimelineRowKeyDown, type RowSelectionState } from "./rowNavigation";

export function deriveTimelineChrome(args: {
  rows: readonly AcpmuxRow[];
  rowIndexById: ReadonlyMap<string, number>;
  virtualItems: readonly VirtualItem[];
  sinceKey: string | undefined;
  canLoadOlder: boolean;
  isAtEnd: boolean;
  dockSpace: number;
  activeId: string | null;
}) {
  const { rows, rowIndexById, virtualItems, sinceKey, canLoadOlder, isAtEnd, dockSpace, activeId } = args;
  const sinceRow = sinceKey ? rows.find((row) => row.kind === SINCE_DIVIDER && row.id === sinceKey) : undefined;
  const sinceIndex = sinceRow ? (rowIndexById.get(sinceRow.id) ?? -1) : -1;
  const sinceOffscreen = sinceIndex >= 0 && virtualItems.length > 0 && sinceIndex < virtualItems[0]!.index;
  const firstMountedIndex = virtualItems[0]?.index ?? -1;
  const showOlderSpinner = canLoadOlder && !isAtEnd && rows.length > 0 && firstMountedIndex === 0;
  const liveLineMounted = virtualItems.some((item) => {
    const row = rows[item.index];
    return row !== undefined && isLiveLine(row);
  });
  const scrollerStyle = (dockSpace > 0 ? { "--acpmux-dock-space": `${dockSpace}px` } : undefined) as
    | React.CSSProperties
    | undefined;
  const tabStopId = activeId ?? (virtualItems[0] ? rows[virtualItems[0].index]?.id : undefined);
  return { sinceRow, sinceIndex, sinceOffscreen, showOlderSpinner, liveLineMounted, scrollerStyle, tabStopId };
}

export function buildTimelineViewportAttrs(args: {
  liveLineMounted: boolean;
  readOnly: boolean;
  jumpShown: boolean;
  dockSpace: number;
  canLoadOlder: boolean;
  minimapBeside: boolean;
  hasAnchor: boolean;
}): Record<string, string | boolean | undefined> {
  return {
    "data-live-line": args.liveLineMounted || undefined,
    "data-read-only-transcript": args.readOnly ? "" : undefined,
    "data-jump-shown": args.jumpShown || undefined,
    "data-docked": args.dockSpace > 0 || undefined,
    "data-loads-older": args.canLoadOlder || undefined,
    "data-minimap-beside": args.minimapBeside || undefined,
    [SHOWN_SCROLLER_ATTRIBUTE]: "",
    ...(args.hasAnchor ? { [WEB_SWAP_KEPT_SCROLL]: "kept" } : {}),
  };
}

/** Finds the turnSummary footer id belonging to the same turn as `rowId`, if any. */
export function turnSummaryIdForRow(rows: readonly AcpmuxRow[], rowId: string): string | null {
  let idx = -1;
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.id === rowId) {
      idx = i;
      break;
    }
  }
  if (idx < 0) return null;
  if (rows[idx]!.kind === "turnSummary") return rowId;
  for (let i = idx + 1; i < rows.length; i += 1) {
    const candidate = rows[i]!;
    if (candidate.kind === "turnSummary") return candidate.id;
    if (candidate.kind === "user" && !candidate.incoming && candidate.received === undefined) return null;
  }
  return null;
}

function findRowElementById(scroller: HTMLElement | null, rowId: string): HTMLElement | null {
  if (!scroller) return null;
  if (typeof CSS !== "undefined" && typeof CSS.escape === "function") {
    return scroller.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${CSS.escape(rowId)}"]`);
  }
  for (const el of scroller.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")) {
    if (el.dataset.rowId === rowId) return el;
  }
  return null;
}

/** Toggles `data-turn-revealed` on the hovered turn's summary row without React re-renders. */
export function syncTurnHoverReveal(
  scroller: HTMLElement | null,
  rows: readonly AcpmuxRow[],
  hoveredRowId: string | null,
  prevRevealedId: string | null,
): string | null {
  const nextId = hoveredRowId ? turnSummaryIdForRow(rows, hoveredRowId) : null;
  if (prevRevealedId && prevRevealedId !== nextId) {
    findRowElementById(scroller, prevRevealedId)?.removeAttribute("data-turn-revealed");
  }
  if (nextId) {
    findRowElementById(scroller, nextId)?.setAttribute("data-turn-revealed", "");
  }
  return nextId;
}

/** Keeps `data-turn-revealed` synced on the hovered turn's summary row without triggering React re-renders. */
export function useTurnHoverReveal(virtualizer: ChatVirtualizerHandle, rows: readonly AcpmuxRow[]) {
  const hoveredRowIdRef = useRef<string | null>(null);
  const revealedSummaryIdRef = useRef<string | null>(null);
  const rowsRef = useRef(rows);

  useLayoutEffect(() => {
    rowsRef.current = rows;
    if (hoveredRowIdRef.current !== null || revealedSummaryIdRef.current !== null) {
      revealedSummaryIdRef.current = syncTurnHoverReveal(
        virtualizer.getScrollElement(),
        rows,
        hoveredRowIdRef.current,
        revealedSummaryIdRef.current,
      );
    }
  }, [virtualizer, rows]);

  const onPointerOver = useCallback((event: PointerEvent<HTMLDivElement>) => {
    const target =
      event.target instanceof Element ? event.target.closest<HTMLElement>(".acpmux-row[data-row-id]") : null;
    const nextHovered = target?.dataset.rowId ?? null;
    if (nextHovered === hoveredRowIdRef.current) return;
    hoveredRowIdRef.current = nextHovered;
    revealedSummaryIdRef.current = syncTurnHoverReveal(
      event.currentTarget,
      rowsRef.current,
      nextHovered,
      revealedSummaryIdRef.current,
    );
  }, []);

  const onPointerLeave = useCallback((event: PointerEvent<HTMLDivElement>) => {
    if (hoveredRowIdRef.current === null && revealedSummaryIdRef.current === null) return;
    hoveredRowIdRef.current = null;
    revealedSummaryIdRef.current = syncTurnHoverReveal(
      event.currentTarget,
      rowsRef.current,
      null,
      revealedSummaryIdRef.current,
    );
  }, []);

  return { onPointerOver, onPointerLeave };
}

/** Stable row callbacks that read latest timeline state via ref so row memoization never busts during streaming. */
export function useStableRowHandlers(args: {
  rows: readonly AcpmuxRow[];
  rowIndexById: ReadonlyMap<string, number>;
  selection: RowSelectionState;
  setSelection: Dispatch<SetStateAction<RowSelectionState>>;
  virtualizer: ChatVirtualizerHandle;
  onToggleActivity: (id: string, covers?: readonly string[]) => void;
}) {
  const stateRef = useRef(args);
  useLayoutEffect(() => {
    stateRef.current = args;
  });

  const onToggleActivity = useCallback((id: string) => {
    const cur = stateRef.current;
    const idx = cur.rowIndexById.get(id);
    const clicked = idx !== undefined ? cur.rows[idx] : undefined;
    cur.onToggleActivity(id, clicked ? foldCovers(clicked) : undefined);
  }, []);

  const onFocusRow = useCallback((id: string) => {
    stateRef.current.setSelection((prev) =>
      prev.activeId === id ? prev : { activeId: id, anchorId: prev.anchorId ?? id, selectedIds: prev.selectedIds },
    );
  }, []);

  const onRowKeyDown = useCallback((index: number, event: KeyboardEvent<HTMLElement>) => {
    const cur = stateRef.current;
    handleTimelineRowKeyDown({
      index,
      event,
      rows: cur.rows,
      selection: cur.selection,
      setSelection: cur.setSelection,
      scrollToIndex: (targetIndex) => cur.virtualizer.scrollToIndex(targetIndex, { align: "auto" }),
    });
  }, []);

  return { onToggleActivity, onFocusRow, onRowKeyDown };
}
