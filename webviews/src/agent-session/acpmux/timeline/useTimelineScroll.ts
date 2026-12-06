// Viewport scroll handler & visible-row/keep-from reporter for ChatTimeline.
// Reports onSeenRows and onKeepFrom on mount, session switch, send, row updates, and scroll;
// guards hidden viewports (clientHeight <= 0); and delegates bidirectional history paging.
import { useEffect, useLayoutEffect, useRef, type UIEvent } from "react";
import type { VirtualItem } from "@tanstack/react-virtual";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import type { AcpmuxRow } from "../model";
import { SCROLL_ANCHOR_SETTLE_MS } from "../virtualTranscriptModel";
import type { OlderHistoryAskHandle } from "./useOlderHistoryAsk";
import type { ScrollAnchor } from "./useTimelineBridge";

const SCROLL_END_THRESHOLD = 80;

export type TimelineScrollParams = {
  virtualizer: ChatVirtualizerHandle;
  rows: readonly AcpmuxRow[];
  virtualItems: readonly VirtualItem[];
  sessionId?: string;
  sends: number;
  olderAsk: OlderHistoryAskHandle;
  onAnchor?: (anchor: ScrollAnchor | null) => void;
  onFollowingAnchor?: (anchor: ScrollAnchor | null) => void;
  onSeenRows?: (rows: readonly AcpmuxRow[]) => void;
  onKeepFrom?: (rowId: string | null, at?: number) => void;
};

function visibleRowBounds(
  rows: readonly AcpmuxRow[],
  virtualItems: readonly VirtualItem[],
  scrollTop: number,
  clientHeight: number,
): { firstIdx: number; lastIdx: number } {
  if (rows.length === 0 || clientHeight <= 0) return { firstIdx: -1, lastIdx: -1 };
  const viewBottom = scrollTop + clientHeight;
  let firstIdx = -1;
  let lastIdx = -1;
  for (const item of virtualItems) {
    if (item.index < 0 || item.index >= rows.length) continue;
    if (item.end <= scrollTop || item.start >= viewBottom) continue;
    if (firstIdx < 0) firstIdx = item.index;
    lastIdx = item.index;
  }
  if (firstIdx < 0 && virtualItems.length > 0) {
    const first = virtualItems[0]!.index;
    const last = virtualItems[virtualItems.length - 1]!.index;
    if (first >= 0 && last < rows.length && first <= last) {
      return { firstIdx: first, lastIdx: last };
    }
  }
  return { firstIdx, lastIdx };
}

function reportVisibleAndKeepState(args: {
  virtualizer: ChatVirtualizerHandle;
  sessionId: string | undefined;
  onSeenRows: ((rows: readonly AcpmuxRow[]) => void) | undefined;
  onKeepFrom: ((rowId: string | null, at?: number) => void) | undefined;
  seenRangeRef: { current: string };
  lastKeepKeyRef: { current: string };
  node: HTMLDivElement | null;
  currentRows: readonly AcpmuxRow[];
  items: readonly VirtualItem[];
  totalSize: number;
  followingNow: boolean;
}) {
  const {
    virtualizer,
    sessionId,
    onSeenRows,
    onKeepFrom,
    seenRangeRef,
    lastKeepKeyRef,
    node,
    currentRows,
    items,
    totalSize,
    followingNow,
  } = args;
  if (!onSeenRows && !onKeepFrom) return;
  if (!node || node.clientHeight <= 0 || currentRows.length === 0) return;
  // While following after a send/append, the spacer DOM may still hold the previous commit's height
  // for one commit; project the settled bottom scrollTop from the virtualizer's live totalSize.
  const effectiveTop = followingNow
    ? Math.max(node.scrollTop, Math.max(0, totalSize - node.clientHeight))
    : node.scrollTop;
  let { firstIdx, lastIdx } = visibleRowBounds(currentRows, items, effectiveTop, node.clientHeight);
  const topByOffset = virtualizer.getVirtualItemForOffset(effectiveTop);
  if (topByOffset && topByOffset.index >= 0 && topByOffset.index < currentRows.length) {
    if (firstIdx < 0 || topByOffset.index > firstIdx) firstIdx = topByOffset.index;
    if (lastIdx < firstIdx) lastIdx = currentRows.length - 1;
  }
  if (firstIdx < 0 || lastIdx < firstIdx) return;

  if (onSeenRows) {
    const firstId = currentRows[firstIdx]?.id ?? "";
    const lastId = currentRows[lastIdx]?.id ?? "";
    const rangeKey = `${sessionId ?? ""}:${firstId}:${lastId}:${firstIdx}:${lastIdx}:${currentRows.length}`;
    if (rangeKey !== seenRangeRef.current) {
      seenRangeRef.current = rangeKey;
      onSeenRows(currentRows.slice(firstIdx, lastIdx + 1));
    }
  }

  if (onKeepFrom) {
    const firstRow = currentRows[firstIdx];
    const keepId = followingNow ? (firstRow?.id ?? null) : null;
    const keepKey = `${sessionId ?? ""}:${followingNow ? 1 : 0}:${keepId ?? ""}`;
    if (keepKey !== lastKeepKeyRef.current) {
      lastKeepKeyRef.current = keepKey;
      onKeepFrom(keepId, followingNow ? firstRow?.at : undefined);
    }
  }
}

export function useTimelineScroll({
  virtualizer,
  rows,
  virtualItems,
  sessionId,
  sends,
  olderAsk,
  onAnchor,
  onFollowingAnchor,
  onSeenRows,
  onKeepFrom,
}: TimelineScrollParams) {
  const lastFollowingRef = useRef(true);
  const lastScrollTopRef = useRef<number | null>(null);
  const anchorTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const seenRangeRef = useRef<string>("");
  const lastKeepKeyRef = useRef<string>("");
  const liveRowsRef = useRef(rows);
  const liveOnAnchorRef = useRef(onAnchor);

  useLayoutEffect(() => {
    liveRowsRef.current = rows;
    liveOnAnchorRef.current = onAnchor;
  }, [rows, onAnchor]);

  // Reset range deduplication on session switch so the new chat reports its own rows immediately.
  useLayoutEffect(() => {
    seenRangeRef.current = "";
    lastKeepKeyRef.current = "";
    lastFollowingRef.current = true;
    lastScrollTopRef.current = null;
  }, [sessionId]);

  // Report visible rows and oldest kept row on mount, session switch, send, and row/range updates.
  useLayoutEffect(() => {
    const snap = virtualizer.getSnapshot();
    const node = virtualizer.getScrollElement();
    reportVisibleAndKeepState({
      virtualizer,
      sessionId,
      onSeenRows,
      onKeepFrom,
      seenRangeRef,
      lastKeepKeyRef,
      node,
      currentRows: rows,
      items: snap.virtualItems.length > 0 ? snap.virtualItems : virtualItems,
      totalSize: snap.totalSize,
      followingNow: snap.isFollowing,
    });
  }, [virtualizer, rows, virtualItems, sessionId, sends, onSeenRows, onKeepFrom]);

  useEffect(
    () => () => {
      if (anchorTimerRef.current !== undefined) {
        clearTimeout(anchorTimerRef.current);
        anchorTimerRef.current = undefined;
      }
    },
    [sessionId],
  );

  return function syncTimelineScroll(event: UIEvent<HTMLDivElement>) {
    const node = event.currentTarget;
    const clientHeight = node.clientHeight;
    // Hidden pane (display: none / clientHeight === 0): never corrupt follow or saved anchor.
    if (clientHeight <= 0) return;

    const scrollTop = node.scrollTop;
    const rising = lastScrollTopRef.current !== null && scrollTop < lastScrollTopRef.current;
    lastScrollTopRef.current = scrollTop;

    const atEndNow = node.scrollHeight - clientHeight - scrollTop <= SCROLL_END_THRESHOLD;
    if (atEndNow !== lastFollowingRef.current) {
      lastFollowingRef.current = atEndNow;
      if (onFollowingAnchor) {
        if (atEndNow) {
          onFollowingAnchor(null);
        } else {
          const topItem = virtualizer.getVirtualItemForOffset(scrollTop);
          const topRow = topItem ? rows[topItem.index] : undefined;
          onFollowingAnchor(topItem && topRow ? { rowId: topRow.id, offset: scrollTop - topItem.start } : null);
        }
      }
    }

    // Debounced settled scroll anchor for session restore using live post-settle DOM and rows.
    if (onAnchor) {
      if (anchorTimerRef.current !== undefined) clearTimeout(anchorTimerRef.current);
      anchorTimerRef.current = setTimeout(() => {
        anchorTimerRef.current = undefined;
        const report = liveOnAnchorRef.current;
        if (!report || !node.isConnected || node.clientHeight <= 0) return;
        const settledTop = node.scrollTop;
        const settledAtEnd = node.scrollHeight - node.clientHeight - settledTop <= SCROLL_END_THRESHOLD;
        if (settledAtEnd) {
          report(null);
          return;
        }
        const liveRows = liveRowsRef.current;
        const topItem = virtualizer.getVirtualItemForOffset(settledTop);
        const topRow = topItem ? liveRows[topItem.index] : undefined;
        report(topItem && topRow ? { rowId: topRow.id, offset: settledTop - topItem.start } : null);
      }, SCROLL_ANCHOR_SETTLE_MS);
    }

    const snap = virtualizer.getSnapshot();
    reportVisibleAndKeepState({
      virtualizer,
      sessionId,
      onSeenRows,
      onKeepFrom,
      seenRangeRef,
      lastKeepKeyRef,
      node,
      currentRows: rows,
      items: snap.virtualItems,
      totalSize: snap.totalSize,
      followingNow: snap.isFollowing && atEndNow,
    });
    olderAsk.checkOnScroll(node, rising);
  };
}
