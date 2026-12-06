// Narrow imperative bridge connecting external DOM/host APIs (CSS.highlights for Find in Chat,
// Toggle Terminal & Chat anchor/place refs, send/reveal scroll commands, and cold-open/jump signals)
// to the virtualized ChatTimeline — keeping ChatTimeline itself free of useEffect calls.
import { useEffect, useLayoutEffect, useRef, useState, type MutableRefObject, type Ref } from "react";
import type { VirtualItem } from "@tanstack/react-virtual";
import type { ChatVirtualizerHandle } from "../../../ui/chat/useChatVirtualizer";
import { keepTabOnScreen } from "../../../ui/tabReach";
import {
  clearFindHighlights,
  findMemberRowId,
  findRowIndex,
  paintFindHighlights,
  type ChatFind,
} from "../conversation/chatFind";
import { fillRef, setRef } from "../heldFlag";
import type { AcpmuxRow } from "../model";
import { SCROLL_ANCHOR_SETTLE_MS } from "../virtualTranscriptModel";

export type ScrollAnchor = { rowId: string; offset: number };

export type TimelineBridgeParams = {
  virtualizer: ChatVirtualizerHandle;
  rows: readonly AcpmuxRow[];
  virtualItems: readonly VirtualItem[];
  isAtEnd: boolean;
  canLoadOlder: boolean;
  canLoadNewer: boolean;
  sends: number;
  reveal?: { rowId: string; key: number; toolId: string; land?: true };
  find?: ChatFind;
  coldOpen?: number;
  onColdOpenShown?: (open: number) => void;
  onAnchor?: (anchor: ScrollAnchor | null) => void;
  onJumpShownChange?: (shown: boolean) => void;
  jumpShown: boolean;
  onReturnToLatest?: () => Promise<void>;
  anchorNow?: MutableRefObject<(() => ScrollAnchor | null | undefined) | undefined>;
  placeNow?: Ref<(rowId: string | null) => boolean>;
  inViewNow?: MutableRefObject<(() => readonly string[] | null) | undefined>;
  getIndexById: (id: string) => number;
  userInputSeqRef: MutableRefObject<number>;
};

function computeLiveAnchor(
  virtualizer: ChatVirtualizerHandle,
  rows: readonly AcpmuxRow[],
): ScrollAnchor | null | undefined {
  const scroller = virtualizer.getScrollElement();
  if (!scroller || scroller.clientHeight <= 0) return undefined;
  const top = scroller.scrollTop;
  const item = virtualizer.getVirtualItemForOffset(top);
  const row = item ? rows[item.index] : undefined;
  if (!item || !row) return null;
  return { rowId: row.id, offset: top - item.start };
}

function computeCurrentAnchor(
  virtualizer: ChatVirtualizerHandle,
  rows: readonly AcpmuxRow[],
  fallbackParked: ScrollAnchor | null,
): ScrollAnchor | null | undefined {
  if (virtualizer.getSnapshot().isFollowing) return null;
  const live = computeLiveAnchor(virtualizer, rows);
  if (live !== undefined) return live;
  return fallbackParked ?? undefined;
}

function computeInViewRowIds(virtualizer: ChatVirtualizerHandle, rows: readonly AcpmuxRow[]): readonly string[] | null {
  const snap = virtualizer.getSnapshot();
  if (snap.isFollowing) return null;
  const scroller = virtualizer.getScrollElement();
  if (!scroller || scroller.clientHeight <= 0) return [];
  const top = scroller.scrollTop;
  const bottom = top + scroller.clientHeight;
  const ids: string[] = [];
  for (const item of snap.virtualItems) {
    if (item.end <= top || item.start >= bottom) continue;
    const row = rows[item.index];
    if (row) ids.push(row.id);
  }
  return ids;
}

function applyFindHighlights(
  scroller: HTMLElement | null,
  rows: readonly AcpmuxRow[],
  find: ChatFind | undefined,
): void {
  if (!scroller || !find?.open || !find.query) {
    clearFindHighlights();
    return;
  }
  const activeMatch = find.matches[find.active];
  const activeIndex = activeMatch ? findRowIndex(rows, activeMatch.rowId) : -1;
  const activeRow = activeIndex >= 0 ? rows[activeIndex] : undefined;
  const highlightTarget = activeMatch
    ? {
        rowId: findMemberRowId(activeRow, activeMatch.rowId) ?? activeMatch.rowId,
        card: activeRow?.ended === true,
        occurrence: activeMatch.occurrence,
      }
    : undefined;
  paintFindHighlights(scroller, find.query, highlightTarget);
}

function clearRefIf<T>(ref: MutableRefObject<T | undefined> | undefined, expected: T): void {
  if (ref && ref.current === expected) {
    fillRef(ref, undefined);
  }
}

class FindAnchorScheduler {
  private timer: ReturnType<typeof setTimeout> | undefined;

  schedule(delayMs: number, run: () => void): void {
    this.clear();
    this.timer = setTimeout(() => {
      this.timer = undefined;
      run();
    }, delayMs);
  }

  clear(): void {
    if (this.timer !== undefined) {
      clearTimeout(this.timer);
      this.timer = undefined;
    }
  }
}

export function useTimelineBridge({
  virtualizer,
  rows,
  virtualItems,
  isAtEnd,
  canLoadNewer,
  sends,
  reveal,
  find,
  coldOpen,
  onColdOpenShown,
  onAnchor,
  onJumpShownChange,
  jumpShown,
  onReturnToLatest,
  anchorNow,
  placeNow,
  inViewNow,
  getIndexById,
  userInputSeqRef,
}: TimelineBridgeParams): { repaintFindHighlights: () => void } {
  const lastSendsRef = useRef(sends);
  const lastRevealKeyRef = useRef<number | undefined>(undefined);
  const pendingRevealRef = useRef<{ key: number; inputSeq: number } | null>(null);
  const lastFindTargetRef = useRef<string>("");
  const pendingFindRef = useRef<{ key: string; inputSeq: number } | null>(null);
  const lastColdOpenRef = useRef<number | undefined>(undefined);
  const parkedAnchorRef = useRef<ScrollAnchor | null>(null);
  const [findAnchorScheduler] = useState(() => new FindAnchorScheduler());
  const latestFindRef = useRef<{ rows: readonly AcpmuxRow[]; find: ChatFind | undefined }>({ rows, find });
  const latestOnAnchorRef = useRef(onAnchor);

  // Sync imperative host bridge refs (Toggle Terminal & Chat placement and turn-end visibility check).
  useLayoutEffect(() => {
    latestFindRef.current = { rows, find };
    latestOnAnchorRef.current = onAnchor;
    if (virtualizer.snapshot.isFollowing) {
      parkedAnchorRef.current = null;
    } else {
      const live = computeLiveAnchor(virtualizer, rows);
      if (live) parkedAnchorRef.current = live;
    }
    const readAnchor = () => computeCurrentAnchor(virtualizer, rows, parkedAnchorRef.current);
    const readInView = () => computeInViewRowIds(virtualizer, rows);
    const applyPlace = (rowId: string | null): boolean => {
      if (rowId === null) {
        parkedAnchorRef.current = null;
        if (canLoadNewer && onReturnToLatest) {
          void onReturnToLatest();
        }
        virtualizer.scrollToEnd();
        return true;
      }
      const idx = getIndexById(rowId);
      if (idx < 0) return false;
      virtualizer.scrollToIndex(idx, { align: "start" });
      const live = computeLiveAnchor(virtualizer, rows);
      if (live) parkedAnchorRef.current = live;
      return true;
    };

    if (anchorNow) fillRef(anchorNow, readAnchor);
    if (inViewNow) fillRef(inViewNow, readInView);
    if (placeNow) setRef(placeNow, applyPlace);

    return () => {
      clearRefIf(anchorNow, readAnchor);
      clearRefIf(inViewNow, readInView);
      if (placeNow) setRef(placeNow, null);
    };
  }, [virtualizer, rows, find, onAnchor, canLoadNewer, onReturnToLatest, anchorNow, placeNow, inViewNow, getIndexById]);

  // Report jump-to-latest visibility to the external pane toast deck and clear on unmount.
  useEffect(() => {
    onJumpShownChange?.(jumpShown);
    return () => {
      if (jumpShown) onJumpShownChange?.(false);
    };
  }, [onJumpShownChange, jumpShown]);

  // Execute external imperative scroll/host signals (cold-open shown, prompt send, row reveal).
  useLayoutEffect(() => {
    if (coldOpen !== undefined && rows.length > 0 && lastColdOpenRef.current !== coldOpen) {
      lastColdOpenRef.current = coldOpen;
      onColdOpenShown?.(coldOpen);
    }
    if (sends !== lastSendsRef.current) {
      lastSendsRef.current = sends;
      parkedAnchorRef.current = null;
      if (canLoadNewer && onReturnToLatest) {
        void onReturnToLatest();
      }
      virtualizer.scrollToEnd();
    }
    if (reveal) {
      if (reveal.key !== lastRevealKeyRef.current) {
        const idx = getIndexById(reveal.rowId);
        if (idx >= 0) {
          const pending = pendingRevealRef.current;
          const cancelled =
            pending !== null && pending.key === reveal.key && userInputSeqRef.current !== pending.inputSeq;
          lastRevealKeyRef.current = reveal.key;
          pendingRevealRef.current = null;
          if (!cancelled && (!reveal.land || isAtEnd)) {
            virtualizer.scrollToIndex(idx, { align: "center" });
          }
        } else if (pendingRevealRef.current?.key !== reveal.key) {
          pendingRevealRef.current = { key: reveal.key, inputSeq: userInputSeqRef.current };
        }
      }
    } else {
      pendingRevealRef.current = null;
    }
  }, [
    coldOpen,
    rows,
    onColdOpenShown,
    sends,
    canLoadNewer,
    onReturnToLatest,
    reveal,
    isAtEnd,
    getIndexById,
    virtualizer,
    userInputSeqRef,
  ]);

  // Paint CSS Custom Highlights for Find in Chat and scroll active match into view.
  useLayoutEffect(() => {
    const scroller = virtualizer.getScrollElement();
    if (!scroller || !find?.open || !find.query) {
      clearFindHighlights();
      lastFindTargetRef.current = "";
      pendingFindRef.current = null;
      return;
    }
    const activeMatch = find.matches[find.active];
    const activeIndex = activeMatch ? findRowIndex(rows, activeMatch.rowId) : -1;
    const targetKey = activeMatch ? `${find.query}:${activeMatch.rowId}:${activeMatch.occurrence}:${find.active}` : "";
    if (activeMatch && targetKey !== lastFindTargetRef.current) {
      if (activeIndex >= 0) {
        const pending = pendingFindRef.current;
        const cancelled = pending !== null && pending.key === targetKey && userInputSeqRef.current !== pending.inputSeq;
        lastFindTargetRef.current = targetKey;
        pendingFindRef.current = null;
        if (!cancelled) {
          const alreadyVisible = virtualizer.isIndexVisible(activeIndex);
          if (!alreadyVisible) {
            virtualizer.scrollToIndex(activeIndex, { align: "center" });
          }
          // Capture the concrete wake anchor BEFORE park() notifies onFollowingChange (which may hide the pane).
          const live = computeLiveAnchor(virtualizer, rows);
          if (live) parkedAnchorRef.current = live;
          virtualizer.park();
          const settledAnchor = parkedAnchorRef.current;
          findAnchorScheduler.schedule(SCROLL_ANCHOR_SETTLE_MS, () => {
            if (!virtualizer.getSnapshot().isFollowing && settledAnchor) {
              latestOnAnchorRef.current?.(settledAnchor);
            }
          });
        }
      } else if (pendingFindRef.current?.key !== targetKey) {
        pendingFindRef.current = { key: targetKey, inputSeq: userInputSeqRef.current };
      }
    }
    applyFindHighlights(scroller, rows, find);
  }, [virtualizer, rows, virtualItems, find, userInputSeqRef, findAnchorScheduler]);

  const scrollerForTabGuard = virtualizer.getScrollElement();
  useEffect(() => {
    if (!scrollerForTabGuard) return;
    return keepTabOnScreen(scrollerForTabGuard);
  }, [scrollerForTabGuard]);

  useEffect(
    () => () => {
      clearFindHighlights();
      findAnchorScheduler.clear();
    },
    [findAnchorScheduler],
  );

  const repaintFindHighlights = () => {
    const current = latestFindRef.current;
    applyFindHighlights(virtualizer.getScrollElement(), current.rows, current.find);
  };

  return { repaintFindHighlights };
}
