// Native-scrolling chat transcript powered by @tanstack/react-virtual (chat end-anchoring mode)
// and shadcn MessageScroller interaction rules:
//   - Normal scroll container (overflow-y: auto, overscroll-behavior-y: contain) with normal item order
//   - Zero Pretext / zero OffscreenCanvas measurement: cheap pure-JS initial size estimates refined
//     natively via TanStack Virtual's shared ResizeObserver (`measureElement`)
//   - `anchorTo: "end"` keeps prepended older history rock-steady and tracks streaming bottom growth
//     when pinned at the live edge without fighting native momentum
//   - User-intent-first following: wheel up (accumulated across slow trackpad pauses/horizontal drift),
//     scrollbar drag, scroll-up keys, text selection, or an explicit message jump release following
//     immediately; scrolling back down to the live edge or pressing Jump to latest re-engages it
//   - Turn anchoring on send: anchors the newly sent prompt near the top with a peek of the previous
//     turn above it (`SCROLL_PREVIOUS_ITEM_PEEK`) and lets the answer stream downward into open space
//     until it fills the viewport and hands off to live-edge follow
//   - First-commit target projection + `data-pending-scroll` prevent top->bottom flashes and avoid
//     mounting stale top rows on open or chat switch

import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { observeElementsResize } from "../../../ui/sharedResizeObserver";
import React, { useCallback, useEffect, useImperativeHandle, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { pageAway } from "../../shared/pageReveal";
import {
  type TurnEndCapture,
  type TurnEndFold,
  captureTurnEnd,
  endsTurn,
  playTurnEnd,
  settleTurnEnd,
} from "../conversation/turnEndFold";
import { BeforeCommit } from "./BeforeCommit";
import type { TurnRows } from "./useListFolds";
import { type VirtualItem } from "@tanstack/react-virtual";
import { type LayoutGeometry } from "../conversationGeometry";
import { experimentArm } from "../../../experiments/experiment";
import { followShownScrollerFade, SHOWN_INK_PROPERTIES } from "../../../scrollers";
import { MOTION_MS, MOTION_SEND_MS } from "../../../motion/scale.generated";
import { bezierAt } from "../../../ui/cubicBezier";
import { motionMode } from "../../../ui/motion/motionMode";
import { motionToken } from "../../../ui/motion/motionTokens";
import { keepTabOnScreen } from "../../../ui/tabReach";
import { trailingTimer, type TrailingTimer } from "../../../ui/trailingTimer";
import { useChatVirtualizer, type ItemEstimateInvalidation } from "../../../ui/useChatVirtualizer";
import { cssEscape } from "../../../cssEscape";
import { holdWebSwap } from "../../../pages/shared/webSwap";
import { useChatDisplay, useSendScrollsToTop } from "../chatDisplay";
import { minimapReserve } from "../chatMinimap/paint";
import { chatColumnOf, useChatSizing } from "../chatWidth";
import { useComposerSettings } from "../composerSettings";
import { turnOpener } from "../conversation/bareReferences";
import { cssTimeMs, foldMs } from "../conversation/fold";
import {
  ANCHORED_COLLAPSE_EVENT,
  FOLD_DRAW_WAIT_MS,
  FOLD_HOLD_MIN_MS,
  FOLD_SETTLE_MS,
  atFoldBottom,
  foldToggleAt,
  opensBody,
} from "../conversation/foldAnchor";
import { installGutterSelect } from "../conversation/gutterSelect";
import { isRegroupHold } from "../conversation/keepOpenedLineModel";
import { keptPrefix } from "../conversation/prefixFlatMap";
import { endOffscreenMotion } from "../conversation/offscreenMotion";
import { stopReadingAloud } from "../conversation/readAloud";
import { RowFrameCache } from "../conversation/rowFrameCache";
import { writeScrollBy, writeScrollTop } from "../conversation/scrollController";
import { noteSendFromLatest } from "../conversation/sendMorph";
import { thumbMotion } from "../conversation/thumbMotion.experiment";
import { LIVE_THINKING } from "../conversation/turns";
import { deliberateClick } from "../conversation/useAnchoredCollapse";
import { useBesideStack } from "../conversation/useBesideStack";
import { attachUserScrollIntent, USER_SCROLL_INTENT_MS, userScrollIntent } from "../conversation/userScroll";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { editableTarget, wheelScrollsDown, wheelScrollsUp } from "../conversation/wheelChain";
import { noteTranscriptMount } from "../flickerLog";
import { fillRef } from "../heldFlag";
import { useT } from "../i18n";
import { type AcpmuxRow, type PlacedLayout, finalFooterId, restRoom, rowFrameKey, transcriptRowWidth } from "../model";
import { acpmuxPerf } from "../perf";
import { useCountedRender } from "../perfRender";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import { shouldScrollToBottomAfterSend } from "../sendScrollSetting";
import { TRAY_GHOST } from "../subagents/trayMotionModel";
import { noteReaderScroll } from "../summary/heldWhileScrolling";
import { JUMP_CURVE, jumpGlideStart } from "../threadMinimap/model";
import { holdMomentum, installMomentumHold } from "../threadMinimap/momentumHold";
import { railOwnsWheel } from "../threadMinimap/railWheel";
import { animateScroll, stopScroll } from "../threadMinimap/scrollMotion";
import { type TranscriptMover } from "../threadMinimap/transcriptMover";
import { drawnHeightFromEntry, drawnHeightOf, type QueueDrawn } from "../transcript/drawnHeight";
import { type TranscriptReferences } from "../transcript/references";
import { THREAD_TOP } from "../transcript/RowFrame";
import { drawRowFrames, type RowFrameSources } from "../transcript/rowFrames";
import { mountedIndexOf } from "../transcript/rowIndex";
import { scrollerHandlesLatestArrowDown, toLatestKey } from "../transcript/rowKeys";
import { restingAnchor, type ScrollAnchor } from "../transcript/scrollAnchors";
import { paintSoftEdges } from "../transcript/softEdges";
import { drawTranscriptShell, type TranscriptShellDeps } from "../transcript/transcriptShell";
import { useHiddenRelease } from "../transcript/useHiddenRelease";
import { useLiveRows } from "../transcript/useLiveRows";
import { TRANSCRIPT_ROW } from "../transcriptSelectors";
import { useRestingDock } from "../useRestingDock";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { installWheelGlide } from "../wheelGlide";
import { installDockWheelHold, installWheelPassThrough, wheelPixels } from "../wheelPassThrough";
import { type ListGlide } from "./listEngine";
import { ListEstimator } from "./listEstimate";
import { LIVE_RESIZE_MS } from "../conversation/liveResizeStep";
import { useTranscriptView } from "../conversation/transcriptView";
import { disclosureRevision } from "../conversation/disclosureStore";
import { setSessionKeepThoughts, useKeepThoughtsContext, viewChat } from "../conversation/transcriptDisclosureModel";
import { jumpGlide } from "./listGlide";
import { OlderAsk } from "./listOlderAsk";
import { pageScrollQuiet } from "../scrollQuiet";
import {
  type CommittedRow,
  type PreCommitAnchor,
  captureCommittedRows,
  capturePreCommitAnchor,
  computeRelativeAnchorTarget,
  resolvePreCommitCandidate,
} from "./prependAnchor";
import { ReservePlanner } from "./reservePlanner";
import { useListArrivals } from "./useListArrivals";
import { KeepFrom, SeenRows, unloadedTurns } from "./useListClient";
import { useListJumpUp, useListSince } from "./useListJumpUp";
import { useListKeptLayouts } from "./useListKeptLayouts";
import { useCommittedEvent } from "../useCommittedEvent";
import { useListKeys } from "./useListKeys";
import { useListLayoutWatch } from "./useListLayoutWatch";
import { useListOpenHold } from "./useListOpenHold";
import { useListFind, useListReveal } from "./useListReveal";
import { useCopyDock, useTrayToggle } from "./useListStack";
import { useClearTop, useListBox, useListDock, useQueued, useRetryTarget } from "./useListView";
import { TAIL_ROOM_QUIET_MS } from "./listTailRoom";
import { playRoomGiven } from "./useListTailRoom";
import {
  type SendTopState,
  StackRoomTracker,
  TailRoomTracker,
  computeFootRoom,
  computeLiveTailRoom,
  computeSendTopPlan,
  didTakeSession,
  geometryFromMeasurements,
  isSameSendTopPrompt,
  reconcileClampedScrollTop,
  snapshotGeometryFromMeasurements,
} from "./tanStackRooms";
import { TRANSCRIPT_ROW } from "../transcriptSelectors";
import { useSentPrompts } from "./useSentPrompts";
import { useTurnPointer } from "./useTurnPointer";
import { VirtualListAdapter } from "./virtualAdapter";
import { scrollWarmWindow, type RowWindow } from "./listPlacement";

const NO_RANGES: readonly { first: number; last: number }[] = [];
const EMPTY_GAPS = new Float64Array(0);
const NOOP = () => {};
const NOOP_QUEUE_DRAWN: QueueDrawn = () => NOOP;

/// Distance from the bottom considered "at the live edge" by TanStack Virtual's end-anchoring.
const FOLLOW_END_THRESHOLD = 64;
/// Allow fractional scroll offsets when deciding whether the reader has reached the end.
const REACHED_END_TOLERANCE = 1;
/// Near-end hysteresis for the Jump to latest pill and interrupted jump animations.
const NEAR_END_THRESHOLD = 20;
/// Distance from the bottom before showing the Jump to latest pill.
const BEHIND_THRESHOLD = 80;
/// Pre-fetch newer history when scrolling down within this many viewports of the bottom edge.
const NEWER_PREFETCH_VIEWPORTS = 2.5;
const NEWER_PREFETCH_MIN_PX = 1600;
/// Rest debounce before reporting a settled scroll anchor to the host.
const ANCHOR_REST_MS = 400;
/// Accumulated net upward wheel travel (px) required to break live-edge following.
/// Strictly above 2 px so alternating trackpad settle nudges (`-2, +2, -1, +3`) stay followed,
/// while slow multi-step scroll-up (`3 x -2 = 6px`) with pauses or horizontal drift always breaks.
const WHEEL_BREAK_PX = 4;
/// A pause in the reader's upward scroll events this long ends the gesture whose travel counts toward
/// WHEEL_BREAK_PX (trackpad and fling frames come every 8 to 16 ms; a busy main thread delays them more).
const UP_SCROLL_GESTURE_MS = 250;
/// Overscan rows above and below the viewport (keeps mounted DOM lean while preventing scroll blanks).
const OVERSCAN = 6;
/// On default tail open of long chats, lex exact Markdown estimates only for rows within this
/// distance of the bottom (matching `VirtualTranscript.tsx`'s `(HISTORY_VIEWPORTS + 2) * 600`);
/// older offscreen rows use cheap fallbacks on frame 1 so initial paint skips offscreen Markdown
/// lexing, and refine after paint so scroll-anchor coordinates stay exact.
const ROUGH_ABOVE_PX = 3600;
/// Sentinel distinct from `undefined` so a transcript opened without `sessionId` still completes
/// its initial positioning pass and clears `data-pending-scroll`.
const UNPOSITIONED = Symbol("unpositioned");

type RowGlide = Pick<ListGlide, "ms" | "curve"> & { viewports?: number };
type RailDrawn = { rowId: string; run: (row: HTMLElement) => void };

/// Remembers each session's most recently sent prompt so switching chats and returning preserves
/// the pure geometric last-turn viewport floor without unexpected layout shifts (capped to 64).
const SESSION_TURN_ANCHOR_LIMIT = 64;
const sessionTurnAnchors = new Map<string, string>();
function rememberSessionTurnAnchor(sessionId: string | undefined, rowId: string) {
  if (!sessionId) return;
  sessionTurnAnchors.delete(sessionId);
  sessionTurnAnchors.set(sessionId, rowId);
  if (sessionTurnAnchors.size > SESSION_TURN_ANCHOR_LIMIT) {
    const oldest = sessionTurnAnchors.keys().next().value;
    if (oldest !== undefined) sessionTurnAnchors.delete(oldest);
  }
}

/// Window within which a browser `scroll` event matching a recent programmatic write counts as our own echo.
/// Uses `MOTION_MS.large` (240 ms) so heavy cold-open frames do not falsely disengage follow.
const OWN_WRITE_MS = MOTION_MS.large;
/// Brief settle window after landing an `openAt` anchor with `offset > 0` so first measurement of
/// a tall row keeps the row's top at `openAt.offset` instead of anchoring its bottom (cancelled on input).
const OPEN_AT_SETTLE_MS = MOTION_MS.large;
/// How long a reopened chat waits, drawn out of sight, for the page holding its kept place (`openAt`
/// with a `seq` whose row is not among the rows yet) before it opens at its newest message instead.
const OPEN_AT_WAIT_MS = 1_500;
/// Window during a pane/window resize while re-measure passes settle around the saved reading anchor.
const RESIZE_SETTLE_MS = MOTION_MS.large;
const sendClockMs = (node: HTMLElement) => cssTimeMs(motionToken(node, "--agent-motion-send")) ?? MOTION_SEND_MS;
const runThen = (fn: () => void, after: () => void) => {
  try {
    fn();
  } finally {
    after();
  }
};

/// Tracks a monotonic structural key version for `useChatVirtualizer` in O(changed suffix) via
/// `keptPrefix`, so tail-only streamed tokens keep `getItemKey` stable while any mid-list ID swap,
/// prepend, append, trim, or session switch bumps the version immediately.
class RowKeyVersionTracker {
  private sessionId: string | undefined;
  private prevRows: readonly AcpmuxRow[] = [];
  private version = 0;

  versionOf(sessionId: string | undefined, rows: readonly AcpmuxRow[]): number {
    const prev = this.prevRows;
    let changed = this.sessionId !== sessionId || prev.length !== rows.length;
    if (!changed && prev !== rows) {
      const start = keptPrefix(prev, rows);
      for (let i = start; i < rows.length; i += 1) {
        if (rowFrameKey(prev[i]!) !== rowFrameKey(rows[i]!)) {
          changed = true;
          break;
        }
      }
    }
    this.sessionId = sessionId;
    this.prevRows = rows;
    if (changed) this.version += 1;
    return this.version;
  }
}

/// Finds changed stable-key rows whose JS height or gap estimate changed while offscreen.
/// Same-length edits refresh uncached estimates and evict stale body measurements; same-session
/// tail appends/truncations also evict any offscreen row in the shared prefix whose body estimate
/// changed (e.g. a previously measured tool call updating in the same commit a new row appends),
/// while leaving gap-only changes to `GapSyncHolder` so real DOM heights are preserved.
class RowSizeChangeTracker {
  private sessionId: string | undefined;
  private prevRows: readonly AcpmuxRow[] = [];
  private prevHeights: Float64Array<ArrayBufferLike> = new Float64Array(0);
  private prevGaps: Float64Array<ArrayBufferLike> = new Float64Array(0);
  private prevRough = false;
  private readonly none: readonly ItemEstimateInvalidation[] = [];

  changesOf(
    sessionId: string | undefined,
    rows: readonly AcpmuxRow[],
    heights: Float64Array,
    gaps: Float64Array,
    rough: boolean | undefined,
  ): readonly ItemEstimateInvalidation[] {
    const previousRows = this.prevRows;
    const previousHeights = this.prevHeights;
    const previousGaps = this.prevGaps;
    const sameSession = this.sessionId === sessionId;
    const sameLength = previousRows.length === rows.length;
    const roughChanged = this.prevRough !== Boolean(rough);
    const shared = Math.min(previousRows.length, rows.length);
    let changes: ItemEstimateInvalidation[] | undefined;

    if (sameSession && shared > 0 && (previousRows !== rows || roughChanged)) {
      const start = roughChanged ? 0 : keptPrefix(previousRows, rows);
      let structural = false;
      const scanStart = Math.max(0, start - 1);
      for (let index = scanStart; index < shared; index += 1) {
        if (rowFrameKey(previousRows[index]!) !== rowFrameKey(rows[index]!)) {
          structural = true;
          break;
        }
        const heightChanged = heights[index]! !== previousHeights[index]!;
        const nextGap = index + 1 < gaps.length ? gaps[index + 1]! : 0;
        const prevGap = index + 1 < previousGaps.length ? previousGaps[index + 1]! : 0;
        const gapChanged = nextGap !== prevGap;
        if (heightChanged || (sameLength && gapChanged)) {
          (changes ??= []).push({ index, evict: heightChanged });
        }
      }
      if (structural) changes = undefined;
    }

    this.sessionId = sessionId;
    this.prevRows = rows;
    this.prevHeights = heights;
    this.prevGaps = gaps;
    this.prevRough = Boolean(rough);
    return changes && changes.length > 0 ? changes : this.none;
  }
}

class OlderAskBox {
  private onRetry: (byReader: boolean, up: boolean) => void = NOOP;
  readonly ask = new OlderAsk(
    {
      now: () => performance.now(),
      frame: (run) => requestAnimationFrame(run),
      timer: (run, ms) => setTimeout(run, ms),
      cancelTimer: (id) => {
        if (id !== undefined) clearTimeout(id as ReturnType<typeof setTimeout>);
      },
    },
    () => this.onRetry(false, false),
  );
  setRetry(fn: (byReader: boolean, up: boolean) => void) {
    this.onRetry = fn;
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
  origin = 0,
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
    origin,
    gaps: estimateGaps,
  };
}

const EMPTY_PLACED_LAYOUT = createVirtualPlacedLayout(0, [], EMPTY_GAPS, EMPTY_GAPS, 0, 0, 0, 0);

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

function mergeMountedRanges(ranges: readonly RowWindow[]): RowWindow[] {
  if (ranges.length <= 1) return ranges.length === 1 ? [{ ...ranges[0]! }] : [];
  const sorted = [...ranges].filter((range) => range.first < range.last).sort((a, b) => a.first - b.first);
  const merged: RowWindow[] = [];
  for (const range of sorted) {
    const previous = merged.at(-1);
    if (previous && range.first <= previous.last) previous.last = Math.max(previous.last, range.last);
    else merged.push({ ...range });
  }
  return merged;
}

/// Projects the initial scroll offset and visible `[first, last)` range directly from the
/// current measurements so a chat open or switch mounts only target-window rows on its first commit.
function projectWindow(
  measurements: readonly VirtualItem[],
  rows: readonly AcpmuxRow[],
  openAt: ScrollAnchor | null | undefined,
  contentStart: number,
  totalSize: number,
  viewHeight: number,
): { offset: number; range: { first: number; last: number }[] } {
  const count = rows.length;
  if (count === 0 || measurements.length === 0) return { offset: 0, range: [] };
  const vh = viewHeight > 0 ? viewHeight : 600;
  let targetOffset = Math.max(0, totalSize - vh);
  if (openAt) {
    const idx = rowIndexOf(rows, openAt.rowId);
    if (idx !== undefined && idx < measurements.length) {
      const rowTop = measurements[idx]!.start - contentStart;
      targetOffset = Math.max(0, Math.min(Math.max(0, totalSize - vh), rowTop + openAt.offset));
    }
  }
  const topEdge = targetOffset;
  const bottomEdge = targetOffset + vh;
  let lo = 0;
  let hi = measurements.length;
  while (lo < hi) {
    const mid = (lo + hi) >>> 1;
    if (measurements[mid]!.end <= topEdge) lo = mid + 1;
    else hi = mid;
  }
  let end = lo;
  while (end < measurements.length && measurements[end]!.start < bottomEdge) end += 1;
  const first = Math.max(0, lo - OVERSCAN);
  const last = Math.min(count, Math.max(lo + 1, end) + OVERSCAN);
  return { offset: targetOffset, range: first < last ? [{ first, last }] : [] };
}

/// Pure-plan / effect-commit tracker for the scroll-ahead warm window so React Compiler compiles
/// `TanStackTranscript` without reading or mutating refs during render.
class ScrollWarmTracker {
  private delta = 0;
  private at = 0;
  private window: RowWindow | undefined;
  private lastScrollTop = 0;

  noteScroll(delta: number, at: number): void {
    this.delta = delta;
    this.at = at;
  }

  plan(
    geometry: LayoutGeometry,
    scrollOffset: number | null | undefined,
    contentStart: number,
    viewHeight: number,
  ): RowWindow | undefined {
    const scrollTop = (scrollOffset ?? this.lastScrollTop) - contentStart;
    const recentDelta = performance.now() - this.at <= 120 ? this.delta : 0;
    return scrollWarmWindow(geometry, scrollTop, viewHeight, recentDelta, this.window);
  }

  commit(next: RowWindow | undefined, scrollTop: number | undefined): void {
    this.window = next;
    if (scrollTop !== undefined) this.lastScrollTop = scrollTop;
  }
}

const EMPTY_COMMITTED_ROWS: readonly CommittedRow[] = [];

type TurnEndState = { capture?: TurnEndCapture; end?: TurnEndFold };
type RecentWrite = { top: number; at: number };

function ensureTurnEnd(ref: { current: TurnEndState | null }): TurnEndState {
  if (!ref.current) ref.current = {};
  return ref.current;
}

function ensureRecentWrites(ref: { current: RecentWrite[] | null }): RecentWrite[] {
  if (!ref.current) ref.current = [];
  return ref.current;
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
    noOlderTurns = false,
    canLoadNewer = false,
    onLoadOlder,
    onLoadNewer,
    onReturnToLatest,
    historyFrom,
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
    dockPending = false,
    queueWithdrawn,
    loading = false,
    coldOpen,
    onColdOpenShown,
    clockOffset = 0,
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
    openAround,
    openAt,
    onAnchor,
    onFollowingAnchor,
    anchorNow,
    placeNow,
    inViewNow,
    onScreenNow,
    promptAuthor,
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
  const released = useHiddenRelease(scroller, undefined, sessionId);
  // A turn's end folds its work into "Worked for" in one motion (conversation/turnEndFold.ts), as the
  // anchored list plays it (useListFolds.tsx): the rows drawn before the commit are read, and the fold
  // plays from them to the rows this commit placed. Without it the ended turn's lines drop in one frame
  // and the rows under them jump up by their height (chat-flow-shift-budget compaction-steer: 40 px).
  const turnEnd = useRef<TurnEndState | null>(null);
  const committedRowsRef = useRef<readonly CommittedRow[]>(EMPTY_COMMITTED_ROWS);
  const preCommitAnchorRef = useRef<PreCommitAnchor | null>(null);
  const preCommitVirtualizerDeltaRef = useRef(0);
  const prevHoldOffsetRef = useRef(0);
  const topInsetRef = useRef(topInset);
  const contentStartRef = useRef(topInset + THREAD_TOP);
  const releasedRef = useRef(released);
  useLayoutEffect(() => {
    releasedRef.current = released;
  });
  const [adapter] = useState(() => new VirtualListAdapter());

  // Viewport geometry and bottom composer/tray stack.
  const box = useListBox(scroller);
  const [boxMeasured, setBoxMeasured] = useState(false);
  const boxMeasuredRef = useRef(false);
  const followingRef = useRef(true);
  const [following, setFollowingState] = useState(true);
  const [behind, setBehind] = useState(false);
  const behindRef = useRef(false);
  const [reservePlanner] = useState(() => new ReservePlanner());
  const [reserveTick, setReserveTick] = useState(0);
  const cancelReserveSettleRef = useRef<(() => void) | undefined>(undefined);
  const markReserveScrolling = useCallback(() => {
    reservePlanner.setScrolling(true);
    if (cancelReserveSettleRef.current !== undefined) return;
    const waitForRest = () => {
      const node = scroller.current;
      if (node && userScrollIntent(node).isHeld()) {
        cancelReserveSettleRef.current = userScrollIntent(node).subscribeQuiet(() => {
          cancelReserveSettleRef.current = undefined;
          const quietNow = pageScrollQuiet();
          if (quietNow?.scrolling()) {
            cancelReserveSettleRef.current = quietNow.afterScroll(waitForRest);
            return;
          }
          if (reservePlanner.setScrolling(false)) setReserveTick((t) => t + 1);
        });
        return;
      }
      const quietNow = pageScrollQuiet();
      if (quietNow?.scrolling()) {
        cancelReserveSettleRef.current = quietNow.afterScroll(waitForRest);
        return;
      }
      cancelReserveSettleRef.current = undefined;
      if (reservePlanner.setScrolling(false)) setReserveTick((t) => t + 1);
    };
    const quiet = pageScrollQuiet();
    if (quiet) {
      cancelReserveSettleRef.current = quiet.afterScroll(waitForRest);
    } else {
      waitForRest();
    }
  }, [reservePlanner]);
  useEffect(
    () => () => {
      cancelReserveSettleRef.current?.();
      cancelReserveSettleRef.current = undefined;
    },
    [],
  );
  // Both `undefined` (parked New Tab) and `""` (harnessSwitch placeholder summary before session/new
  // resolves) represent the same sessionless starting chat.
  const sessionKey = sessionId ?? "";
  const [shownSession, setShownSession] = useState<{
    key: string;
    hadRows: boolean;
    sends: number;
    adopted?: boolean;
  }>({
    key: sessionKey,
    hadRows: rows.length > 0,
    sends,
  });
  const [positionedSession, setPositionedSession] = useState<string | typeof UNPOSITIONED>(UNPOSITIONED);
  const switched = shownSession.key !== sessionKey;
  const tookSession = didTakeSession({
    switched,
    shownSessionKey: shownSession.key,
    shownHadRows: shownSession.hadRows,
    shownSends: shownSession.sends,
    sessionKey,
    positionedIsSessionless: positionedSession === "",
    openAt: Boolean(openAt),
    canLoadOlder,
    canLoadNewer,
    sends,
    rows,
  });
  if (switched || shownSession.hadRows !== rows.length > 0) {
    setShownSession({
      key: sessionKey,
      hadRows: rows.length > 0,
      sends,
      adopted: switched ? tookSession : shownSession.adopted,
    });
  }
  if (tookSession && positionedSession !== sessionKey) {
    setPositionedSession(sessionKey);
  } else if (switched && !tookSession && positionedSession !== UNPOSITIONED) {
    // Switching away (including through an empty/loading session) must clear prior positioning so
    // returning to the previous chat never skips `pendingScroll` or paints at clamped scrollTop=0.
    setPositionedSession(UNPOSITIONED);
  }
  const [frameSession, setFrameSession] = useState({ session: sessionKey, key: sessionKey });
  // Only preserve the sessionless `""` frameKey when a brand-new chat with mounted rows took its
  // assigned sessionId (`tookSession`); otherwise every chat gets its own `sessionKey` prefix so
  // `itemSizeCache` / `measuredKeysRef` heights can never collide and overlap across switches.
  const frameKey =
    frameSession.session === sessionKey || (tookSession && frameSession.session === "") ? frameSession.key : sessionKey;
  if (frameSession.session !== sessionKey) setFrameSession({ session: sessionKey, key: frameKey });

  const [sendTopState, setSendTopState] = useState<SendTopState>({
    session: sessionKey,
    promptId: undefined,
    room: 0,
  });
  const sendTopKey = sendTopState.session ?? "";
  const sendTopSessionMatches = sendTopKey === sessionKey || (tookSession && sendTopKey === "");
  const sendTopRoom = !canLoadNewer && sendTopSessionMatches ? sendTopState.room : 0;
  const sendTopRoomRef = useRef(sendTopRoom);
  if (sendTopKey !== sessionKey) {
    setSendTopState(
      tookSession && sendTopKey === ""
        ? { ...sendTopState, session: sessionKey }
        : { session: sessionKey, promptId: undefined, room: 0 },
    );
  }
  // Temporary tail floor held while a live turn (`working`) has no `sendTopRoom` (e.g. reopened
  // running chat or a running turn taller than one viewport) so collapsing a tool call at/near the
  // bottom never clamps `scrollTop` down. Consumed naturally as streaming rows grow, trimmed when
  // scrolling up, and cleared once the turn finishes (`!working`), on send, or on Jump to latest.
  const [liveTailState, setLiveTailState] = useState<{
    session: string | undefined;
    floor: number;
    room: number;
    settling?: boolean;
  }>({ session: sessionKey, floor: 0, room: 0 });
  const liveTailKey = liveTailState.session ?? "";
  const liveTailSessionMatches = liveTailKey === sessionKey || (tookSession && liveTailKey === "");
  if (
    liveTailKey !== sessionKey ||
    ((!working || canLoadNewer) && (liveTailState.floor !== 0 || liveTailState.room !== 0 || liveTailState.settling))
  ) {
    if (tookSession && liveTailKey === "" && working && !canLoadNewer) {
      setLiveTailState({ ...liveTailState, session: sessionKey });
    } else {
      setLiveTailState({ session: sessionKey, floor: 0, room: 0 });
    }
  }
  const liveTailFloor = working && !canLoadNewer && liveTailSessionMatches ? liveTailState.floor : 0;
  const liveTailRoom = working && !canLoadNewer && sendTopRoom === 0 && liveTailSessionMatches ? liveTailState.room : 0;
  // Running-turn tail room held when bottom rows shrink mid-turn (listTailRoom.ts: e.g. auto-folding
  // Antigravity/Gemini thoughts or collapsing tool steps) so rows above do not drop and bounce back.
  const [tailRoomState, setTailRoomState] = useState<{ session: string | undefined; hold: number }>({
    session: sessionKey,
    hold: 0,
  });
  const tailRoomKey = tailRoomState.session ?? "";
  const tailRoomSessionMatches = tailRoomKey === sessionKey || (tookSession && tailRoomKey === "");
  if (tailRoomKey !== sessionKey || (canLoadNewer && tailRoomState.hold !== 0)) {
    if (tookSession && tailRoomKey === "" && !canLoadNewer) {
      setTailRoomState({ ...tailRoomState, session: sessionKey });
    } else {
      setTailRoomState({ session: sessionKey, hold: 0 });
    }
  }
  const tailRoomHold =
    !canLoadNewer && sendTopRoom === 0 && liveTailRoom === 0 && tailRoomSessionMatches ? tailRoomState.hold : 0;
  const [stackTracker] = useState(() => new StackRoomTracker());
  const [tailTracker] = useState(() => new TailRoomTracker());
  const [stackGrowHint, setStackGrowHint] = useState<{ gen: number; grew: number } | null>(null);
  const [roomTick, setRoomTick] = useState(0);
  const [footLatch, setFootLatch] = useState<{ session: string | undefined; seated: boolean }>({
    session: sessionId,
    seated: false,
  });
  const [footHoldState, setFootHoldState] = useState<{ session: string | undefined; room: number } | null>(null);
  const liveTailFloorRef = useRef(liveTailFloor);
  const liveTailRoomRef = useRef(liveTailRoom);
  const tailRoomRef = useRef(tailRoomHold);
  const stackOpenedRef = useRef(0);
  const liveTailSettleTimerRef = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const workingRef = useRef(working);
  const hasAnchoredTurnRef = useRef(false);
  useLayoutEffect(() => {
    sendTopRoomRef.current = sendTopRoom;
    liveTailFloorRef.current = liveTailFloor;
    liveTailRoomRef.current = liveTailRoom;
    tailRoomRef.current = tailRoomHold;
    workingRef.current = working;
  });
  const [subpixelLift, setSubpixelLift] = useState(0);
  const subpixelLiftRef = useRef(0);
  const applySubpixelLift = useCallback(
    (next: number) => {
      const clamped = Number.isFinite(next) && Math.abs(next) <= 1 ? next : 0;
      subpixelLiftRef.current = clamped;
      const host = thread.current;
      if (host) host.style.top = `${topInset + clamped}px`;
      setSubpixelLift((cur) => (cur === clamped ? cur : clamped));
    },
    [topInset],
  );

  const lastSessionRef = useRef<string>(sessionKey);
  const minimapPlaced = useRef<((top?: number) => void) | undefined>(undefined);
  const positionedSessionRef = useRef<string | typeof UNPOSITIONED>(UNPOSITIONED);
  const settlePassRef = useRef<{ session: string; remaining: number } | null>(null);
  const prevReleasedRef = useRef(released);
  const [layoutReadyTick, setLayoutReadyTick] = useState(0);
  useLayoutEffect(() => {
    boxMeasuredRef.current = boxMeasured;
  });
  const pendingClampRetryRef = useRef<{ sessionId: string | undefined; targetTop: number } | null>(null);
  const clampRetryRafRef = useRef(0);
  const clearClampRetry = useCallback(() => {
    pendingClampRetryRef.current = null;
    if (clampRetryRafRef.current !== 0) {
      cancelAnimationFrame(clampRetryRafRef.current);
      clampRetryRafRef.current = 0;
    }
  }, []);
  const boxHeightRef = useRef(box.height);
  const lastClientSizeRef = useRef({ w: 0, h: 0 });
  const originRef = useRef(0);
  const olderRoomRef = useRef(0);
  const newerRoomRef = useRef(0);
  const holdOffsetRef = useRef(0);
  const draggingThumbRef = useRef(false);
  const resizingUntilRef = useRef(0);
  const resizeRestorePendingRef = useRef(false);
  const openAtSettleUntilRef = useRef(0);
  const readerActedRef = useRef(false);
  const appliedOpenAtRef = useRef<{ sessionId: string | undefined; rowId: string; offset: number } | null>(null);
  // The kept place a reopen waits for (`awaitsOpenAt`); `done` once its read failed or ran out.
  const openAtWaitRef = useRef<{ sessionId: string | undefined; rowId: string; until: number; done: boolean } | null>(
    null,
  );
  const [openAtWaitTick, setOpenAtWaitTick] = useState(0);
  // The read a kept place waits on, without placing again on each render's new callback.
  const openAroundRef = useRef(openAround);
  useLayoutEffect(() => {
    openAroundRef.current = openAround;
  });
  const glideTokenRef = useRef(0);
  const cancelResizeRestore = useCallback(() => {
    resizingUntilRef.current = 0;
    resizeRestorePendingRef.current = false;
  }, []);
  const readingAnchorRef = useRef<{ sessionId: string | undefined; rowId: string; screenY: number } | null>(null);
  const freshSessionlessStart = sessionKey === "" && !openAt && !canLoadOlder && !canLoadNewer;
  const needsPositioning =
    rows.length > 0 && !tookSession && !freshSessionlessStart && (switched || positionedSession !== sessionKey);
  const pendingScroll = needsPositioning;
  const pendingScrollRef = useRef(pendingScroll);
  useLayoutEffect(() => {
    pendingScrollRef.current = pendingScroll;
  });
  useLayoutEffect(() => {
    const el = scroller.current;
    if (!boxMeasured && el && el.clientHeight > 0) {
      boxMeasuredRef.current = true;
      setBoxMeasured(true);
    }
  }, [boxMeasured, box.height, box.width, layoutReadyTick, pendingScroll, released]);

  // Ring of recent programmatic scroll writes + rAF grace so heavy cold-open frames or back-to-back
  // layout writes never misread their own async browser scroll echo as a manual scroll-up.
  const recentWritesRef = useRef<RecentWrite[] | null>(null);
  const writeGracePendingRef = useRef(false);
  const writeGraceRafRef = useRef(0);
  const lastScrollTopRef = useRef(0);
  const [scrollWarmTracker] = useState(() => new ScrollWarmTracker());
  const recordProgrammaticWrite = useCallback((landed: number) => {
    const now = performance.now();
    const ring = ensureRecentWrites(recentWritesRef);
    ring.push({ top: landed, at: now });
    if (ring.length > 8) ring.splice(0, ring.length - 8);
    if (typeof requestAnimationFrame === "function") {
      writeGracePendingRef.current = true;
      if (writeGraceRafRef.current === 0) {
        writeGraceRafRef.current = requestAnimationFrame(() => {
          writeGraceRafRef.current = 0;
          writeGracePendingRef.current = false;
        });
      }
    }
    lastScrollTopRef.current = landed;
  }, []);
  const writeProgrammaticScrollTop = useCallback(
    (node: HTMLElement, target: number, reason: Parameters<typeof writeScrollTop>[2]) => {
      writeScrollTop(node, target, reason);
      const landed = node.scrollTop;
      recordProgrammaticWrite(landed);
      return landed;
    },
    [recordProgrammaticWrite],
  );
  const noteProgrammaticWrite = useCallback(
    (landed: number, delta?: number) => {
      if (delta !== undefined && delta !== 0) {
        preCommitVirtualizerDeltaRef.current += delta;
      }
      recordProgrammaticWrite(landed);
    },
    [recordProgrammaticWrite],
  );

  const [riseView] = useState(() => ({
    follows: () => followingRef.current,
    // The sent turn's floor (`sendTopRoom`): the dock's room comes out of it or goes into it, so the rows
    // stay where they are while it lasts.
    floor: () => sendTopRoomRef.current + liveTailRoomRef.current + tailRoomRef.current,
    moveBy: (delta: number) => {
      const node = scroller.current;
      if (!node || !delta) return 0;
      const before = node.scrollTop;
      const next = Math.max(0, before + delta);
      writeScrollTop(node, next, "lift");
      const landed = node.scrollTop;
      recordProgrammaticWrite(landed);
      return landed - before;
    },
  }));
  const stack = useListDock(dock, scroller, sessionId, props.queueIds, riseView);
  const freezeStackRef = useRef(stack.freeze);
  useLayoutEffect(() => {
    freezeStackRef.current = stack.freeze;
  });
  useBesideStack(dock, scroller, TRAY_GHOST);

  const { scale: chatScale } = useChatSizing();
  const chatLook = useChatDisplay();
  const { attachmentView, scrollToBottomOnSend } = useComposerSettings();
  const endReserve = Math.max(cardReserve, minimapBeside ? minimapReserve(box.width) : 0);
  const rowWidth = transcriptRowWidth(box.width, chatColumnOf(chatLook, chatScale), endReserve);
  const [restExtra] = useState(restRoom);
  const copyDock = useCopyDock(dockPending, restExtra);
  const queued = useQueued(stack, sessionId, props.queueIds);
  const queuedKey = queued.length > 0 ? queued.join("\0") : "";
  const withdrawnKey = queueWithdrawn && queueWithdrawn.length > 0 ? queueWithdrawn.join("\0") : "";

  // Pure-JS initial height and exact spacing-gap estimates (zero Pretext).
  // Skip synchronous Markdown lexing for offscreen rows above the tail on cold open, then refine
  // after first paint so scroll-anchor restoration stays exact.
  const [refinedSession, setRefinedSession] = useState<string | typeof UNPOSITIONED>(UNPOSITIONED);
  if (tookSession && refinedSession === "") setRefinedSession(sessionKey);
  const roughAbove =
    !openAt && refinedSession !== sessionKey && !(tookSession && refinedSession === "") ? ROUGH_ABOVE_PX : undefined;
  const [estimator] = useState(() => new ListEstimator());
  const [resizeSettled, setResizeSettled] = useState(0);
  // The view its rows open by (Normal, Thinking, Verbose) and whether Normal keeps thoughts
  // visible (Gemini / Antigravity): the estimate opens what ToolRun / ToolGroupRow open.
  const view = useTranscriptView(viewChat(sessionId));
  const keepThoughts = useKeepThoughtsContext();
  const estimate = useMemo(() => {
    setSessionKeepThoughts(sessionId, keepThoughts);
    return estimator.estimate(
      rows,
      rowWidth,
      { registry, sessionId, look: chatLook, attachments: attachmentView, view },
      roughAbove,
      { settleToken: resizeSettled },
    );
  }, [
    estimator,
    rows,
    rowWidth,
    registry,
    sessionId,
    chatLook,
    attachmentView,
    view,
    keepThoughts,
    roughAbove,
    resizeSettled,
  ]);
  useEffect(() => {
    if (!estimator.isPartial()) return;
    const timer = setTimeout(() => {
      setResizeSettled((n) => n + 1);
    }, LIVE_RESIZE_MS);
    return () => clearTimeout(timer);
  }, [estimator, estimate, rowWidth]);
  useEffect(() => {
    if (!estimate.rough) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const frame = requestAnimationFrame(() => {
      // Only switch off rough offscreen estimates while still following at the tail; if the reader
      // already scrolled up, keep estimates steady so unmeasured rows above the viewport never jump.
      timer = setTimeout(() => {
        // The scroll-up bench reads each refine (`__cmuxRefineTrace`) and whether it was skipped.
        (globalThis as { __cmuxRefineTrace?: { at: number; following: boolean }[] }).__cmuxRefineTrace?.push({
          at: performance.now(),
          following: followingRef.current,
        });
        if (followingRef.current) setRefinedSession(sessionKey);
      }, 0);
    });
    return () => {
      cancelAnimationFrame(frame);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [estimate.rough, sessionId, sessionKey]);
  useListKeptLayouts(estimator, {
    rows,
    width: rowWidth,
    estimate,
    registry,
    sessionId,
    look: chatLook,
    attachments: attachmentView,
    view,
  });

  // Short-chat open hold and foot-seating parity with AnchoredList.
  const unloaded = useMemo(
    () => unloadedTurns({ rows, canLoadOlder, noOlderTurns, earlier, promptCount }),
    [rows, canLoadOlder, noOlderTurns, earlier, promptCount],
  );
  const openHold = useListOpenHold(scroller, sessionId);
  const restsAtFoot = openHold.restsAtFoot(unloaded);

  // Live refs read by imperative callbacks / ResizeObserver (written in layout effect, never render).
  const estimateGaps = estimate.gaps ?? EMPTY_GAPS;
  const rowsRef = useRef(rows);
  useLayoutEffect(() => {
    rowsRef.current = rows;
  });

  const setSize = String(canLoadOlder ? -1 : rows.length);
  const setSizeRef = useRef(setSize);
  // Rows read the previous count on mount. Update mounted rows after a count change, including
  // the first history load. Streaming updates with the same count leave the mounted window alone.
  useLayoutEffect(() => {
    setSizeRef.current = setSize;
    const threadNode = thread.current;
    if (!threadNode) return;
    for (const node of threadNode.querySelectorAll(`:scope > ${TRANSCRIPT_ROW}`)) {
      if (node.getAttribute("aria-setsize") !== setSize) node.setAttribute("aria-setsize", setSize);
    }
  }, [setSize]);

  const firstGap = rows.length > 0 && estimateGaps.length > 0 ? estimateGaps[0]! : 0;
  const contentStart = topInset + THREAD_TOP;
  const stackStale = stack.space > 0 && !tookSession && stack.chat !== sessionId;
  const stackPlanSpace = stackStale ? Math.max(0, stack.space - stack.tray - stack.notice) : stack.space;
  const stackPlanBase = {
    session: sessionKey,
    tookSession,
    space: stackPlanSpace,
    tray: stackStale ? 0 : stack.tray,
    notice: stackStale ? 0 : stack.notice,
    copy: copyDock,
    card: stack.card,
    queuedKey: stackStale ? "" : queuedKey,
    rows,
    estimateHeights: estimate.heights,
    estimateGaps,
    follows: following,
    running: working,
    restExtra,
    sends,
    withdrawnKey,
    tick: roomTick,
  };
  const preStackRoom = stackTracker.plan({ ...stackPlanBase, growHint: stackGrowHint });
  // Whole px: the dock's space animates through fractions, and a fractional end padding rounds the
  // scroll height up and down frame to frame, so the follow clamp walked the rows by a pixel back and
  // forth while the dock grew or shrank (chat-flow-shift-budget background, 1.5 px at the turn's end).
  // `stackRoom.reach` holds cleared composer lines on send, dequeued queue cards until their row
  // lands, tray/notice room, and scrolled-up room stability (listStackRoom.ts).
  const effectiveDockSpace = preStackRoom.reach ?? Math.max(stackPlanSpace, copyDock);
  const baseBottomPadding = Math.ceil(Math.max(0, effectiveDockSpace + restExtra));

  // Estimated content span (without footRoom) for openHold settling and foot-seating short chats.
  // `estimate.totalHeight` already includes `firstGap` and every row height + inter-row gap (O(1)).
  const estimatedRowsHeight = Math.max(0, estimate.totalHeight - firstGap);

  const rawContentHeight = contentStart + estimate.totalHeight + baseBottomPadding;
  openHold.settle({
    sessionId,
    rowCount: rows.length,
    viewHeight: boxMeasured ? box.height : 0,
    rowsHeight: rawContentHeight,
    olderTurnsToLoad: unloaded !== 0,
    knownUnloaded: unloaded,
    working,
  });

  const footLatched = footLatch.session === sessionId && footLatch.seated;
  if (footLatch.session !== sessionId) {
    setFootLatch({ session: sessionId, seated: false });
  }
  const shouldSeatAtFoot = restsAtFoot || footLatched;
  useLayoutEffect(() => {
    if (
      !openHold.held &&
      restsAtFoot &&
      rows.length > 0 &&
      boxMeasured &&
      box.height > 0 &&
      rawContentHeight < box.height &&
      !footLatched
    ) {
      setFootLatch({ session: sessionId, seated: true });
    }
  }, [openHold.held, restsAtFoot, rows.length, boxMeasured, box.height, rawContentHeight, footLatched, sessionId]);

  // Freeze `footRoom` when a reader expands or collapses a disclosure on a short foot-seated chat so
  // `paddingStart` never shifts rows above the clicked header. Cleared on session switch or send.
  if (
    footHoldState !== null &&
    (footHoldState.session !== sessionId || !shouldSeatAtFoot || box.height <= 0 || rows.length === 0)
  ) {
    setFootHoldState(null);
  }
  const footRoom = computeFootRoom({
    shouldSeatAtFoot,
    sendTopRoom,
    boxHeight: box.height,
    rowCount: rows.length,
    rawContentHeight,
    footHoldRoom: footHoldState !== null && footHoldState.session === sessionId ? footHoldState.room : undefined,
  });
  const footRoomRef = useRef(footRoom);
  useLayoutEffect(() => {
    footRoomRef.current = footRoom;
  });

  // Plan `olderRoomPx` and `newerRoomPx` synchronously before `useChatVirtualizer` runs so cold opens
  // and prepended pages update `rows` and `paddingStart` in one commit without double-subtraction jumps.
  const loadsOlder = canLoadOlder && !noOlderTurns;
  const reservePlan = reservePlanner.plan({
    sessionId: frameKey,
    rows,
    firstGap,
    estimateHeights: estimate.heights,
    estimateGaps,
    estimateTotalHeight: estimate.totalHeight,
    contentStart,
    baseBottomPadding,
    footRoom,
    boxHeight: box.height,
    rowWidth,
    loadsOlder,
    canLoadNewer,
    earlierCount: earlier?.length,
    promptCount,
    openAt,
    pendingScroll,
    tick: reserveTick,
    rowIndexOf,
  });
  const olderRoomPx = reservePlan.older;
  const newerRoomPx = reservePlan.newer;
  const paddingEnd = baseBottomPadding + sendTopRoom + liveTailRoom + tailRoomHold + newerRoomPx;
  const origin = Math.max(olderRoomPx, footRoom);
  const paddingStart = contentStart + origin + firstGap;

  const placedLayoutRef = useRef<PlacedLayout>(EMPTY_PLACED_LAYOUT);
  // Tracks `${frameKey}:${row.id}` -> measurement signature for rows already cached in TanStack
  // Virtual's `itemSizeCache` (bounded strictly under its 1024-entry cap) so warm `return` switches
  // skip redundant `getBoundingClientRect()` passes during initial positioning.
  const measuredKeysRef = useRef<Map<string, string>>(new Map());
  const frameKeyRef = useRef(frameKey);
  const measureSigBase = `${rowWidth}:${chatScale}:${view}:${keepThoughts ? 1 : 0}`;
  const measureSigBaseRef = useRef(measureSigBase);
  useLayoutEffect(() => {
    frameKeyRef.current = frameKey;
    measureSigBaseRef.current = measureSigBase;
  });

  const isCachedRowSizeFresh = useCallback(
    (index: number): boolean => {
      if (index < 0 || index >= rows.length) return false;
      const row = rows[index]!;
      const key = `${frameKey}:${rowFrameKey(row)}`;
      const sig = `${row.version}:${measureSigBaseRef.current}:${disclosureRevision()}`;
      return measuredKeysRef.current.get(key) === sig;
    },
    [frameKey, rows],
  );

  const measureRowElement = useCallback(
    (element: Element, entry?: ResizeObserverEntry): number | undefined => {
      const rawIndex = element.getAttribute("data-index");
      const index = rawIndex !== null ? Number(rawIndex) : -1;
      // Never treat a zero-width / hidden scroller's layout as a real row measurement.
      if (rowWidth <= 0) return undefined;
      // Prefer `drawnHeightFromEntry` when ResizeObserver supplies `borderBoxSize` so measuring a
      // row never forces a synchronous `getBoundingClientRect()` layout (e.g. after `readOffsetIn`
      // commits new virtual rows). Both return undefined when hidden (`display: none`) or skipped;
      // returning `undefined` keeps `delta === 0` in `useChatVirtualizer` so unlaid-out rows never
      // poison `itemSizeCache` with a fallback estimate.
      const drawn = entry ? drawnHeightFromEntry(entry) : drawnHeightOf(element as HTMLElement);
      if (drawn === undefined) {
        const rowId = element.getAttribute("data-row-id");
        if (
          rowId !== null &&
          index >= 0 &&
          rows[index]?.id === rowId &&
          index < placedLayoutRef.current.geometry.count
        ) {
          const prev = placedLayoutRef.current.geometry.heightAt(index);
          if (prev > 0) return prev;
        }
        return undefined;
      }
      if (index >= 0 && index < rows.length) {
        const row = rows[index]!;
        const key = `${frameKey}:${rowFrameKey(row)}`;
        const sig = `${row.version}:${measureSigBase}:${disclosureRevision()}`;
        const cache = measuredKeysRef.current;
        cache.delete(key);
        cache.set(key, sig);
        while (cache.size > 512) {
          const oldest = cache.keys().next().value;
          if (oldest === undefined) break;
          cache.delete(oldest);
        }
      }
      return drawn;
    },
    [frameKey, measureSigBase, rowWidth, rows],
  );

  const estimateRowSize = useCallback(
    (index: number) => (index >= 0 && index < estimate.heights.length ? estimate.heights[index]! : 56),
    [estimate.heights],
  );

  const getRowGap = useCallback(
    (index: number) => (index >= 0 && index + 1 < estimateGaps.length ? estimateGaps[index + 1]! : 0),
    [estimateGaps],
  );

  const getRowKey = useCallback(
    (index: number) => {
      const row = rows[index];
      return `${frameKey}:${row ? rowFrameKey(row) : index}`;
    },
    [frameKey, rows],
  );
  const getScrollElement = useCallback(() => scroller.current, []);

  // Compute initialOffset once for mount so first render starts at the tail (or openAt).
  const [initialOffset] = useState(() => {
    if (rows.length === 0) return 0;
    const vh = box.height > 0 ? box.height : 600;
    if (openAt) {
      const idx = rowIndexOf(rows, openAt.rowId);
      if (idx !== undefined) {
        let top = origin + firstGap;
        for (let i = 0; i < idx; i += 1) {
          top +=
            (i < estimate.heights.length ? estimate.heights[i]! : 56) +
            (i + 1 < estimateGaps.length ? estimateGaps[i + 1]! : 0);
        }
        return Math.max(0, top + openAt.offset);
      }
    }
    return Math.max(0, paddingStart + estimatedRowsHeight + paddingEnd - vh);
  });

  const initialRect = useMemo(() => ({ width: box.width, height: box.height }), [box.width, box.height]);

  const [rowKeyTracker] = useState(() => new RowKeyVersionTracker());
  const itemKeyVersion = rowKeyTracker.versionOf(frameKey, rows);
  const [rowSizeTracker] = useState(() => new RowSizeChangeTracker());
  const itemSizeChanges = rowSizeTracker.changesOf(frameKey, rows, estimate.heights, estimateGaps, estimate.rough);

  const virtualizer = useChatVirtualizer({
    // Keep `count: rows.length` even when `released` is true (hidden tab) so the spacer height
    // and scrollTop stay preserved; `mountedRanges` unmounts row DOM while hidden.
    count: rows.length,
    getScrollElement,
    estimateSize: estimateRowSize,
    getItemKey: getRowKey,
    itemKeyVersion,
    getItemGap: getRowGap,
    itemGapToken: estimateGaps,
    measureElement: measureRowElement,
    isCachedSizeFresh: isCachedRowSizeFresh,
    followOnAppend:
      following && sendTopRoom === 0 && liveTailRoom === 0 && liveTailFloor === 0 && !pendingScroll && !canLoadNewer
        ? "auto"
        : false,
    // Setting `-1` when not following disables TanStack Virtual's `wasAtEnd` resize adjustment so
    // streaming growth near the bottom never pulls the reader back down after follow is released,
    // while keeping `anchorTo: "end"` active for prepend anchoring.
    scrollEndThreshold:
      following && sendTopRoom === 0 && liveTailRoom === 0 && liveTailFloor === 0 && !pendingScroll && !canLoadNewer
        ? FOLLOW_END_THRESHOLD
        : -1,
    overscan: OVERSCAN,
    paddingStart,
    paddingEnd,
    initialOffset,
    initialRect,
    onProgrammaticWrite: noteProgrammaticWrite,
  });

  const virtualItems = virtualizer.virtualItems;
  const virtualMeasurements = virtualizer.measurementsCache;
  const totalSize = virtualizer.totalSize;
  const holdOffset = virtualizer.holdOffset;
  const virtualApi = virtualizer.api;

  // Rebuild offscreen virtualizer positions from updated JS estimates (e.g. cold-open rough->full
  // refinement or offscreen tool-call recalculations) without writing estimates into `itemSizeCache`,
  // so first-time above-fold DOM measurements still compensate cleanly during trackpad scroll.
  useLayoutEffect(() => {
    if (itemSizeChanges.length > 0) virtualApi.invalidateItemEstimates(itemSizeChanges);
  }, [virtualApi, itemSizeChanges]);

  const isCachedRowSizeFreshRef = useRef(isCachedRowSizeFresh);
  const rowWidthRef = useRef(rowWidth);
  useLayoutEffect(() => {
    isCachedRowSizeFreshRef.current = isCachedRowSizeFresh;
    rowWidthRef.current = rowWidth;
  });

  // A tab parked drawn (`pageDrawn(doc) === true` with `document.visibilityState === "hidden"`)
  // keeps rows mounted while hidden; if a row grew while hidden and ResizeObserver was throttled
  // or missed, remeasure only rows whose cached size signature is stale when the tab returns.
  // Warm returns where nothing changed execute 0 DOM layout reads.
  useEffect(() => {
    const el = scroller.current;
    const doc = el?.ownerDocument ?? document;
    const onVisible = () => {
      if (doc.visibilityState !== "visible") return;
      const scrollerEl = scroller.current;
      const threadEl = thread.current;
      if (!scrollerEl || !threadEl || rowWidthRef.current <= 0) return;
      const fresh = isCachedRowSizeFreshRef.current;
      for (const node of threadEl.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)) {
        const rawIndex = node.getAttribute("data-index");
        if (rawIndex === null) continue;
        const index = Number(rawIndex);
        if (!Number.isInteger(index) || index < 0 || index >= rowsRef.current.length) continue;
        if (!virtualApi.hasCachedSize(index) || !fresh(index)) {
          virtualApi.remeasureElement(node);
        }
      }
    };
    doc.addEventListener("visibilitychange", onVisible);
    return () => doc.removeEventListener("visibilitychange", onVisible);
  }, [virtualApi]);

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
        origin,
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
      origin,
    ],
  );
  useLayoutEffect(() => {
    placedLayoutRef.current = placedLayout;
    originRef.current = origin;
    olderRoomRef.current = olderRoomPx;
    newerRoomRef.current = newerRoomPx;
    holdOffsetRef.current = holdOffset;
    boxHeightRef.current = box.height;
    topInsetRef.current = topInset;
    contentStartRef.current = contentStart;
  });

  // Compute mounted ranges: while positioning is pending (initial open or chat switch), project
  // target-window rows directly so the first commit mounts latest/openAt rows, never top rows.
  const mountedPlan = useMemo(() => {
    if (released) {
      return { ranges: NO_RANGES, warm: undefined };
    }
    if (pendingScroll) {
      return {
        ranges: projectWindow(virtualizer.measurementsCache, rows, openAt, contentStart, totalSize, box.height).range,
        warm: undefined,
      };
    }
    const visible = rangesOfVirtualItems(virtualItems);
    const warm = scrollWarmTracker.plan(placedLayout.geometry, virtualizer.scrollOffset, contentStart, box.height);
    return { ranges: warm ? mergeMountedRanges([...visible, warm]) : visible, warm };
  }, [
    released,
    pendingScroll,
    virtualizer.measurementsCache,
    rows,
    openAt,
    contentStart,
    totalSize,
    box.height,
    virtualItems,
    virtualizer.scrollOffset,
    placedLayout,
    scrollWarmTracker,
  ]);
  const mountedRanges = mountedPlan.ranges;
  useLayoutEffect(() => {
    scrollWarmTracker.commit(mountedPlan.warm, lastScrollTopRef.current);
  }, [scrollWarmTracker, mountedPlan.warm]);

  // Refine stack room and running-turn tail room (`listStackRoom.ts` / `listTailRoom.ts`) from
  // measured geometry before callbacks capture `stackTracker` / `tailTracker` so React Compiler
  // sees all render-time reads completed before memoized closures reference them.
  const measureShift = contentStart + holdOffset;
  const measuredGeometry = geometryFromMeasurements(
    rows.length,
    virtualMeasurements,
    estimate.heights,
    estimateGaps,
    measureShift,
  );
  const measuredGrowth = stackTracker.measuredGrowth(sessionKey, tookSession, rows, measuredGeometry);
  const stackRoom = stackTracker.plan({ ...stackPlanBase, rowsGrew: measuredGrowth.grew });
  const measuredBaseBottomPadding = Math.ceil(
    Math.max(0, (stackRoom.reach ?? Math.max(stackPlanSpace, copyDock)) + restExtra),
  );
  if (
    measuredBaseBottomPadding !== baseBottomPadding &&
    (!stackGrowHint ||
      stackGrowHint.gen !== measuredGrowth.gen ||
      Math.abs(stackGrowHint.grew - measuredGrowth.grew) > 0.5)
  ) {
    setStackGrowHint(measuredGrowth);
  }
  const trayView = useMemo(
    () => ({
      trayToggled: (on: boolean) => {
        if (stackTracker.setToggled(on)) setRoomTick((n) => n + 1);
      },
    }),
    [stackTracker, setRoomTick],
  );
  useTrayToggle(dock, trayView);
  const rawPlannedTail =
    !pendingScroll && !released && sendTopRoom === 0 && liveTailRoom === 0 && !canLoadNewer
      ? tailTracker.plan({
          session: sessionKey,
          tookSession,
          rows,
          measurements: virtualMeasurements,
          estimateHeights: estimate.heights,
          estimateGaps,
          shift: measureShift,
          follows: following,
          running: working && !released,
          tick: roomTick,
        })
      : undefined;

  const captureReadingAnchorFromLayout = useCallback(
    (scrollTop: number) => {
      const curRows = rowsRef.current;
      if (curRows.length === 0) return null;
      const placed = placedLayoutRef.current;
      const { geometry } = placed;
      if (geometry.count > 0) {
        const lift = subpixelLiftRef.current;
        // Row DOM rect top relative to scrollerRect.top is:
        //   (topInset + THREAD_TOP + lift + geometry.topAt(i)) - scrollTop.
        // Find the first row whose bottom crosses `topInset + 1` in O(log N) with zero DOM reads
        // so 120Hz scroll events never trigger forced synchronous layout after paintSoftEdges.
        const targetOffset = scrollTop - THREAD_TOP - lift;
        let idx = Math.max(0, Math.min(curRows.length - 1, geometry.upperBoundTop(Math.max(0, targetOffset)) - 1));
        while (idx < curRows.length - 1 && geometry.topAt(idx) + geometry.heightAt(idx) <= targetOffset + 1) {
          idx += 1;
        }
        const row = curRows[idx];
        if (row) {
          return {
            sessionId: lastSessionRef.current,
            rowId: row.id,
            screenY: topInset + THREAD_TOP + lift + geometry.topAt(idx) - scrollTop,
          };
        }
      }
      const anchor = restingAnchor(scrollTop, false, placed, curRows);
      if (!anchor) return null;
      return {
        sessionId: lastSessionRef.current,
        rowId: anchor.rowId,
        screenY: topInset + THREAD_TOP + subpixelLiftRef.current - anchor.offset,
      };
    },
    [topInset],
  );

  const captureReadingAnchor = useCallback(
    (el: HTMLDivElement) => {
      const curRows = rowsRef.current;
      if (curRows.length === 0) return null;
      const host = thread.current;
      const scrollerRect = el.getBoundingClientRect();
      if (host && scrollerRect.height > 0) {
        for (const node of host.querySelectorAll<HTMLElement>(".acpmux-row")) {
          const rowId = node.getAttribute("data-row-id");
          if (!rowId) continue;
          const rect = node.getBoundingClientRect();
          if (rect.height <= 0 && rect.bottom <= rect.top) continue;
          if (rect.bottom > scrollerRect.top + topInset + 1) {
            return { sessionId: lastSessionRef.current, rowId, screenY: rect.top - scrollerRect.top };
          }
        }
      }
      return captureReadingAnchorFromLayout(el.scrollTop);
    },
    [topInset, captureReadingAnchorFromLayout],
  );

  const restoreReadingAnchor = useCallback(
    (el: HTMLDivElement): boolean => {
      const anchor = readingAnchorRef.current;
      if (!anchor || anchor.sessionId !== lastSessionRef.current) return false;
      const idx = rowIndexOf(rowsRef.current, anchor.rowId);
      if (idx === undefined) return false;
      const measurements = virtualApi.getMeasurements();
      const item = idx < measurements.length ? measurements[idx] : undefined;
      if (!item) return false;
      const viewH = el.clientHeight > 0 ? el.clientHeight : boxHeightRef.current;
      const totalH = Math.max(el.scrollHeight, virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight);
      const floor = olderRoomRef.current;
      const ceiling = Math.max(floor, totalH - newerRoomRef.current - viewH);
      const desired = Math.max(
        floor,
        Math.min(ceiling, item.start - holdOffsetRef.current + subpixelLiftRef.current - anchor.screenY),
      );
      if (Math.abs(el.scrollTop - desired) <= 0.5) {
        resizeRestorePendingRef.current = false;
        return true;
      }
      const landed = writeProgrammaticScrollTop(el, desired, "anchor");
      const synced = el.clientHeight > 0 ? landed : desired;
      virtualApi.syncOffset(synced);
      minimapPlaced.current?.(synced);
      resizeRestorePendingRef.current = Math.abs(landed - desired) > 1;
      return true;
    },
    [virtualApi, writeProgrammaticScrollTop],
  );

  // `virtualApi.remeasureMounted()` clears `itemSizeCache` and synchronously re-measures mounted
  // `.acpmux-row` nodes without invoking `flushSync` inside `useLayoutEffect` or triggering
  // estimate->actual scroll jumps during a resize.
  const remeasureMounted = useCallback(() => {
    measuredKeysRef.current.clear();
    const host = thread.current;
    if (!host) {
      virtualApi.measure();
      return;
    }
    virtualApi.remeasureMounted(host.querySelectorAll<HTMLElement>(".acpmux-row"));
  }, [virtualApi]);

  // Re-measure cached row heights when width, font/look, or attachment display changes, and
  // preserve scroll position across horizontal and vertical resizes (pinned to bottom when
  // following, or anchored to the reader's visible row when scrolled up). Never clear cached
  // measurements while hidden/released or at zero width, or row heights collapse back to estimates.
  const prevWidthLookRef = useRef({
    rowWidth,
    boxWidth: box.width,
    boxHeight: box.height,
    boxMeasured: false,
    chatLook,
    chatScale,
    attachmentView,
    registry,
  });
  const pendingRemeasureRef = useRef(false);
  useLayoutEffect(() => {
    const prev = prevWidthLookRef.current;
    const widthChanged = rowWidth > 0 && prev.rowWidth !== rowWidth;
    const hadPriorBox = prev.boxMeasured && prev.boxWidth > 0 && prev.boxHeight > 0;
    const boxChanged =
      (box.width > 0 && prev.boxWidth !== box.width) || (box.height > 0 && prev.boxHeight !== box.height);
    const lookChanged =
      prev.chatLook !== chatLook ||
      prev.chatScale !== chatScale ||
      prev.attachmentView !== attachmentView ||
      prev.registry !== registry;
    const applyResize = (shouldRemeasure: boolean) => {
      const el = scroller.current;
      if (el && el.clientWidth > 0 && el.clientHeight > 0) {
        lastClientSizeRef.current = { w: el.clientWidth, h: el.clientHeight };
      }
      if (
        el &&
        !followingRef.current &&
        !pendingScrollRef.current &&
        rowsRef.current.length > 0 &&
        (!readingAnchorRef.current || readingAnchorRef.current.sessionId !== sessionId)
      ) {
        readingAnchorRef.current = captureReadingAnchor(el);
      }
      if (shouldRemeasure) {
        pendingRemeasureRef.current = false;
        if (reservePlanner.clearMeasured()) setReserveTick((t) => t + 1);
        remeasureMounted();
      }
      if (!el || pendingScrollRef.current || rowsRef.current.length === 0 || el.clientHeight <= 0) return;
      if (followingRef.current && !canLoadNewer) {
        const maxTop = Math.max(
          0,
          Math.max(el.scrollHeight, virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight) - el.clientHeight,
        );
        const landed = writeProgrammaticScrollTop(el, maxTop, "follow");
        virtualApi.syncOffset(landed);
        minimapPlaced.current?.(landed);
      } else if (!followingRef.current && !draggingThumbRef.current && !userScrollIntent(el).isScrollbarDragging()) {
        resizeRestorePendingRef.current = true;
        restoreReadingAnchor(el);
      }
    };
    if (widthChanged || lookChanged || boxChanged || (boxMeasured && !prev.boxMeasured)) {
      prevWidthLookRef.current = {
        rowWidth: rowWidth > 0 ? rowWidth : prev.rowWidth,
        boxWidth: box.width > 0 ? box.width : prev.boxWidth,
        boxHeight: box.height > 0 ? box.height : prev.boxHeight,
        boxMeasured: prev.boxMeasured || boxMeasured,
        chatLook,
        chatScale,
        attachmentView,
        registry,
      };
      // Only arm the resize settle window on a real post-open resize (never initial lastBox -> measured WxH mount).
      if (
        !pendingScrollRef.current &&
        (hadPriorBox || (prev.boxMeasured && prev.rowWidth > 0 && widthChanged) || lookChanged)
      ) {
        resizingUntilRef.current = performance.now() + RESIZE_SETTLE_MS;
      }
      if (released || rowWidth <= 0) {
        if (widthChanged || lookChanged) pendingRemeasureRef.current = true;
      } else if (hadPriorBox || lookChanged || (widthChanged && virtualApi.getCachedSizeCount() > 0)) {
        applyResize(widthChanged || lookChanged);
      }
      return;
    }
    if (pendingRemeasureRef.current && !released && rowWidth > 0) {
      if (!pendingScrollRef.current) resizingUntilRef.current = performance.now() + RESIZE_SETTLE_MS;
      applyResize(true);
    }
  }, [
    reservePlanner,
    remeasureMounted,
    captureReadingAnchor,
    restoreReadingAnchor,
    virtualApi,
    writeProgrammaticScrollTop,
    canLoadNewer,
    sessionId,
    released,
    boxMeasured,
    rowWidth,
    box.width,
    box.height,
    chatLook,
    chatScale,
    attachmentView,
    registry,
  ]);

  // Complete reading-anchor restoration on follow-up layout commits after `remeasureMounted()` updates
  // spacer height during a pane/window resize, or while a tall `openAt` row finishes its first measurement.
  useLayoutEffect(() => {
    if (released || pendingScroll || followingRef.current || rows.length === 0) return;
    const now = performance.now();
    if (!resizeRestorePendingRef.current && now >= resizingUntilRef.current && now >= openAtSettleUntilRef.current)
      return;
    const el = scroller.current;
    if (!el || el.clientHeight <= 0 || draggingThumbRef.current || userScrollIntent(el).isScrollbarDragging()) return;
    restoreReadingAnchor(el);
  }, [released, pendingScroll, rows.length, placedLayout, totalSize, box.width, box.height, restoreReadingAnchor]);

  const currentAnchor = useCallback((): ScrollAnchor | null => {
    const el = scroller.current;
    if (!el || rowsRef.current.length === 0) return null;
    const anchor = restingAnchor(el.scrollTop, followingRef.current, placedLayoutRef.current, rowsRef.current);
    if (!anchor) return null;
    return anchor.offset < 0 ? { rowId: anchor.rowId, offset: 0 } : anchor;
  }, []);

  // Helper to update following state cleanly and notify parent/host hooks.
  const updateFollowing = useCallback(
    (next: boolean, reportAnchor = false) => {
      if (followingRef.current === next) return;
      followingRef.current = next;
      if (next) {
        readingAnchorRef.current = null;
        resizeRestorePendingRef.current = false;
      }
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
  /// When the reader last gave input that scrolls this list down (a wheel down the transcript itself
  /// takes, a down key), until one that goes up. Only it, or a scrollbar drag, brings following back at
  /// the end: a scroll with no such input behind it (a layout change, the browser's scroll anchoring, an
  /// inner scroller's wheel) is not the reader's, and following it pulled a scrolled-up reader back down
  /// while the reply streamed (Leo, 2026-11-07: only the reader's own scroll down, or an explicit action,
  /// brings a scrolled-up chat back to the bottom; carried from #82771).
  const readerDownAtRef = useRef<number | undefined>(undefined);
  const upwardWheelPxRef = useRef(0);
  const upwardWheelAtRef = useRef(Number.NEGATIVE_INFINITY);
  /// Net upward travel of the reader's own scroll events (not this list's writes, not a layout clamp) while
  /// following. WebKit scrolls a passive-wheel scroller on its scrolling thread and can hand the page the
  /// scroll before its wheel (later still while a streamed render holds the main thread): counting only
  /// wheel travel left a gentle scroll up followed, and the next streamed commit pinned it back to the end
  /// (#85425: "it doesnt let me go up unless i scroll very hard").
  const upwardScrollPxRef = useRef(0);
  /// When `upwardScrollPxRef` last grew: a pause longer than a gesture's (UP_SCROLL_GESTURE_MS) starts it over,
  /// so stray pixel moves spread over a long followed session never add up to a release.
  const upwardScrollAtRef = useRef(Number.NEGATIVE_INFINITY);
  const activeGlideRef = useRef(false);
  const disclosureOpenUntilRef = useRef(0);
  const listGlideFrameRef = useRef(0);
  const pointerInScrollerRef = useRef(false);
  const prevAppliedOriginRef = useRef<{ sessionId: string | undefined; origin: number }>({
    sessionId,
    origin,
  });
  const prevEdgeIdsRef = useRef<{
    sessionId: string | undefined;
    firstId: string | undefined;
    lastId: string | undefined;
    length: number;
  }>({
    sessionId,
    firstId: rows[0]?.id,
    lastId: rows.at(-1)?.id,
    length: rows.length,
  });
  const pinnedAnchorRef = useRef<{ sessionId: string | undefined; rowId: string; screenY: number } | null>(null);

  const stopListGlide = useCallback(() => {
    if (listGlideFrameRef.current !== 0) {
      cancelAnimationFrame(listGlideFrameRef.current);
      listGlideFrameRef.current = 0;
      activeGlideRef.current = false;
    }
  }, []);

  const stopFollowing = useCallback(
    (options?: { releaseSendTop?: boolean }) => {
      upwardWheelPxRef.current = 0;
      upwardScrollPxRef.current = 0;
      readerActedRef.current = true;
      openAtSettleUntilRef.current = 0;
      if (recentWritesRef.current) recentWritesRef.current.length = 0;
      writeGracePendingRef.current = false;
      stopListGlide();
      clearClampRetry();
      activeGlideRef.current = false;
      if (options?.releaseSendTop !== false) {
        setSendTopState((prev) => (prev.room === 0 || prev.released ? prev : { ...prev, released: true }));
      }
      virtualApi.cancelScroll();
      virtualApi.disableEndAnchor();
      updateFollowing(false, true);
      const el = scroller.current;
      if (el && rowsRef.current.length > 0 && performance.now() >= resizingUntilRef.current) {
        readingAnchorRef.current =
          placedLayoutRef.current.geometry.count > 0
            ? captureReadingAnchorFromLayout(el.scrollTop)
            : captureReadingAnchor(el);
      }
    },
    [
      stopListGlide,
      clearClampRetry,
      virtualApi,
      updateFollowing,
      captureReadingAnchor,
      captureReadingAnchorFromLayout,
      setSendTopState,
    ],
  );

  const declareMove = useListLayoutWatch(scroller, { rows, working });

  // Active pre-paint disclosure anchor: keeps the clicked header at its exact viewport `top`
  // synchronously in `useLayoutEffect` across React commits and virtualizer ResizeObserver passes
  // without relying on post-paint rAF fallbacks.
  const disclosureAnchorRef = useRef<{
    sessionId: string | undefined;
    header: HTMLElement;
    top: number;
    span: number;
    until: number;
    latest: number;
    pending: boolean;
  } | null>(null);

  const captureDisclosureAnchor = useCallback((header: HTMLElement | null) => {
    if (!header || !header.isConnected) return;
    const now = performance.now();
    const span = Math.max(foldMs(header) + FOLD_SETTLE_MS, FOLD_HOLD_MIN_MS);
    disclosureAnchorRef.current = {
      sessionId: lastSessionRef.current,
      header,
      top: header.getBoundingClientRect().top,
      span,
      until: now + span,
      latest: now + Math.max(FOLD_DRAW_WAIT_MS, span),
      pending: true,
    };
  }, []);

  const freezeFootRoomForDisclosure = useCallback(() => {
    const room = footRoomRef.current;
    if (room > 0) {
      const sid = lastSessionRef.current;
      setFootHoldState((prev) => (prev && prev.session === sid ? prev : { session: sid, room }));
    }
  }, [setFootHoldState]);

  const clearLiveTailSettle = useCallback(() => {
    if (liveTailSettleTimerRef.current !== undefined) {
      clearTimeout(liveTailSettleTimerRef.current);
      liveTailSettleTimerRef.current = undefined;
    }
  }, []);
  useEffect(() => clearLiveTailSettle, [clearLiveTailSettle]);

  const armLiveTailSettle = useCallback(() => {
    clearLiveTailSettle();
    const sid = lastSessionRef.current;
    liveTailSettleTimerRef.current = setTimeout(
      () => {
        liveTailSettleTimerRef.current = undefined;
        setLiveTailState((prev) =>
          prev.session === sid && prev.settling
            ? { session: prev.session, floor: prev.room > 0 ? prev.floor : 0, room: prev.room }
            : prev,
        );
      },
      Math.max(MOTION_MS.large, FOLD_HOLD_MIN_MS),
    );
  }, [clearLiveTailSettle, setLiveTailState]);

  const holdLiveTailForDisclosure = useCallback(() => {
    if (liveTailFloorRef.current <= 0) return;
    const sid = lastSessionRef.current;
    armLiveTailSettle();
    setLiveTailState((prev) =>
      prev.session === sid && prev.floor > 0 && !prev.settling ? { ...prev, settling: true } : prev,
    );
  }, [armLiveTailSettle, setLiveTailState]);

  const prepareDisclosureClose = useCallback(
    (el: HTMLElement, header: HTMLElement | null) => {
      freezeFootRoomForDisclosure();
      if (hasAnchoredTurnRef.current || workingRef.current) {
        // Prevent TanStack Virtual's `wasAtEnd` from writing `scrollTop -= delta` inside ResizeObserver
        // before synchronous render adjusts `sendTopRoom` / `liveTailRoom`.
        virtualApi.disableEndAnchor();
        disclosureOpenUntilRef.current = performance.now() + MOTION_MS.large;
        if (!hasAnchoredTurnRef.current && workingRef.current) {
          const viewH = el.clientHeight > 0 ? el.clientHeight : boxHeightRef.current;
          const floor = Math.ceil(el.scrollTop + viewH);
          const sid = lastSessionRef.current;
          armLiveTailSettle();
          setLiveTailState((prev) => {
            const nextFloor = prev.session === sid ? Math.max(prev.floor, floor) : floor;
            const nextRoom = prev.session === sid ? prev.room : 0;
            if (prev.session === sid && prev.floor === nextFloor && prev.room === nextRoom && prev.settling)
              return prev;
            return { session: sid, floor: nextFloor, room: nextRoom, settling: true };
          });
        }
        captureDisclosureAnchor(header);
        return;
      }
      if (followingRef.current && atFoldBottom(el.scrollTop, el.clientHeight, el.scrollHeight, 2)) {
        // Non-working, non-anchored close at the very bottom: stay pinned to the shorter end.
        disclosureAnchorRef.current = null;
        return;
      }
      captureDisclosureAnchor(header);
    },
    [freezeFootRoomForDisclosure, virtualApi, armLiveTailSettle, captureDisclosureAnchor, setLiveTailState],
  );

  // Unified `ANCHORED_COLLAPSE_EVENT` handler (installed in `useLayoutEffect` so it is active from
  // first paint and never races with a second listener). Always handles the event natively inside
  // `TanStackTranscript` so `useAnchoredCollapse`'s post-paint rAF fallback never writes `scrollTop`.
  useLayoutEffect(() => {
    const el = scroller.current;
    if (!el) return;
    const holdDisclosure = (event: Event) => {
      const header = event.target;
      if (!(header instanceof HTMLElement) || header.closest(".acpmux-scroll") !== el) return;
      const row = header.closest<HTMLElement>(".acpmux-row");
      const rowId = row?.dataset.rowId;
      if (rowId !== undefined) declareMove(rowId);
      const detail = (event as CustomEvent<unknown>).detail;
      if (isRegroupHold(detail)) {
        event.preventDefault();
        if (!followingRef.current) {
          const moved = header.getBoundingClientRect().top - detail.top;
          if (Math.abs(moved) >= 0.5) {
            const nextTop = Math.max(olderRoomRef.current, el.scrollTop + moved);
            const landed = writeProgrammaticScrollTop(el, nextTop, "anchor");
            virtualApi.syncOffset(landed);
            minimapPlaced.current?.(landed);
          }
        }
        return;
      }
      // Keep the pre-direction event contract for keyboard and older callers that only ask the
      // transcript to hold a disclosure.
      if (detail == null) {
        event.preventDefault();
        freezeFootRoomForDisclosure();
        captureDisclosureAnchor(header);
        return;
      }
      if (typeof detail !== "boolean" || pendingScrollRef.current) return;
      event.preventDefault();
      if (detail) {
        freezeFootRoomForDisclosure();
        holdLiveTailForDisclosure();
        disclosureOpenUntilRef.current = performance.now() + MOTION_MS.large;
        if (!disclosureAnchorRef.current || disclosureAnchorRef.current.sessionId !== lastSessionRef.current) {
          captureDisclosureAnchor(header);
        }
        if (followingRef.current) {
          freezeStackRef.current();
          stopFollowing({ releaseSendTop: false });
        }
      } else {
        prepareDisclosureClose(el, header);
      }
    };
    el.addEventListener(ANCHORED_COLLAPSE_EVENT, holdDisclosure);
    return () => el.removeEventListener(ANCHORED_COLLAPSE_EVENT, holdDisclosure);
  }, [
    declareMove,
    stopFollowing,
    writeProgrammaticScrollTop,
    virtualApi,
    freezeFootRoomForDisclosure,
    holdLiveTailForDisclosure,
    captureDisclosureAnchor,
    prepareDisclosureClose,
  ]);

  // Reset per-session state on chat switch.
  const pendingLatestRef = useRef<{ focused: boolean } | null>(null);
  const pendingRailJumpRef = useRef<{
    sessionId: string | undefined;
    rowId: string;
    under: number;
    ride?: RowGlide;
    drawn?: (row: HTMLElement) => void;
  } | null>(null);
  const railDrawnRef = useRef<RailDrawn | undefined>(undefined);
  const newerAskInFlightRef = useRef(false);
  const newerAskTokenRef = useRef(0);
  const reportRafRef = useRef(0);
  const pendingScrollSyncRafRef = useRef(0);
  const postPaintChannelRef = useRef<MessageChannel | null>(null);
  const postPaintRunRef = useRef<(() => void) | undefined>(undefined);
  const restTimerRef = useRef<TrailingTimer | undefined>(undefined);
  const placeDueRef = useRef(false);
  const restAnchorRef = useRef<{
    onAnchor: typeof onAnchor;
    currentAnchor: () => ScrollAnchor | null;
  }>({ onAnchor, currentAnchor: () => null });
  const foldOpeningRef = useRef(false);

  const readTurnEnd = useCallback((before: TurnRows, next: TurnRows) => {
    const el = scroller.current;
    const virtualizerDelta = preCommitVirtualizerDeltaRef.current;
    preCommitVirtualizerDeltaRef.current = 0;
    if (
      before.sessionId === next.sessionId &&
      el &&
      !releasedRef.current &&
      !pendingScrollRef.current &&
      !followingRef.current &&
      !draggingThumbRef.current &&
      !activeGlideRef.current &&
      !pendingRailJumpRef.current &&
      (committedRowsRef.current.length > 0 || placedLayoutRef.current.geometry.count > 0)
    ) {
      const viewH =
        lastClientSizeRef.current.h > 0
          ? lastClientSizeRef.current.h
          : boxHeightRef.current > 0
            ? boxHeightRef.current
            : el.clientHeight;
      if (viewH > 0) {
        const placed = placedLayoutRef.current;
        const fallback =
          placed.geometry.count === before.rows.length
            ? { rows: before.rows, geometry: placed.geometry, contentStart: contentStartRef.current }
            : undefined;
        preCommitAnchorRef.current = capturePreCommitAnchor(
          before.sessionId,
          el.scrollTop,
          topInsetRef.current,
          committedRowsRef.current,
          virtualizerDelta,
          viewH,
          fallback,
        );
      } else {
        preCommitAnchorRef.current = null;
      }
    } else {
      preCommitAnchorRef.current = null;
    }
    if (before.sessionId !== next.sessionId) {
      if (turnEnd.current) turnEnd.current.capture = undefined;
      return;
    }
    if (endsTurn(before.rows, next.rows) && !pageAway()) {
      const nextCapture = captureTurnEnd(thread.current, scroller.current, next.rows, next.sessionId);
      if (nextCapture !== undefined || turnEnd.current) ensureTurnEnd(turnEnd).capture = nextCapture;
    }
  }, []);

  // Older history ask state machine (shared with AnchoredList: after-paint, velocity lookahead,
  // once-per-page key deduplication, 500ms retry, wheel-up-at-top retry).
  const [olderAskBox] = useState(() => new OlderAskBox());
  const olderAsk = olderAskBox.ask;
  useEffect(() => () => olderAsk.reset(), [olderAsk]);

  const checkOlder = useCallback(
    (byReader: boolean, up: boolean, measured?: { top: number; viewH: number; scrollH: number }) => {
      const el = scroller.current;
      const curRows = rowsRef.current;
      if (!el || curRows.length === 0) return;
      if (!canLoadOlder || !onLoadOlder) {
        olderAsk.check({ ask: undefined, under: 0, viewHeight: 0, fill: false, key: "" }, byReader, up);
        return;
      }
      const useTracked =
        !measured && !byReader && boxMeasuredRef.current && boxHeightRef.current > 0 && lastClientSizeRef.current.h > 0;
      const viewH = measured
        ? measured.viewH
        : useTracked
          ? boxHeightRef.current
          : el.clientHeight > 0
            ? el.clientHeight
            : box.height;
      if (viewH <= 0) return;
      const rawScrollH = measured
        ? measured.scrollH
        : useTracked
          ? Math.max(virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight)
          : el.scrollHeight;
      const scrollH = Math.max(rawScrollH, placedLayoutRef.current.totalHeight);
      const loadedHeight = Math.max(0, scrollH - origin - newerRoomPx);
      const fill = loadedHeight <= viewH + 1;
      const visualOrigin = Math.max(0, origin - holdOffsetRef.current);
      const under = Math.max(
        0,
        (measured ? measured.top : useTracked ? lastScrollTopRef.current : el.scrollTop) - visualOrigin,
      );
      const firstId = curRows[0]?.id ?? "";
      const key = `${firstId}:${historyFrom ?? ""}`;
      olderAsk.check(
        {
          ask: (rising, isFill) => onLoadOlder(isFill, rising, isFill),
          under,
          viewHeight: viewH,
          fill,
          key,
        },
        byReader,
        up,
      );
    },
    [olderAsk, canLoadOlder, onLoadOlder, historyFrom, box.height, origin, newerRoomPx, virtualApi],
  );
  useLayoutEffect(() => {
    olderAskBox.setRetry(checkOlder);
  }, [olderAskBox, checkOlder]);

  useLayoutEffect(() => {
    if (lastSessionRef.current === sessionKey) return;
    const adoptedSession =
      lastSessionRef.current === "" &&
      sessionKey !== "" &&
      (positionedSessionRef.current === "" || committedRowsRef.current.length > 0) &&
      !openAt;
    lastSessionRef.current = sessionKey;
    if (adoptedSession) {
      positionedSessionRef.current = sessionKey;
      setPositionedSession(sessionKey);
      if (readingAnchorRef.current && (readingAnchorRef.current.sessionId ?? "") === "") {
        readingAnchorRef.current = { ...readingAnchorRef.current, sessionId: sessionKey };
      }
      if (appliedOpenAtRef.current && (appliedOpenAtRef.current.sessionId ?? "") === "") {
        appliedOpenAtRef.current = { ...appliedOpenAtRef.current, sessionId: sessionKey };
      }
      if (pendingClampRetryRef.current && (pendingClampRetryRef.current.sessionId ?? "") === "") {
        pendingClampRetryRef.current = { ...pendingClampRetryRef.current, sessionId: sessionKey };
      }
      return;
    }
    glideTokenRef.current += 1;
    stopListGlide();
    clearClampRetry();
    applySubpixelLift(0);
    wheelGlideRef.current?.stop();
    if (scroller.current) stopScroll(scroller.current);
    cancelAnimationFrame(reportRafRef.current);
    reportRafRef.current = 0;
    cancelAnimationFrame(pendingScrollSyncRafRef.current);
    pendingScrollSyncRafRef.current = 0;
    postPaintRunRef.current = undefined;
    olderAsk.reset();
    cancelReserveSettleRef.current?.();
    cancelReserveSettleRef.current = undefined;
    reservePlanner.reset(frameKey);
    stackTracker.reset(sessionKey);
    tailTracker.reset(sessionKey);
    pinnedAnchorRef.current = null;
    readingAnchorRef.current = null;
    committedRowsRef.current = EMPTY_COMMITTED_ROWS;
    preCommitAnchorRef.current = null;
    preCommitVirtualizerDeltaRef.current = 0;
    prevHoldOffsetRef.current = 0;
    cancelResizeRestore();
    openAtSettleUntilRef.current = 0;
    disclosureOpenUntilRef.current = 0;
    disclosureAnchorRef.current = null;
    clearLiveTailSettle();
    readerActedRef.current = false;
    appliedOpenAtRef.current = null;
    if (recentWritesRef.current) recentWritesRef.current.length = 0;
    writeGracePendingRef.current = false;
    if (writeGraceRafRef.current !== 0) {
      cancelAnimationFrame(writeGraceRafRef.current);
      writeGraceRafRef.current = 0;
    }
    scrollIntentDirRef.current = null;
    readerDownAtRef.current = undefined;
    upwardWheelPxRef.current = 0;
    upwardScrollPxRef.current = 0;
    activeGlideRef.current = false;
    positionedSessionRef.current = UNPOSITIONED;
    setPositionedSession(UNPOSITIONED);
    pendingLatestRef.current = null;
    pendingRailJumpRef.current = null;
    railDrawnRef.current = undefined;
    newerAskTokenRef.current += 1;
    newerAskInFlightRef.current = false;
    behindRef.current = false;
    setBehind(false);
    followingRef.current = true;
    setFollowingState(true);
    onFollowingChange?.(true);
    setRefinedSession(UNPOSITIONED);
    // Keep `itemSizeCache` intact across warm session switches: keys are already `${sessionId}:${row.id}`
    // and bounded by `useChatVirtualizer`, so revisiting a chat reuses its real DOM-measured heights.
  }, [
    sessionKey,
    frameKey,
    openAt,
    reservePlanner,
    stackTracker,
    tailTracker,
    olderAsk,
    onFollowingChange,
    stopListGlide,
    clearClampRetry,
    cancelResizeRestore,
    applySubpixelLift,
    clearLiveTailSettle,
  ]);

  // Seen rows & keepFrom reporting (throttled to 1 rAF per scroll frame).
  const [seenTracker] = useState(() => new SeenRows());
  const [keptTracker] = useState(() => new KeepFrom());
  const reportVisible = useCallback(() => {
    reportRafRef.current = 0;
    if (pendingScrollRef.current) return;
    const el = scroller.current;
    const items = virtualApi.getVirtualItems();
    const curRows = rowsRef.current;
    // Narrow TanStack Virtual's overscanned range strictly to rows intersecting the visible band
    // (between `topInset` and the bottom dock) so overscan rows below the fold never mark unseen
    // messages as read.
    let firstVisible = -1;
    let lastVisible = -1;
    if (el && items.length > 0 && curRows.length > 0) {
      const cachedH = lastClientSizeRef.current.h;
      const scrollTopNow = cachedH > 0 ? lastScrollTopRef.current : el.scrollTop;
      const viewH = cachedH > 0 ? cachedH : el.clientHeight;
      const viewTop = scrollTopNow + topInset;
      const viewBottom = Math.max(viewTop, scrollTopNow + viewH - stack.space);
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

  // Commit the synchronously planned `olderRoom`/`newerReserve` state and record mounted DOM row sizes.
  useLayoutEffect(() => {
    if (reservePlanner.commit(reservePlan, virtualItems, rows, estimate.heights, estimateGaps, rowWidth)) {
      setReserveTick((t) => t + 1);
    }
  }, [reservePlanner, reservePlan, virtualItems, rows, estimate.heights, estimateGaps, rowWidth]);

  // Initial scroll position on open / chat switch (shadcn data-pending-scroll prevents top->bottom flash),
  // plus late `openAt` restoration if the saved anchor arrives asynchronously or lands via `backfillOpen`
  // before the reader interacts.
  useLayoutEffect(() => {
    if (
      !tookSession &&
      positionedSession !== sessionKey &&
      positionedSessionRef.current !== UNPOSITIONED &&
      positionedSessionRef.current !== sessionKey
    ) {
      positionedSessionRef.current = UNPOSITIONED;
      settlePassRef.current = null;
      appliedOpenAtRef.current = null;
      clearClampRetry();
    }
    const wasReleased = prevReleasedRef.current;
    prevReleasedRef.current = released;
    if (released) return;
    if (wasReleased && positionedSessionRef.current === sessionKey) {
      settlePassRef.current = { session: sessionKey, remaining: 2 };
    }
    if (rows.length === 0) return;
    if (!boxMeasured || box.height <= 0) return;

    const el = scroller.current;
    if (!el) return;

    if (positionedSessionRef.current === sessionKey) {
      const applied = appliedOpenAtRef.current;
      const needsLateOpenAt =
        Boolean(
          openAt &&
          !readerActedRef.current &&
          (!applied ||
            (applied.sessionId ?? "") !== sessionKey ||
            applied.rowId !== openAt.rowId ||
            applied.offset !== openAt.offset),
        ) && rowIndexOf(rows, openAt!.rowId) !== undefined;
      const settle = settlePassRef.current;
      const needsCommit2Settle =
        !pendingScroll && settle !== null && settle.session === sessionKey && settle.remaining > 0;
      if (!needsLateOpenAt && !needsCommit2Settle) return;
    }

    if (el.clientHeight <= 0 && isPageHidden(el.ownerDocument)) return;

    const viewH = el.clientHeight > 0 ? el.clientHeight : box.height;
    const scheduleClampRetry = (targetTop: number) => {
      pendingClampRetryRef.current = { sessionId: sessionKey, targetTop };
      cancelAnimationFrame(clampRetryRafRef.current);
      clampRetryRafRef.current = requestAnimationFrame(() => {
        clampRetryRafRef.current = 0;
        const pending = pendingClampRetryRef.current;
        if (!pending || pending.sessionId !== lastSessionRef.current) return;
        const node = scroller.current;
        if (!node || node.clientHeight <= 0) return;
        const maxNow = Math.max(0, node.scrollHeight - node.clientHeight);
        if (maxNow <= 0 && pending.targetTop > 2) return;
        const desired = followingRef.current ? maxNow : Math.min(maxNow, pending.targetTop);
        const landedRetry = writeProgrammaticScrollTop(node, desired, "open");
        virtualApi.syncOffset(landedRetry);
        minimapPlaced.current?.(landedRetry);
        if (Math.abs(landedRetry - desired) <= 2) pendingClampRetryRef.current = null;
      });
    };

    const syncMeasuredSpacer = (freshTotal: number) => {
      if (Math.abs(freshTotal - placedLayoutRef.current.totalHeight) <= 0.5) return;
      const spacer = el.querySelector<HTMLElement>(":scope > .acpmux-spacer");
      if (spacer) spacer.style.height = `${freshTotal}px`;
    };

    const applyOpenAt = (anchor: ScrollAnchor): boolean => {
      const idx = rowIndexOf(rows, anchor.rowId);
      if (idx === undefined) return false;
      const freshMeasurements = virtualApi.getMeasurements();
      const freshTotal = Math.max(box.height, virtualApi.getTotalSize());
      syncMeasuredSpacer(freshTotal);
      const item = idx < freshMeasurements.length ? freshMeasurements[idx] : undefined;
      const rowTop = item
        ? item.start - contentStartRef.current - holdOffsetRef.current
        : placedLayoutRef.current.geometry.topAt(idx);
      const maxTop = Math.max(0, Math.max(el.scrollHeight, freshTotal) - viewH);
      const targetTop = Math.max(olderRoomPx, Math.min(maxTop, rowTop + anchor.offset));
      const landed = writeProgrammaticScrollTop(el, targetTop, "open");
      // Never sync TanStack Virtual to an unclamped targetTop while the DOM scroller clamped to 0,
      // or mounted rows sit offscreen leaving a blank viewport.
      const synced = el.clientHeight > 0 ? landed : targetTop;
      virtualApi.syncOffset(synced);
      minimapPlaced.current?.(synced);
      if (el.clientHeight <= 0 || Math.abs(landed - targetTop) > 2) {
        scheduleClampRetry(targetTop);
      } else {
        clearClampRetry();
      }
      readingAnchorRef.current = {
        sessionId: sessionKey,
        rowId: anchor.rowId,
        screenY: topInset + THREAD_TOP - anchor.offset,
      };
      appliedOpenAtRef.current = { sessionId: sessionKey, rowId: anchor.rowId, offset: anchor.offset };
      openAtSettleUntilRef.current = anchor.offset > 0 ? performance.now() + OPEN_AT_SETTLE_MS : 0;
      reservePlanner.noteUnder(Math.max(0, synced - olderRoomPx));
      followingRef.current = false;
      setFollowingState(false);
      onFollowingChange?.(false);
      return true;
    };

    // A kept place whose row is not among the rows yet (a reopen far above the newest page): the page
    // around its record is read first (`openAround`) and the rows stay out of sight (`pendingScroll`)
    // until it lands, so the chat opens at the place in one frame, never at its end and then scrolled
    // up to it (Leo, 2026-12-10: "going back to a chat it loads and scrolls up rapidly to get back to
    // where it was"). Bounded by OPEN_AT_WAIT_MS, then it opens at its end as before.
    const awaitsOpenAt = (anchor: ScrollAnchor): boolean => {
      const read = openAroundRef.current;
      if (anchor.seq === undefined || !read) return false;
      const wait = openAtWaitRef.current;
      if (wait && wait.sessionId === sessionId && wait.rowId === anchor.rowId)
        return !wait.done && performance.now() < wait.until;
      const next = { sessionId, rowId: anchor.rowId, until: performance.now() + OPEN_AT_WAIT_MS, done: false };
      openAtWaitRef.current = next;
      const end = () => {
        if (openAtWaitRef.current !== next || next.done) return;
        next.done = true;
        setOpenAtWaitTick((tick) => tick + 1);
      };
      // timeout: a read slower than the bound opens the chat at its end; a landed one never waits for it.
      setTimeout(end, OPEN_AT_WAIT_MS);
      // A read that holds the record brings the rows, which place the chat; one that cannot ends the wait.
      void read(anchor.seq).then((held) => {
        if (!held) end();
      }, end);
      return true;
    };
    if (
      positionedSessionRef.current !== sessionKey &&
      openAt &&
      !readerActedRef.current &&
      rowIndexOf(rows, openAt.rowId) === undefined &&
      awaitsOpenAt(openAt)
    )
      return;

    if (positionedSessionRef.current === sessionKey) {
      const applied = appliedOpenAtRef.current;
      if (
        openAt &&
        !readerActedRef.current &&
        (!applied ||
          (applied.sessionId ?? "") !== sessionKey ||
          applied.rowId !== openAt.rowId ||
          applied.offset !== openAt.offset)
      ) {
        if (applyOpenAt(openAt)) {
          scheduleVisibleReport();
          checkOlder(false, false);
        }
      }
      // Commit 2 (`pendingScroll === false`) attaches `measureRef` and can reveal rows above
      // Commit 1's `projectWindow` at rough estimates. `measureRef` updates `itemSizeCache`
      // synchronously during ref attach without forcing a placement render before paint, leaving
      // stale `style.top` offsets that cause taller rows to overlap rows beneath them. Compare
      // fresh measurements against `placedLayoutRef` (zero extra DOM reads for already-measured
      // rows) and re-commit synchronously before paint if any mounted row shifted or stayed uncached.
      const settle = settlePassRef.current;
      if (!pendingScroll && settle && settle.session === sessionKey && settle.remaining > 0 && thread.current) {
        const mountedIndices: number[] = [];
        const canMeasure = rowWidth > 0;
        for (const node of thread.current.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)) {
          const rawIndex = node.getAttribute("data-index");
          if (rawIndex === null) continue;
          const index = Number(rawIndex);
          if (!Number.isInteger(index) || index < 0 || index >= rows.length) continue;
          mountedIndices.push(index);
          if (canMeasure && (!virtualApi.hasCachedSize(index) || !isCachedRowSizeFresh(index))) {
            virtualApi.remeasureElement(node);
          }
        }
        const freshMeasurements = virtualApi.getMeasurements();
        const freshTotal = Math.max(box.height, virtualApi.getTotalSize());
        const shift = contentStartRef.current + holdOffsetRef.current;
        let drifted = Math.abs(freshTotal - placedLayoutRef.current.totalHeight) > 1;
        if (!drifted) {
          for (const index of mountedIndices) {
            const item = index < freshMeasurements.length ? freshMeasurements[index] : undefined;
            if (!item) continue;
            const freshTop = item.start - shift;
            const placedTop =
              index < placedLayoutRef.current.geometry.count ? placedLayoutRef.current.geometry.topAt(index) : freshTop;
            if (Math.abs(freshTop - placedTop) > 1) {
              drifted = true;
              break;
            }
          }
        }
        if (drifted) {
          settle.remaining -= 1;
          syncMeasuredSpacer(freshTotal);
          if (openAt && !readerActedRef.current) {
            applyOpenAt(openAt);
          } else if (followingRef.current) {
            const maxTop = Math.max(0, freshTotal - viewH);
            const landed = writeProgrammaticScrollTop(el, maxTop, "open");
            const synced = el.clientHeight > 0 ? landed : maxTop;
            virtualApi.syncOffset(synced);
            minimapPlaced.current?.(synced);
          }
          setLayoutReadyTick((n) => n + 1);
        } else {
          settlePassRef.current = null;
        }
      }
      return;
    }

    positionedSessionRef.current = sessionKey;
    pendingScrollRef.current = false;
    cancelResizeRestore();
    // Batch-measure only uncached mounted rows in one pure read-only pass (zero interleaved
    // `scrollTop` writes during Commit 1, and zero forced `getBoundingClientRect()` calls on warm
    // `return` switches where `itemSizeCache` already holds measured heights).
    const cachedCount = virtualApi.getCachedSizeCount();
    if (cachedCount === 0 && measuredKeysRef.current.size > 0) {
      measuredKeysRef.current.clear();
    }
    let measuredCount = 0;
    if (thread.current && rowWidth > 0) {
      const cache = measuredKeysRef.current;
      const disclosureRev = disclosureRevision();
      const measured: { index: number; size: number }[] = [];
      for (const node of thread.current.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW)) {
        const rawIndex = node.getAttribute("data-index");
        if (rawIndex === null) continue;
        const index = Number(rawIndex);
        if (!Number.isInteger(index) || index < 0 || index >= rows.length) continue;
        const row = rows[index]!;
        const key = `${frameKey}:${rowFrameKey(row)}`;
        const sig = `${row.version}:${measureSigBase}:${disclosureRev}`;
        if (cachedCount > 0 && virtualApi.hasCachedSize(index) && cache.get(key) === sig) {
          cache.delete(key);
          cache.set(key, sig);
          continue;
        }
        const body = drawnHeightOf(node);
        if (body === undefined) continue;
        const gap = index + 1 < estimateGaps.length ? estimateGaps[index + 1]! : 0;
        measured.push({ index, size: body + gap });
        cache.delete(key);
        cache.set(key, sig);
      }
      while (cache.size > 512) {
        const oldest = cache.keys().next().value;
        if (oldest === undefined) break;
        cache.delete(oldest);
      }
      measuredCount = measured.length;
      if (measured.length > 0) {
        // Align virtualizer offset before `refreshItemSizes` so its internal `readOffsetIn`
        // does not emit a synchronous `flushSync` notification inside `useLayoutEffect`.
        virtualApi.syncOffset(el.scrollTop);
        virtualApi.refreshItemSizes(measured);
      }
    }
    if (el.clientWidth > 0 && el.clientHeight > 0) {
      lastClientSizeRef.current = { w: el.clientWidth, h: el.clientHeight };
    }

    if (openAt && applyOpenAt(openAt)) {
      settlePassRef.current = { session: sessionKey, remaining: 2 };
      setPositionedSession(sessionKey);
      scheduleVisibleReport();
      checkOlder(false, false);
      return;
    }

    // Default open: sync `.acpmux-spacer` to the freshly measured total size before writing
    // `scrollTop` so the browser never clamps against stale pre-measurement `scrollHeight`.
    const freshTotal = Math.max(box.height, virtualApi.getTotalSize());
    syncMeasuredSpacer(freshTotal);
    const openScrollHeight = measuredCount > 0 ? freshTotal : Math.max(el.scrollHeight, freshTotal);
    const maxTop = Math.max(0, openScrollHeight - viewH);
    const landed = writeProgrammaticScrollTop(el, maxTop, "open");
    const synced = el.clientHeight > 0 ? landed : maxTop;
    virtualApi.syncOffset(synced);
    minimapPlaced.current?.(synced);
    if (el.clientHeight <= 0 || Math.abs(landed - maxTop) > 2) {
      scheduleClampRetry(maxTop);
    } else {
      clearClampRetry();
    }
    readingAnchorRef.current = null;
    reservePlanner.noteUnder(undefined);
    followingRef.current = true;
    setFollowingState(true);
    onFollowingChange?.(true);
    settlePassRef.current = { session: sessionKey, remaining: 2 };
    setPositionedSession(sessionKey);
    scheduleVisibleReport();
    checkOlder(false, false);
  }, [
    released,
    sessionId,
    sessionKey,
    tookSession,
    positionedSession,
    pendingScroll,
    frameKey,
    measureSigBase,
    estimateGaps,
    rows,
    boxMeasured,
    box.height,
    olderRoomPx,
    topInset,
    layoutReadyTick,
    openAt,
    openAtWaitTick,
    reservePlanner,
    isCachedRowSizeFresh,
    virtualApi,
    writeProgrammaticScrollTop,
    clearClampRetry,
    cancelResizeRestore,
    onFollowingChange,
    scheduleVisibleReport,
    checkOlder,
  ]);

  // Atomically preserve the reader's live visual anchor across older-page prepends, olderRoom
  // settlements, and above-viewport estimate-to-actual height changes. Uses the pre-commit snapshot
  // captured by `<BeforeCommit>` right before DOM mutation so intervening upward wheel/momentum
  // travel is never snapped back, and performs zero scrollTop writes when the anchor did not move.
  useLayoutEffect(() => {
    const preCommit = preCommitAnchorRef.current;
    preCommitAnchorRef.current = null;
    const prev = prevAppliedOriginRef.current;
    prevAppliedOriginRef.current = { sessionId, origin };
    const prevEdge = prevEdgeIdsRef.current;
    const edgeKeysChanged =
      prevEdge.sessionId !== sessionId ||
      prevEdge.length !== rows.length ||
      prevEdge.firstId !== rows[0]?.id ||
      prevEdge.lastId !== rows.at(-1)?.id;
    prevEdgeIdsRef.current = {
      sessionId,
      firstId: rows[0]?.id,
      lastId: rows.at(-1)?.id,
      length: rows.length,
    };
    // `paddingStart` shifts by `deltaOrigin` whenever either `olderRoomPx` or `footRoom` changes.
    const deltaOrigin = prev.sessionId === sessionId ? origin - prev.origin : 0;
    const originChanged = Math.abs(deltaOrigin) > 0.5;
    if (originChanged) {
      const pendingClamp = pendingClampRetryRef.current;
      if (pendingClamp && (pendingClamp.sessionId ?? "") === sessionKey) {
        const clampAnchor = readingAnchorRef.current?.sessionId === sessionId ? readingAnchorRef.current : null;
        const clampIdx = clampAnchor ? rowIndexOf(rows, clampAnchor.rowId) : undefined;
        if (clampAnchor && clampIdx !== undefined) {
          const measurements = virtualApi.getMeasurements();
          const item = clampIdx < measurements.length ? measurements[clampIdx] : undefined;
          if (item) {
            pendingClampRetryRef.current = {
              sessionId,
              targetTop: Math.max(olderRoomPx, item.start - holdOffsetRef.current - clampAnchor.screenY),
            };
          }
        } else if (!edgeKeysChanged) {
          pendingClampRetryRef.current = {
            sessionId,
            targetTop: Math.max(olderRoomPx, pendingClamp.targetTop + deltaOrigin),
          };
        }
      }
    }

    const now = performance.now();
    const canAdjust =
      prev.sessionId === sessionId &&
      !released &&
      !pendingScroll &&
      !followingRef.current &&
      !pendingRailJumpRef.current &&
      !draggingThumbRef.current &&
      !activeGlideRef.current &&
      now >= resizingUntilRef.current &&
      now >= disclosureOpenUntilRef.current &&
      (disclosureAnchorRef.current === null ||
        now >
          (disclosureAnchorRef.current.pending
            ? disclosureAnchorRef.current.latest
            : disclosureAnchorRef.current.until)) &&
      now >= openAtSettleUntilRef.current &&
      rows.length > 0;
    const el = scroller.current;

    const holdChanged = Math.abs(holdOffset - prevHoldOffsetRef.current) > 0.5;
    prevHoldOffsetRef.current = holdOffset;

    if (canAdjust && el && !userScrollIntent(el).isScrollbarDragging()) {
      // Visual start of row 0 shifts by `-holdOffset` while TanStack Virtual defers a wheel-time
      // prepend adjustment; clamping against raw `olderRoomPx` snapped the viewport downward by `+holdOffset`.
      const effectiveOlderFloor = Math.max(0, olderRoomPx - holdOffset);
      const pinned = pinnedAnchorRef.current?.sessionId === sessionId ? pinnedAnchorRef.current : null;
      const structuralChange = edgeKeysChanged || originChanged || holdChanged;
      const usePinnedAnchor = Boolean(pinned) && originChanged;
      let resolvedPreCommitCandidate: ReturnType<typeof resolvePreCommitCandidate> = null;
      if (!usePinnedAnchor && preCommit && preCommit.sessionId === sessionId) {
        const measurements = virtualApi.getMeasurements();
        resolvedPreCommitCandidate = resolvePreCommitCandidate(preCommit, rows, rowIndexOf, (idx) =>
          idx < measurements.length ? measurements[idx]!.start - holdOffset : undefined,
        );
      }
      const nearOlderFloor =
        effectiveOlderFloor > 0.5 &&
        (lastScrollTopRef.current < effectiveOlderFloor - 0.5 ||
          (preCommit !== null && preCommit.preCommitScrollTop < effectiveOlderFloor - 0.5));
      const trackedViewH = boxMeasuredRef.current && boxHeightRef.current > 0 ? boxHeightRef.current : 0;
      const trackedTotalH =
        trackedViewH > 0 ? Math.max(virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight) : 0;
      const trackedCeiling =
        trackedViewH > 0 ? Math.max(effectiveOlderFloor, trackedTotalH - newerRoomRef.current - trackedViewH) : 0;
      const candidateShift =
        resolvedPreCommitCandidate !== null
          ? resolvedPreCommitCandidate.postCommitStart - resolvedPreCommitCandidate.preCommitStart
          : 0;
      const candidateNeedsCheck =
        resolvedPreCommitCandidate !== null &&
        (Math.abs(candidateShift) > 0.5 ||
          (structuralChange &&
            (trackedViewH <= 0 ||
              preCommit === null ||
              preCommit.preCommitScrollTop < effectiveOlderFloor - 0.5 ||
              preCommit.preCommitScrollTop > trackedCeiling + 0.5)));
      const needsDomAdjustmentCheck =
        usePinnedAnchor ||
        candidateNeedsCheck ||
        (resolvedPreCommitCandidate === null && originChanged) ||
        nearOlderFloor;
      const viewH = needsDomAdjustmentCheck ? (trackedViewH > 0 ? trackedViewH : el.clientHeight) : 0;
      if (needsDomAdjustmentCheck && viewH > 0) {
        const totalH =
          trackedViewH > 0
            ? trackedTotalH
            : Math.max(el.scrollHeight, virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight);
        const ceiling = Math.max(effectiveOlderFloor, totalH - newerRoomRef.current - viewH);
        let nextTop: number | undefined;
        if (usePinnedAnchor && pinned) {
          const pinnedIdx = rowIndexOf(rows, pinned.rowId);
          if (pinnedIdx !== undefined) {
            const measurements = virtualApi.getMeasurements();
            const item = pinnedIdx < measurements.length ? measurements[pinnedIdx] : undefined;
            if (item) {
              nextTop = Math.max(effectiveOlderFloor, Math.min(ceiling, item.start - holdOffset - pinned.screenY));
            }
          }
        } else {
          if (resolvedPreCommitCandidate && preCommit) {
            nextTop = computeRelativeAnchorTarget({
              snapshot: {
                ...preCommit,
                rowId: resolvedPreCommitCandidate.rowId,
                preCommitStart: resolvedPreCommitCandidate.preCommitStart,
              },
              postCommitStart: resolvedPreCommitCandidate.postCommitStart,
              liveScrollTop: el.scrollTop,
              olderRoomPx: effectiveOlderFloor,
              ceiling,
              structuralChange,
            });
          } else if (originChanged) {
            const anchor = readingAnchorRef.current?.sessionId === sessionId ? readingAnchorRef.current : null;
            const anchorIdx = anchor ? rowIndexOf(rows, anchor.rowId) : undefined;
            if (anchor && anchorIdx !== undefined) {
              const measurements = virtualApi.getMeasurements();
              const item = anchorIdx < measurements.length ? measurements[anchorIdx] : undefined;
              if (item) {
                nextTop = Math.max(effectiveOlderFloor, Math.min(ceiling, item.start - holdOffset - anchor.screenY));
              }
            } else if (!edgeKeysChanged) {
              nextTop = Math.max(effectiveOlderFloor, Math.min(ceiling, lastScrollTopRef.current + deltaOrigin));
            }
          }
          // Even if all visible pre-commit candidates collapsed without `olderChanged`, never leave
          // the viewport stranded inside the blank `olderRoom` spacer above `rows[0]`.
          if (nextTop === undefined && effectiveOlderFloor > 0.5 && el.scrollTop < effectiveOlderFloor - 0.5) {
            nextTop = Math.min(ceiling, effectiveOlderFloor);
          }
        }
        if (nextTop !== undefined && Math.abs(el.scrollTop - nextTop) > 0.5) {
          const landed = writeProgrammaticScrollTop(el, nextTop, "anchor");
          applySubpixelLift(landed - nextTop);
          const synced = landed > 0 || nextTop === 0 ? landed : nextTop;
          virtualApi.syncOffset(synced);
          minimapPlaced.current?.(nextTop);
        }
      }
    }

    // Clear any virtualizer write delta emitted during this commit's `_willUpdate()` so it never
    // bleeds into the next commit's `<BeforeCommit>` snapshot.
    preCommitVirtualizerDeltaRef.current = 0;
    // Capture post-layout measurements (not the pre-effect `virtualItems` render closure) so any
    // shift applied by `invalidateItemEstimates` in this commit is not re-applied on Commit 2.
    committedRowsRef.current = released
      ? []
      : captureCommittedRows(
          virtualItems,
          rows,
          holdOffset,
          itemSizeChanges.length > 0 ? virtualApi.getMeasurements() : undefined,
        );
  }, [
    sessionId,
    sessionKey,
    olderRoomPx,
    origin,
    released,
    pendingScroll,
    rows,
    itemSizeChanges,
    virtualItems,
    totalSize,
    holdOffset,
    virtualApi,
    writeProgrammaticScrollTop,
    applySubpixelLift,
  ]);

  // Synchronously restore the clicked disclosure header to its exact pre-toggle viewport `top`
  // before paint whenever a toggle triggers a layout/virtualizer commit (0.00 px drift).
  useLayoutEffect(() => {
    const anchor = disclosureAnchorRef.current;
    if (!anchor) return;
    const now = performance.now();
    const deadline = anchor.pending ? anchor.latest : anchor.until;
    if (anchor.sessionId !== sessionId || now > deadline || !anchor.header.isConnected) {
      disclosureAnchorRef.current = null;
      return;
    }
    if (anchor.pending) {
      anchor.pending = false;
      anchor.until = now + anchor.span;
    }
    if (
      released ||
      pendingScroll ||
      pendingRailJumpRef.current !== null ||
      draggingThumbRef.current ||
      activeGlideRef.current
    ) {
      return;
    }
    const el = scroller.current;
    if (!el || el.clientHeight <= 0 || userScrollIntent(el).isScrollbarDragging()) return;
    const moved = anchor.header.getBoundingClientRect().top - anchor.top;
    if (Math.abs(moved) < 0.01) return;
    const viewH = el.clientHeight > 0 ? el.clientHeight : boxHeightRef.current;
    const totalH = Math.max(el.scrollHeight, virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight);
    const ceiling = Math.max(olderRoomPx, totalH - newerRoomRef.current - viewH);
    const desired = Math.max(olderRoomPx, Math.min(ceiling, el.scrollTop - subpixelLiftRef.current + moved));
    if (Math.abs(desired - el.scrollTop) >= 0.5) {
      const landed = writeProgrammaticScrollTop(el, desired, "anchor");
      applySubpixelLift(landed - desired);
      virtualApi.syncOffset(landed);
      minimapPlaced.current?.(landed);
    } else if (Math.abs(el.scrollTop - desired) <= 1) {
      applySubpixelLift(el.scrollTop - desired);
    }
  }, [
    sessionId,
    released,
    pendingScroll,
    olderRoomPx,
    rows,
    virtualItems,
    totalSize,
    placedLayout,
    virtualApi,
    writeProgrammaticScrollTop,
    applySubpixelLift,
  ]);

  // Keep pinned to the live edge when composer/dock padding or streamed content grows while following.
  // Skip while hidden (`released` or `clientHeight <= 0`), while an explicit glide runs, or while
  // TanStack Virtual holds a WebKit wheel adjustment (`holdOffset !== 0`).
  useLayoutEffect(() => {
    if (released || pendingScroll || pendingRailJumpRef.current !== null || activeGlideRef.current || holdOffset !== 0)
      return;
    if (!following || !followingRef.current) {
      // When `paddingEnd` shrinks while scrolled up, the browser may clamp `el.scrollTop` to the
      // new real DOM `maxTop` before its async `scroll` event fires. Verify against real DOM
      // `el.scrollHeight` and `el.scrollTop` so a temporarily underestimated `totalSize` never
      // corrupts `lastScrollTopRef` or records a phantom programmatic write.
      const el = scroller.current;
      const trackedH = lastClientSizeRef.current.h > 0 ? lastClientSizeRef.current.h : boxHeightRef.current;
      const minKnownTotal = Math.min(totalSize, placedLayoutRef.current.totalHeight);
      if (
        el &&
        rows.length > 0 &&
        (trackedH <= 0 || lastScrollTopRef.current + trackedH >= minKnownTotal - 2) &&
        el.clientHeight > 0
      ) {
        const clamped = reconcileClampedScrollTop({
          lastScrollTop: lastScrollTopRef.current,
          domScrollTop: el.scrollTop,
          domScrollHeight: el.scrollHeight,
          totalSize,
          placedTotalHeight: placedLayoutRef.current.totalHeight,
          viewHeight: el.clientHeight,
        });
        if (clamped !== undefined) {
          lastScrollTopRef.current = clamped;
          virtualApi.syncOffset(clamped);
          minimapPlaced.current?.(clamped);
        }
      }
      return;
    }
    const activeAnchor = disclosureAnchorRef.current;
    const activeDisclosure =
      activeAnchor !== null && performance.now() <= (activeAnchor.pending ? activeAnchor.latest : activeAnchor.until);
    if (activeDisclosure || canLoadNewer) return;
    const el = scroller.current;
    if (!el || el.clientHeight <= 0 || rows.length === 0) return;
    const maxTop = Math.max(0, Math.max(el.scrollHeight, placedLayoutRef.current.totalHeight) - el.clientHeight);
    if (Math.abs(maxTop - el.scrollTop) > 1) {
      const landed = writeProgrammaticScrollTop(el, maxTop, "follow");
      virtualApi.syncOffset(landed);
      minimapPlaced.current?.(landed);
    } else if (Math.abs(el.scrollTop - lastScrollTopRef.current) > 0.5) {
      // Browser natively clamped scrollTop when paddingEnd/composer/olderRoom shrank: mark the
      // resulting scroll event as our own layout echo so it never drops live-edge follow.
      noteProgrammaticWrite(el.scrollTop);
      virtualApi.syncOffset(el.scrollTop);
      minimapPlaced.current?.(el.scrollTop);
    }
  }, [
    released,
    pendingScroll,
    holdOffset,
    following,
    totalSize,
    paddingEnd,
    rows.length,
    box.height,
    canLoadNewer,
    virtualApi,
    writeProgrammaticScrollTop,
    noteProgrammaticWrite,
  ]);

  // Synchronously keep pinned to latest when the viewport resizes, unblock initial positioning
  // when a hidden/zero-height pane becomes visible/sized (preventing stuck `data-pending-scroll`),
  // and complete any initial scroll write that was clamped while `scrollHeight` was still 0.
  useLayoutEffect(() => {
    const el = scroller.current;
    if (!el) return;
    const doc = el.ownerDocument;
    const onVisibility = () => {
      const shown = !isPageHidden(doc);
      if ((!boxMeasuredRef.current || pendingScrollRef.current) && (shown || el.clientHeight > 0)) {
        setLayoutReadyTick((n) => n + 1);
        return;
      }
      if (
        shown &&
        !releasedRef.current &&
        !pendingScrollRef.current &&
        !activeGlideRef.current &&
        followingRef.current &&
        !canLoadNewer &&
        el.clientHeight > 0 &&
        rowsRef.current.length > 0
      ) {
        const maxTop = Math.max(0, Math.max(el.scrollHeight, placedLayoutRef.current.totalHeight) - el.clientHeight);
        if (Math.abs(el.scrollTop - maxTop) > 1) {
          const landed = writeProgrammaticScrollTop(el, maxTop, "follow");
          virtualApi.syncOffset(landed);
          minimapPlaced.current?.(landed);
        }
      }
    };
    const stopVisibility = subscribePageVisibilityWake(onVisibility, doc);
    const onResize = () => {
      if ((!boxMeasuredRef.current || pendingScrollRef.current) && el.clientHeight > 0) {
        setLayoutReadyTick((n) => n + 1);
        return;
      }
      const clampRetry = pendingClampRetryRef.current;
      if (
        clampRetry &&
        clampRetry.sessionId === lastSessionRef.current &&
        el.clientHeight > 0 &&
        el.scrollHeight > el.clientHeight
      ) {
        const maxNow = Math.max(0, el.scrollHeight - el.clientHeight);
        const desired = followingRef.current ? maxNow : Math.min(maxNow, clampRetry.targetTop);
        const landed = writeProgrammaticScrollTop(el, desired, "open");
        virtualApi.syncOffset(landed);
        minimapPlaced.current?.(landed);
        if (Math.abs(landed - desired) <= 2) pendingClampRetryRef.current = null;
        return;
      }
      if (releasedRef.current || pendingScrollRef.current || activeGlideRef.current || rowsRef.current.length === 0)
        return;
      if (!followingRef.current) {
        if (
          (resizeRestorePendingRef.current || performance.now() < resizingUntilRef.current) &&
          !draggingThumbRef.current &&
          !userScrollIntent(el).isScrollbarDragging() &&
          el.clientHeight > 0
        ) {
          restoreReadingAnchor(el);
        }
        return;
      }
      if (el.clientHeight <= 0) return;
      if (canLoadNewer) return;
      const activeAnchor = disclosureAnchorRef.current;
      if (
        activeAnchor !== null &&
        performance.now() <= (activeAnchor.pending ? activeAnchor.latest : activeAnchor.until)
      )
        return;
      const maxTop = Math.max(
        0,
        Math.max(el.scrollHeight, virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight) - el.clientHeight,
      );
      if (Math.abs(el.scrollTop - maxTop) > 0.5) {
        const landed = writeProgrammaticScrollTop(el, maxTop, "follow");
        virtualApi.syncOffset(landed);
        minimapPlaced.current?.(landed);
      }
    };
    const spacer = el.querySelector<HTMLElement>(":scope > .acpmux-spacer");
    const stopResize = observeElementsResize([el, spacer], onResize);
    return () => {
      stopVisibility();
      stopResize();
    };
  }, [canLoadNewer, virtualApi, writeProgrammaticScrollTop, restoreReadingAnchor]);

  // Shared helper to return to and pin the live edge (used by send, Jump to latest, End/Cmd-Down, and `canLoadNewer` completion).
  const pinToLatest = useCallback(
    (options: { focused: boolean; behavior?: ScrollBehavior; isSend?: boolean }) => {
      const { focused, behavior, isSend = false } = options;
      const el = scroller.current;
      disclosureOpenUntilRef.current = 0;
      disclosureAnchorRef.current = null;
      clearLiveTailSettle();
      setSendTopState((prev) =>
        prev.released
          ? {
              session: prev.session,
              promptId: prev.promptId,
              ...(prev.canonicalPromptId !== undefined ? { canonicalPromptId: prev.canonicalPromptId } : {}),
              room: prev.room,
            }
          : prev,
      );
      setLiveTailState((prev) =>
        prev.floor === 0 && prev.room === 0 && !prev.settling
          ? prev
          : { session: lastSessionRef.current, floor: 0, room: 0 },
      );
      const droppedTail = tailTracker.drop();
      const tookStack = !isSend && stackTracker.takeAll();
      if (droppedTail || tookStack) {
        setTailRoomState((prev) => (prev.hold === 0 ? prev : { session: prev.session, hold: 0 }));
        setRoomTick((n) => n + 1);
      }
      setFootHoldState(null);
      glideTokenRef.current += 1;
      stopListGlide();
      clearClampRetry();
      cancelResizeRestore();
      readerActedRef.current = true;
      openAtSettleUntilRef.current = 0;
      reservePlanner.noteUnder(undefined);
      applySubpixelLift(0);
      pinnedAnchorRef.current = null;
      readingAnchorRef.current = null;
      wheelGlideRef.current?.stop();
      if (el) stopScroll(el);
      activeGlideRef.current = false;
      virtualApi.cancelScroll();
      scrollIntentDirRef.current = "down";
      upwardWheelPxRef.current = 0;
      upwardScrollPxRef.current = 0;
      if (canLoadNewer && onReturnToLatest) {
        pendingLatestRef.current = { focused };
        void onReturnToLatest();
        return;
      }
      followingRef.current = true;
      setFollowingState(true);
      behindRef.current = false;
      setBehind(false);
      onFollowingChange?.(true);
      onFollowingAnchor?.(null);
      if (el) {
        const targetEnd = () => {
          const viewH = el.clientHeight > 0 ? el.clientHeight : box.height;
          return Math.max(0, Math.max(el.scrollHeight, placedLayoutRef.current.totalHeight) - viewH);
        };
        holdMomentum(el, targetEnd);
        const end = targetEnd();
        const dist = Math.abs(end - el.scrollTop);
        if (behavior !== "auto" && dist > 1 && motionMode(el.ownerDocument, el) === "full") {
          const glide = isSend
            ? (() => {
                const ms = sendClockMs(el);
                return ms > 0 ? { viewports: 1, curve: JUMP_CURVE, ms: () => ms } : undefined;
              })()
            : jumpGlide(el);
          if (glide) {
            const viewH = el.clientHeight > 0 ? el.clientHeight : box.height;
            const start = glide.viewports !== undefined ? jumpGlideStart(el.scrollTop, end, viewH) : el.scrollTop;
            if (start !== el.scrollTop) writeProgrammaticScrollTop(el, start, "jump");
            const ms = glide.ms(Math.abs(end - start));
            if (ms > 0) {
              const glideSession = lastSessionRef.current;
              const glideToken = ++glideTokenRef.current;
              const syncLanded = () => {
                activeGlideRef.current = false;
                const landed = el.scrollTop;
                recordProgrammaticWrite(landed);
                virtualApi.syncOffset(landed);
                minimapPlaced.current?.(landed);
              };
              const onCancel = () => {
                if (glideTokenRef.current !== glideToken || lastSessionRef.current !== glideSession) return;
                syncLanded();
                if (targetEnd() - el.scrollTop > NEAR_END_THRESHOLD) {
                  updateFollowing(false, true);
                  readingAnchorRef.current = captureReadingAnchor(el);
                }
              };
              activeGlideRef.current = true;
              animateScroll(el, targetEnd, ms, glide.curve, syncLanded, onCancel, { explicit: true });
              if (focused) focusComposer?.();
              return;
            }
          }
        }
        const landed = writeProgrammaticScrollTop(el, end, "jump");
        virtualApi.syncOffset(landed > 0 || end === 0 ? landed : end);
        minimapPlaced.current?.(landed > 0 || end === 0 ? landed : end);
        if (onAnchor) {
          placeDueRef.current = true;
          if (!restTimerRef.current) {
            restTimerRef.current = trailingTimer(() => {
              placeDueRef.current = false;
              const { onAnchor: save, currentAnchor: read } = restAnchorRef.current;
              save?.(followingRef.current ? null : read());
            });
          }
          restTimerRef.current.push(ANCHOR_REST_MS);
        }
      }
      if (focused) focusComposer?.();
    },
    [
      canLoadNewer,
      onReturnToLatest,
      onFollowingChange,
      onFollowingAnchor,
      onAnchor,
      virtualApi,
      box.height,
      reservePlanner,
      stackTracker,
      tailTracker,
      recordProgrammaticWrite,
      writeProgrammaticScrollTop,
      focusComposer,
      stopListGlide,
      clearClampRetry,
      cancelResizeRestore,
      applySubpixelLift,
      updateFollowing,
      clearLiveTailSettle,
      captureReadingAnchor,
      setSendTopState,
      setLiveTailState,
      setTailRoomState,
      setRoomTick,
      setFootHoldState,
    ],
  );

  // Pin to latest when the user sends a new prompt (following cmux's `scrollToBottomOnSend` rule).
  const sentTrackerRef = useRef({ sessionId, sends });
  useLayoutEffect(() => {
    const prev = sentTrackerRef.current;
    sentTrackerRef.current = { sessionId, sends };
    if (prev.sessionId !== sessionId || prev.sends === sends) return;
    readerActedRef.current = true;
    openAtSettleUntilRef.current = 0;
    disclosureAnchorRef.current = null;
    clearLiveTailSettle();
    setLiveTailState((prev) =>
      prev.floor === 0 && prev.room === 0 && !prev.settling ? prev : { session: sessionId, floor: 0, room: 0 },
    );
    setFootHoldState(null);

    const el = scroller.current;
    const atLatest = followingRef.current && !canLoadNewer && rows.length > 0;
    if (el) noteSendFromLatest(atLatest, el);

    if (!shouldScrollToBottomAfterSend(scrollToBottomOnSend, atLatest)) return;

    pinToLatest({ focused: false, behavior: atLatest ? "auto" : "smooth", isSend: true });
  }, [sessionId, sends, rows.length, canLoadNewer, scrollToBottomOnSend, pinToLatest, clearLiveTailSettle]);

  // Complete a queued Jump-to-latest once `canLoadNewer` finishes returning to the newest page.
  useLayoutEffect(() => {
    const waits = pendingLatestRef.current;
    if (canLoadNewer || !waits) return;
    pendingLatestRef.current = null;
    pinToLatest({ focused: waits.focused, behavior: "auto" });
  }, [canLoadNewer, pinToLatest]);

  // Proactive newer-history prefetch when scrolling downward in a historical window.
  // Accepts already-measured scroll geometry so scroll handlers avoid post-write layout reads.
  const maybeFetchNewer = useCallback(
    (measured?: { top: number; viewH: number; maxTop: number }) => {
      const el = scroller.current;
      if (!el || pendingScrollRef.current) return;
      if (!canLoadNewer || !onLoadNewer || newerAskInFlightRef.current || scrollIntentDirRef.current !== "down") return;
      const viewH = measured ? measured.viewH : el.clientHeight;
      const threshold = Math.max(viewH * NEWER_PREFETCH_VIEWPORTS, NEWER_PREFETCH_MIN_PX);
      const distEnd = measured
        ? Math.max(0, measured.maxTop - newerRoomPx - measured.top)
        : Math.max(0, el.scrollHeight - newerRoomPx - el.clientHeight - el.scrollTop);
      if (distEnd < threshold) {
        const token = ++newerAskTokenRef.current;
        newerAskInFlightRef.current = true;
        void Promise.resolve(onLoadNewer()).finally(() => {
          if (newerAskTokenRef.current === token) newerAskInFlightRef.current = false;
        });
      }
    },
    [canLoadNewer, onLoadNewer, newerRoomPx],
  );

  // Check edges after rows or height changes (e.g., short initial page or after a page lands).
  useEffect(() => {
    if (!pendingScroll && rows.length > 0) {
      checkOlder(false, false);
      maybeFetchNewer();
    }
  }, [pendingScroll, rows, box.height, checkOlder, maybeFetchNewer]);

  useEffect(
    () => () => {
      stopListGlide();
      cancelAnimationFrame(clampRetryRafRef.current);
      clampRetryRafRef.current = 0;
      cancelAnimationFrame(writeGraceRafRef.current);
      writeGraceRafRef.current = 0;
      cancelAnimationFrame(reportRafRef.current);
      reportRafRef.current = 0;
      cancelAnimationFrame(pendingScrollSyncRafRef.current);
      pendingScrollSyncRafRef.current = 0;
      postPaintRunRef.current = undefined;
      if (postPaintChannelRef.current) {
        postPaintChannelRef.current.port1.onmessage = null;
        postPaintChannelRef.current.port1.close?.();
        postPaintChannelRef.current.port2.close?.();
        postPaintChannelRef.current = null;
      }
      placeDueRef.current = false;
      restTimerRef.current?.stop();
    },
    [stopListGlide],
  );

  useLayoutEffect(() => {
    restAnchorRef.current = { onAnchor, currentAnchor };
  });

  useEffect(() => {
    if (!pendingScroll) scheduleVisibleReport();
  }, [pendingScroll, scheduleVisibleReport, rows, sessionId]);

  // Imperative soft edges + scroll state attributes (zero React re-renders per scroll pixel).
  // `fromScrollEvent`: only genuine reader-driven scroll events update reader scroll intent,
  // `adapter.noteMove(true)`, or drop live-edge following; echoes of our own programmatic writes
  // never suppress `playSendMorph` or cause false unfollows.
  const syncScrollVisuals = useCallback(
    (fromScrollEvent = false): boolean => {
      const el = scroller.current;
      if (!el) return false;
      // Never let hidden-tab layout clamps or zero-height background frames corrupt scroll tracking
      // or disengage live-edge following (e.g., rapid Chat <-> Terminal tab switching).
      // During React layout commits (`!fromScrollEvent`), reading `clientHeight`/`scrollTop`/`scrollHeight`
      // right after DOM mutations forces a full synchronous style+layout pass. Reuse tracked geometry
      // once measured; genuine scroll events still read live DOM coordinates.
      const useTrackedGeometry =
        !fromScrollEvent && boxMeasuredRef.current && boxHeightRef.current > 0 && lastClientSizeRef.current.h > 0;
      const clientH = useTrackedGeometry ? boxHeightRef.current : el.clientHeight;
      if (fromScrollEvent && (releasedRef.current || clientH <= 0 || isPageHidden(el.ownerDocument))) {
        return false;
      }
      let top = useTrackedGeometry ? lastScrollTopRef.current : el.scrollTop;
      const prevTop = lastScrollTopRef.current;
      lastScrollTopRef.current = top;
      const delta = top - prevTop;
      const now = performance.now();
      const ring = recentWritesRef.current;
      let matchedIdx = -1;
      if (ring) {
        for (let i = ring.length - 1; i >= 0; i -= 1) {
          const entry = ring[i]!;
          if (Math.abs(top - entry.top) <= 1.5 && (writeGracePendingRef.current || now - entry.at < OWN_WRITE_MS)) {
            matchedIdx = i;
            break;
          }
        }
      }
      const matchedOwnWrite = matchedIdx >= 0;
      if (fromScrollEvent && matchedOwnWrite && ring) ring.splice(0, matchedIdx + 1);
      const viewH = clientH > 0 ? clientH : box.height;
      let scrollH = useTrackedGeometry
        ? Math.max(virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight)
        : el.scrollHeight;
      let domMaxTop = Math.max(0, scrollH - viewH);
      const isLayoutBottomClamp =
        fromScrollEvent &&
        !matchedOwnWrite &&
        followingRef.current &&
        delta < -0.5 &&
        Math.max(0, domMaxTop - top) <= 1.5 &&
        upwardWheelPxRef.current < WHEEL_BREAK_PX &&
        !draggingThumbRef.current &&
        !userScrollIntent(el).scrolledByHand();
      const isOwnEcho = activeGlideRef.current || matchedOwnWrite || isLayoutBottomClamp;
      const readerMoved = fromScrollEvent && !isOwnEcho;
      const prevClient = lastClientSizeRef.current;
      if (clientH > 0 && prevClient.h <= 0) lastClientSizeRef.current = { w: prevClient.w, h: clientH };
      const clientW = fromScrollEvent && clientH > 0 && prevClient.h > 0 && prevClient.w > 0 ? el.clientWidth : 0;
      const boxResizedNow =
        fromScrollEvent &&
        clientH > 0 &&
        clientW > 0 &&
        prevClient.h > 0 &&
        prevClient.w > 0 &&
        (Math.abs(clientH - prevClient.h) > 0.5 || Math.abs(clientW - prevClient.w) > 0.5);
      if (boxResizedNow) {
        resizingUntilRef.current = performance.now() + RESIZE_SETTLE_MS;
        if (!followingRef.current) resizeRestorePendingRef.current = true;
      }
      let clampedOlder = false;
      let clampedNewer = false;
      if (readerMoved) {
        if (ring) ring.length = 0;
        writeGracePendingRef.current = false;
        readerActedRef.current = true;
        openAtSettleUntilRef.current = 0;
        disclosureAnchorRef.current = null;
        clearClampRetry();
        pinnedAnchorRef.current = null;
        if (workingRef.current && delta < -0.5) {
          const viewEnd = Math.ceil(top + viewH);
          clearLiveTailSettle();
          setLiveTailState((prev) =>
            prev.session === lastSessionRef.current && (prev.floor > viewEnd || prev.settling)
              ? { session: prev.session, floor: Math.min(prev.floor, viewEnd), room: prev.room }
              : prev,
          );
        }
        if (subpixelLiftRef.current !== 0) applySubpixelLift(0);
        if (delta < -0.5) scrollIntentDirRef.current = "up";
        else if (delta > 0.5) scrollIntentDirRef.current = "down";
        if (Math.abs(delta) > 0.5) scrollWarmTracker.noteScroll(delta, now);
        if (Math.abs(delta) > 0.5) olderAsk.scrolled(delta);
        noteReaderScroll();
        pageScrollQuiet()?.scrolled();
        markReserveScrolling();
        // Keep wheel/momentum flings out of unloaded older/newer reserve space while letting a
        // scrollbar-thumb drag scrub freely across the full track.
        if (!draggingThumbRef.current && !userScrollIntent(el).isScrollbarDragging()) {
          const floor = Math.max(0, olderRoomRef.current - holdOffsetRef.current);
          const loadedMaxTop = Math.max(floor, domMaxTop - newerRoomRef.current);
          if (floor > 0.5 && top < floor - 0.5) {
            top = writeProgrammaticScrollTop(el, floor, "anchor");
            virtualApi.syncOffset(top);
            clampedOlder = true;
          } else if (newerRoomRef.current > 0.5 && delta > 0.5 && top > loadedMaxTop + 0.5) {
            top = writeProgrammaticScrollTop(el, loadedMaxTop, "anchor");
            virtualApi.syncOffset(top);
            clampedNewer = true;
          }
          if (clampedOlder || clampedNewer) {
            scrollH = el.scrollHeight;
            domMaxTop = Math.max(0, scrollH - viewH);
          }
        }
      }
      const domBelow = Math.max(0, domMaxTop - top);
      const maxTop = Math.max(domMaxTop, Math.max(0, placedLayoutRef.current.totalHeight - viewH));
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

      // Re-engage live-edge following only when user actively scrolls DOWN back to the bottom
      // without an active text selection (never on an upward scroll step near the bottom).
      const resizing = boxResizedNow || performance.now() < resizingUntilRef.current;
      // Only a move that leaves the view off its end counts: content shrinking under a view at the end clamps
      // the offset up to the new end, which is no reader's move even inside the input window `scrolledByHand`
      // keeps (that window lets such a clamp through `isLayoutBottomClamp` as a reader move).
      if (readerMoved && followingRef.current && !resizing && !clampedOlder && !clampedNewer) {
        if (delta < -0.5 && domBelow > 1.5) {
          if (now - upwardScrollAtRef.current > UP_SCROLL_GESTURE_MS) upwardScrollPxRef.current = 0;
          upwardScrollPxRef.current += -delta;
          upwardScrollAtRef.current = now;
        } else if (delta > 0.5) upwardScrollPxRef.current = Math.max(0, upwardScrollPxRef.current - delta);
      }
      const pulledUpByReader =
        upwardWheelPxRef.current >= WHEEL_BREAK_PX ||
        upwardScrollPxRef.current >= WHEEL_BREAK_PX ||
        draggingThumbRef.current ||
        (!resizing && (pointerInScrollerRef.current || domBelow > FOLLOW_END_THRESHOLD));
      if (
        readerMoved &&
        !followingRef.current &&
        !canLoadNewer &&
        scrollIntentDirRef.current === "down" &&
        (draggingThumbRef.current ||
          userScrollIntent(el).isScrollbarDragging() ||
          (readerDownAtRef.current !== undefined && now - readerDownAtRef.current <= USER_SCROLL_INTENT_MS)) &&
        delta > 0 &&
        below <= REACHED_END_TOLERANCE &&
        !hasSelectionInside(el)
      ) {
        upwardWheelPxRef.current = 0;
        upwardScrollPxRef.current = 0;
        setSendTopState((prev) =>
          prev.released
            ? {
                session: prev.session,
                promptId: prev.promptId,
                ...(prev.canonicalPromptId !== undefined ? { canonicalPromptId: prev.canonicalPromptId } : {}),
                room: prev.room,
              }
            : prev,
        );
        updateFollowing(true, true);
      } else if (readerMoved && followingRef.current && delta < -0.5 && pulledUpByReader) {
        upwardWheelPxRef.current = 0;
        upwardScrollPxRef.current = 0;
        setSendTopState((prev) => (prev.room === 0 || prev.released ? prev : { ...prev, released: true }));
        // Off at once, as `stopFollowing` does: a row landing before the next render must not pin the
        // reader back through TanStack's end anchor (`followOnAppend`, `scrollEndThreshold`).
        virtualApi.disableEndAnchor();
        updateFollowing(false, true);
      } else if (readerMoved && !followingRef.current && delta < -0.5) {
        // If a disclosure expand turned following off without releasing sendTopRoom, a subsequent
        // upward scroll still freezes sendTopRoom so later growth/expands do not clamp scrollTop.
        setSendTopState((prev) => (prev.room === 0 || prev.released ? prev : { ...prev, released: true }));
      }
      // Genuine non-clamp reader scroll cancels any pending resize anchor restore and captures the
      // new anchor purely from placedLayout geometry (zero DOM reads / zero FSL at 120Hz).
      if (
        readerMoved &&
        !followingRef.current &&
        (!resizing || (!boxResizedNow && domBelow > 1 && Math.abs(delta) > 0.5))
      ) {
        cancelResizeRestore();
        readingAnchorRef.current = captureReadingAnchorFromLayout(top);
      }

      // Once Jump to latest appears, keep it shown until the reader reaches the latest message.
      const nextBehind =
        canLoadNewer ||
        (!followingRef.current && (below > BEHIND_THRESHOLD || (behindRef.current && below > NEAR_END_THRESHOLD)));
      if (behindRef.current !== nextBehind) {
        behindRef.current = nextBehind;
        setBehind(nextBehind);
      }

      // The rail's band follows every scroll from the offset read above: no second layout read here.
      minimapPlaced.current?.(top);
      if (reservePlanner.noteUnder(followingRef.current ? undefined : Math.max(0, top - olderRoomRef.current))) {
        setReserveTick((t) => t + 1);
      }
      adapter.noteMove(readerMoved);
      scheduleVisibleReport();
      if (readerMoved) {
        checkOlder(true, clampedOlder || delta < -0.5, { top, viewH, scrollH });
        if (clampedNewer) scrollIntentDirRef.current = "down";
        maybeFetchNewer({ top, viewH, maxTop: domMaxTop });
      }

      if (readerMoved && onAnchor) {
        placeDueRef.current = true;
        if (!restTimerRef.current) {
          restTimerRef.current = trailingTimer(() => {
            placeDueRef.current = false;
            const { onAnchor: save, currentAnchor: read } = restAnchorRef.current;
            save?.(followingRef.current ? null : read());
          });
        }
        restTimerRef.current.push(ANCHOR_REST_MS);
      }
      return readerMoved;
    },
    [
      box.height,
      canLoadNewer,
      clearClampRetry,
      cancelResizeRestore,
      updateFollowing,
      captureReadingAnchorFromLayout,
      virtualApi,
      reservePlanner,
      scrollWarmTracker,
      markReserveScrolling,
      writeProgrammaticScrollTop,
      scheduleVisibleReport,
      olderAsk,
      checkOlder,
      maybeFetchNewer,
      onAnchor,
      adapter,
      applySubpixelLift,
      clearLiveTailSettle,
      setLiveTailState,
      setSendTopState,
    ],
  );

  useLayoutEffect(() => {
    syncScrollVisuals(false);
  }, [syncScrollVisuals, sessionId, placedLayout, totalSize, box.height]);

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
    const readerMoved = syncScrollVisuals(true);
    if (!readerMoved || pendingScrollSyncRafRef.current !== 0) return;
    pendingScrollSyncRafRef.current = requestAnimationFrame(() => {
      pendingScrollSyncRafRef.current = 0;
      const checkAfterPaint = () => {
        const el = scroller.current;
        if (!el || Math.abs(el.scrollTop - lastScrollTopRef.current) <= 0.5) return;
        syncScrollVisuals(true);
      };
      // Reading el.scrollTop inside rAF runs before Blink's lifecycle and forces a synchronous
      // layout of every newly mounted virtual row (~3 ms/frame). Deferring the settle check to a
      // post-paint task lets Blink lay out once per frame cleanly while keeping jsdom tests sync.
      const Channel = (
        scroller.current?.ownerDocument.defaultView as (Window & { MessageChannel?: typeof MessageChannel }) | null
      )?.MessageChannel;
      if (typeof Channel === "function") {
        let ch = postPaintChannelRef.current;
        if (!ch) {
          ch = new Channel();
          ch.port1.onmessage = () => {
            const run = postPaintRunRef.current;
            postPaintRunRef.current = undefined;
            run?.();
          };
          postPaintChannelRef.current = ch;
        }
        postPaintRunRef.current = checkAfterPaint;
        ch.port2.postMessage(null);
      } else {
        checkAfterPaint();
      }
    });
  }, [syncScrollVisuals]);

  // Jump to latest action (glides on cmux's curve when motion is full, or reloads tail if `canLoadNewer`).
  const jumpToLatest = useCallback(
    (focused: boolean, behavior?: ScrollBehavior) => {
      pinToLatest({ focused, behavior });
    },
    [pinToLatest],
  );

  // Hold wheel over the bottom dock stack so it never leaks into the transcript underneath.
  useEffect(() => (dock ? installDockWheelHold(dock) : undefined), [dock]);

  const maybeReengageAtBottom = useCallback(
    (measured?: { top: number; viewH: number; scrollH: number }) => {
      const el = scroller.current;
      if (!el || followingRef.current || canLoadNewer || hasSelectionInside(el)) return;
      if (performance.now() < disclosureOpenUntilRef.current) return;
      const viewH = measured ? measured.viewH : el.clientHeight > 0 ? el.clientHeight : box.height;
      const scrollH = measured ? measured.scrollH : el.scrollHeight;
      const maxTop = Math.max(0, Math.max(scrollH, placedLayoutRef.current.totalHeight) - viewH);
      const rawBelow = maxTop - (measured ? measured.top : el.scrollTop);
      if (Math.abs(rawBelow) <= REACHED_END_TOLERANCE) {
        upwardWheelPxRef.current = 0;
        upwardScrollPxRef.current = 0;
        updateFollowing(true, true);
      }
    },
    [box.height, canLoadNewer, updateFollowing],
  );

  // Keep latest handlers in a ref so mount-once wheel/glide/gutter listeners never tear down mid-scroll.
  const giveTrayRoomOnWheel = useCallback(() => {
    if (!followingRef.current || releasedRef.current || stackOpenedRef.current <= 0.5) return false;
    if (!stackTracker.giveTray()) return false;
    flushSync(() => {
      stopFollowing();
      setRoomTick((n) => n + 1);
    });
    return true;
  }, [stackTracker, stopFollowing, setRoomTick]);
  const inputHandlersRef = useRef({
    stopFollowing,
    stopListGlide,
    jumpToLatest,
    checkOlder,
    maybeFetchNewer,
    maybeReengageAtBottom,
    writeProgrammaticScrollTop,
    freezeFootRoomForDisclosure,
    holdLiveTailForDisclosure,
    captureDisclosureAnchor,
    prepareDisclosureClose,
    giveTrayRoomOnWheel,
    canLoadOlder: canLoadOlder && Boolean(onLoadOlder),
    canLoadNewer: canLoadNewer && Boolean(onLoadNewer),
  });
  useLayoutEffect(() => {
    inputHandlersRef.current = {
      stopFollowing,
      stopListGlide,
      jumpToLatest,
      checkOlder,
      maybeFetchNewer,
      maybeReengageAtBottom,
      writeProgrammaticScrollTop,
      freezeFootRoomForDisclosure,
      holdLiveTailForDisclosure,
      captureDisclosureAnchor,
      prepareDisclosureClose,
      giveTrayRoomOnWheel,
      canLoadOlder: canLoadOlder && Boolean(onLoadOlder),
      canLoadNewer: canLoadNewer && Boolean(onLoadNewer),
    };
  });

  // Install notched-mouse smoothing (`installWheelGlide`), dock/jump wheel pass-through,
  // gutter drag selection, scrollbar fade, and native wheel/scrollbar-drag/keyboard listeners once per mount.
  const gutterReleaseRef = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    const el = scroller.current;
    if (!el) return;
    // Install user-scroll-intent capture listeners FIRST (handles railOwnsWheel, drag, scroll keys),
    // then momentum hold so a Jump-to-latest or send mid-fling absorbs WebKit's leftover momentum.
    const removeUserScrollIntent = attachUserScrollIntent(el);
    const removeMomentumHold = installMomentumHold(el, () => activeGlideRef.current);
    const glide = installWheelGlide(el);
    wheelGlideRef.current = glide;
    const main = el.closest(".acpmux-stage")?.parentElement?.closest<HTMLElement>(".acpmux-main") ?? null;
    // A wheel over the dock or Jump to latest scrolls the transcript from here (`installWheelPassThrough`,
    // the gutter's drag): it is the reader's own input, so one down may bring following back at the end.
    const scrollByDelta = (delta: number) => {
      if (delta > 0) readerDownAtRef.current = performance.now();
      else if (delta < 0) readerDownAtRef.current = undefined;
      writeScrollBy(el, delta, "wheel");
    };
    const removePassThrough = main ? installWheelPassThrough(el, main, scrollByDelta) : undefined;
    const rowsHost = thread.current;
    const gutter = rowsHost
      ? installGutterSelect(el, rowsHost, () => userScrollIntent(el).mark(), NOOP, main, scrollByDelta)
      : undefined;
    gutterReleaseRef.current = gutter?.release;
    const stopFade = followShownScrollerFade(el, SHOWN_INK_PROPERTIES, experimentArm(thumbMotion));

    const onNativeWheel = (event: WheelEvent) => {
      if (railOwnsWheel(event)) return;
      const trackedH = boxMeasuredRef.current && boxHeightRef.current > 0 ? boxHeightRef.current : 0;
      let clientH = trackedH;
      const px =
        event.deltaMode === 2
          ? wheelPixels(event, clientH > 0 ? clientH : (clientH = el.clientHeight))
          : wheelPixels(event, 0);
      // Horizontal drift (`deltaY === 0`) neither advances nor resets upward scroll accumulation.
      if (px === 0) return;
      // Inner scrollable tool outputs / code blocks consume their own wheel before reaching the transcript.
      const scrollsTranscript =
        typeof event.composedPath !== "function" || (px < 0 ? wheelScrollsUp(event, el) : wheelScrollsDown(event, el));
      if (!scrollsTranscript) return;
      inputHandlersRef.current.stopListGlide();
      resizingUntilRef.current = 0;
      resizeRestorePendingRef.current = false;
      openAtSettleUntilRef.current = 0;
      adapter.noteMove(true);
      pageScrollQuiet()?.scrolled();
      markReserveScrolling();
      const viewH =
        clientH > 0 ? clientH : lastClientSizeRef.current.h > 0 ? lastClientSizeRef.current.h : el.clientHeight;
      if (px < 0) {
        scrollIntentDirRef.current = "up";
        readerDownAtRef.current = undefined;
        const wheelNow = performance.now();
        if (wheelNow - upwardWheelAtRef.current > UP_SCROLL_GESTURE_MS) upwardWheelPxRef.current = 0;
        upwardWheelPxRef.current += -px;
        upwardWheelAtRef.current = wheelNow;
        if (followingRef.current && upwardWheelPxRef.current >= WHEEL_BREAK_PX) {
          inputHandlersRef.current.stopFollowing();
        }
        if (inputHandlersRef.current.canLoadOlder) {
          const top = el.scrollTop;
          const atTop = top <= originRef.current + 1;
          olderAsk.wheeledUp(-px, atTop);
          const scrollH = el.scrollHeight;
          inputHandlersRef.current.checkOlder(true, true, viewH > 0 ? { top, viewH, scrollH } : undefined);
        }
      } else {
        scrollIntentDirRef.current = "down";
        readerDownAtRef.current = performance.now();
        upwardWheelPxRef.current = Math.max(0, upwardWheelPxRef.current - px);
        if (inputHandlersRef.current.giveTrayRoomOnWheel()) return;
        if (!followingRef.current || inputHandlersRef.current.canLoadNewer) {
          const top = el.scrollTop;
          const scrollH = el.scrollHeight;
          const measured = viewH > 0 ? { top, viewH, scrollH } : undefined;
          inputHandlersRef.current.maybeReengageAtBottom(measured);
          inputHandlersRef.current.maybeFetchNewer(
            measured ? { top, viewH, maxTop: Math.max(0, scrollH - viewH) } : undefined,
          );
        }
      }
    };
    const onPointerDown = (event: PointerEvent) => {
      pointerInScrollerRef.current = true;
      inputHandlersRef.current.stopListGlide();
      adapter.noteInput();
      const rect = el.getBoundingClientRect();
      const onScrollbar = event.clientX >= rect.left + el.clientWidth;
      draggingThumbRef.current = onScrollbar;
      if (reservePlanner.setDragging(onScrollbar)) setReserveTick((t) => t + 1);
      if (onScrollbar) {
        resizingUntilRef.current = 0;
        resizeRestorePendingRef.current = false;
        openAtSettleUntilRef.current = 0;
        inputHandlersRef.current.stopFollowing();
      }
    };
    const onPointerEnd = () => {
      pointerInScrollerRef.current = false;
      draggingThumbRef.current = false;
      if (reservePlanner.setDragging(false)) setReserveTick((t) => t + 1);
    };
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return;
      if (editableTarget(event.target)) return;
      adapter.noteInput();
      if (scrollerHandlesLatestArrowDown(event)) {
        event.preventDefault();
        inputHandlersRef.current.jumpToLatest(false);
      } else if (
        event.key === "PageUp" ||
        event.key === "ArrowUp" ||
        event.key === "Home" ||
        (event.key === " " && event.shiftKey)
      ) {
        resizingUntilRef.current = 0;
        resizeRestorePendingRef.current = false;
        openAtSettleUntilRef.current = 0;
        scrollIntentDirRef.current = "up";
        readerDownAtRef.current = undefined;
        inputHandlersRef.current.stopFollowing();
      } else if (
        event.key === "PageDown" ||
        event.key === "ArrowDown" ||
        event.key === "End" ||
        (event.key === " " && !event.shiftKey)
      ) {
        readerDownAtRef.current = performance.now();
        resizingUntilRef.current = 0;
        resizeRestorePendingRef.current = false;
        openAtSettleUntilRef.current = 0;
        inputHandlersRef.current.stopListGlide();
        scrollIntentDirRef.current = "down";
        if (event.key !== "PageDown" && event.key !== " ") inputHandlersRef.current.maybeReengageAtBottom();
      }
    };
    const doc = el.ownerDocument;
    const win = doc.defaultView;
    const onDocumentKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || !toLatestKey(event) || event.target !== doc.body) return;
      if (editableTarget(event.target)) return;
      event.preventDefault();
      inputHandlersRef.current.jumpToLatest(false);
    };
    let pressedToggleAt: { x: number; y: number } | undefined;
    const onDisclosurePointerDown = (event: PointerEvent) => {
      const toggle = event.button === 0 ? foldToggleAt(event.target, el) : undefined;
      pressedToggleAt = toggle ? { x: event.clientX, y: event.clientY } : undefined;
    };
    const onDisclosureClick = (event: MouseEvent) => {
      const toggle = foldToggleAt(event.target, el);
      const at = pressedToggleAt;
      pressedToggleAt = undefined;
      if (!toggle || !deliberateClick(event, toggle, at)) return;
      if (opensBody(toggle)) {
        inputHandlersRef.current.freezeFootRoomForDisclosure();
        inputHandlersRef.current.holdLiveTailForDisclosure();
        inputHandlersRef.current.captureDisclosureAnchor(toggle);
        disclosureOpenUntilRef.current = performance.now() + MOTION_MS.large;
        if (followingRef.current) {
          freezeStackRef.current();
          inputHandlersRef.current.stopFollowing({ releaseSendTop: false });
        }
      } else {
        inputHandlersRef.current.prepareDisclosureClose(el, toggle);
      }
    };
    // A finger drag: moving up scrolls the rows down (the reader's own down input), moving down scrolls up.
    let touchY: number | undefined;
    const onTouchStart = (event: TouchEvent) => {
      touchY = event.touches[0]?.clientY;
    };
    const onTouchMove = (event: TouchEvent) => {
      const y = event.touches[0]?.clientY;
      if (y === undefined || touchY === undefined) return;
      if (y < touchY - 0.5) readerDownAtRef.current = performance.now();
      else if (y > touchY + 0.5) readerDownAtRef.current = undefined;
      touchY = y;
    };
    el.addEventListener("touchstart", onTouchStart, { passive: true });
    el.addEventListener("touchmove", onTouchMove, { passive: true });
    el.addEventListener("wheel", onNativeWheel, { passive: true });
    el.addEventListener("pointerdown", onPointerDown, { passive: true });
    el.addEventListener("pointerdown", onDisclosurePointerDown, { capture: true, passive: true });
    el.addEventListener("click", onDisclosureClick, { capture: true });
    doc.addEventListener("pointerup", onPointerEnd, { passive: true });
    doc.addEventListener("pointercancel", onPointerEnd, { passive: true });
    doc.addEventListener("lostpointercapture", onPointerEnd, { passive: true });
    win?.addEventListener("blur", onPointerEnd, { passive: true });
    el.addEventListener("keydown", onKeyDown);
    doc.addEventListener("keydown", onDocumentKeyDown);
    return () => {
      el.removeEventListener("touchstart", onTouchStart);
      el.removeEventListener("touchmove", onTouchMove);
      el.removeEventListener("wheel", onNativeWheel);
      el.removeEventListener("pointerdown", onPointerDown);
      el.removeEventListener("pointerdown", onDisclosurePointerDown, { capture: true });
      el.removeEventListener("click", onDisclosureClick, { capture: true });
      doc.removeEventListener("pointerup", onPointerEnd);
      doc.removeEventListener("pointercancel", onPointerEnd);
      doc.removeEventListener("lostpointercapture", onPointerEnd);
      win?.removeEventListener("blur", onPointerEnd);
      el.removeEventListener("keydown", onKeyDown);
      doc.removeEventListener("keydown", onDocumentKeyDown);
      stopFade();
      gutterReleaseRef.current = undefined;
      gutter?.remove();
      removePassThrough?.();
      glide.remove();
      removeMomentumHold();
      removeUserScrollIntent();
      if (wheelGlideRef.current === glide) wheelGlideRef.current = undefined;
    };
  }, [adapter, markReserveScrolling, olderAsk, reservePlanner, virtualApi]);

  useEffect(() => () => gutterReleaseRef.current?.(), [sessionId]);
  useEffect(() => () => stopReadingAloud(), [sessionId]);
  useLayoutEffect(() => (scroller.current ? keepTabOnScreen(scroller.current) : undefined), []);
  useLayoutEffect(() => endOffscreenMotion(scroller.current), []);

  const onJumpLatest = useCallback(
    (focused: boolean) => {
      const asks = needsYou?.count ?? 0;
      const here = asks - (needsYou?.elsewhere ?? 0);
      const shouldScroll = asks === 0 || (behind && here > 0);
      if (shouldScroll) jumpToLatest(focused);
      if (needsYou && asks > 0) needsYou.next(shouldScroll);
    },
    [needsYou, behind, jumpToLatest],
  );

  // Imperative row scrolling helper used by Prompt Rail, Find, Reveal, Keys, JumpUp, and `placeNow`.
  // Kept referentially stable across streamed tokens so `ThreadMinimap` (`React.memo`) never re-renders
  // on tokens; jumps arriving from child `useLayoutEffect`s before parent refs update queue in `pendingRailJumpRef`.
  const scrollToRowById = useCallback(
    (
      rowId: string,
      offsetFromTop?: number,
      within = 0,
      _behavior: ScrollBehavior = "auto",
      glide?: RowGlide,
    ): boolean => {
      const idx = rowIndexOf(rowsRef.current, rowId);
      if (idx === undefined) return false;
      const el = scroller.current;
      disclosureOpenUntilRef.current = 0;
      disclosureAnchorRef.current = null;
      glideTokenRef.current += 1;
      stopListGlide();
      cancelResizeRestore();
      wheelGlideRef.current?.stop();
      if (el) stopScroll(el);
      stopFollowing();
      const targetFor = () => {
        const curIdx = rowIndexOf(rowsRef.current, rowId);
        if (curIdx === undefined) return el?.scrollTop ?? 0;
        const top = placedLayoutRef.current.geometry.topAt(curIdx);
        const useTracked = boxMeasuredRef.current && boxHeightRef.current > 0;
        const viewH = useTracked ? boxHeightRef.current : el && el.clientHeight > 0 ? el.clientHeight : box.height;
        const max = el
          ? Math.max(
              0,
              (useTracked
                ? Math.max(virtualApi.getTotalSize(), placedLayoutRef.current.totalHeight)
                : Math.max(el.scrollHeight, placedLayoutRef.current.totalHeight)) - viewH,
            )
          : Math.max(0, placedLayoutRef.current.totalHeight);
        const floor = olderRoomRef.current;
        const ceiling = newerRoomRef.current > 0 ? Math.max(floor, max - newerRoomRef.current) : max;
        return Math.max(floor, Math.min(ceiling, top + within - (offsetFromTop ?? 0)));
      };
      const target = targetFor();
      const useGlide = glide !== undefined && el !== null && motionMode(el.ownerDocument, el) === "full";
      if (useGlide) {
        const viewH = el.clientHeight > 0 ? el.clientHeight : box.height;
        const from = el.scrollTop - subpixelLiftRef.current;
        const start = glide.viewports !== undefined ? jumpGlideStart(from, target, viewH) : from;
        const ms = glide.ms(Math.abs(target - start));
        if (ms > 0) {
          applySubpixelLift(0);
          if (Math.abs(start - el.scrollTop) > 0.5) writeProgrammaticScrollTop(el, start, "glide");
          const begun = performance.now();
          activeGlideRef.current = true;
          const step = () => {
            listGlideFrameRef.current = 0;
            if (!activeGlideRef.current) return;
            const end = targetFor();
            const progress = Math.min(1, Math.max(0, (performance.now() - begun) / ms));
            const eased = bezierAt(glide.curve, progress);
            if (progress >= 1) {
              activeGlideRef.current = false;
              const landed = writeProgrammaticScrollTop(el, end, "glide");
              const shift = landed - end;
              applySubpixelLift(shift);
              const curIdx = rowIndexOf(rowsRef.current, rowId);
              if (curIdx !== undefined) {
                const anchor = {
                  sessionId: lastSessionRef.current,
                  rowId,
                  screenY:
                    topInset +
                    (Math.abs(shift) <= 1 ? shift : 0) +
                    placedLayoutRef.current.geometry.topAt(curIdx) +
                    THREAD_TOP -
                    landed,
                };
                pinnedAnchorRef.current = anchor;
                readingAnchorRef.current = anchor;
              }
              virtualApi.syncOffset(landed > 0 || end === 0 ? landed : end);
              minimapPlaced.current?.(end);
              syncScrollVisuals(false);
              return;
            }
            const next = start + (end - start) * eased;
            const landed = writeProgrammaticScrollTop(el, next, "glide");
            virtualApi.syncOffset(landed > 0 || next === 0 ? landed : next);
            minimapPlaced.current?.(next);
            listGlideFrameRef.current = requestAnimationFrame(step);
          };
          listGlideFrameRef.current = requestAnimationFrame(step);
          return true;
        }
      }
      if (el) {
        const landed = writeProgrammaticScrollTop(el, target, "anchor");
        const shift = landed - target;
        applySubpixelLift(shift);
        const anchor = {
          sessionId: lastSessionRef.current,
          rowId,
          screenY:
            topInset +
            (Math.abs(shift) <= 1 ? shift : 0) +
            placedLayoutRef.current.geometry.topAt(idx) +
            THREAD_TOP -
            landed,
        };
        pinnedAnchorRef.current = anchor;
        readingAnchorRef.current = anchor;
        const synced = landed > 0 || target === 0 ? landed : target;
        virtualApi.syncOffset(synced);
        minimapPlaced.current?.(target);
      }
      syncScrollVisuals(false);
      return true;
    },
    [
      box.height,
      topInset,
      stopListGlide,
      cancelResizeRestore,
      stopFollowing,
      applySubpixelLift,
      virtualApi,
      writeProgrammaticScrollTop,
      syncScrollVisuals,
    ],
  );

  // Sync adapter snapshot before shared hooks run their effects.
  useLayoutEffect(() => {
    adapter.sync({
      scroller: scroller.current,
      thread: thread.current,
      rows,
      layout: placedLayout,
      viewHeight: box.height,
      topInset,
      dockSpace: stack.space,
      footRoom: origin,
      following: followingRef.current,
      released,
      onScrollToRow: (rowId, topOffset, within, glide) =>
        scrollToRowById(rowId, topOffset, within ?? 0, glide ? "smooth" : "auto", glide),
      onStay: () => stopFollowing(),
    });
  });

  const mountedFirst = mountedRanges.length > 0 ? mountedRanges[0]!.first : 0;
  const mountedLast = mountedRanges.length > 0 ? mountedRanges[mountedRanges.length - 1]!.last : 0;
  useLayoutEffect(() => {
    if (mountedLast > mountedFirst) {
      estimator.noteMounted(sessionKey, rows, mountedFirst, mountedLast);
    }
  }, [estimator, sessionKey, rows, mountedFirst, mountedLast]);
  const mountedWindow = useMemo(() => ({ first: mountedFirst, last: mountedLast }), [mountedFirst, mountedLast]);
  const jumpToLatestUnfocused = useCallback(() => jumpToLatest(false), [jumpToLatest]);

  // Shared keyboard navigation, range selection, and Cmd-C copy (`useListKeys`).
  const keys = useListKeys(adapter, {
    rows,
    sessionId,
    window: mountedWindow,
    toLatest: jumpToLatestUnfocused,
  });

  // Shared Find in Chat & explicit row reveal (`useListFind`, `useListReveal`).
  const { findReveal, leave: leaveFind } = useListFind(adapter, scroller, {
    rows,
    find,
    viewHeight: box.height,
    window: mountedWindow,
  });
  const countReveal = useListReveal(adapter, {
    rows,
    reveal,
    viewHeight: box.height,
  });

  // Prompt rail mover (`ThreadMinimap` -> `TranscriptMover`).
  const mover = useMemo<TranscriptMover>(
    () => ({
      toRow(rowId, under, ride, drawn) {
        leaveFind();
        railDrawnRef.current = undefined;
        pendingRailJumpRef.current = null;
        const host = thread.current;
        const existingNode = host?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(rowId)}"]`);
        // A step or bookmark jump rides to a row that is drawn, and cuts to one that is not.
        const effectiveRide = existingNode ? ride : undefined;
        olderAsk.deferUntilPaint();
        const ok = scrollToRowById(rowId, under - THREAD_TOP, 0, "auto", effectiveRide);
        if (!ok) {
          // Child `ThreadMinimap` layout effects run before parent `rowsRef`/`placedLayoutRef` sync;
          // release follow now (so intermediate commits never write `"follow"`) and defer to the
          // parent's same-commit layout pass so newly loaded rows still land before paint.
          stopFollowing();
          pendingRailJumpRef.current = { sessionId: lastSessionRef.current, rowId, under, ride: undefined, drawn };
          return true;
        }
        if (drawn) {
          const node =
            existingNode ?? host?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(rowId)}"]`);
          if (node) drawn(node);
          else railDrawnRef.current = { rowId, run: drawn };
        }
        return true;
      },
    }),
    [leaveFind, olderAsk, scrollToRowById, stopFollowing],
  );

  // Flush any rail jump queued from `ThreadMinimap`'s child `useLayoutEffect` now that parent refs
  // have settled.
  useLayoutEffect(() => {
    const pending = pendingRailJumpRef.current;
    if (!pending) return;
    pendingRailJumpRef.current = null;
    if ((pending.sessionId ?? "") !== sessionKey) return;
    olderAsk.deferUntilPaint();
    const ok = scrollToRowById(pending.rowId, pending.under - THREAD_TOP, 0, "auto", pending.ride);
    if (!ok || !pending.drawn) return;
    const host = thread.current;
    const node = host?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(pending.rowId)}"]`);
    if (node) pending.drawn(node);
    else railDrawnRef.current = { rowId: pending.rowId, run: pending.drawn };
  }, [sessionKey, rows, placedLayout, olderRoomPx, newerRoomPx, olderAsk, scrollToRowById]);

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
      const el = scroller.current;
      if (!el || followingRef.current || el.clientHeight === 0) return null;
      const top = el.scrollTop;
      const bottom = top + el.clientHeight;
      const items = virtualApi.getVirtualItems();
      if (items.length === 0) return null;
      const curRows = rowsRef.current;
      const ids: string[] = [];
      for (const item of items) {
        if (item.end <= top || item.start >= bottom) continue;
        const row = curRows[item.index];
        if (row) ids.push(row.id);
      }
      return ids.length > 0 ? ids : null;
    });
    return () => fillRef(inViewNow, undefined);
  }, [inViewNow, virtualApi]);

  useEffect(() => {
    if (!onScreenNow) return;
    fillRef(onScreenNow, () => {
      const el = scroller.current;
      if (!el || el.clientHeight === 0) return null;
      const top = el.scrollTop;
      const bottom = top + el.clientHeight;
      const items = virtualApi.getVirtualItems();
      if (items.length === 0) return null;
      const curRows = rowsRef.current;
      const ids: string[] = [];
      for (const item of items) {
        if (item.end <= top || item.start >= bottom) continue;
        const row = curRows[item.index];
        if (row) ids.push(row.id);
      }
      return ids.length > 0 ? ids : null;
    });
    return () => fillRef(onScreenNow, undefined);
  }, [onScreenNow, virtualApi]);

  useImperativeHandle(
    placeNow,
    () => (rowId: string | null) => {
      if (rowId === null) {
        jumpToLatest(false, "auto");
        return true;
      }
      return scrollToRowById(rowId, undefined, 0, "auto");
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

  // Unread divider ("New since you looked"), Jump up, layout watch, and hover turn pointer.
  const since = useListSince({ rows, sessionId, sinceKey, working, following });
  const latestShown = jumpButton && (behind || (needsYou?.elsewhere ?? 0) > 0);
  const up = useListJumpUp(adapter, scroller, {
    rows,
    layout: placedLayout,
    viewHeight: box.height,
    sessionId,
    jumpButton,
    promptAuthor,
    sinceKey,
    sinceRow: since.sinceRow,
    latestShown,
    sends,
    toLatest: jumpToLatestUnfocused,
    left: leaveFind,
  });

  const pointAt = useTurnPointer(thread, rows, mountedWindow);
  const floatsOverTop = corner !== undefined || (sinceKey !== undefined && onJumpToSince !== undefined);
  const clearTop = useClearTop(scroller, floatsOverTop, topInset);

  // Row arrivals & entrances (`useListArrivals`: enables live message entrances, sendMorph claiming,
  // cold-open fade, older row fade, and preserves frameKey across new-chat session assignment).
  const [foldOpeningFn] = useState(() => () => foldOpeningRef.current);
  const arrivals = useListArrivals(adapter, scroller, {
    rows,
    sessionId,
    loading,
    sends,
    coldOpen,
    onColdOpenShown,
    clockOffset,
    foldOpening: foldOpeningFn,
    tookSession: switched ? tookSession : shownSession.adopted === true,
  });

  // Row frames & memoization caches.
  const rowRepositories = useRowRepositories(rows, githubRepository, fallbackRepository);
  const scopeAt = useMemo(
    () => (index: number) => references.scopeOf(turnOpener(references.cache, rows, index)),
    [rows, references],
  );
  const retryTarget = useRetryTarget(rows);
  const finalFooter = useMemo(() => finalFooterId(rows), [rows]);
  const [rowFrameCache] = useState(() => new RowFrameCache());
  const sessionAdopted = tookSession || (!switched && arrivals.switched && shownSession.adopted === true);
  const sentPromptIds = useSentPrompts(rows, sends, arrivals.switched && !sessionAdopted);
  const sendScrollsToTop = useSendScrollsToTop();

  // Pure geometric last-turn viewport floor computed synchronously during render from
  // `virtualizer.measurementsCache`: when a tool call collapses or expands, React discards any
  // stale-padding render and commits the updated row height + compensating `sendTopRoom` atomically
  // in one DOM pass (0.00 px spacer dip, 0.00 px browser scrollTop clamp, zero 1-frame jump).
  const sendTopPlan = computeSendTopPlan({
    sendTop: sendScrollsToTop,
    sessionId: sessionKey,
    rows,
    sentPromptIds,
    rememberedAnchor: sessionId ? sessionTurnAnchors.get(sessionId) : undefined,
    measurements: virtualizer.measurementsCache,
    canLoadNewer,
    boxHeight: box.height,
    topInset,
    contentStart,
    origin,
    baseBottomPadding,
    prevState: sendTopState,
  });
  if (
    sendTopState.session !== sendTopPlan.session ||
    sendTopState.promptId !== sendTopPlan.promptId ||
    sendTopState.canonicalPromptId !== sendTopPlan.canonicalPromptId ||
    sendTopState.room !== sendTopPlan.room
  ) {
    const samePrompt =
      sendTopState.session === sendTopPlan.session &&
      isSameSendTopPrompt(sendTopState, sendTopPlan.promptId, sendTopPlan.canonicalPromptId);
    setSendTopState({
      session: sendTopPlan.session,
      promptId: sendTopPlan.promptId,
      ...(sendTopPlan.canonicalPromptId !== undefined ? { canonicalPromptId: sendTopPlan.canonicalPromptId } : {}),
      room: sendTopPlan.room,
      ...(samePrompt && sendTopState.released ? { released: true } : {}),
    });
  }
  if (liveTailFloor > 0 && rows.length > 0) {
    const lastItem = virtualizer.measurementsCache[rows.length - 1];
    if (lastItem) {
      const nextLiveRoom = computeLiveTailRoom({
        liveTailFloor,
        lastItemEnd: lastItem.end,
        holdOffset,
        baseBottomPadding,
        sendTopRoom: sendTopPlan.room,
      });
      // Keep `liveTailFloor` alive while a disclosure toggle is settling: re-opening "Working for"
      // after `forgetInsideTurn` initially reads the stale expanded height from `itemSizeCache`,
      // briefly making `nextLiveRoom === 0` before `measureElement` shrinks the collapsed inner row.
      const keepSettling = sendTopPlan.room === 0 && liveTailState.settling === true;
      const nextLiveFloor = nextLiveRoom > 0 || keepSettling ? liveTailFloor : 0;
      const nextSettling = nextLiveFloor > 0 && keepSettling;
      if (
        liveTailState.session !== sessionId ||
        liveTailState.floor !== nextLiveFloor ||
        liveTailState.room !== nextLiveRoom ||
        Boolean(liveTailState.settling) !== nextSettling
      ) {
        setLiveTailState({
          session: sessionId,
          floor: nextLiveFloor,
          room: nextLiveRoom,
          ...(nextSettling ? { settling: true } : {}),
        });
      }
    }
  }
  // Running-turn tail room (`listTailRoom.ts`): holds room when bottom rows shrink mid-turn
  // (e.g. Antigravity/Gemini thoughts auto-folding) and lets subsequent streaming fill it cleanly.
  const tailEligible = !pendingScroll && !released && sendTopPlan.room === 0 && liveTailRoom === 0 && !canLoadNewer;
  const plannedTail = tailEligible ? rawPlannedTail : undefined;
  const nextTailHold = tailEligible ? Math.ceil(plannedTail?.hold ?? 0) : 0;
  if (tailRoomState.session !== sessionKey || tailRoomState.hold !== nextTailHold) {
    setTailRoomState({ session: sessionKey, hold: nextTailHold });
  }
  useLayoutEffect(() => {
    stackOpenedRef.current = stackRoom.opened;
    const trackedTop =
      boxMeasuredRef.current && lastClientSizeRef.current.h > 0
        ? lastScrollTopRef.current
        : (scroller.current?.scrollTop ?? lastScrollTopRef.current);
    const viewTop = Math.max(0, trackedTop - contentStart);
    // Read post-layout measurements (`virtualApi.getMeasurements()`) so `stackTracker` and
    // `tailTracker` never commit stale pre-`refreshItemSizes` estimates from Commit 1.
    const freshMeasurements = virtualApi.getMeasurements();
    if (stackStale || pendingScroll || released) {
      stackTracker.reset(sessionKey);
    } else {
      const committedGeometry = snapshotGeometryFromMeasurements(
        rows,
        freshMeasurements,
        estimate.heights,
        estimateGaps,
        measureShift,
        viewTop,
      );
      stackTracker.commit(
        sessionKey,
        stackRoom,
        stack.space,
        stack.tray,
        stack.notice,
        copyDock,
        stack.card,
        queuedKey,
        rows,
        estimate.heights,
        estimateGaps,
        { rows, geometry: committedGeometry, end: committedGeometry.totalHeight, viewTop },
      );
    }
    if (pendingScroll || released) {
      tailTracker.reset(sessionKey);
    } else {
      tailTracker.commit(
        sessionKey,
        plannedTail,
        rows,
        freshMeasurements,
        estimate.heights,
        estimateGaps,
        measureShift,
        viewTop,
        virtualApi.hasCachedSize,
      );
    }
  });

  // Release held room for a dequeued prompt once its wait (`stackRoom.until`) expires, gliding
  // smoothly if rows drop.
  const stackUntil = stackRoom.until;
  useEffect(() => {
    if (stackUntil === undefined || released) return;
    const delay = Math.max(0, stackUntil - performance.now());
    const timer = setTimeout(() => {
      const host = thread.current;
      if (!host || releasedRef.current) return;
      const all = host.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW);
      const mark = all[all.length - 1];
      const before = mark ? mark.getBoundingClientRect().top : 0;
      flushSync(() => setRoomTick((n) => n + 1));
      if (mark && mark.isConnected && followingRef.current) {
        const dropped = mark.getBoundingClientRect().top - before;
        if (Math.abs(dropped) >= 0.5) playRoomGiven(host, dropped);
      }
    }, delay);
    return () => clearTimeout(timer);
  }, [stackUntil, released]);

  // Release held running-turn tail room and stack blank room once the view stays quiet.
  const heldQuietRoom = tailRoomHold + stackRoom.blank;
  useEffect(() => {
    if (heldQuietRoom <= 0.5 || !following || released) return;
    const timer = setTimeout(() => {
      const node = scroller.current;
      const host = thread.current;
      if (!node || !host || !followingRef.current || releasedRef.current || userScrollIntent(node).isHeld()) return;
      const all = host.querySelectorAll<HTMLElement>(TRANSCRIPT_ROW);
      const mark = all[all.length - 1];
      const before = mark ? mark.getBoundingClientRect().top : 0;
      const changedTail = tailTracker.drop();
      const changedBlank = stackTracker.giveBlank(workingRef.current);
      if (!changedTail && !changedBlank) return;
      flushSync(() => {
        if (changedTail) setTailRoomState((prev) => (prev.hold === 0 ? prev : { session: prev.session, hold: 0 }));
        setRoomTick((n) => n + 1);
      });
      if (mark && mark.isConnected && followingRef.current) {
        const dropped = mark.getBoundingClientRect().top - before;
        if (Math.abs(dropped) >= 0.5) playRoomGiven(host, dropped);
      }
    }, TAIL_ROOM_QUIET_MS);
    return () => clearTimeout(timer);
  }, [
    heldQuietRoom,
    following,
    released,
    rows,
    placedLayout.totalHeight,
    stack.space,
    box.height,
    working,
    stackTracker,
    tailTracker,
  ]);

  useLayoutEffect(() => {
    hasAnchoredTurnRef.current = sendTopPlan.anchored;
    if (sendTopPlan.anchorToRemember) rememberSessionTurnAnchor(sessionId, sendTopPlan.anchorToRemember);
  }, [sessionId, sendTopPlan.anchored, sendTopPlan.anchorToRemember]);

  // Anchor a disclosure toggle (e.g., expanding "Worked for" or "Show more"): expanding a fold
  // above the live edge keeps the reader at their current scroll offset instead of jumping to the bottom.
  // Kept referentially stable via `useCommittedEvent` so `working` flips on send/turn-end or
  // `expanded` updates never invalidate `RowFrameCache` and redraw every mounted row.
  const runDisclosure = useCommittedEvent((_rowId: string, change: () => void) => {
    const el = scroller.current;
    if (el && followingRef.current && !workingRef.current && el.scrollTop <= 1) {
      stopFollowing({ releaseSendTop: false });
    }
    foldOpeningRef.current = true;
    runThen(change, () => {
      queueMicrotask(() => {
        foldOpeningRef.current = false;
      });
    });
  });

  const handleToggleActivity = useCommittedEvent((id: string) => {
    const current = rowsRef.current;
    const index = rowIndexOf(current, id);
    const open = (index === undefined ? undefined : current[index]?.foldOpen) ?? expanded.has(id);
    const el = scroller.current;
    const rowNode = thread.current?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(id)}"]`) ?? null;
    if (!open) {
      freezeFootRoomForDisclosure();
      holdLiveTailForDisclosure();
      captureDisclosureAnchor(rowNode);
      disclosureOpenUntilRef.current = performance.now() + MOTION_MS.large;
      if (followingRef.current && !pendingScrollRef.current) stopFollowing({ releaseSendTop: false });
    } else if (el) {
      prepareDisclosureClose(el, rowNode);
    }
    runDisclosure(id, () => onToggleActivity?.(id));
  });

  const scrollTopNow = virtualizer.scrollOffset ?? 0;
  const renderScroll = useMemo(() => ({ top: scrollTopNow }), [scrollTopNow]);

  const rowFrames = (
    <RowFramesLayer
      cache={rowFrameCache}
      sources={arrivals.sources as RowFrameSources}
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
        frameKey: arrivals.frameKey,
        registry,
        setSizeRef,
        rowWidth,
        expanded,
        observer: undefined,
        // Defer ref-attach measurement while Commit 1 is hidden (`pendingScroll`): our positioning
        // layout effect batch-measures only uncached rows in one read-only pass (zero interleaved
        // `scrollTop` thrash), and Commit 2 attaches ResizeObserver via `measureRef` against the
        // warm `itemSizeCache`.
        measureRef: pendingScroll ? undefined : virtualApi.measureElement,
        queueDrawn: NOOP_QUEUE_DRAWN,
        sentPromptIds,
        enters: arrivals.enters,
        onEntered: arrivals.onEntered,
        loadFades: arrivals.loadFades,
        onLoadFaded: arrivals.onLoadFaded,
        onOlderShown: arrivals.onOlderShown,
        activeRowId: keys.activeRowId,
        selectedRows: keys.selectedRows,
        tabStopId: keys.tabStopId,
        finalFooter,
        onFocus: keys.onFocus,
        onRowKeyDown: keys.onRowKeyDown,
        onToggleActivity: handleToggleActivity,
        onLoadFold,
        onOpenDiff,
        streams,
        sessionId,
        githubRepository,
        rowRepositories,
        scopeAt,
        compositedLiveLine: true,
      }}
    />
  );

  const height = box.height;
  const dockSpace = stack.space;
  const restingSpace = useRestingDock(height, sessionId, dock, dockSpace);
  const railBox = useMemo(
    () => ({
      height: height - topInset,
      foot: height - topInset - (restingSpace || dockSpace),
      live: height - topInset - dockSpace,
    }),
    [height, topInset, restingSpace, dockSpace],
  );

  // The turn that just ended folds from the rows drawn then to the rows this commit placed.
  useLayoutEffect(() => {
    const state = turnEnd.current;
    const capture = state?.capture;
    if (!capture || !state) return;
    state.capture = undefined;
    const host = thread.current;
    if (!host) return;
    settleTurnEnd(host, state.end);
    state.end = playTurnEnd(host, capture, sessionId, scroller.current);
  }, [rows, sessionId]);
  // Another chat shown, or the list unmounting: a playing fold ends at once.
  useLayoutEffect(
    () => () => {
      const state = turnEnd.current;
      if (!state) return;
      settleTurnEnd(thread.current, state.end);
      state.end = undefined;
    },
    [frameKey],
  );

  return (
    <>
      <BeforeCommit<TurnRows> view={{ rows, sessionId, rowsAreCopy: false }} read={readTurnEnd} />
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
        rowsChange={arrivals.rowsChange}
        earlier={earlier}
        canLoadNewer={canLoadNewer}
        canLoadOlder={canLoadOlder}
        footRoom={footRoom}
        openHeld={openHold.held}
        loading={loading}
        later={later}
        promptCount={promptCount}
        loadThrough={loadThrough}
        loadPromptIndex={loadPromptIndex}
        loadTurnPreview={loadTurnPreview}
        sessionId={sessionId}
        room={baseBottomPadding + sendTopRoom + liveTailRoom + tailRoomHold}
        railBox={railBox}
        paneWidth={box.paneWidth}
        width={box.width}
        minimapPlaced={minimapPlaced}
        mover={mover}
        endReserve={endReserve}
        find={find}
        countReveal={countReveal}
        findReveal={findReveal}
        lane={box.lane}
        lift={subpixelLift}
        standIns={NO_RANGES}
        frameKey={arrivals.frameKey}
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
        jumpUp={up.jumpUp}
        upShown={up.upShown}
        jumpBackHeld={up.jumpBackHeld}
        pressUp={up.pressUp}
        working={working}
        onJumpLatest={onJumpLatest}
        needsYou={needsYou}
      />
    </>
  );
}
