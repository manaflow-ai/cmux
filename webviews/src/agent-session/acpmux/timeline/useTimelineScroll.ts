// Viewport scroll handler for ChatTimeline: tracks following state, debounced session-restore
// anchor, visible row reporting, and bidirectional history pagination directly in onScroll (zero useEffect).
import { useEffect, useLayoutEffect, useRef, type UIEvent } from "react";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import type { AcpmuxRow } from "../model";
import { SCROLL_ANCHOR_SETTLE_MS } from "../virtualTranscriptModel";
import type { ScrollAnchor } from "./useTimelineBridge";

const SCROLL_END_THRESHOLD = 80;
const OLDER_PREFETCH_RATIO = 0.3;

export type TimelineScrollParams = {
  virtualizer: ChatVirtualizerHandle;
  rows: readonly AcpmuxRow[];
  totalSize: number;
  sessionId?: string;
  canLoadOlder: boolean;
  historyFrom?: number;
  onLoadOlder?: (fill: boolean, rising: boolean, near: boolean) => Promise<void>;
  canLoadNewer: boolean;
  onLoadNewer?: () => Promise<void>;
  onAnchor?: (anchor: ScrollAnchor | null) => void;
  onFollowingAnchor?: (anchor: ScrollAnchor | null) => void;
  onSeenRows?: (rows: readonly AcpmuxRow[]) => void;
  onKeepFrom?: (rowId: string | null, at?: number) => void;
};

export function useTimelineScroll({
  virtualizer,
  rows,
  totalSize,
  sessionId,
  canLoadOlder,
  historyFrom,
  onLoadOlder,
  canLoadNewer,
  onLoadNewer,
  onAnchor,
  onFollowingAnchor,
  onSeenRows,
  onKeepFrom,
}: TimelineScrollParams) {
  const lastFollowingRef = useRef(true);
  const lastScrollTopRef = useRef<number | null>(null);
  const olderInFlightCursorRef = useRef<number | string | null>(null);
  const olderAskRef = useRef(0);
  const newerInFlightRef = useRef(false);
  const anchorTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const seenRangeRef = useRef<string>("");
  const liveRowsRef = useRef(rows);
  const liveOnAnchorRef = useRef(onAnchor);

  useLayoutEffect(() => {
    liveRowsRef.current = rows;
    liveOnAnchorRef.current = onAnchor;
  }, [rows, onAnchor]);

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
    const scrollTop = node.scrollTop;
    const clientHeight = node.clientHeight;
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
        if (!report || !node.isConnected) return;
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

    // Report visible rows & oldest kept row for history window management.
    if (onSeenRows || onKeepFrom) {
      const viewBottom = scrollTop + clientHeight;
      let firstIdx = -1;
      let lastIdx = -1;
      for (const item of virtualizer.snapshot.virtualItems) {
        if (item.end <= scrollTop || item.start >= viewBottom) continue;
        if (firstIdx < 0) firstIdx = item.index;
        lastIdx = item.index;
      }
      if (firstIdx >= 0 && lastIdx >= firstIdx) {
        const rangeKey = `${sessionId ?? ""}:${firstIdx}:${lastIdx}:${rows.length}`;
        if (rangeKey !== seenRangeRef.current) {
          seenRangeRef.current = rangeKey;
          onSeenRows?.(rows.slice(firstIdx, lastIdx + 1));
          const firstRow = rows[firstIdx];
          onKeepFrom?.(atEndNow ? null : (firstRow?.id ?? null), firstRow?.at);
        }
      }
    }

    // Trigger upward pagination directly in onScroll with top-30% & 2-viewport prefetch margin.
    if (canLoadOlder && onLoadOlder && clientHeight > 0) {
      const threshold = Math.max(clientHeight * 2, totalSize * OLDER_PREFETCH_RATIO);
      const near = scrollTop <= clientHeight;
      const fill = totalSize <= clientHeight * 1.25;
      const cursorKey = historyFrom ?? `len:${rows.length}`;
      if ((scrollTop <= threshold || fill) && olderInFlightCursorRef.current !== cursorKey) {
        olderInFlightCursorRef.current = cursorKey;
        const ask = ++olderAskRef.current;
        window.__cmuxOlderTrace?.("ask", performance.now(), ask);
        void onLoadOlder(fill, rising, near).finally(() => {
          window.__cmuxOlderTrace?.("settled", performance.now(), ask);
          if (olderInFlightCursorRef.current === cursorKey) {
            olderInFlightCursorRef.current = null;
          }
        });
      }
    }

    // Trigger forward pagination when reading inside an older sliding window.
    if (canLoadNewer && onLoadNewer && clientHeight > 0) {
      const remainingBelow = node.scrollHeight - clientHeight - scrollTop;
      if (remainingBelow <= clientHeight * 2 && !newerInFlightRef.current) {
        newerInFlightRef.current = true;
        void onLoadNewer().finally(() => {
          newerInFlightRef.current = false;
        });
      }
    }
  };
}
