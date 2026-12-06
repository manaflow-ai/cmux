// Native-scrolling chat transcript powered by @tanstack/react-virtual (chat end-anchoring mode)
// and shadcn MessageScroller interaction rules:
//   - Normal scroll container (overflow-y: auto, overscroll-behavior-y: contain) with normal item order
//   - Zero Pretext / zero OffscreenCanvas measurement: cheap pure-JS initial size estimates refined
//     natively via TanStack Virtual's shared ResizeObserver (`measureElement`)
//   - `anchorTo: "end"` keeps prepended older history rock-steady and tracks streaming bottom growth
//     when pinned at the live edge without fighting native momentum
//   - User-intent-first following: wheel up, scrollbar drag, scroll-up keys, text selection, or an
//     explicit message jump release following immediately; returning to the live edge or pressing
//     Jump to latest re-engages it
//   - Turn anchoring on send: anchors the newly sent prompt near the top with a peek of the previous
//     turn above it (`SCROLL_PREVIOUS_ITEM_PEEK`) and lets the answer stream downward into open space
//     until it fills the viewport and hands off to live-edge follow
//   - Zero-flash open/switch via `data-pending-scroll` (`visibility: hidden` until positioned)

import React, { useCallback, useEffect, useImperativeHandle, useLayoutEffect, useMemo, useRef, useState } from "react";
import { type VirtualItem } from "@tanstack/react-virtual";
import { experimentArm } from "../../../experiments/experiment";
import { followShownScrollerFade, SHOWN_INK_PROPERTIES } from "../../../scrollers";
import { keepTabOnScreen } from "../../../ui/tabReach";
import { useChatVirtualizer } from "../../../ui/useChatVirtualizer";
import { cssEscape } from "../../../cssEscape";
import { LoadFadeWindow } from "../../shared/loadFade";
import { holdWebSwap } from "../../../pages/shared/webSwap";
import { useChatDisplay } from "../chatDisplay";
import { minimapReserve } from "../chatMinimap/paint";
import { chatColumnOf, useChatSizing } from "../chatWidth";
import { useComposerSettings } from "../composerSettings";
import { turnOpener } from "../conversation/bareReferences";
import {
  clearFindHighlights,
  findMemberRowId,
  findRowIndex,
  foldFind,
  paintFindHighlights,
  type FindRevealTarget,
} from "../conversation/chatFind";
import { installGutterSelect } from "../conversation/gutterSelect";
import { endOffscreenMotion } from "../conversation/offscreenMotion";
import { stopReadingAloud } from "../conversation/readAloud";
import { RowFrameCache } from "../conversation/rowFrameCache";
import { writeScrollBy, writeScrollTop } from "../conversation/scrollController";
import { noteSendFromLatest } from "../conversation/sendMorph";
import { thumbMotion } from "../conversation/thumbMotion.experiment";
import { LIVE_THINKING } from "../conversation/turns";
import { useBesideStack } from "../conversation/useBesideStack";
import { userScrollIntent } from "../conversation/userScroll";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { noteTranscriptMount } from "../flickerLog";
import { fillRef } from "../heldFlag";
import { useT } from "../i18n";
import { type AcpmuxRow, type PlacedLayout, finalFooterId, restRoom, transcriptRowWidth } from "../model";
import { acpmuxPerf } from "../perf";
import { useCountedRender } from "../perfRender";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import { shouldScrollToBottomAfterSend } from "../sendScrollSetting";
import { TRAY_GHOST } from "../subagents/trayMotionModel";
import { noteReaderScroll } from "../summary/heldWhileScrolling";
import { type RowsChange } from "../threadMinimap/model";
import { stopScroll } from "../threadMinimap/scrollMotion";
import { type TranscriptMover } from "../threadMinimap/transcriptMover";
import { drawnHeightOf, type QueueDrawn } from "../transcript/drawnHeight";
import { OlderRowFade } from "../transcript/OlderRowFade";
import { type TranscriptReferences } from "../transcript/references";
import { THREAD_TOP } from "../transcript/RowFrame";
import { drawRowFrames, type RowFrameSources } from "../transcript/rowFrames";
import { mountedIndexOf } from "../transcript/rowIndex";
import { toLatestKey } from "../transcript/rowKeys";
import { type ScrollAnchor } from "../transcript/scrollAnchors";
import { paintSoftEdges } from "../transcript/softEdges";
import { drawTranscriptShell, type TranscriptShellDeps } from "../transcript/transcriptShell";
import { useHiddenRelease } from "../transcript/useHiddenRelease";
import { useLiveRows } from "../transcript/useLiveRows";
import { useRestingDock } from "../useRestingDock";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { installWheelGlide } from "../wheelGlide";
import { installDockWheelHold, installWheelPassThrough, wheelPixels } from "../wheelPassThrough";
import { ListEstimator } from "./listEstimate";
import { KeepFrom, SeenRows } from "./useListClient";
import { useListSince } from "./useListJumpUp";
import { useListKeptLayouts } from "./useListKeptLayouts";
import { useListLayoutWatch } from "./useListLayoutWatch";
import { useClearTop, useListBox, useListDock, useRetryTarget } from "./useListView";
import { useSentPrompts } from "./useSentPrompts";
import { useTurnPointer } from "./useTurnPointer";

const NO_RANGES: readonly { first: number; last: number }[] = [];
const NO_INDICES: ReadonlySet<number> = new Set();
const EMPTY_GAPS = new Float64Array(0);
const NOOP = () => {};
const NOOP_QUEUE_DRAWN: QueueDrawn = () => NOOP;

/// Distance from the bottom considered "at the live edge" by TanStack Virtual's end-anchoring.
const FOLLOW_END_THRESHOLD = 64;
/// Tighter distance required to automatically re-engage following when the reader scrolls back down.
const REENGAGE_END_THRESHOLD = 20;
/// Distance from the bottom before showing the Jump to latest pill.
const BEHIND_THRESHOLD = 80;
/// Context slice of the previous turn kept visible above a newly anchored prompt on send (shadcn MessageScroller).
const SCROLL_PREVIOUS_ITEM_PEEK = 56;
/// Pre-fetch older/newer history when scrolling within this many viewports of an edge.
const PREFETCH_VIEWPORTS = 2.5;
const PREFETCH_MIN_PX = 1600;
/// Rest debounce before reporting a settled scroll anchor to the host.
const ANCHOR_REST_MS = 400;
/// Minimum upward wheel travel (px) to break live-edge following (ignores resting trackpad drift).
const WHEEL_BREAK_PX = 2;
/// Sentinel distinct from `undefined` so a transcript opened without `sessionId` still completes
/// its initial positioning pass and clears `data-pending-scroll`.
const UNPOSITIONED = Symbol("unpositioned");

type RailDrawn = { rowId: string; run: (row: HTMLElement) => void };
type TurnAnchor = { rowId: string; tailRoom: number };

class SizeHolder {
  readonly setSize: { current: string };
  constructor(initial: string) {
    this.setSize = { current: initial };
  }
  set(value: string) {
    this.setSize.current = value;
  }
}

function ListShell(deps: TranscriptShellDeps) {
  return drawTranscriptShell(deps);
}

function RowFramesLayer({
  cache,
  sources,
  view,
}: {
  cache: RowFrameCache;
  sources: RowFrameSources;
  view: Parameters<typeof drawRowFrames>[2];
}) {
  return drawRowFrames(cache, sources, view);
}

/// Lazily indexes `row.id -> index` per immutable `rows` array so streamed updates do not pay
/// an O(N) Map build unless an imperative lookup (`openAt`, `turnAnchor`, `scrollToRowById`) runs.
const rowIndexMaps = new WeakMap<readonly AcpmuxRow[], Map<string, number>>();
function rowIndexOf(rows: readonly AcpmuxRow[], rowId: string): number | undefined {
  let map = rowIndexMaps.get(rows);
  if (!map) {
    map = new Map<string, number>();
    for (let i = 0; i < rows.length; i += 1) map.set(rows[i]!.id, i);
    rowIndexMaps.set(rows, map);
  }
  return map.get(rowId);
}

function hasSelectionInside(root: HTMLElement | null): boolean {
  if (!root || typeof window === "undefined") return false;
  const sel = window.getSelection();
  if (!sel || sel.isCollapsed || !sel.rangeCount) return false;
  const anchor = sel.anchorNode;
  const focus = sel.focusNode;
  return (anchor !== null && root.contains(anchor)) || (focus !== null && root.contains(focus));
}

/// Builds an O(1) `PlacedLayout` adapter backed directly by TanStack Virtual's lazy measurements
/// view + `holdOffset` (so WebKit's deferred wheel scroll corrections stay rock-steady with zero
/// visual row jumps and zero O(N) typed-array allocations per scroll or resize frame).
function createVirtualPlacedLayout(
  count: number,
  measurements: readonly VirtualItem[],
  estimateHeights: Float64Array,
  estimateGaps: Float64Array,
  contentStart: number,
  holdOffset: number,
  totalHeight: number,
): PlacedLayout {
  const shift = contentStart + holdOffset;
  const topAt = (index: number): number => {
    if (index >= count) return totalHeight;
    if (index < 0) return 0;
    const m = index < measurements.length ? measurements[index] : undefined;
    return m ? m.start - shift : 0;
  };
  const gapAt = (index: number): number => (index >= 0 && index < estimateGaps.length ? estimateGaps[index]! : 0);
  const heightAt = (index: number): number => {
    if (index < 0 || index >= count) return 0;
    const gapBelow = index + 1 < estimateGaps.length ? estimateGaps[index + 1]! : 0;
    const m = index < measurements.length ? measurements[index] : undefined;
    if (m) return Math.max(0, m.size - gapBelow);
    return index < estimateHeights.length ? estimateHeights[index]! : 56;
  };
  const upperBoundTop = (target: number): number => {
    let lo = 0;
    let hi = count;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if (topAt(mid) <= target) lo = mid + 1;
      else hi = mid;
    }
    return lo;
  };
  const scan = (
    from: number,
    to: number,
    visit: (index: number, top: number, height: number) => boolean | void,
  ): void => {
    const start = Math.max(0, from);
    const end = Math.min(count, to);
    for (let i = start; i < end; i += 1) {
      if (visit(i, topAt(i), heightAt(i)) === false) break;
    }
  };
  return {
    geometry: { count, totalHeight, topAt, heightAt, gapAt, upperBoundTop, scan },
    totalHeight,
    gaps: estimateGaps,
  };
}

/// Maps TanStack Virtual's sparse/contiguous visible items to merged `{ first, last }` ranges for `drawRowFrames`.
function rangesOfVirtualItems(items: readonly VirtualItem[]): { first: number; last: number }[] {
  if (items.length === 0) return [];
  const ranges: { first: number; last: number }[] = [];
  let first = items[0]!.index;
  let last = first + 1;
  for (let i = 1; i < items.length; i += 1) {
    const idx = items[i]!.index;
    if (idx === last) {
      last = idx + 1;
    } else {
      ranges.push({ first, last });
      first = idx;
      last = idx + 1;
    }
  }
  ranges.push({ first, last });
  return ranges;
}

export function TanStackTranscript(props: VirtualTranscriptProps & { references: TranscriptReferences }) {
  const {
    rows: paneRows,
    streams = false,
    sessionId,
    expanded,
    registry: givenRegistry,
    readOnly = false,
    canLoadOlder = false,
    canLoadNewer = false,
    onLoadOlder,
    onLoadNewer,
    onReturnToLatest,
    onSeenRows,
    onKeepFrom,
    sends = 0,
    focusComposer,
    onLoadFold,
    onOpenDiff,
    onToggleActivity,
    onFollowingChange,
    onJumpShownChange,
    githubRepository,
    fallbackRepository,
    references,
    find,
    reveal,
    sinceKey,
    onJumpToSince,
    working = false,
    jumpButton = false,
    needsYou,
    dock,
    loading = false,
    coldOpen,
    onColdOpenShown,
    afterLatest,
    showMinimap = true,
    endReserve: cardReserve = 0,
    minimapBeside = false,
    topInset = 0,
    corner,
    earlier,
    later,
    promptCount,
    loadThrough,
    loadPromptIndex,
    loadTurnPreview,
    openAt,
    onAnchor,
    onFollowingAnchor,
    anchorNow,
    placeNow,
    inViewNow,
  } = props;

  useCountedRender("transcript");
  if (acpmuxPerf.enabled) acpmuxPerf.render("transcript:body");

  const rehearsed = useRef(props.rehearsal);
  useEffect(() => {
    if (!rehearsed.current) noteTranscriptMount();
  }, []);

  const { rows, livePulse } = useLiveRows(paneRows, streams);
  const registry = givenRegistry ?? (readOnly ? readOnlyRegistry : defaultRegistry);
  const t = useT();
  const scroller = useRef<HTMLDivElement>(null);
  const thread = useRef<HTMLDivElement>(null);
  const released = useHiddenRelease(scroller);

  // Viewport geometry and bottom composer/tray stack.
  const box = useListBox(scroller);
  const followingRef = useRef(true);
  const [following, setFollowingState] = useState(true);
  const [behind, setBehind] = useState(false);
  const [turnAnchor, setTurnAnchor] = useState<TurnAnchor | null>(null);
  const turnAnchorRef = useRef<TurnAnchor | null>(null);
  useLayoutEffect(() => {
    turnAnchorRef.current = turnAnchor;
  });

  // Track session switches in React state so render never reads a ref.
  const [shownSession, setShownSession] = useState(sessionId);
  const switched = shownSession !== sessionId;
  if (switched) setShownSession(sessionId);

  // Pending initial positioning hides the viewport for 1 commit so chat opens/switches never flash top->bottom.
  const positionedSessionRef = useRef<string | undefined | typeof UNPOSITIONED>(UNPOSITIONED);
  const [pendingScroll, setPendingScroll] = useState(true);

  const [riseView] = useState(() => ({
    follows: () => followingRef.current,
    moveBy: (delta: number) => {
      const node = scroller.current;
      if (!node || !delta) return 0;
      const before = node.scrollTop;
      const next = Math.max(0, before + delta);
      writeScrollTop(node, next, "lift");
      return node.scrollTop - before;
    },
  }));
  const stack = useListDock(dock, scroller, sessionId, props.queueIds, riseView);
  useBesideStack(dock, scroller, TRAY_GHOST);

  const { scale: chatScale } = useChatSizing();
  const chatLook = useChatDisplay();
  const { attachmentView, scrollToBottomOnSend } = useComposerSettings();
  const endReserve = Math.max(cardReserve, minimapBeside ? minimapReserve(box.width) : 0);
  const rowWidth = transcriptRowWidth(box.width, chatColumnOf(chatLook, chatScale), endReserve);
  const [restExtra] = useState(restRoom);

  // Pure-JS initial height and exact spacing-gap estimates (zero Pretext).
  const [estimator] = useState(() => new ListEstimator());
  const estimate = useMemo(
    () => estimator.estimate(rows, rowWidth, { registry, sessionId, look: chatLook, attachments: attachmentView }),
    [estimator, rows, rowWidth, registry, sessionId, chatLook, attachmentView],
  );
  useListKeptLayouts(estimator, {
    rows,
    width: rowWidth,
    estimate,
    registry,
    sessionId,
    look: chatLook,
    attachments: attachmentView,
  });

  // Live refs read by imperative callbacks / ResizeObserver (written in layout effect, never render).
  const estimateGaps = estimate.gaps ?? EMPTY_GAPS;
  const rowsRef = useRef(rows);
  const estimateHeightsRef = useRef(estimate.heights);
  const estimateGapsRef = useRef(estimateGaps);
  const [setSizeBox] = useState(() => new SizeHolder(String(canLoadOlder ? -1 : rows.length)));
  useLayoutEffect(() => {
    rowsRef.current = rows;
    estimateHeightsRef.current = estimate.heights;
    estimateGapsRef.current = estimateGaps;
    setSizeBox.set(String(canLoadOlder ? -1 : rows.length));
  });

  const firstGap = rows.length > 0 && estimateGaps.length > 0 ? estimateGaps[0]! : 0;
  const contentStart = topInset + THREAD_TOP;
  const paddingStart = contentStart + firstGap;
  const baseBottomPadding = Math.max(0, stack.space + restExtra);
  const paddingEnd = baseBottomPadding + (turnAnchor?.tailRoom ?? 0);

  const measureRowElement = useCallback((element: Element) => {
    const rawIndex = element.getAttribute("data-index");
    const index = rawIndex !== null ? Number(rawIndex) : -1;
    // `drawnHeightOf` returns undefined when the pane is hidden (`display: none`) or skipped;
    // fall back to the estimate rather than `getBoundingClientRect().height` (`0`) so hidden
    // panes never poison `itemSizeCache` with 0px heights.
    const drawn = drawnHeightOf(element as HTMLElement);
    const heights = estimateHeightsRef.current;
    const body = drawn ?? (index >= 0 && index < heights.length ? heights[index]! : 56);
    const gaps = estimateGapsRef.current;
    const gapBelow = index >= 0 && index + 1 < gaps.length ? gaps[index + 1]! : 0;
    return body + gapBelow;
  }, []);

  const estimateRowSize = useCallback(
    (index: number) => {
      const body = index >= 0 && index < estimate.heights.length ? estimate.heights[index]! : 56;
      const gapBelow = index >= 0 && index + 1 < estimateGaps.length ? estimateGaps[index + 1]! : 0;
      return body + gapBelow;
    },
    [estimate.heights, estimateGaps],
  );

  const getRowKey = useCallback((index: number) => `${sessionId ?? ""}:${rows[index]?.id ?? index}`, [sessionId, rows]);
  const getScrollElement = useCallback(() => scroller.current, []);

  const virtualizer = useChatVirtualizer({
    // Keep `count: rows.length` even when `released` is true (hidden tab) so the spacer height
    // and scrollTop stay preserved; `mountedRanges` unmounts row DOM while hidden.
    count: rows.length,
    getScrollElement,
    estimateSize: estimateRowSize,
    getItemKey: getRowKey,
    measureElement: measureRowElement,
    followOnAppend: following && turnAnchor === null ? "auto" : false,
    // Setting `-1` when not following disables TanStack Virtual's `wasAtEnd` resize adjustment so
    // streaming growth near the bottom never pulls the reader back down after follow is released,
    // while keeping `anchorTo: "end"` active for prepend anchoring.
    scrollEndThreshold: following && turnAnchor === null ? FOLLOW_END_THRESHOLD : -1,
    overscan: 10,
    paddingStart,
    paddingEnd,
  });

  const virtualItems = virtualizer.virtualItems;
  const totalSize = virtualizer.totalSize;
  const holdOffset = virtualizer.holdOffset;
  const virtualApi = virtualizer.api;

  const placedLayout = useMemo(
    () =>
      createVirtualPlacedLayout(
        rows.length,
        virtualizer.measurementsCache,
        estimate.heights,
        estimateGaps,
        contentStart,
        holdOffset,
        Math.max(box.height, totalSize),
      ),
    [
      rows.length,
      virtualizer.measurementsCache,
      estimate.heights,
      estimateGaps,
      contentStart,
      holdOffset,
      box.height,
      totalSize,
    ],
  );

  // Re-measure all cached row heights when width, font/look, or attachment display changes.
  const prevWidthLookRef = useRef({ rowWidth, chatLook, chatScale, attachmentView, registry });
  useLayoutEffect(() => {
    const prev = prevWidthLookRef.current;
    if (
      prev.rowWidth !== rowWidth ||
      prev.chatLook !== chatLook ||
      prev.chatScale !== chatScale ||
      prev.attachmentView !== attachmentView ||
      prev.registry !== registry
    ) {
      prevWidthLookRef.current = { rowWidth, chatLook, chatScale, attachmentView, registry };
      virtualApi.measure();
    }
  }, [virtualApi, rowWidth, chatLook, chatScale, attachmentView, registry]);

  // When a new row appends after the previous last row, that previous row now has a `gapBelow > 0`.
  // Re-measure its mounted element so TanStack Virtual includes the new gap immediately.
  const prevLastIdRef = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    const lastId = rows.at(-1)?.id;
    const prevLastId = prevLastIdRef.current;
    prevLastIdRef.current = lastId;
    if (!prevLastId || prevLastId === lastId) return;
    const host = thread.current;
    if (!host) return;
    const node = host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(prevLastId)}"]`);
    if (node) virtualApi.measureElement(node);
  }, [rows, virtualApi]);

  const currentAnchor = useCallback((): ScrollAnchor | null => {
    const el = scroller.current;
    if (!el || rowsRef.current.length === 0) return null;
    const scrollTop = el.scrollTop;
    const items = virtualApi.getVirtualItems();
    if (items.length === 0) return null;
    for (const item of items) {
      if (item.end > scrollTop + 1) {
        const row = rowsRef.current[item.index];
        if (!row) return null;
        return { rowId: row.id, offset: item.start - scrollTop };
      }
    }
    const first = items[0]!;
    const row = rowsRef.current[first.index];
    return row ? { rowId: row.id, offset: first.start - scrollTop } : null;
  }, [virtualApi]);

  // Helper to update following state cleanly and notify parent/host hooks.
  const updateFollowing = useCallback(
    (next: boolean, reportAnchor = false) => {
      if (followingRef.current === next) return;
      followingRef.current = next;
      setFollowingState(next);
      onFollowingChange?.(next);
      if (reportAnchor) {
        onFollowingAnchor?.(next ? null : currentAnchor());
      }
    },
    [onFollowingChange, onFollowingAnchor, currentAnchor],
  );

  const wheelGlideRef = useRef<ReturnType<typeof installWheelGlide> | undefined>(undefined);
  const scrollIntentDirRef = useRef<"up" | "down" | null>(null);
  const smoothScrollingRef = useRef(false);
  const pendingAnchorTopRef = useRef<number | null>(null);

  const stopFollowing = useCallback(() => {
    smoothScrollingRef.current = false;
    pendingAnchorTopRef.current = null;
    if (turnAnchorRef.current) {
      turnAnchorRef.current = null;
      setTurnAnchor(null);
    }
    virtualApi.cancelScroll();
    updateFollowing(false, true);
  }, [virtualApi, updateFollowing]);

  // Reset per-session state on chat switch.
  const lastSessionRef = useRef<string | undefined>(sessionId);
  const pendingLatestRef = useRef<{ focused: boolean } | null>(null);
  const railDrawnRef = useRef<RailDrawn | undefined>(undefined);
  const olderAskInFlightRef = useRef(false);
  const newerAskInFlightRef = useRef(false);
  const olderAskTokenRef = useRef(0);
  const newerAskTokenRef = useRef(0);
  const coldOpenReportedRef = useRef<string | undefined | typeof UNPOSITIONED>(UNPOSITIONED);

  useLayoutEffect(() => {
    if (lastSessionRef.current === sessionId) return;
    lastSessionRef.current = sessionId;
    wheelGlideRef.current?.stop();
    if (scroller.current) stopScroll(scroller.current);
    scrollIntentDirRef.current = null;
    smoothScrollingRef.current = false;
    pendingAnchorTopRef.current = null;
    positionedSessionRef.current = UNPOSITIONED;
    pendingLatestRef.current = null;
    railDrawnRef.current = undefined;
    olderAskTokenRef.current += 1;
    newerAskTokenRef.current += 1;
    olderAskInFlightRef.current = false;
    newerAskInFlightRef.current = false;
    turnAnchorRef.current = null;
    setTurnAnchor(null);
    setBehind(false);
    followingRef.current = true;
    setFollowingState(true);
    setPendingScroll(true);
    virtualApi.measure();
  }, [sessionId, virtualApi]);

  // Initial scroll position on open / chat switch (shadcn data-pending-scroll prevents top->bottom flash).
  useLayoutEffect(() => {
    if (rows.length === 0) {
      setPendingScroll(false);
      return;
    }
    if (box.height <= 0) return;
    if (positionedSessionRef.current === sessionId) return;

    const el = scroller.current;
    if (!el) return;

    positionedSessionRef.current = sessionId;

    if (openAt) {
      const idx = rowIndexOf(rows, openAt.rowId);
      if (idx !== undefined) {
        const offsetInfo = virtualApi.getOffsetForIndex(idx, "start");
        const targetTop = Math.max(0, (offsetInfo ? offsetInfo[0] : 0) - openAt.offset);
        virtualApi.scrollToOffset(targetTop, { behavior: "auto" });
        followingRef.current = false;
        setFollowingState(false);
        onFollowingChange?.(false);
        setPendingScroll(false);
        return;
      }
    }

    // Default open: jump cleanly to the end before first paint.
    virtualApi.scrollToEnd({ behavior: "auto" });
    if (el.scrollHeight > el.clientHeight) {
      writeScrollTop(el, el.scrollHeight - el.clientHeight, "open");
    }
    followingRef.current = true;
    setFollowingState(true);
    onFollowingChange?.(true);
    setPendingScroll(false);
    if (coldOpen !== undefined && coldOpenReportedRef.current !== sessionId) {
      coldOpenReportedRef.current = sessionId;
      onColdOpenShown?.(coldOpen);
    }
  }, [sessionId, rows, box.height, openAt, virtualApi, onFollowingChange, coldOpen, onColdOpenShown]);

  // Keep pinned to the live edge when composer/dock padding or streamed content grows while following.
  // Skip while an explicit smooth jump (`jumpToLatest` / send) is animating so we never abort it mid-flight.
  useLayoutEffect(() => {
    if (
      pendingScroll ||
      smoothScrollingRef.current ||
      !followingRef.current ||
      turnAnchorRef.current !== null ||
      canLoadNewer
    )
      return;
    const el = scroller.current;
    if (!el || rows.length === 0) return;
    const maxTop = Math.max(0, el.scrollHeight - el.clientHeight);
    if (maxTop - el.scrollTop > 1) {
      writeScrollTop(el, maxTop, "follow");
    }
  }, [pendingScroll, totalSize, paddingEnd, rows.length, box.height, canLoadNewer]);

  // Execute a queued turn-anchor smooth scroll once `paddingEnd` (`tailRoom`) has committed to the DOM.
  useLayoutEffect(() => {
    const targetTop = pendingAnchorTopRef.current;
    if (targetTop === null) return;
    pendingAnchorTopRef.current = null;
    smoothScrollingRef.current = true;
    virtualApi.scrollToOffset(targetTop, { behavior: "smooth" });
  }, [paddingEnd, virtualApi]);

  // Turn anchoring tail-room adjustment: as the assistant reply streams in below the anchored user
  // prompt, shrink `tailRoom` so the prompt stays pinned near the top until the turn fills the viewport.
  useLayoutEffect(() => {
    const anchor = turnAnchorRef.current;
    if (!anchor || box.height <= 0) return;
    const promptIdx = rowIndexOf(rows, anchor.rowId);
    if (promptIdx === undefined) {
      turnAnchorRef.current = null;
      setTurnAnchor(null);
      return;
    }
    const promptItem = virtualizer.measurementsCache[promptIdx];
    const lastItem = virtualizer.measurementsCache[rows.length - 1];
    if (!promptItem || !lastItem) return;
    const turnHeight = Math.max(0, lastItem.end - promptItem.start);
    const visibleHeight = Math.max(0, box.height - topInset - baseBottomPadding);
    const neededTail = Math.max(0, Math.round(visibleHeight - turnHeight - SCROLL_PREVIOUS_ITEM_PEEK));
    if (neededTail <= 2) {
      turnAnchorRef.current = null;
      setTurnAnchor(null);
      updateFollowing(true, false);
    } else if (Math.abs(neededTail - anchor.tailRoom) >= 4) {
      const next = { rowId: anchor.rowId, tailRoom: neededTail };
      turnAnchorRef.current = next;
      setTurnAnchor(next);
    }
  }, [rows, virtualizer.measurementsCache, totalSize, box.height, topInset, baseBottomPadding, updateFollowing]);

  // Trigger turn anchoring or scroll-to-end when the user sends a new prompt.
  const sentTrackerRef = useRef({ sessionId, sends });
  useLayoutEffect(() => {
    const prev = sentTrackerRef.current;
    sentTrackerRef.current = { sessionId, sends };
    if (prev.sessionId !== sessionId || prev.sends === sends) return;

    const el = scroller.current;
    const atLatest = followingRef.current && !canLoadNewer;
    if (el) noteSendFromLatest(atLatest, el);

    if (!shouldScrollToBottomAfterSend(scrollToBottomOnSend, atLatest)) return;

    if (canLoadNewer && onReturnToLatest) {
      pendingLatestRef.current = { focused: false };
      void onReturnToLatest();
      return;
    }

    // Find the newest user prompt row to anchor near the top with previous-turn peek.
    let promptIdx = -1;
    for (let i = rows.length - 1; i >= 0; i -= 1) {
      if (rows[i]!.kind === "user") {
        promptIdx = i;
        break;
      }
    }

    const visibleHeight = Math.max(0, box.height - topInset - baseBottomPadding);
    if (promptIdx > 0 && visibleHeight > 200) {
      const promptItem = virtualizer.measurementsCache[promptIdx];
      const lastItem = virtualizer.measurementsCache[rows.length - 1];
      const promptStart = promptItem?.start ?? 0;
      if (promptStart > contentStart + SCROLL_PREVIOUS_ITEM_PEEK * 2) {
        const turnHeight = lastItem && promptItem ? Math.max(0, lastItem.end - promptItem.start) : 64;
        const tailRoom = Math.max(0, Math.round(visibleHeight - turnHeight - SCROLL_PREVIOUS_ITEM_PEEK));
        if (tailRoom > 24) {
          const nextAnchor = { rowId: rows[promptIdx]!.id, tailRoom };
          turnAnchorRef.current = nextAnchor;
          setTurnAnchor(nextAnchor);
          followingRef.current = true;
          setFollowingState(true);
          onFollowingChange?.(true);
          pendingAnchorTopRef.current = Math.max(0, promptStart - topInset - SCROLL_PREVIOUS_ITEM_PEEK);
          return;
        }
      }
    }

    turnAnchorRef.current = null;
    setTurnAnchor(null);
    followingRef.current = true;
    setFollowingState(true);
    onFollowingChange?.(true);
    smoothScrollingRef.current = true;
    virtualApi.scrollToEnd({ behavior: "smooth" });
  }, [
    sessionId,
    sends,
    rows,
    canLoadNewer,
    onReturnToLatest,
    scrollToBottomOnSend,
    box.height,
    topInset,
    contentStart,
    baseBottomPadding,
    virtualApi,
    virtualizer.measurementsCache,
    onFollowingChange,
  ]);

  // Complete a queued Jump-to-latest once `canLoadNewer` finishes returning to the newest page.
  useLayoutEffect(() => {
    const waits = pendingLatestRef.current;
    if (canLoadNewer || !waits) return;
    pendingLatestRef.current = null;
    turnAnchorRef.current = null;
    setTurnAnchor(null);
    followingRef.current = true;
    setFollowingState(true);
    onFollowingChange?.(true);
    virtualApi.scrollToEnd({ behavior: "auto" });
    if (waits.focused) focusComposer?.();
  }, [canLoadNewer, virtualApi, onFollowingChange, focusComposer]);

  // Proactive older/newer history prefetch guarded by reader scroll direction so long trajectories
  // exceeding `HELD_RECORDS` never ping-pong between loading older and newer pages.
  const maybeFetchEdges = useCallback(() => {
    const el = scroller.current;
    if (!el || pendingScroll) return;
    const viewH = el.clientHeight;
    const threshold = Math.max(viewH * PREFETCH_VIEWPORTS, PREFETCH_MIN_PX);
    const dir = scrollIntentDirRef.current;

    if (canLoadOlder && onLoadOlder && !olderAskInFlightRef.current) {
      const shortFill = el.scrollHeight <= viewH * 1.5 && !canLoadNewer;
      if (shortFill || (dir === "up" && el.scrollTop < threshold)) {
        const token = ++olderAskTokenRef.current;
        olderAskInFlightRef.current = true;
        void Promise.resolve(onLoadOlder(shortFill, !shortFill, shortFill)).finally(() => {
          if (olderAskTokenRef.current === token) olderAskInFlightRef.current = false;
        });
      }
    }

    if (canLoadNewer && onLoadNewer && !newerAskInFlightRef.current && dir === "down") {
      const distEnd = Math.max(0, el.scrollHeight - el.clientHeight - el.scrollTop);
      if (distEnd < threshold) {
        const token = ++newerAskTokenRef.current;
        newerAskInFlightRef.current = true;
        void Promise.resolve(onLoadNewer()).finally(() => {
          if (newerAskTokenRef.current === token) newerAskInFlightRef.current = false;
        });
      }
    }
  }, [pendingScroll, canLoadOlder, canLoadNewer, onLoadOlder, onLoadNewer]);

  // Check edges after rows or height changes (e.g., short initial page or after a page lands).
  useEffect(() => {
    if (!pendingScroll && rows.length > 0) maybeFetchEdges();
  }, [pendingScroll, rows.length, box.height, maybeFetchEdges]);

  // Seen rows & keepFrom reporting (throttled to 1 rAF per scroll frame).
  const [seenTracker] = useState(() => new SeenRows());
  const [keptTracker] = useState(() => new KeepFrom());
  const reportRafRef = useRef(0);
  const restTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const placeDueRef = useRef(false);
  const minimapPlaced = useRef<((top?: number) => void) | undefined>(undefined);

  const reportVisible = useCallback(() => {
    reportRafRef.current = 0;
    const el = scroller.current;
    const items = virtualApi.getVirtualItems();
    const curRows = rowsRef.current;
    // Narrow TanStack Virtual's overscanned range strictly to rows intersecting the visible band
    // (between `topInset` and the bottom dock) so overscan rows below the fold never mark unseen
    // messages as read.
    let firstVisible = -1;
    let lastVisible = -1;
    if (el && items.length > 0 && curRows.length > 0) {
      const viewTop = el.scrollTop + topInset;
      const viewBottom = Math.max(viewTop, el.scrollTop + el.clientHeight - stack.space);
      for (const item of items) {
        if (item.end > viewTop && item.start < viewBottom) {
          if (firstVisible === -1) firstVisible = item.index;
          lastVisible = item.index + 1;
        }
      }
    }
    const shown =
      firstVisible >= 0 && lastVisible > firstVisible
        ? {
            first: firstVisible,
            last: Math.min(curRows.length, lastVisible),
            rows: curRows,
            sessionId,
          }
        : undefined;
    if (onSeenRows && !released) {
      const nextSeen = seenTracker.next(shown);
      if (nextSeen) onSeenRows(nextSeen);
    }
    if (onKeepFrom) {
      const nextKept = keptTracker.next(shown, followingRef.current);
      if (nextKept) onKeepFrom(nextKept.row?.id ?? null, nextKept.row?.at);
    }
  }, [virtualApi, sessionId, topInset, stack.space, onSeenRows, onKeepFrom, released, seenTracker, keptTracker]);

  const scheduleVisibleReport = useCallback(() => {
    if ((!onSeenRows && !onKeepFrom) || reportRafRef.current !== 0) return;
    reportRafRef.current = requestAnimationFrame(reportVisible);
  }, [onSeenRows, onKeepFrom, reportVisible]);

  useEffect(
    () => () => {
      cancelAnimationFrame(reportRafRef.current);
      reportRafRef.current = 0;
      if (restTimerRef.current !== undefined) clearTimeout(restTimerRef.current);
    },
    [],
  );

  useEffect(() => {
    scheduleVisibleReport();
  }, [scheduleVisibleReport, rows, sessionId]);

  // Imperative soft edges + scroll state attributes (zero React re-renders per scroll pixel).
  // `fromScrollEvent`: only real upward scroll movement breaks live-edge following; layout/content
  // growth under a pinned view never falsely drops following.
  const lastScrollTopRef = useRef(0);
  const syncScrollVisuals = useCallback(
    (fromScrollEvent = false) => {
      const el = scroller.current;
      if (!el) return;
      const top = el.scrollTop;
      const prevTop = lastScrollTopRef.current;
      lastScrollTopRef.current = top;
      if (fromScrollEvent) {
        if (top < prevTop - 0.5) scrollIntentDirRef.current = "up";
        else if (top > prevTop + 0.5) scrollIntentDirRef.current = "down";
        noteReaderScroll();
      }
      const maxTop = Math.max(0, el.scrollHeight - el.clientHeight);
      const below = Math.max(0, maxTop - top);
      paintSoftEdges(el, top, below, followingRef.current);

      // Mirror shadcn MessageScroller data attributes onto the viewport.
      const canUp = top > 1;
      const canDown = below > 1 || canLoadNewer;
      const scrollable = canUp || canDown;
      if ((el.dataset.scrollable === "true") !== scrollable) {
        if (scrollable) el.dataset.scrollable = "true";
        else delete el.dataset.scrollable;
      }

      const nextBehind = canLoadNewer || below > BEHIND_THRESHOLD;
      setBehind((prev) => (prev === nextBehind ? prev : nextBehind));

      if (smoothScrollingRef.current && below <= REENGAGE_END_THRESHOLD) {
        smoothScrollingRef.current = false;
      }

      // Re-engage live-edge following only when user scrolls back to the bottom without an active selection.
      if (
        fromScrollEvent &&
        !followingRef.current &&
        !canLoadNewer &&
        below <= REENGAGE_END_THRESHOLD &&
        !hasSelectionInside(el)
      ) {
        updateFollowing(true, true);
      } else if (
        fromScrollEvent &&
        followingRef.current &&
        turnAnchorRef.current === null &&
        top < prevTop - WHEEL_BREAK_PX &&
        below > FOLLOW_END_THRESHOLD
      ) {
        updateFollowing(false, true);
      }

      minimapPlaced.current?.(top);
      scheduleVisibleReport();
      maybeFetchEdges();

      if (fromScrollEvent && onAnchor) {
        placeDueRef.current = true;
        if (restTimerRef.current !== undefined) clearTimeout(restTimerRef.current);
        restTimerRef.current = setTimeout(() => {
          restTimerRef.current = undefined;
          placeDueRef.current = false;
          onAnchor(followingRef.current ? null : currentAnchor());
        }, ANCHOR_REST_MS);
      }
    },
    [canLoadNewer, updateFollowing, scheduleVisibleReport, maybeFetchEdges, onAnchor, currentAnchor],
  );

  useLayoutEffect(() => {
    syncScrollVisuals(false);
  }, [syncScrollVisuals, totalSize, box.height]);

  useEffect(
    () => (onAnchor ? holdWebSwap(() => (placeDueRef.current ? "transcript.place-unsaved" : null)) : undefined),
    [onAnchor],
  );

  // Stop following if the user selects text inside the transcript (shadcn MessageScroller rule).
  useEffect(() => {
    const onSelectionChange = () => {
      if (followingRef.current && hasSelectionInside(scroller.current)) {
        stopFollowing();
      }
    };
    document.addEventListener("selectionchange", onSelectionChange);
    return () => document.removeEventListener("selectionchange", onSelectionChange);
  }, [stopFollowing]);

  const handleScroll = useCallback(() => {
    syncScrollVisuals(true);
  }, [syncScrollVisuals]);

  // Jump to latest action (smooth scroll, or reload tail if `canLoadNewer`).
  const jumpToLatest = useCallback(
    (focused: boolean, behavior: ScrollBehavior = "smooth") => {
      wheelGlideRef.current?.stop();
      if (scroller.current) stopScroll(scroller.current);
      scrollIntentDirRef.current = "down";
      if (canLoadNewer && onReturnToLatest) {
        pendingLatestRef.current = { focused };
        void onReturnToLatest();
        return;
      }
      turnAnchorRef.current = null;
      setTurnAnchor(null);
      followingRef.current = true;
      setFollowingState(true);
      onFollowingChange?.(true);
      onFollowingAnchor?.(null);
      smoothScrollingRef.current = behavior === "smooth";
      virtualApi.scrollToEnd({ behavior });
      if (focused) focusComposer?.();
    },
    [canLoadNewer, onReturnToLatest, onFollowingChange, onFollowingAnchor, virtualApi, focusComposer],
  );

  // Hold wheel over the bottom dock stack so it never leaks into the transcript underneath.
  useEffect(() => (dock ? installDockWheelHold(dock) : undefined), [dock]);

  // Keep latest handlers in a ref so mount-once wheel/glide/gutter listeners never tear down mid-scroll.
  const inputHandlersRef = useRef({ stopFollowing, jumpToLatest, maybeFetchEdges });
  useLayoutEffect(() => {
    inputHandlersRef.current = { stopFollowing, jumpToLatest, maybeFetchEdges };
  });

  // Install notched-mouse smoothing (`installWheelGlide`), dock/jump wheel pass-through,
  // gutter drag selection, scrollbar fade, and native wheel/scrollbar-drag/keyboard listeners once per mount.
  const gutterReleaseRef = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    const el = scroller.current;
    if (!el) return;
    const glide = installWheelGlide(el);
    wheelGlideRef.current = glide;
    const main = el.closest(".acpmux-stage")?.parentElement?.closest<HTMLElement>(".acpmux-main") ?? null;
    const scrollByDelta = (delta: number) => writeScrollBy(el, delta, "wheel");
    const removePassThrough = main ? installWheelPassThrough(el, main, scrollByDelta) : undefined;
    const rowsHost = thread.current;
    const gutter = rowsHost
      ? installGutterSelect(el, rowsHost, () => userScrollIntent(el).mark(), NOOP, main, scrollByDelta)
      : undefined;
    gutterReleaseRef.current = gutter?.release;
    const stopFade = followShownScrollerFade(el, SHOWN_INK_PROPERTIES, experimentArm(thumbMotion));

    const onNativeWheel = (event: WheelEvent) => {
      const px = wheelPixels(event, el.clientHeight);
      if (px < -WHEEL_BREAK_PX) {
        scrollIntentDirRef.current = "up";
        inputHandlersRef.current.stopFollowing();
        inputHandlersRef.current.maybeFetchEdges();
      } else if (px > WHEEL_BREAK_PX) {
        scrollIntentDirRef.current = "down";
        inputHandlersRef.current.maybeFetchEdges();
      }
    };
    const onPointerDown = (event: PointerEvent) => {
      const rect = el.getBoundingClientRect();
      if (event.clientX >= rect.left + el.clientWidth) {
        inputHandlersRef.current.stopFollowing();
      }
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (
        event.key === "PageUp" ||
        event.key === "ArrowUp" ||
        event.key === "Home" ||
        (event.key === " " && event.shiftKey)
      ) {
        scrollIntentDirRef.current = "up";
        inputHandlersRef.current.stopFollowing();
      } else if (event.key === "PageDown" || event.key === "ArrowDown" || event.key === "End") {
        scrollIntentDirRef.current = "down";
      } else if (toLatestKey(event)) {
        event.preventDefault();
        inputHandlersRef.current.jumpToLatest(false, "smooth");
      }
    };
    el.addEventListener("wheel", onNativeWheel, { passive: true });
    el.addEventListener("pointerdown", onPointerDown, { passive: true });
    el.addEventListener("keydown", onKeyDown);
    return () => {
      el.removeEventListener("wheel", onNativeWheel);
      el.removeEventListener("pointerdown", onPointerDown);
      el.removeEventListener("keydown", onKeyDown);
      stopFade();
      gutterReleaseRef.current = undefined;
      gutter?.remove();
      removePassThrough?.();
      glide.remove();
      if (wheelGlideRef.current === glide) wheelGlideRef.current = undefined;
    };
  }, []);

  useEffect(() => () => gutterReleaseRef.current?.(), [sessionId]);
  useEffect(() => () => stopReadingAloud(), [sessionId]);
  useLayoutEffect(() => (scroller.current ? keepTabOnScreen(scroller.current) : undefined), []);
  useLayoutEffect(() => endOffscreenMotion(scroller.current), []);

  const onJumpLatest = useCallback(
    (focused: boolean) => {
      const asks = needsYou?.count ?? 0;
      const here = asks - (needsYou?.elsewhere ?? 0);
      const shouldScroll = asks === 0 || (behind && here > 0);
      if (shouldScroll) jumpToLatest(focused, "smooth");
      if (needsYou && asks > 0) needsYou.next(shouldScroll);
    },
    [needsYou, behind, jumpToLatest],
  );

  // Imperative row scrolling helper used by Prompt Rail, Find, Reveal, and `placeNow`.
  const scrollToRowById = useCallback(
    (rowId: string, offsetFromTop?: number, behavior: ScrollBehavior = "auto"): boolean => {
      const idx = rowIndexOf(rows, rowId);
      if (idx === undefined) return false;
      wheelGlideRef.current?.stop();
      if (scroller.current) stopScroll(scroller.current);
      stopFollowing();
      if (offsetFromTop !== undefined) {
        const offsetInfo = virtualApi.getOffsetForIndex(idx, "start");
        const start = offsetInfo ? offsetInfo[0] : (virtualApi.getMeasurements()[idx]?.start ?? 0);
        const target = Math.max(0, start - offsetFromTop);
        virtualApi.scrollToOffset(target, { behavior });
      } else {
        virtualApi.scrollToIndex(idx, { align: "center", behavior });
      }
      return true;
    },
    [rows, stopFollowing, virtualApi],
  );

  // Prompt rail mover (`ThreadMinimap` -> `TranscriptMover`).
  const mover = useMemo<TranscriptMover>(
    () => ({
      toRow(rowId, under, ride, drawn) {
        railDrawnRef.current = undefined;
        const ok = scrollToRowById(rowId, under, ride ? "smooth" : "auto");
        if (!ok) return false;
        if (drawn) {
          const host = thread.current;
          const node = host?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(rowId)}"]`);
          if (node) drawn(node);
          else railDrawnRef.current = { rowId, run: drawn };
        }
        return true;
      },
    }),
    [scrollToRowById],
  );

  // Deliver deferred rail-landing highlight callback once the jumped-to row mounts.
  useLayoutEffect(() => {
    const waits = railDrawnRef.current;
    if (!waits) return;
    const host = thread.current;
    const node = host?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(waits.rowId)}"]`);
    if (!node) return;
    railDrawnRef.current = undefined;
    waits.run(node);
  }, [virtualItems]);

  // Expose imperative handles (`anchorNow`, `inViewNow`, `placeNow`) and `onJumpShownChange`.
  useEffect(() => {
    if (!anchorNow) return;
    fillRef(anchorNow, () => (followingRef.current ? null : currentAnchor()));
    return () => fillRef(anchorNow, undefined);
  }, [anchorNow, currentAnchor]);

  useEffect(() => {
    if (!inViewNow) return;
    fillRef(inViewNow, () => {
      const items = virtualApi.getVirtualItems();
      if (items.length === 0) return null;
      const curRows = rowsRef.current;
      const ids: string[] = [];
      for (const item of items) {
        const row = curRows[item.index];
        if (row) ids.push(row.id);
      }
      return ids.length > 0 ? ids : null;
    });
    return () => fillRef(inViewNow, undefined);
  }, [inViewNow, virtualApi]);

  useImperativeHandle(
    placeNow,
    () => (rowId: string | null) => {
      if (rowId === null) {
        jumpToLatest(false, "auto");
        return true;
      }
      return scrollToRowById(rowId, undefined, "auto");
    },
    [jumpToLatest, scrollToRowById],
  );

  const jumpVisible = jumpButton && behind;
  useLayoutEffect(() => {
    onJumpShownChange?.(jumpVisible);
  }, [onJumpShownChange, jumpVisible]);
  const jumpShownReport = useRef(onJumpShownChange);
  useLayoutEffect(() => {
    jumpShownReport.current = onJumpShownChange;
  });
  useLayoutEffect(() => () => jumpShownReport.current?.(false), []);

  // Keyboard roving tab stop over rows.
  const [activeRowId, setActiveRowId] = useState<string | undefined>(undefined);

  const handleRowFocus = useCallback((id: string) => setActiveRowId(id), []);
  const handleRowKeyDown = useCallback(
    (index: number, event: React.KeyboardEvent<HTMLElement>) => {
      if (event.key === "ArrowUp" && index > 0) {
        event.preventDefault();
        const target = rows[index - 1];
        if (target) {
          setActiveRowId(target.id);
          scrollToRowById(target.id, undefined, "auto");
        }
      } else if (event.key === "ArrowDown" && index + 1 < rows.length) {
        event.preventDefault();
        const target = rows[index + 1];
        if (target) {
          setActiveRowId(target.id);
          scrollToRowById(target.id, undefined, "auto");
        }
      } else if (toLatestKey(event)) {
        event.preventDefault();
        jumpToLatest(false, "smooth");
      }
    },
    [rows, scrollToRowById, jumpToLatest],
  );

  // Find in Chat highlighting and match reveal.
  const activeMatch = find?.open && find.query ? find.matches[find.active] : undefined;
  const activeFindIdx = activeMatch ? findRowIndex(rows, activeMatch.rowId) : -1;
  const activeFindRow = activeFindIdx >= 0 ? rows[activeFindIdx] : undefined;
  const activeHighlight = useMemo(
    () =>
      activeMatch && activeFindRow
        ? {
            rowId: findMemberRowId(activeFindRow, activeMatch.rowId) ?? activeFindRow.id,
            card: activeFindRow.ended === true,
            occurrence: activeMatch.occurrence,
          }
        : undefined,
    [activeMatch, activeFindRow],
  );

  const repaintFind = useCallback(() => {
    const host = thread.current;
    if (!host || !find?.open || !find.query) return;
    paintFindHighlights(host, find.query, activeHighlight);
  }, [find, activeHighlight]);

  const findReveal: FindRevealTarget | undefined = useMemo(() => {
    if (!find?.open || !find.query || !activeMatch || !activeFindRow) return undefined;
    const memberRowId = findMemberRowId(activeFindRow, activeMatch.rowId);
    return {
      rowId: activeFindRow.id,
      card: activeFindRow.ended === true,
      needle: foldFind(find.query),
      repaint: repaintFind,
      ...(memberRowId ? { matchRowId: memberRowId } : {}),
    };
  }, [find, activeMatch, activeFindRow, repaintFind]);

  const countReveal: FindRevealTarget | undefined = useMemo(() => {
    if (!reveal) return undefined;
    return {
      rowId: reveal.rowId,
      card: false,
      needle: "",
      repaint: NOOP,
      toolId: reveal.toolId,
    };
  }, [reveal]);

  const lastFindKeyRef = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    const host = thread.current;
    if (!host) return;
    if (!find?.open || !find.query) {
      clearFindHighlights();
      lastFindKeyRef.current = undefined;
      return;
    }
    paintFindHighlights(host, find.query, activeHighlight);
    const activeKey = activeMatch ? `${activeMatch.rowId}:${activeMatch.occurrence}:${find.active}` : undefined;
    if (activeKey && activeKey !== lastFindKeyRef.current && activeFindIdx >= 0) {
      lastFindKeyRef.current = activeKey;
      stopFollowing();
      virtualApi.scrollToIndex(activeFindIdx, { align: "center", behavior: "auto" });
    }
  }, [
    find?.open,
    find?.query,
    find?.active,
    activeMatch,
    activeFindIdx,
    activeHighlight,
    virtualItems,
    stopFollowing,
    virtualApi,
  ]);

  // Explicit row reveal (`?message=` link, running count, unread return).
  const lastRevealKeyRef = useRef<number | undefined>(undefined);
  useLayoutEffect(() => {
    if (!reveal || reveal.key === lastRevealKeyRef.current) return;
    if (scrollToRowById(reveal.rowId, Math.round(box.height / 3), "smooth")) {
      lastRevealKeyRef.current = reveal.key;
    }
  }, [reveal, scrollToRowById, box.height]);

  // Unread divider ("New since you looked") + layout watch + hover turn pointer.
  useListLayoutWatch(scroller, { rows, working });
  const since = useListSince({ rows, sessionId, sinceKey, working, following });
  const mountedRanges = useMemo(
    () => (released ? NO_RANGES : rangesOfVirtualItems(virtualItems)),
    [released, virtualItems],
  );
  const mountedWindow = useMemo(
    () =>
      mountedRanges.length > 0
        ? { first: mountedRanges[0]!.first, last: mountedRanges[mountedRanges.length - 1]!.last }
        : { first: 0, last: 0 },
    [mountedRanges],
  );
  const pointAt = useTurnPointer(thread, rows, mountedWindow);
  const floatsOverTop = corner !== undefined || (sinceKey !== undefined && onJumpToSince !== undefined);
  const clearTop = useClearTop(scroller, floatsOverTop, topInset);

  // Row frames & memoization caches.
  const rowRepositories = useRowRepositories(rows, githubRepository, fallbackRepository);
  const scopeAt = useMemo(
    () => (index: number) => references.scopeOf(turnOpener(references.cache, rows, index)),
    [rows, references],
  );
  const retryTarget = useRetryTarget(rows);
  const finalFooter = useMemo(() => finalFooterId(rows), [rows]);
  const [rowFrameCache] = useState(() => new RowFrameCache());

  const [sources] = useState<RowFrameSources>(() => ({
    entering: { current: new Set<string>() },
    loadFade: new LoadFadeWindow(),
    older: new OlderRowFade(() => null),
  }));
  const [rowsChangeBox] = useState<{ current: RowsChange | undefined }>(() => ({ current: undefined }));
  const sentPromptIds = useSentPrompts(rows, sends, switched);
  const frameKey = sessionId ?? "chat";

  const runDisclosure = useCallback((_rowId: string, change: () => void) => {
    change();
  }, []);

  const handleToggleActivity = useCallback(
    (id: string) => {
      onToggleActivity?.(id);
    },
    [onToggleActivity],
  );

  const tabStopId = activeRowId ?? rows[mountedWindow.first]?.id;

  const scrollTopNow = virtualizer.scrollOffset ?? 0;
  const renderScroll = useMemo(() => ({ top: scrollTopNow }), [scrollTopNow]);

  const rowFrames = (
    <RowFramesLayer
      cache={rowFrameCache}
      sources={sources}
      view={{
        rows,
        mountedRanges,
        skipSettledRows: false,
        settledBefore: 0,
        geometry: placedLayout.geometry,
        viewTop: scrollTopNow - contentStart,
        viewHeight: 0,
        enterViewHeight: following ? 0 : box.height,
        shelfAbove: -Infinity,
        frameKey,
        registry,
        setSizeRef: setSizeBox.setSize,
        rowWidth,
        expanded,
        observer: undefined,
        measureRef: virtualApi.measureElement,
        queueDrawn: NOOP_QUEUE_DRAWN,
        sentPromptIds,
        enters: false,
        onEntered: NOOP,
        loadFades: false,
        onLoadFaded: NOOP,
        onOlderShown: NOOP,
        activeRowId,
        selectedRows: NO_INDICES,
        tabStopId,
        finalFooter,
        onFocus: handleRowFocus,
        onRowKeyDown: handleRowKeyDown,
        onToggleActivity: handleToggleActivity,
        onLoadFold,
        onOpenDiff,
        streams,
        sessionId,
        githubRepository,
        rowRepositories,
        scopeAt,
      }}
    />
  );

  const height = box.height;
  const dockSpace = stack.space;
  const restingSpace = useRestingDock(height, sessionId, dock, dockSpace);

  return (
    <ListShell
      readOnly={readOnly}
      retryTarget={retryTarget}
      livePulse={livePulse}
      runDisclosure={runDisclosure}
      ref={scroller}
      slimFollow
      liveLineMounted={mountedIndexOf(rows, mountedRanges, LIVE_THINKING) >= 0}
      onAnchor={onAnchor}
      t={t}
      onScroll={handleScroll}
      onWheel={NOOP}
      pendingScroll={pendingScroll}
      renderScroll={renderScroll}
      origin={0}
      renderFollowing={following}
      jumpButton={jumpButton}
      behind={behind}
      dockSpace={dockSpace}
      corner={corner}
      dockHoles={stack.holes}
      topInset={topInset}
      showMinimap={showMinimap}
      rows={rows}
      layout={placedLayout}
      height={height}
      rowsChange={rowsChangeBox}
      earlier={earlier}
      canLoadNewer={canLoadNewer}
      canLoadOlder={canLoadOlder}
      footRoom={0}
      openHeld={false}
      loading={loading}
      later={later}
      promptCount={promptCount}
      loadThrough={loadThrough}
      loadPromptIndex={loadPromptIndex}
      loadTurnPreview={loadTurnPreview}
      sessionId={sessionId}
      room={baseBottomPadding}
      railBox={{
        height: height - topInset,
        foot: height - topInset - (restingSpace || dockSpace),
        live: height - topInset - dockSpace,
      }}
      paneWidth={box.paneWidth}
      width={box.width}
      minimapPlaced={minimapPlaced}
      mover={mover}
      endReserve={endReserve}
      find={find}
      countReveal={countReveal}
      findReveal={findReveal}
      lane={box.lane}
      lift={0}
      standIns={NO_RANGES}
      frameKey={frameKey}
      thread={thread}
      pointAt={pointAt}
      rowFrames={rowFrames}
      afterLatest={afterLatest}
      dockHeight={stack.height}
      sinceKey={sinceKey}
      onJumpToSince={onJumpToSince}
      sinceRow={since.sinceRow}
      clearTop={clearTop}
      sinceIndex={since.sinceIndex}
      jumpUp={false}
      upShown={false}
      jumpBackHeld={false}
      pressUp={NOOP}
      working={working}
      onJumpLatest={onJumpLatest}
      needsYou={needsYou}
    />
  );
}
