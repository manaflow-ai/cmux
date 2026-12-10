import type { PromptHeads } from "./promptHeads";
import { PendingEntrances } from "./conversation/pendingEntrances";
import { TRANSCRIPT_COMPOSER_GAP, gridScale } from "./transcriptGrid";
import React, {
  startTransition,
  useCallback,
  useDeferredValue,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useReducer,
  useRef,
  useState,
  useSyncExternalStore,
  useInsertionEffect,
  useEffectEvent,
} from "react";
import { flushSync } from "react-dom";
import { pageScrollQuiet } from "./scrollQuiet";
import { rowPresence, type RowPresenceHints } from "./conversation/rowPresence";
import { LayeredMap } from "./conversation/layeredMap";
import { setEffectKeyframes } from "./conversation/keyframeKinds";
import { dockClearSpans, dockClearStops } from "./conversation/dockClear";
import { keptLayouts } from "./transcriptKeptLayouts";
import { turnRenderCache } from "./conversation/turnRenderCache";
import { isAgentMotionOff } from "../shared/motion";
import { LoadFadeWindow } from "../shared/loadFade";
import { entranceAllowed, pageAway } from "../shared/pageReveal";
import { holdUntilSettled } from "./conversation/unsettledHeights";
import { fadeInOpenedChat } from "./transcript/openFade";
import { endOffscreenMotion } from "./conversation/offscreenMotion";
import { shelfLine } from "./conversation/shelvedRows";
import {
  layoutConversation,
  type PlacedLayout,
  type ConversationLayout,
  LayoutBuffers,
  type RowHeights,
  layoutGeometry,
  placedFromEstimate,
  placedWithOrigin,
  placeRowsIndexed,
  transcriptRowWidth,
  mergeRowRanges,
  scrollLeadRanges,
  visibleLayoutRange,
  type AcpmuxRow,
  nextDrawnRow,
  prevDrawnRow,
  finalFooterId,
  keepsReplyRoom,
  statusEdge,
  isLiveLine,
  isLineRow,
  restRoom,
  rowFrameKey,
  SINCE_DIVIDER,
} from "./model";
import { RowFrameCache } from "./conversation/rowFrameCache";
import { railOwnsWheel } from "./threadMinimap/railWheel";
import { animateScroll, MOTION_SCROLL_EVENT, stopScroll, scrollRunning } from "./threadMinimap/scrollMotion";
import { holdMomentum, installMomentumHold } from "./threadMinimap/momentumHold";
import { JUMP_CURVE, jumpDuration, jumpGlideStart } from "./threadMinimap/model";
import { cssTimeMs, foldMotion, foldMs } from "./conversation/fold";
import { threadTransaction, transactionOn } from "./conversation/motionTransaction";
import { drawTranscriptShell } from "./transcript/transcriptShell";
import { useHiddenRelease } from "./transcript/useHiddenRelease";
import { useLiveRows } from "./transcript/useLiveRows";
import { useStableCallback } from "./stableCallback";
import { minimapReserve } from "./chatMinimap/paint";
import type { RowsChange } from "./threadMinimap/model";
import { preserveScrollAnchorTop, scrollAnchorBase } from "./conversation/scrollAnchor";
import { useBesideStack } from "./conversation/useBesideStack";
import { attachUserScrollIntent, userScrollIntent } from "./conversation/userScroll";
import {
  clearScrollOrigin,
  layoutScrollTop,
  physicalScrollTop,
  retainScrollOrigin,
  scrollOrigin,
  writeAnchorScrollTop,
} from "./conversation/scrollCoordinates";
import { scrollWrites, writeScrollBy, writeScrollTop } from "./conversation/scrollController";
import { AnchoredList } from "./list/AnchoredList";
import { heightLook } from "./list/listEstimate";
import { TanStackTranscript } from "./list/TanStackTranscript";
import { pageLanes } from "./schedule";
import { anchoredListEnabled, tanStackVirtualEnabled } from "./list/listFlag";
import { createFollowGlide, followRoom } from "./conversation/followGlide";
import { createTailGlide, type PlacedRows, type TailGlide } from "./conversation/tailGlide";
import {
  finishCarry,
  notePinPass,
  pinLiveLine,
  pinMovesRow,
  refreshPinned,
  pinnedLiveRow,
} from "./conversation/pinnedLiveLine";
import {
  createFollowChase,
  type FollowChase,
  ARRIVAL_EASE,
  arrivalStepMs,
  sendMotionMs,
  popRiseMs,
  sendRiseMs,
} from "./conversation/followChase";
import { shareFrameBudget, type FrameBudget, rowsMoved } from "./conversation/frameBudget";
import { chatRenderPipeline } from "./chatRenderPipeline.experiment";
import { settledBefore } from "./conversation/settledRowSkip";
import { followMotion } from "./conversation/followMotion.experiment";
import { composerDockMotion } from "./composer/dockMotion.experiment";
import { acpmuxPerf, type MountedSpan } from "./perf";
import { layoutWatchWanted, startLayoutWatch } from "./conversation/layoutWatch";
import { transition, type MotionList, registerListScroll, runningTransition } from "./conversation/motionOwner";
import { captureRowFlip, endRowFlip, playRowFlip, type RowFlip } from "./conversation/rowFlip";
import { type RunDisclosure } from "./conversation/transcriptDisclosureModel";
import { useCountedRender } from "./perfRender";
import { rowsDrawnNow } from "./liveThought";
import { followTrace } from "./followTrace";
import {
  FIELD_GROWTH_EVENT,
  type FieldGrowthDetail,
  growthTranslate,
  shiftTranslate,
  type FieldGrowthEvent,
  growthPendingIn,
} from "./composer/fieldGrowthEvent";
import { ScrollPacing } from "./pacing";
import { AdaptiveRenderRate, reportScrollPacing } from "./renderPacing";
import { holdOlderScrollTarget, noteOlderScrollTarget } from "./conversation/olderScrollTarget";
import { noteFoldCopyOrphan, noteTranscriptMount } from "./flickerLog";
import { useEndedReplyCheck } from "./conversation/replyJudge";
import { authoritativeScrollIntent, createScrollPacer, type ScrollFrame } from "./scrollPacer";
import { transcriptScrollPacer } from "./transcriptScrollPacer.experiment";
import { FrameGuard } from "./conversation/frameGuard";
import { standInRanges, standInRun } from "./conversation/standIns";
import { paintSoftEdges } from "./transcript/softEdges";
import { clipEnteringAbove } from "./conversation/enteringAbove";
import { useT } from "./i18n";
import { TRAY_GHOST } from "./subagents/trayMotionModel";
import { noteReaderScroll, readerScroll } from "./summary/heldWhileScrolling";
import { FisheyeFilters } from "../../ui/glass/Fisheye";
import { keepTabOnScreen, leaveOnScreenRef } from "../../ui/tabReach";
import { type TrailingTimer, trailingTimer } from "../../ui/trailingTimer";
import { useRowRepositories } from "./conversation/useRowRepositories";
import {
  newReferenceScopeCache,
  referenceScopes,
  turnOpener,
  type ReferenceScope,
  type ReferenceScopeCache,
  setReferenceChat,
} from "./conversation/bareReferences";
import { stopReadingAloud } from "./conversation/readAloud";
import { heightFoldInFlight, heightFoldPlaying, settleFoldsIn } from "./conversation/fold";
import { inputPending } from "./inputPending";
import { FoldRide, type FoldRideOptions } from "./conversation/foldRide";
import { fillRef, runThen } from "./heldFlag";
import { useCommittedEvent } from "./useCommittedEvent";
import { useHeldPer } from "./useHeldPer";
import { useRestingDock } from "./useRestingDock";
import { deliberateClick } from "./conversation/useAnchoredCollapse";
import { isRegroupHold } from "./conversation/keepOpenedLineModel";
import {
  ANCHORED_COLLAPSE_EVENT,
  atFoldBottom,
  clickFold,
  FOLD_HOLD_MIN_MS,
  opensBody,
  FOLD_SETTLE_MS,
  foldHoldTarget,
  foldHolding,
  foldRoomFor,
  foldToggleAt,
  holdFold,
  keepFold,
  pushUpCut,
  trimmedFoldRoom,
  verticalWheel,
  type FoldAnchor,
  notePlacement,
} from "./conversation/foldAnchor";
import { settleTurnFold, startTurnFold, sweepFoldCopies, watchTurnFold, type TurnFold } from "./conversation/turnFold";
import { drawnOpenStateHolds, rowOpenState } from "./conversation/rowOpenState";
import {
  captureTurnEnd,
  endsTurn,
  playTurnEnd,
  settleTurnEnd,
  TURN_END_ATTR,
  type TurnEndCapture,
  type TurnEndFold,
  turnEndRecap,
} from "./conversation/turnEndFold";
import { installGutterSelect, type HeldRow } from "./conversation/gutterSelect";
import {
  clearFindHighlights,
  foldFind,
  findRowIndex,
  findMemberRowId,
  paintFindHighlights,
  type ChatFind,
  rowHolds,
} from "./conversation/chatFind";
import {
  LIVE_THINKING,
  foldCovers,
  turnFooterFrom,
  retryScanOf,
  type RetryScan,
  NEXT_STEP,
} from "./conversation/turns";
import { installWheelGlide } from "./wheelGlide";
import { installDockWheelHold, installWheelPassThrough } from "./wheelPassThrough";
import { type TranscriptNeedsYou } from "./needsYou/JumpPill";
import { copyTextResult } from "./conversation/clipboard";
import { transcriptRangeText } from "./conversation/transcriptCopy";
import { chatColumnOf, useChatSizing } from "./chatWidth";
import { useChatDisplay, useChatRenderPipeline, sendPopEnabled, useSendScrollsToTop } from "./chatDisplay";
import { useComposerSettings } from "./composerSettings";
import { type Folds } from "./conversation/viewFolds";
import { noteSendFromLatest } from "./conversation/sendMorph";
import { sinceDone } from "./conversation/unreadState";
import {
  readUnread,
  subscribeUnread,
  unreadPending,
  noteUnreadNews,
  noteUnreadCount,
} from "./conversation/unreadState";
import { sinceNews, sinceCount, type HeldSpan, SinceTurnHold } from "./conversation/sinceNews";
import {
  jumpUpShown,
  jumpUpTarget,
  lastOwnPrompt,
  placeOffView,
  type JumpBack,
  type PromptScan,
  IdleTracker,
} from "./jumpUp";
import { jumpUpButton } from "./jumpUp.experiment";
import { experimentArm } from "../../experiments/experiment";
import { MOTION_MS, MOTION_SEND_CURVE, MOTION_SEND_MS } from "../../motion/scale.generated";
import { motionToken, warmMotionTokens } from "../../ui/motion/motionTokens";
import { followShownScrollerFade, SHOWN_INK_PROPERTIES } from "../../scrollers";
import { thumbMotion } from "./conversation/thumbMotion.experiment";
import { editableTarget, wheelScrollsDown } from "./conversation/wheelChain";
import { heightLeftAbove, type NewerReserve, newerReserve, rowsReplaced } from "./conversation/newerReserve";
import { OlderAhead } from "./conversation/olderAhead";
import { type OlderReserve, olderReserve, roomWithLeftAbove } from "./conversation/olderReserve";
import {
  floorEnd,
  HELD_ROOM_QUIET_MS,
  type HeldRoom,
  heldBlank,
  roomUnder,
  type TailBase,
} from "./conversation/roomUnder";
import { type ChatOpen, type ChatRows, drawnKey, happenedAfterOpen, openChat } from "./conversation/openBreakpoint";
import { hasPromptTops, keepPromptTops, knownPromptTop } from "./conversation/transcriptHeights";
import { holdWebSwap } from "../../pages/shared/webSwap";
import { playChatSwitch, type ChatSwitchPlay } from "./chatSwitch";
import { chatSwitchMotion } from "./chatSwitch.experiment";
import { callNative } from "./callNative";
import { StreamReveal } from "./streamReveal";
import { type NativeRegistry, type OpenDiff } from "./rows/rowProps";
import { defaultRegistry, readOnlyRegistry } from "./rows/registry";
import { NO_ROWS, rowKind, FOLLOW_BOTTOM_DEADBAND_PX, SCROLL_ANCHOR_SETTLE_MS } from "./virtualTranscriptModel";
import { focusRoute } from "../../ui/focusRoute";
import {
  continuesLiveResize,
  LIVE_RESIZE_MS,
  stepLiveResize,
  resumesLiveResize,
  widthChanged,
} from "./conversation/liveResizeStep";
import { DOCK_NOTICE } from "./noticeSlotModel";
import { chatSnapshotDock, showsChatSnapshot } from "./chatSnapshot/live";
import {
  type DrawnHeight,
  type ReportDrawn,
  type QueueDrawn,
  noQueue,
  drawnHeightOf,
  collapsingRow,
  type DrawnHeights,
} from "./transcript/drawnHeight";
import { OlderRowFade } from "./transcript/OlderRowFade";
import {
  OPEN_HOLD_MS,
  type OpenHold,
  openHeld,
  openHoldNext,
  openHoldRanOut,
  openRestsAtTop,
  openShown,
} from "./transcript/openHold";
import { THREAD_TOP } from "./transcript/RowFrame";
import { type RowFrameSources, drawRowFrames } from "./transcript/rowFrames";
import {
  ARRIVAL_TAIL,
  SENT_PROMPT_ID_LIMIT,
  rememberSentPromptId,
  ARRIVAL_PASS_MS,
  arrivedAtTail,
  TokenRows,
  broughtSentPrompt,
  noReplyCame,
  newestPromptIndex,
  promptLanded,
} from "./transcript/arrivals";
import {
  scrollRangeIn,
  scrollRangeInBoxes,
  FIND_REVEAL_MS,
  FIND_REVEAL_FRAMES,
  FIND_REVEAL_STILL_FRAMES,
  FIND_REVEAL_MAX_FRAMES,
  findActiveRange,
  findMatchOffset,
} from "./transcript/findReveal";
import {
  type ScrollAnchor,
  restingAnchor,
  warmAnchor,
  warmAnchorTop,
  heldWarmAnchor,
  heldReaderPlace,
} from "./transcript/scrollAnchors";
import { jumpToLatestWith, placeViewWith, pressUpWith } from "./transcript/jumpWiring";
import { indexOfRow, mountedIndexOf } from "./transcript/rowIndex";
import { toLatestKey } from "./transcript/rowKeys";
import { type TranscriptReferences, LIST_PROPS, sameList } from "./transcript/references";
import { type LastEstimate, estimateFrom, nearView } from "./transcript/liveEstimate";
import { SNAPSHOT_HOST_TAG } from "./chatSnapshot/shared";
import { useStreamAppendDeclaration } from "./devMotionAudit";
export { RowContent } from "./transcript/RowFrame";
export type { ScrollAnchor } from "./transcript/scrollAnchors";
export { JumpToLatest, JumpUp } from "./transcript/JumpButtons";
import { cssEscape } from "../../cssEscape";

/// The live-resize window and the width hold before a whole-chat measure live in
/// conversation/liveResizeStep.ts (LIVE_RESIZE_MS above).

/// Quiet time before a chat held whole saves its prompts' places (`keepPromptTops`): a stream
/// changes rows every frame and the save reads every row.
const PROMPT_TOPS_QUIET_MS = 1000;
/// Live width steps before the rows flow (`FLOW_CLASS`).
const LIVE_FLOW_STEPS = 2;
/// Thread class while a live drag flows its rows (conversation.css): rows sit in normal flow
/// from their placed range and the browser rewraps them.
const FLOW_CLASS = "acpmux-thread--flow";
/// With FLOW_CLASS while following the latest row: rows hang from the end of a box ending at the
/// latest row, under a strut as tall as the room above a chat that fits.
const FLOW_END_CLASS = "acpmux-thread--flow-end";
/// The thread's two flow lengths (conversation.css): when following, `end` is the box height and
/// `start` the most its top strut takes; otherwise `start` is the padding above the first mounted row.
const FLOW_VARS = {
  start: "--acpmux-flow-start",
  end: "--acpmux-flow-end",
} as const;
/// A mounted row's gap under it while rows flow (its margin, conversation.css). Written on the
/// row by `anchorFlow` alone, so only a drag sets it.
const FLOW_ROW_GAP = "--acpmux-flow-gap";
/// Flow lengths last written on a thread (`writeFlow`); undefined if unset.
type FlowWritten = { node: HTMLElement; start?: string; end?: string };
/// Sets one flow length on `node` (undefined removes it), skipping a value already written, so an
/// unchanged drag frame writes no style.
function writeFlow(
  live: { wrote?: FlowWritten },
  node: HTMLElement,
  name: keyof typeof FLOW_VARS,
  value: string | undefined,
): void {
  if (live.wrote?.node !== node) live.wrote = { node };
  if (live.wrote[name] === value) return;
  live.wrote[name] = value;
  if (value === undefined) node.style.removeProperty(FLOW_VARS[name]);
  else node.style.setProperty(FLOW_VARS[name], value);
}

/// No turn held back from the unread line (sinceNews.ts `HeldSpan`).
const NO_HELD: readonly HeldSpan[] = [];
/// A store subscription that hears nothing (Jump up off: unread state unread).
const NO_SUBSCRIPTION = () => () => {};
/// Constant unread view for Jump up off, so a scroll reads no unread state.
const NO_UNREAD = () => undefined;

/// Last measured transcript box on this page; a remounting transcript starts from it.
const lastTranscriptBox = { height: 600, width: 760 };
/// The page's first transcript starts from the chat copy's box (chatSnapshot/paint.ts) when one
/// is up. From the 760 x 600 guess, a relaunched chat laid out every row twice (~100 ms on a
/// 120-turn chat, before the copy could swap).
let seededFromCopy = false;
function transcriptBoxFromCopy(): void {
  if (seededFromCopy || typeof document === "undefined") return;
  seededFromCopy = true;
  const scroller = document.querySelector(SNAPSHOT_HOST_TAG)?.shadowRoot?.querySelector<HTMLElement>(".acpmux-scroll");
  if (!scroller || scroller.clientHeight <= 0 || scroller.clientWidth <= 0) return;
  lastTranscriptBox.height = scroller.clientHeight;
  lastTranscriptBox.width = scroller.offsetWidth;
}

/// Whether any of `rows` is drawn inside the scroller's view (a grown row there would overdraw
/// rows below until placed again). One rect read per observed row, in the callback where layout is clean.
function inSight(scroller: HTMLElement | null, rows: readonly HTMLElement[]): boolean {
  if (!scroller || rows.length === 0) return false;
  const view = scroller.getBoundingClientRect();
  return rows.some((row) => {
    const rect = row.getBoundingClientRect();
    return rect.bottom > view.top && rect.top < view.bottom;
  });
}

type TranscriptRange = { anchorId: string; focusId: string };

/// A committed render's key of what it drew from the scroll offset (`scrollDrawsAt`), and how to
/// compute another offset's.
type ScrollDrawn = {
  at: (top: number, delta: number, followed: boolean, shownBefore: boolean, held?: string) => string;
  /// Jump to latest as drawn, and the held warm-row anchor (`warmAt`): next frame's inputs.
  shown: boolean;
  warmAt: string;
  /// React's `following` as rendered: a frame that changes it commits.
  following: boolean;
  layout: unknown;
  key: string;
};

/// Whether `entry` is the height already kept for its row. Heights compare exactly: a fold's last
/// frame draws a fraction short (145.72px, then 146px), and with slack the row kept that height, so
/// rows below sat too high over the row above. Unchanged heights compare equal and render nothing.
/// The version is not compared: placement reads only height and the fields below, so a new version
/// at the same height places nothing new. Compared, each streamed live-line update drew the whole
/// transcript twice.
function sameDrawn(old: DrawnHeight | undefined, entry: DrawnHeight): boolean {
  return (
    old !== undefined &&
    old.sessionId === entry.sessionId &&
    old.width === entry.width &&
    old.height === entry.height &&
    Boolean(old.actions) === Boolean(entry.actions) &&
    old.status === entry.status &&
    Boolean(old.collapsing) === Boolean(entry.collapsing) &&
    (old.open ?? "") === (entry.open ?? "")
  );
}

/// Whether `updates` change any drawn height in `current`.
function changesDrawn(current: DrawnHeights, updates: Map<string, DrawnHeight>): boolean {
  for (const [id, entry] of updates) if (!sameDrawn(current.get(id), entry)) return true;
  return false;
}

/// Whether `updates` move any row from where `current` places it: `changesDrawn` ignoring version.
/// Placement never reads a version (`queueDrawn`), so a newer version at the same height places nothing.
function movesDrawn(current: DrawnHeights, updates: Map<string, DrawnHeight>): boolean {
  for (const [id, entry] of updates) {
    const old = current.get(id);
    if (!old || !sameDrawn({ ...old, version: entry.version }, entry)) return true;
  }
  return false;
}

/// What a row's content draws from (the registry component's props, and the component).
/// `liveTools`: the pane's live transcript, whose rows draw a running command's newer output ahead
/// of the pane's snapshot (liveToolOutput.ts).
type RowContentProps = {
  Component: React.ComponentType<RowProps>;
  liveTools?: boolean;
} & RowProps;

/// A row's content, drawn again only when what it draws from changes: never for its frame's place
/// (`top`, `index`, `gapBelow`), focus (`tabStop`, `active`, `selected`) or entrance flags. A scroll
/// moves every mounted frame each time a row above is measured or an older page lands, and the
/// roving tab stop follows the first row in view; with the content drawn inside the frame, each such
/// change drew every mounted row's whole content again (Leo, 2026-11-06: "Still seeing the flicker
/// re-render. Sometimes when I scroll up").
///
/// The row is compared by object, not by `sameRowDraw`: a renderer may draw from fields its row's
/// version does not cover (ActivityLineRow's `doingSendTo`), and only its own comparator knows
/// which. A new row object reaches the renderer, whose memo decides; a history row keeps its object
/// across snapshots, so a scroll still draws none of them again.
export const RowContent = React.memo(
  function RowContent({ Component, liveTools = false, ...props }: RowContentProps) {
    // Counted when committed: a render React set aside (an interrupted concurrent pass) drew nothing.
    useLayoutEffect(() => {
      if (acpmuxPerf.enabled) acpmuxPerf.render(`content:${props.row.id}`);
    });
    // A running command's output that moved on without the pane: this row alone draws it.
    const row = useLiveToolRow(props.row, liveTools);
    return <Component {...props} row={row} />;
  },
  (previous, next) => {
    const keys = Object.keys(next) as (keyof RowContentProps)[];
    if (keys.length !== Object.keys(previous).length) return false;
    return keys.every((key) => Object.is(previous[key], next[key]));
  },
);

/// One transcript row. It reports its drawn height before the frame paints whenever it mounts or
/// its content, width or expansion changes; the transcript's ResizeObserver reports later changes
/// (a font that loads, a custom renderer that grows).
const RowFrame = React.memo(function RowFrame({
  row,
  kind,
  joinsPrevious,
  joinsNext,
  opensTurn,
  beforeFooter,
  beforeIndicator,
  replyActions,
  status,
  lastFooter,
  finalFooter,
  continuationFooter,
  lastTurn,
  index,
  setSizeRef,
  top,
  rowWidth,
  expanded,
  observer,
  queueDrawn,
  sendThinking,
  enter,
  onEntered,
  loadFade,
  onLoadFaded,
  older,
  onOlderShown,
  active,
  selected,
  tabStop,
  onFocus,
  onRowKeyDown,
  referenceScope,
  gapBelow,
  children,
}: {
  row: AcpmuxRow;
  kind: string;
  /// The placed gap under the row (grid.md 5.5: the stack owns it, the row has no padding): the row's
  /// gap target spans it, so a drag from between two rows starts a selection.
  gapBelow: number;
  /// A step row (tool calls, thoughts, a background task's end) after another: no gap above it.
  joinsPrevious: boolean;
  /// A step row before another: no gap below it, so steps keep one 26px rhythm across rows.
  joinsNext: boolean;
  /// The first row of a turn the agent ran on its own, drawn as its own turn (model.ts
  /// `opensBackgroundTurn`): the turn gap over it is the stack's (MARK_OPENS_TURN); the row says so
  /// as `data-opens-turn`, the turn's boundary, so nothing reads it as the row above's tail.
  opensTurn: boolean;
  /// A reply right over its turn's footer: the footer hugs it (`--cv-meta-gap`), as a meta row.
  beforeFooter: boolean;
  /// A prompt right over the live line (transcriptGrid.ts waiting rule): the gap under it is the block
  /// gap, not the turn gap, so its action row is laid centred in that (conversation.css).
  beforeIndicator: boolean;
  /// Whether the row (a reply) keeps its action row's room (model.ts `keepsReplyRoom`): its height
  /// depends on it, so the frame redraws and measures again when it changes.
  replyActions: boolean;
  /// Next to a status row (model.ts `statusEdge`): the room between the row and the next one is the
  /// status gap, so a status line between two replies sits in the middle of it.
  status: StatusEdge | undefined;
  /// The chat's last footer: it ends at the message gap, so no band sits over the composer.
  lastFooter: boolean;
  /// The footer that ends the chat (nothing drawn after it): its turn has ended, so its Copy row
  /// shows without a hover (Leo, 2026-11-02: "i should be able to see the copy buttons on your
  /// responses when your things end").
  finalFooter: boolean;
  /// The next drawn turn belongs to this same assistant: half the normal turn gap.
  continuationFooter: boolean;
  /// The final row of a latest turn without a footer: preserve the normal turn gap at the composer.
  lastTurn: boolean;
  index: number;
  /// The list's length for `aria-setsize`, held in a ref so a row that arrives changes no prop here
  /// (TranscriptView, `setSize`). The row writes the attribute on the mount that puts it in the list.
  setSizeRef: React.MutableRefObject<string>;
  top: number;
  rowWidth: number;
  expanded: boolean;
  observer: ResizeObserver | undefined;
  queueDrawn: QueueDrawn;
  /// This thinking row belongs to a prompt that entered on the current send. It may be separated
  /// from that prompt by finished activity rows, so the style cannot rely on adjacent siblings.
  sendThinking: boolean;
  /// The row arrived live: it enters with the shared motion on this, its first mount.
  enter: boolean;
  onEntered: (id: string) => void;
  /// The row arrived while the chat loaded and mounts now, its first time: it fades in once.
  loadFade: boolean;
  onLoadFaded: (id: string) => void;
  /// The row came in on a late page of older history and has never mounted: its first copy fades once.
  older: OlderRowFade | undefined;
  onOlderShown: (id: string) => void;
  active: boolean;
  selected: boolean;
  tabStop: boolean;
  onFocus: (id: string) => void;
  onRowKeyDown: (index: number, event: React.KeyboardEvent<HTMLElement>) => void;
  /// What the child row draws from, compared instead of `children` (a new element every render).
  contentType: unknown;
  controls?: string;
  onToggleActivity: (id: string) => void;
  onOpenDiff?: OpenDiff;
  githubRepository?: string;
  /// Which repository the row's bare `#N` names (conversation/bareReferences.ts).
  referenceScope?: ReferenceScope;
  children: React.ReactNode;
}) {
  acpmuxPerf.span("row.renders", 1);
  if (acpmuxPerf.enabled) acpmuxPerf.render(`row:${row.id}`);
  const t = useT();
  const ref = useRef<HTMLElement>(null);
  const [entering] = useState(enter);
  // Prompts and replies get the message-specific entrance. Tool/status rows keep the existing
  // generic rise, while the row's reserved height and absolute placement stay unchanged.
  // Hidden user rows render no content and keep the empty-row geometry. Notice rows are user-kind
  // status lines whose `.cv-tools` strip row CSS targets as the article's direct child, so they keep
  // the generic entrance too. Only real prompts and replies get the presentation wrapper.
  const messageEntering =
    entering &&
    (row.kind === "assistant" ||
      (row.kind === "user" && row.incoming?.kind !== "hidden" && row.incoming?.kind !== "notice"));
  const [olderFade] = useState(older);
  const [loadFading] = useState(loadFade);
  // A prompt sent from the latest row: what the composer drew of it moves into this row's bubble and
  // previews, as its entrance (conversation/sendMorph.ts). Its first mount only, before it paints.
  const morphOnMount = useEffectEvent(() => {
    if (messageEntering && row.kind === "user" && ref.current) playSendMorph(ref.current);
  });
  useLayoutEffect(() => morphOnMount(), []);
  const handleKeyDown = useCallback(
    (event: React.KeyboardEvent<HTMLElement>) => onRowKeyDown(index, event),
    [index, onRowKeyDown],
  );
  const rowTabStop = rovingTabStopProps(tabStop, handleKeyDown);
  // A frame drawn again for its place hands down the scope object it had while that names the same
  // repositories (sameRowFrame compares it so): a new object would redraw its content's chips.
  const [scope, setScope] = useState(referenceScope);
  if (scope !== referenceScope && !sameReferenceScope(scope, referenceScope)) setScope(referenceScope);
  const content = <ReferenceScopeContext.Provider value={scope ?? null}>{children}</ReferenceScopeContext.Provider>;
  useLayoutEffect(() => {
    if (acpmuxPerf.enabled) acpmuxPerf.render(`frame:${row.id}`);
  });
  const countMount = useEffectEvent(() => {
    // Mounts and same-commit remounts, counted only while measuring (loadDebug.ts `loadTick`).
    const id = row.id;
    acpmuxPerf.rowMounted(id);
    // Always on: a remount in place goes to the flicker detector's ring file (flickerLog.ts).
    noteMounted(`row:${id}`, "row", row.kind);
    return () => {
      acpmuxPerf.rowUnmounted(id);
      noteUnmounted(`row:${id}`);
    };
  });
  // The id the frame mounted with: a message run's line can take over its first row's frame
  // (model.ts `rowFrameKey`), so the count is closed under the id it opened with.
  useLayoutEffect(() => countMount(), []);
  // Only the first mount fades.
  const fadeInOnMount = useEffectEvent(() => {
    if (loadFading) onLoadFaded(row.id);
  });
  useLayoutEffect(() => fadeInOnMount(), []);
  // Only the first mount enters.
  const enterOnMount = useEffectEvent(() => {
    if (entering) onEntered(rowFrameKey(row));
  });
  useLayoutEffect(() => enterOnMount(), []);
  // A generic row's entrance starts on the frame that first draws it, not at this commit: WebKit
  // starts its clock here, and a busy main thread drew the row only after its fade had ended, whole
  // at once (conversation/entranceClock.ts). Messages keep their own send clock.
  const holdEntranceOnMount = useEffectEvent(() => {
    if (!entering || messageEntering || !ref.current) return undefined;
    return holdEntranceForFirstFrame(ref.current);
  });
  useLayoutEffect(() => holdEntranceOnMount(), []);
  const olderFadeOnMount = useEffectEvent(() => {
    const node = ref.current;
    if (!node || !olderFade) return;
    // A warm-window copy has rendered too: consume eligibility and start its fade before paint,
    // even offscreen. Neither a later intersection nor a remount may defer or replay it.
    onOlderShown(row.id);
    node.dataset.olderShown = "true";
    return olderFade.watch(node, () => onOlderShown(row.id));
  });
  // Only the first mount fades.
  useLayoutEffect(() => olderFadeOnMount(), []);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node || !observer) return;
    observer.observe(node);
    return () => observer.unobserve(node);
  }, [observer]);
  const writeSetSizeOnMount = useEffectEvent(() => {
    // The mount that puts this row in the list writes its `aria-setsize`. A later length is written
    // by the transcript's own sweep, which runs only when the length changed, so a streamed token
    // reads no mounted row at all.
    ref.current?.setAttribute("aria-setsize", setSizeRef.current);
  });
  // Only this mount: the ref holds the length, so a changed one re-runs nothing here.
  useLayoutEffect(() => writeSetSizeOnMount(), []);
  useLayoutEffect(() => {
    const node = ref.current;
    if (node) return queueDrawn(node, row.id, row.version, replyActions, status);
  }, [
    row.id,
    row.version,
    replyActions,
    status,
    rowWidth,
    expanded,
    joinsPrevious,
    joinsNext,
    beforeFooter,
    lastFooter,
    continuationFooter,
    lastTurn,
    queueDrawn,
  ]);
  const placedTop = top + THREAD_TOP;
  const integralTop = Math.floor(placedTop);
  return (
    <article
      ref={ref}
      id={rowDomId(row.id)}
      data-row-id={row.id}
      data-row-card={row.ended ? "true" : undefined}
      data-opens-turn={opensTurn ? "true" : undefined}
      data-send-thinking={sendThinking ? "true" : undefined}
      className={`acpmux-row acpmux-${kind}${isLineRow(row) ? " acpmux-row--line" : ""}${row.below ? " acpmux-row--below" : ""}${joinsPrevious ? " acpmux-row--after-step" : ""}${joinsNext ? " acpmux-row--before-step" : ""}${beforeFooter ? " acpmux-row--before-footer" : ""}${beforeIndicator ? " acpmux-row--before-indicator" : ""}${replyActions ? " acpmux-row--reply-room" : ""}${status ? ` acpmux-row--${status}` : ""}${lastFooter ? " acpmux-row--last-footer" : ""}${finalFooter ? " acpmux-row--final-footer" : ""}${continuationFooter ? " acpmux-row--continuation-footer" : ""}${lastTurn ? " acpmux-row--last-turn" : ""}${messageEntering ? " acpmux-row--message-enter" : entering ? " acpmux-row--enter" : ""}${olderFade ? " acpmux-row--older" : ""}${loadFading ? ` ${LOAD_FADE_CLASS}` : ""}`}
      data-transcript-active={active ? "true" : undefined}
      data-transcript-selected={selected ? "true" : undefined}
      aria-current={active ? "true" : undefined}
      {...rowTabStop}
      aria-label={speaker(kind, t)}
      aria-posinset={index + 1}
      // `aria-setsize` is not here: the transcript writes it to the mounted nodes, so a row that arrives
      // does not change a prop on every other one (TranscriptView, `setSize`).
      // `top`, not a transform: in the app (the page at its UI-scale zoom) a drag over a row placed
      // by `translateY` selected the line above the pointer (user 2026-10-21). A set `top` counts
      // from the thread's padding edge, not where an unset one sat, so it adds the padding.
      // Large CSS numeric offsets lose fractional bits in WebKit. Keep the integer offset and
      // its subpixel remainder separate so animated row heights remain adjacent in long chats.
      style={{ top: integralTop, marginTop: placedTop - integralTop }}
      onFocus={() => onFocus(row.id)}
    >
      {/* The row's own trailing gap is the only row-local empty surface owned by transcript selection.
          Keeping it as a separate hit target means content controls (including native media) never
          need to be enumerated by the gap handler. On the grid the stack places the gap under the row
          (design/grid.md 5.5), so the target spans the row's own bottom padding (inherited) and that
          placed gap under it, down to the next row. It comes first: the action rows
          laid in the same gap are positioned later in the row and stay over it, with their clicks. */}
      <span
        className="acpmux-row__gap"
        data-transcript-gap="row"
        aria-hidden="true"
        style={gapBelow > 0 ? { bottom: -gapBelow, height: gapBelow, boxSizing: "content-box" } : undefined}
      />
      {messageEntering ? (
        // The article is the virtualizer's measured box. Animate only this presentation wrapper:
        // compositor scale/opacity cannot change drawnHeightOf(article) while the entrance runs.
        <div className="acpmux-row__message-presentation">{content}</div>
      ) : (
        content
      )}
    </article>
  );
}, sameRowFrame);

/// Whether the rows at the tail changed by more than the reply's own text: a row came or went, or a
/// row other than a reply and the live line changed (a call finished, a thought grew, a steer
/// landed). O(1): the last ARRIVAL_TAIL rows, by id and version.
const ARRIVAL_TAIL = 6;
/// Sent thinking markers live only for the recent sends that can still be in their landing window.
/// This keeps the identity side table constant-size even when a long transcript is retained.
const SENT_PROMPT_ID_LIMIT = 32;

function rememberSentPromptId(ids: Set<string>, id: string): void {
  ids.delete(id);
  ids.add(id);
  while (ids.size > SENT_PROMPT_ID_LIMIT) {
    const oldest = ids.values().next().value as string | undefined;
    if (oldest === undefined) break;
    ids.delete(oldest);
  }
}
/// How long after a row arrived its room still counts as the arrival: the passes that measure it.
const ARRIVAL_PASS_MS = 100;
function arrivedAtTail(before: readonly AcpmuxRow[], after: readonly AcpmuxRow[]): boolean {
  if (before.length !== after.length) return true;
  for (let index = after.length - 1; index >= Math.max(0, after.length - ARRIVAL_TAIL); index -= 1) {
    const row = after[index]!;
    const was = before[index]!;
    if (row.id !== was.id) return true;
    if (row === was || row.version === was.version) continue;
    if (row.id !== LIVE_THINKING && row.kind !== "assistant") return true;
  }
  return false;
}

/// Whether a pass brought a sent prompt (a new user row that is no line). It lands at once with what
/// came in the same pass (its live line, a reply already there); tool rows and the reply that land in
/// the send's window after it are the turn's and chase. O(1): inspect bounded windows at the append
/// boundary and tail, so a prompt followed by a burst of rows is still recognized without scanning history.
export function broughtSentPrompt(before: readonly AcpmuxRow[], after: readonly AcpmuxRow[]): boolean {
  const promptRow = (row: AcpmuxRow | undefined): row is AcpmuxRow => row?.kind === "user" && !isLineRow(row);
  const becameCanonical = (was: AcpmuxRow | undefined, row: AcpmuxRow | undefined) => {
    if (!promptRow(was) || !promptRow(row)) return false;
    // The normal path keeps the optimistic `local-*` row, but a rebuild can replace it in place.
    // Treat that identity hand-off as the send landing even when the snapshot length is unchanged.
    const optimistic =
      was.id.startsWith("local-") ||
      was.pending === true ||
      was.delivery?.state === "sending" ||
      was.delivery?.state === "delivered";
    const settled = row.pending !== true && row.delivery?.state !== "sending" && row.delivery?.state !== "delivered";
    return optimistic && settled && (was.id !== row.id || was.version !== row.version);
  };
  if (after.length === before.length) {
    const first = Math.max(0, before.length - ARRIVAL_TAIL);
    for (let index = first; index < after.length; index += 1)
      if (becameCanonical(before[index], after[index])) return true;
    return false;
  }
  if (after.length < before.length) return false;
  const seen = new Set<number>();
  const first = Math.max(0, before.length - ARRIVAL_TAIL);
  const last = Math.min(after.length, before.length + ARRIVAL_TAIL);
  for (let index = first; index < last; index += 1) seen.add(index);
  for (let index = Math.max(0, after.length - ARRIVAL_TAIL); index < after.length; index += 1) seen.add(index);
  for (const index of seen) {
    const row = after[index]!;
    const was = before[index];
    if (row.kind === "user" && !isLineRow(row) && row.id !== was?.id) return true;
  }
  return false;
}

/// Where a scroller sits, read while its content still matches `totalHeight`.
const scrollPosition = (node: HTMLElement, totalHeight: number) => ({
  top: node.scrollTop,
  atLatest: layoutScrollTop(node) >= totalHeight - node.clientHeight - FOLLOW_BOTTOM_DEADBAND_PX,
});

/// Whether reader input moves toward the latest row (wheel down or a down-scrolling key). It never
/// leaves the latest row, so follow-bottom need not wait for it.
function movingDown(event?: Event): boolean {
  if (event?.type === "wheel") return (event as WheelEvent).deltaY > 0;
  if (event?.type === "keydown")
    return ["ArrowDown", "PageDown", "End", " ", "Spacebar"].includes((event as KeyboardEvent).key);
  return false;
}

/// Holds the rows under a bottom fold's opened line where they were drawn, against the thread's
/// slide, and cuts each rising row at the line they hold (`pushUpCut`), on the thread animation's
/// timing. The first call runs before the slide starts, when boxes read settled places: a row is held
/// if its top did not rise with the stack since the click. Later calls (a late measure changed
/// `stack.from`) update the same effects and start any cut a row now needs at the slide's `time`.
function holdUnderStack(
  host: HTMLElement,
  stack: {
    from: number;
    drawn: Map<Element, number>;
    line?: number;
    held?: Animation[];
    cuts?: Map<HTMLElement, Animation>;
  },
  timing: EffectTiming,
  time: CSSNumberish | null = 0,
): void {
  const hold = [{ translate: `0 ${-stack.from}px` }, { translate: "0 0" }];
  const hostTop = host.getBoundingClientRect().top;
  const rows = [...host.children] as HTMLElement[];
  if (stack.line === undefined) {
    const still = rows.filter((each) => {
      const was = stack.drawn.get(each);
      // Opening moves rows above up (`from` > 0), closing moves them down (`from` < 0): rows that kept
      // their place either way are under the line.
      return was !== undefined && Math.abs(was - each.getBoundingClientRect().top) < Math.abs(stack.from) / 2;
    });
    stack.line = still.length
      ? Math.min(...still.map((each) => each.getBoundingClientRect().top - hostTop))
      : Math.max(0, ...rows.map((each) => each.getBoundingClientRect().bottom - hostTop));
    stack.held = still.map((each) => each.animate(hold, { ...timing, composite: "add" }));
    stack.cuts = new Map();
  } else for (const held of stack.held ?? []) setEffectKeyframes(held.effect as KeyframeEffect, hold);
  const heldRows = new Set(stack.held?.map((held) => (held.effect as KeyframeEffect).target));
  for (const each of rows) {
    if (heldRows.has(each)) continue;
    // A row rising with the thread moves with it, so its box reads its settled place.
    const frames = pushUpCut(each.getBoundingClientRect().bottom - hostTop - stack.line, stack.from);
    const cut = stack.cuts?.get(each);
    if (cut) setEffectKeyframes(cut.effect as KeyframeEffect, frames);
    else if (frames.length) {
      const animation = each.animate(frames, timing);
      animation.currentTime = time;
      stack.cuts?.set(each, animation);
    }
  }
}

/// Puts a following view at the latest row. Anything past browser rounding is corrected: the
/// stack's eased growth (queue max-height move, #24718) steps under `FOLLOW_BOTTOM_DEADBAND_PX`, and
/// a deadband left the view that far from its end. A fractional end rounds up: WebKit floors a/
/// fractional offset but rounds content height, so the raw end rested a pixel short; the browser
/// clamps past it.
/// Returns whether it moved and the offset it left: all reads precede the style write, and callers
/// take the offset from here, never from the scroller afterward (each such read re-lays out the
/// page, per streamed token).
function settleFollowBottomAt(node: HTMLElement, latest: number): { moved: boolean; top: number } {
  const end = Math.ceil(latest - 0.01);
  const current = node.scrollTop;
  // Where the write lands: a scroller already clamped there is at its end.
  const lands = Math.min(end, Math.max(0, node.scrollHeight - node.clientHeight));
  const moved = Math.abs(lands - current) > 0.5;
  if (moved) writeScrollTop(node, end, "follow");
  // Read right after the scroll write, before the origin style write: the page is still laid out,
  // so this forces no layout.
  const top = moved ? node.scrollTop : current;
  // Measurements above the view can move the logical end half a pixel while the physical end stays
  // rounded. Keep that fraction even when already clamped, so releasing follow before the next
  // wheel does not jump a half pixel.
  retainScrollOrigin(node, latest);
  return { moved, top };
}

/// Scroll steps of rows mounted ahead in the scroll direction, capped in viewports. A scroll
/// commits a frame after the offset moves, so without the lead a fling shows a blank edge.
const SCROLL_LEAD_STEPS = 2;

/// Once a fling stops, keep its lead only briefly. A stale direction keeps rows mounted far ahead
/// of the reader and makes every later render pay for a scroll that already ended.
// motion-allow: a scroll idle timeout, not a motion
const SCROLL_LEAD_IDLE_MS = 120;

/// How long after the offset last moved the frame guard (`armFrameGuard`) keeps reading it each
/// frame: a fling's frames and pauses between trackpad flicks.
const SCROLL_GUARD_IDLE_MS = 250;

/// More new rows than this in one update are a load (session switch, older history), not live rows.
const LIVE_ROWS_PER_UPDATE = 3;

/// Keys of rows gone from the list that the known-rows set keeps before it drops them (`knownRows`).
const KNOWN_ROWS_SLACK = 512;

/// How recent an empty chat's first prompt is when its transcript mounts, to enter (above).
const FIRST_SEND_FRESH_MS = 2000;

/// Viewports from the top of loaded rows within which an older page came late: the reader reached
/// unloaded rows, so the page fades in. Pages ask ahead (OLDER_AHEAD_VIEWPORTS), so normally one
/// lands farther away and draws in place.
const OLDER_LATE_VIEWPORTS = 1;
/// Loaded rows at least this many views tall keep the older-history room while the reader waits at
/// their top (`giveRoomNearTop`); a shorter tail gives it up, so scrolling up is never pushed down.
const OLDER_KEEP_ROOM_VIEWPORTS = 3;

/// Whether the reader's view is at the top of loaded rows, read before a page lands above. A hidden
/// or unplaced scroller draws in place (WebKit would play a hidden page's fade on return).
/// `room` is the space above the loaded rows (ConversationLayout.origin).
function readerAtLoadedTop(node: HTMLElement | null, room: number): boolean {
  if (!node || node.clientHeight === 0) return false;
  return node.scrollTop - scrollOrigin(node) - room < node.clientHeight * OLDER_LATE_VIEWPORTS;
}

/// How far around the last mounted range to look for a row whose drawn height changed; farther
/// (a jump), the whole transcript is placed again.
const DRAWN_SEARCH_ROWS = 64;

const MAX_SCROLL_LEAD_VIEWPORTS = 4;

/// Viewports of just-passed rows kept mounted behind a moving scroll (scrollLeadRanges `trail`), so a
/// quick reversal finds them drawn.
const SCROLL_TRAIL_VIEWPORTS = 1;

/// Viewports of rows kept mounted either side of the reader, built between frames.
const WARM_VIEWPORTS = 1;

/// Viewports of history mounted above the reader in the commit that draws the view, so a chat opens
/// with rows to scroll up into, kept by the warm rows (Leo, 2026-11-12: "if you try to scroll up, you can't really scroll much of anything up at
/// all. Like it doesn't load enough"). Held rows only; older pages still come by OLDER_AHEAD_VIEWPORTS.
/// Above the view a followed end anchors them, so no visible row moves.
const HISTORY_VIEWPORTS = 4;

/// Viewports the reader scrolls before the warm rows move with them.
const WARM_STEP_VIEWPORTS = 0.5;

/// Distance above the latest message at which Jump to latest shows.
const JUMP_LATEST_DISTANCE = 80;

/// How long a scroll event is attributed to the reader's latest input. Expiry never changes the
/// follow choice; it only distinguishes later events.
const READER_SCROLL_MS = 1000;

/// Rise a followed view needs, with no input seen, to count as the reader's scroll. WebKit itself
/// moves a followed offset a pixel or two above the latest line as a reply grows (cx-02st5,
/// agent-pane-follow-live), so a rise within the follow deadband is layout work.
const UNSEEN_READER_MOVE_PX = FOLLOW_BOTTOM_DEADBAND_PX;

/// A pause in the wheel this long ends its gesture, for the travel `nudgeAtEnd` adds up: trackpad
/// events come every frame or so while the fingers move.
const NUDGE_GESTURE_MS = 200;
/// Most upward wheel travel a followed view at its end takes as trackpad settling, not leaving:
/// under the 3px a deliberate move up parks at (transcript-parked-stream.test.ts).
const NUDGE_AT_END_PX = 2;

/// How long a followed view keeps the room a queued prompt's card left, for the prompt to arrive.
const FLOOR_HOLD_MS = 1000;

/// How long after a send from the latest row new rows (the prompt's row, its reply's first rows:
/// acpmux's echo, the live line) still rise on its glide.
const SEND_RISE_MS = 1000;

/// The room a send's cleared card gave back that the rows are not drawn down by (TranscriptView's
/// `sendHeldPx`): what the last pass held (`before.held`), less what grew since, gone once a prompt's
/// row came at the tail (before the live line; O(rows that came)), plus what this pass would draw
/// the rows down by within a send's window against the lift the last pass drew.
function sendHoldPx(
  before: { readonly held: number; readonly lift: number },
  placedRows: readonly { readonly kind: string; readonly id: string }[],
  rows: readonly { readonly kind: string; readonly id: string }[],
  pass: { unheldLift: number; rowsGrew: number; following: boolean; sessionSwitched: boolean; sendWindow: boolean },
): number {
  const { unheldLift, rowsGrew, following, sessionSwitched, sendWindow } = pass;
  let promptCame = false;
  if (before.held > 0)
    for (let index = rows.length - 1; index >= Math.max(0, placedRows.length - 2); index -= 1) {
      const row = rows[index]!;
      if (row.kind === "user" && row.id !== placedRows[index]?.id) promptCame = true;
    }
  const heldBefore = sessionSwitched || !following || promptCame ? 0 : Math.max(0, before.held - Math.max(0, rowsGrew));
  const drawnDownBy =
    following && !sessionSwitched && sendWindow ? Math.max(0, unheldLift - (before.lift + before.held)) : 0;
  return Math.max(0, Math.min(unheldLift, heldBefore + drawnDownBy));
}

/// Tokens a send's commit reads on the scroller and thread (warmMotionTokens keeps them read).
const SEND_MOTION_TOKENS = ["--agent-motion-send", "--agent-motion-move", "--agent-motion-in"] as const;

/// A send's clock on `node` (`--agent-motion-send`, the send step scaled by host speed). The
/// product's is 0 (Leo, 2026-11-11: "that slow settle animation is just so bad. Like, just do
/// it."): then rows and the composer's returned room move at once, never on the chase.
const sendClockMs = (node: HTMLElement) => cssTimeMs(motionToken(node, "--agent-motion-send")) ?? MOTION_SEND_MS;

/// How far (px) a followed reply's new text may lie under the bottom stack while the follow motion
/// catches up (followChase.ts), past the room the live line keeps.
const CHASE_UNDER_STACK_PX = 20;

/// How long the room a withdrawn prompt's card left is kept after the reply last grew: streaming
/// fills it, a tool call or thinking turn has nothing to.
const WITHDRAWN_HOLD_MS = 250;

/// Delay before asking again for an older page after an ask that brought nothing.
const OLDER_RECHECK_MS = 500;

/// How near the first loaded row, in viewports, the view asks for the next older page: far enough
/// ahead that the acpmux read lands before a fast flick reaches the top (two viewports was a
/// fraction of a second). A fast reader asks further ahead (conversation/olderAhead.ts).
const OLDER_AHEAD_VIEWPORTS = 6;

export type VirtualTranscriptProps = Omit<React.ComponentProps<typeof TranscriptView>, "references">;

/// The bare `#N` scopes of `source` (referenceScopes), kept as the last value while every scope is
/// unchanged: same reading of every earlier row, same scope for the last row's turn.
function useTranscriptReferences(
  source: readonly AcpmuxRow[],
  chat: string | undefined,
  folder: string | undefined,
): TranscriptReferences {
  const cache = useRef<ReferenceScopeCache>(undefined as unknown as ReferenceScopeCache);
  cache.current ??= newReferenceScopeCache();
  // The chat whose evidence its rows are read into, and its folder's remote (githubRefsStore.ts).
  setReferenceChat(cache.current, chat, folder);
  const held = useRef<
    | {
        source: readonly AcpmuxRow[];
        value: TranscriptReferences;
        lastTurn?: string;
        lastScope?: ReferenceScope;
      }
    | undefined
  >(undefined);
  const before = held.current;
  if (before?.source === source) return before.value;
  const kept = cache.current;
  const { generation, prefixLength, evidence } = kept;
  const scopeOf = referenceScopes(source, kept);
  const lastId = source.at(-1)?.id;
  const lastTurn = lastId === undefined ? undefined : kept.rowTurn.get(lastId);
  const lastScope = lastTurn === undefined ? undefined : scopeOf(lastTurn);
  const same =
    before !== undefined &&
    generation === kept.generation &&
    prefixLength === kept.prefixLength &&
    evidence === kept.evidence &&
    before.lastTurn === lastTurn &&
    before.lastScope === lastScope;
  const value = same ? before.value : { cache: kept, scopeOf };
  held.current = { source, value, lastTurn, lastScope };
  return value;
}

/// The transcript, redrawn only when what it is handed changes. The pane renders on every snapshot,
/// including a running command's output update, and used to pass new callbacks and new same-row
/// lists, re-rendering everything (bench/delta-renders.bench.ts: 1.07 renders per output update at
/// 75, 750 and 7,500 rows). Now callbacks are stable functions calling the pane's newest one
/// (presence still counts), same-row lists keep identity, and `sourceRows` (read only for bare `#N`)
/// reach the transcript as scopes. Streamed reply text reaches its row via streamingRow.ts.
export function VirtualTranscript(props: VirtualTranscriptProps) {
  // Newest props for the stable callbacks below, written during render so callbacks run in the
  // transcript's layout effects use this render's function.
  const latest = useRef(props);
  latest.current = props;
  const calls = useRef(new Map<string, (...args: unknown[]) => unknown>());
  const lists = useRef(new Map<string, readonly unknown[]>());
  const stable: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(props)) {
    if (typeof value === "function") {
      let call = calls.current.get(key);
      if (!call) {
        call = (...args: unknown[]) =>
          (latest.current as unknown as Record<string, ((...args: unknown[]) => unknown) | undefined>)[key]?.(...args);
        calls.current.set(key, call);
      }
      stable[key] = call;
    } else if (Array.isArray(value) && LIST_PROPS.has(key)) {
      const before = lists.current.get(key);
      const kept = before && sameList(before, value) ? before : value;
      lists.current.set(key, kept);
      stable[key] = kept;
    } else stable[key] = value;
  }
  const extraTopInset = stable.extraTopInset as number | undefined;
  if (extraTopInset) {
    stable.topInset = ((stable.topInset as number | undefined) ?? 0) + extraTopInset;
  }
  delete stable.extraTopInset;
  const source = (stable.sourceRows ?? stable.rows) as readonly AcpmuxRow[];
  delete stable.sourceRows;
  const references = useTranscriptReferences(
    source,
    stable.sessionId as string | undefined,
    stable.githubRepository as string | undefined,
  );
  // A working turn grows the transcript at its end: declare that layout move here so every
  // transcript (chat, pane, galleries), not only App.tsx, gets it.
  useStreamAppendDeclaration(props.working === true);
  // Native TanStack Virtual chat scroller (list/TanStackTranscript.tsx) is the default.
  if (tanStackVirtualEnabled())
    return <TanStackTranscriptMemo {...(stable as VirtualTranscriptProps)} references={references} />;
  if (anchoredListEnabled())
    return <AnchoredListMemo {...(stable as VirtualTranscriptProps)} references={references} />;
  return <TranscriptViewMemo {...(stable as VirtualTranscriptProps)} references={references} />;
}

/// A cold open at the chat's end (layoutConversation `roughAbove`): px above the end measured whole,
/// with the view and history (HISTORY_VIEWPORTS) mounted plus a viewport of margin each side.
/// Undefined if anything is measured or kept, the box has no height, or the chat opens at a saved place.
function coldOpenRoughAbove(
  cache: ReadonlyMap<string, unknown>,
  kept: LastEstimate | undefined,
  resizing: unknown,
  rows: readonly AcpmuxRow[],
  view: { height: number; openAt?: ScrollAnchor },
): number | undefined {
  if (cache.size > 0 || kept || resizing || view.height <= 0) return undefined;
  const openAt = view.openAt;
  if (openAt && rows.some((row) => row.id === openAt.rowId)) return undefined;
  return (HISTORY_VIEWPORTS + 2) * view.height;
}

function TranscriptView({
  rows: paneRows,
  streams = false,
  earlier,
  promptCount,
  loadThrough,
  loadPromptIndex,
  loadTurnPreview,
  sessionId,
  onToggleActivity,
  onLoadFold,
  onOpenDiff,
  expanded,
  registry: givenRegistry,
  readOnly = false,
  rehearsal = false,
  canLoadOlder = false,
  noOlderTurns = false,
  historyFrom,
  canLoadNewer = false,
  historyThrough,
  later,
  onLoadNewer,
  onReturnToLatest,
  githubRepository,
  fallbackRepository,
  references,
  find,
  reveal,
  working = false,
  jumpButton = false,
  needsYou,
  dock,
  dockPending = false,
  stackOutside = false,
  queueWithdrawn,
  queueIds,
  queuedTail,
  focusComposer,
  openAt,
  onAnchor,
  onFollowingAnchor,
  anchorNow,
  placeNow,
  inViewNow,
  onSeenRows,
  heldWorkedClosing,
  rowsAreCopy = false,
  onLoadOlder,
  sends = 0,
  onFollowingChange,
  onKeepFrom,
  onJumpShownChange,
  coldOpen,
  onColdOpenShown,
  loading = false,
  clockOffset = 0,
  afterLatest,
  sinceKey,
  promptAuthor,
  onJumpToSince,
  showMinimap = true,
  endReserve: cardReserve = 0,
  minimapBeside = false,
  topInset: rawTopInset = 0,
  extraTopInset = 0,
  corner,
}: {
  rows: readonly AcpmuxRow[];
  /// The pane's live transcript: draws the streaming reply's row ahead of the snapshot
  /// (streamingRow.ts), so a chunk re-renders this transcript and that row, not the pane.
  streams?: boolean;
  /// Prompts older than `rows` (snapshot `earlierPrompts`): the thread rail lays them out from the
  /// first frame, so it never shifts as history pages in.
  earlier?: PromptHeads;
  /// Prompt count while not every prompt is held (snapshot `promptCount`): the rail starts at that
  /// height, with held prompts at their final rows.
  promptCount?: number;
  /// Pages history in until the prompt at `seq` is held (click on an earlier prompt's tick).
  loadThrough?: (seq: number) => Promise<boolean>;
  /// Asks for the chat's prompt index (hover or click on a pending tick): true once it named them.
  loadPromptIndex?: () => Promise<boolean>;
  /// Reads the start of the reply to the prompt at `seq` for the rail's card (direct.ts `loadTurnPreview`).
  loadTurnPreview?: (seq: number) => Promise<string | undefined>;
  sessionId?: string;
  /// Where the transcript opens instead of the latest message, when that row is loaded.
  openAt?: ScrollAnchor;
  /// Where it rests after each settled scroll (null at the latest message).
  onAnchor?: (anchor: ScrollAnchor | null) => void;
  /// Where it rests the moment following starts or stops, before the scroll settles: Toggle Terminal
  /// and Chat reads it on the next key (AgentPaneTogglePlace.swift). `onAnchor` still reports per settle.
  onFollowingAnchor?: (anchor: ScrollAnchor | null) => void;
  /// Where it last rested in view (null at latest, undefined if never in view), for a page about to
  /// let go.
  anchorNow?: React.MutableRefObject<(() => ScrollAnchor | null | undefined) | undefined>;
  /// Fill with the placement Toggle Terminal and Chat makes before the pane shows (togglePlace.ts):
  /// row `rowId` at the view's top, or latest for null, in one frame without glide. False if the row
  /// is not loaded. With no height yet, it places on first layout.
  placeNow?: React.Ref<(rowId: string | null) => boolean>;
  /// Ids of the rows in the reader's view now, or null while following the latest message (a turn's
  /// end keeps those rows open, conversation/turnEndHold.ts).
  inViewNow?: React.MutableRefObject<(() => readonly string[] | null) | undefined>;
  /// The rows truly on screen, with no overscan, whenever the visible layout range changes.
  onSeenRows?: (rows: readonly AcpmuxRow[]) => void;
  /// Set by the pane when the next rows close a turn's Worked for held open while the reader was
  /// scrolled up (App.tsx `heldWorked`) and is now back at latest. That close folds in the turn's end
  /// motion (conversation/turnEndFold.ts). Read-only here: the pane clears it after the commit.
  heldWorkedClosing?: React.MutableRefObject<boolean>;
  /// The rows are a copy drawn before acpmux's attach answered (turnEndFold.ts `drawsCopy`): a turn
  /// shown running that the attach shows ended draws ended in place.
  rowsAreCopy?: boolean;
  /// A reply is streaming: Jump to latest stays static while the shared transcript spinner shows
  /// working.
  working?: boolean;
  /// Draw Jump to latest: the chat's own stage only, which positions it above the composer.
  jumpButton?: boolean;
  /// Open asks: Jump to latest becomes the Needs your input pill (needsYou/JumpPill.tsx).
  needsYou?: TranscriptNeedsYou;
  /// The chat's bottom stack over the transcript's foot (bottomStack.css): the view runs under it, the
  /// scrollbar track to the pane's bottom as in the Claude and Codex apps. Its height is room under the
  /// last row, followed before the frame paints.
  dock?: HTMLElement | null;
  /// The bottom stack still lacks acpmux's chat state (its queue: the pane has not read the chat list,
  /// snapshot `listedSessions`). Meanwhile the room under the last row keeps the saved copy's stack
  /// (`copyHold`).
  dockPending?: boolean;
  /// The bottom stack sits under the scroller in the pane's flow (composerPlace.experiment.ts
  /// `outside`): composer growth shrinks the viewport. Following latest, each resize puts the end back
  /// on the last row before paint; scrolled up, the offset stays so the top row holds.
  stackOutside?: boolean;
  /// Prompts withdrawn from the queue (snapshot `queueWithdrawn`): no row comes for one whose card
  /// leaves, so the view keeps no room for it.
  queueWithdrawn?: readonly string[];
  /// IDs from the queue snapshot: a folded prompt has no DOM card but stays queued, so it must not be
  /// recorded as withdrawn when the fold changes.
  queueIds?: readonly string[];
  /// Waiting agent messages at the rows' end (conversation/queuedMessages.ts), one array while the
  /// queue holds them.
  queuedTail?: readonly AcpmuxRow[];
  /// Where a keyboard Jump to latest leaves focus, since the button hides (inert) once there.
  focusComposer?: () => void;
  /// `covers`: the clicked line's other keys (turns.ts `foldCovers`), toggled with it.
  onToggleActivity: (id: string, covers?: readonly string[]) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff?: OpenDiff;
  expanded: Folds;
  registry?: NativeRegistry;
  canLoadOlder?: boolean;
  /// True when `canLoadOlder` reflects only pre-turn metadata with zero older user turns left.
  noOlderTurns?: boolean;
  /// Oldest event seq held (AcpmuxSnapshot.historyFrom): a read that drew no row still moves it.
  historyFrom?: number;
  /// Pages older history in (canLoadOlder): asked once per loaded page near the top.
  /// `fill`: loaded rows do not reach the view's top, so the first page drawn above lands at once.
  /// `rising`: the reader scrolls up as it asks (OlderAhead), so the page is big, with more ahead.
  /// `near`: the loaded rows' top is under the view's top (the band above them is in sight): the page is for
  /// rows in sight, not read-ahead, so a chat that shed while following still reads it (direct.ts `loadOlder`).
  onLoadOlder?: (fill: boolean, rising: boolean, near: boolean) => Promise<void>;
  /// The chat continues past the rows (AcpmuxSnapshot.canLoadNewer): a reader scrolled far up holds a
  /// window. Rows that left are room under the last row (conversation/newerReserve.ts); the view is
  /// never at latest there.
  canLoadNewer?: boolean;
  /// Newest event seq held while `canLoadNewer` (AcpmuxSnapshot.historyThrough): a read that drew no
  /// row still moves it.
  historyThrough?: number;
  /// Prompts newer than `rows` while `canLoadNewer` (snapshot `laterPrompts`): the rail keeps their
  /// ticks after the held ones.
  later?: PromptHeads;
  /// Reads the next newer page (canLoadNewer): asked once per page near the rows' end.
  onLoadNewer?: () => Promise<void>;
  /// The reader goes to latest while `canLoadNewer` (Jump to latest, End, a send): the pane reads the
  /// chat's newest page in place of the window.
  onReturnToLatest?: () => Promise<void>;
  /// Prompts this pane has sent: each new one puts the view at the latest message.
  sends?: number;
  /// Keeps the parent send path in sync with the reader's follow state.
  onFollowingChange?: (following: boolean) => void;
  /// Oldest row drawn while following latest, else null: the client keeps every held record above it
  /// (direct.ts `setKeepFrom`).
  onKeepFrom?: (rowId: string | null, at?: number) => void;
  /// Jump to latest (or Needs your input pill) shows or hides: the pane lifts its bottom toast deck
  /// above it while shown (toastLayer.css). Told `false` when the transcript goes.
  onJumpShownChange?: (shown: boolean) => void;
  githubRepository?: string;
  /// Repository a bare `#N` means when `githubRepository` is unknown and no earlier transcript text
  /// names one (the header pull request's).
  fallbackRepository?: string;
  /// The client's rows, which still hold work a closed "Worked for" folds away: searched for a bare
  /// `#N`'s repository (conversation/bareReferences.ts). Else `rows`.
  sourceRows?: readonly AcpmuxRow[];
  /// Bare `#N` scopes of `sourceRows` (`useTranscriptReferences`).
  references: TranscriptReferences;
  /// Find in Chat (chatFind.ts): bar, query to highlight, and match to bring into view.
  find?: ChatFind;
  /// A row to bring into view (a count on the running line, WorkingFor.tsx); a new `key` asks again.
  /// The run holding call `toolId` opens, as for a Find match.
  /// `land`: opens at the row on a return (unread line, App.tsx); only a view at latest moves, a
  /// scrolled-up reader keeps their place.
  reveal?: { rowId: string; key: number; toolId: string; land?: true };
  /// A chat read cold after a page switch, by open number (new per open), whose rows have not shown:
  /// they fade in once on first draw (fadeInOpenedChat). Undefined for a chat drawn from a kept tail
  /// (shown whole, "instant if cached"), the page's first chat (host reveals, pane.painted), and once
  /// the open's rows have shown.
  coldOpen?: number;
  /// The chat's rows are still being read (pane `chatRead` not in). Rows arriving meanwhile or just
  /// after, following a blank or partly blank first paint, fade in once on first mount
  /// (shared/loadFade.ts). Rows drawn at first paint, mounted by scroll, or already on screen never fade.
  loading?: boolean;
  /// How far this computer's clock is ahead of the agent host's (snapshot `clockOffsetMs`): row times
  /// are the host's, the open's breakpoint is this computer's (openBreakpoint.ts).
  clockOffset?: number;
  /// Rows of open `coldOpen` have shown. The pane keeps this so a remounted transcript (back from New
  /// Tab or a replay) does not fade the same open twice.
  onColdOpenShown?: (open: number) => void;
  /// Content placed right after the latest message, outside the scroller.
  afterLatest?: React.ReactNode;
  /// Key of "New since you looked" in these rows, if any: Jump to new shows while it is out of view
  /// (conversation/SinceDivider.tsx); `onJumpToSince` brings it in.
  sinceKey?: string;
  /// Author id this pane sends as (multiplayer/presenceClient.ts `selfId`): Jump up's "sent" mark is
  /// this author's newest prompt, never another person's in a shared chat (jumpUp.ts).
  promptAuthor?: string;
  onJumpToSince?: () => void;
  /// The focused chat's palette action can hide this pane's rail without changing the minimap
  /// experiment or other panes.
  showMinimap?: boolean;
  /// For a reader who may not act (shared chat guest, conversation/readOnly.ts): rows come from
  /// `readOnlyRegistry` unless a registry is given, and no row draws an owner's control.
  readOnly?: boolean;
  /// The spare page's offscreen warm-up (spareRehearsal.tsx), never shown: its mount is not the page's
  /// transcript, so the flicker log does not count it (every New Tab page logged `transcript-mount n: 2`,
  /// a remount that never happened) and the launch span does not end on it.
  rehearsal?: boolean;
  /// Room kept at the column's right for the computer use live preview (`--cv-inset-end`,
  /// computerUse/computerUsePreview.ts): rows lay out that much narrower.
  endReserve?: number;
  /// The VS Code Minimap is on beside this transcript (App.tsx data-vscode-minimap): the column's end
  /// also keeps its room in a wide enough chat (chatMinimap/paint.ts minimapReserve).
  minimapBeside?: boolean;
  /// CSS px of the scroller's top that the pane's tab row floats over (one-tab pane, header/tabRow.ts
  /// `soloTab`): the scroller runs under the row, rows draw this much lower and content is this much
  /// taller, so the first row rests below the row and the latest above the composer. 0 below a header.
  topInset?: number;
  /// Additional CSS px reserved at scrollTop 0 for floating in-card headers (Shell / Connected Tab Sheet).
  extraTopInset?: number;
  /// Small controls floated in the top end corner over the rows, taking no row's room: a subagent
  /// view's close and Resume (subagents/SubagentViewCorner.tsx). Rows lie as a chat's do.
  corner?: React.ReactNode;
}) {
  const topInset = rawTopInset + extraTopInset;
  // Debug measurement (acpmuxPerf): committed transcript renders (perf.ts `renders`); tests count
  // them (test/composer-smooth-grow.test.ts).
  useCountedRender("transcript");
  // The rows drawn: the streaming reply's newer text when the pane has not redrawn, the live line's
  // pulse, and what the pane hears this transcript drew (transcript/useLiveRows.ts). `catchUpLive`
  // places a grown row (`observer`).
  const { rows, livePulse, catchUp: catchUpLive } = useLiveRows(paneRows, Boolean(streams));
  const registry = givenRegistry ?? (readOnly ? readOnlyRegistry : defaultRegistry);
  const t = useT();
  // Debug measurement (acpmuxPerf): off until the first debug call.
  const renderStart = acpmuxPerf.enabled ? performance.now() : 0;
  acpmuxPerf.span("vt.renders", 1);
  // Counts every render pass, including ones React discards (interrupted transitions); `transcript`
  // (useCountedRender above) counts commits. One shared name double-counted, so
  // `transcript_per_stream_event` read 2.6 instead of ~1.25 (composer-typing.bench.ts).
  if (acpmuxPerf.enabled) acpmuxPerf.render("transcript:body");
  const scrollRef = useRef({ top: 0, delta: 0 });
  /// What the scroll handler reads between commits for the soft edges and the rows on screen: the last
  /// commit's layout, rows, viewport height and lift, and the chat and callback its seen rows go to.
  const scrollInputs = useRef<{
    layout?: PlacedLayout;
    rows: readonly AcpmuxRow[];
    height: number;
    lift: number;
    session?: string;
    onSeen?: typeof onSeenRows;
  }>({ rows: [], height: 0, lift: 0 });
  /// The rows on screen last told to `onSeenRows`, so a commit or a scroll frame that shows the same rows
  /// tells nothing.
  const seenReported = useRef<{ first: number; last: number; rows: readonly AcpmuxRow[]; session?: string }>(undefined);
  const seenFrame = useRef(0);
  /// `rowsNow`, `session` and `report` come from the same commit as `onScreen`: a commit passes its own,
  /// a scroll frame the last commit's (`scrollInputs`), so a range never slices another commit's rows.
  const reportSeenRows = (
    onScreen: { first: number; last: number },
    rowsNow: readonly AcpmuxRow[],
    session: string | undefined,
    report: typeof onSeenRows,
  ) => {
    if (!report || session === undefined || onScreen.last <= onScreen.first) return;
    const before = seenReported.current;
    if (
      before &&
      before.first === onScreen.first &&
      before.last === onScreen.last &&
      before.rows === rowsNow &&
      before.session === session
    )
      return;
    seenReported.current = { first: onScreen.first, last: onScreen.last, rows: rowsNow, session };
    report(rowsNow.slice(onScreen.first, onScreen.last));
  };
  /// The scroll handler's half of the soft edges and the rows on screen, from the live offset: a scroll frame
  /// that mounts nothing new commits nothing, and these still follow it. Seen rows once a frame at most.
  const paintScrolled = (node: HTMLDivElement) => {
    const { layout: drawnLayout, height: drawnHeight } = scrollInputs.current;
    if (!drawnLayout || drawnHeight <= 0) return;
    const top = node.scrollTop - scrollOrigin(node);
    paintSoftEdges(node, top, drawnLayout.totalHeight - drawnHeight - top, followingRef.current);
    if (!onSeenRows || seenFrame.current !== 0) return;
    seenFrame.current = requestAnimationFrame(() => {
      seenFrame.current = 0;
      const live = scrollInputs.current;
      if (!live.layout || !ref.current) return;
      const shown = ref.current.scrollTop - live.lift - scrollOrigin(ref.current);
      reportSeenRows(visibleLayoutRange(live.layout, shown, live.height, 0), live.rows, live.session, live.onSeen);
    });
  };
  useEffect(
    () => () => {
      cancelAnimationFrame(seenFrame.current);
      seenFrame.current = 0;
    },
    [],
  );
  /// What the last commit drew from the scroll offset (`scrollDrawsAt`): a scroll frame drawing the same
  /// skips the render (`scrollUnchanged`).
  const scrollDrawn = useRef<ScrollDrawn | undefined>(undefined);
  /// Where the warm rows were built from (warmAnchor), held while a fast scroll outruns them.
  const heldWarmAt = useRef<string | undefined>(undefined);
  /// The session whose first followed frame has painted, so its history above mounts in full
  /// (`deferHistory`).
  const [historySession, setHistorySession] = useState<string | undefined>();
  /// Rows arriving above a followed view at once (a turn's fold) mount a few a frame, nearest first
  /// (conversation/enteringAbove.ts): the frame count, the rows mounted as the frame began (`ids`; every
  /// commit in it measures against them, so the fold's follow-up commits add none), and the last commit's.
  const [aboveFrame, setAboveFrame] = useState(0);
  const mountedForAbove = useRef<{
    frame: number;
    ids: ReadonlySet<string>;
    next: ReadonlySet<string>;
    /// The last commit let the history above the view in (`history`), so it came in before. The first history (the commit after
    /// `deferHistory`) mounts in full, as that wait promises; only rows entering over history are clipped.
    above: boolean;
  }>({
    frame: 0,
    ids: new Set(),
    next: new Set(),
    above: false,
  });
  /// The frame guard (conversation/frameGuard.ts, `armFrameGuard`), its last-read and handled offsets.
  /// Made in the first render (one per transcript life), before the rows' `observer`, so its read runs
  /// first in a frame's ResizeObserver callbacks. Read, frame and node are given on mount (`connect`);
  /// until then they do nothing (`transcriptMounted`).
  const guardRead = useRef<() => void>(() => {});
  const frameGuard = useRef<{
    seen: number | undefined;
    handled: number | undefined;
  }>({
    seen: undefined,
    handled: undefined,
  });
  const [guard] = useState(
    () =>
      new FrameGuard({
        read: () => {},
        node: () => null,
        idleMs: SCROLL_GUARD_IDLE_MS,
        observer: (callback) => (typeof ResizeObserver === "function" ? new ResizeObserver(callback) : undefined),
      }),
  );
  const [, setScroll] = useState(scrollRef.current);
  /// The scroll lead's reset: one timer per quiet stretch however many frames push it
  /// (ui/trailingTimer.ts). A ref made at first push, so scroll writers (setScrollAt) read only refs.
  const scrollLeadTimer = useRef<TrailingTimer | undefined>(undefined);
  const scheduleScrollLeadReset = () => {
    if (scrollRef.current.delta === 0) {
      scrollLeadTimer.current?.cancel();
      return;
    }
    scrollLeadTimer.current ??= trailingTimer(() => {
      if (scrollRef.current.delta === 0) return;
      scrollRef.current = { ...scrollRef.current, delta: 0 };
      if (scrollUnchanged(followingRef.current)) return;
      setScroll(scrollRef.current);
    });
    scrollLeadTimer.current.push(SCROLL_LEAD_IDLE_MS);
  };
  /// State any-offset commit would settle (older-history hold, flow, fold): no scroll frame skips its
  /// render while it lasts.
  const scrollSkipHeld = () =>
    olderScrollTarget.current !== undefined ||
    liveResize.current.flow !== undefined ||
    renderedFlowing.current ||
    turnFold.current !== undefined;
  /// The scroll offset (scrollRef) draws what the last commit drew: same mounted rows, view, Jump to
  /// latest and soft edges, so the scroll frame needs no React work. Any state a commit there would
  /// settle (unplaced layout, fold, flow, older-history hold, another chat) renders.
  const scrollUnchanged = (followNow: boolean) => {
    const drawn = scrollDrawn.current;
    if (!drawn || drawn.layout !== previousLayout.current || drawn.following !== followNow) return false;
    if (scrollSkipHeld()) return false;
    const { top, delta } = scrollRef.current;
    if (drawn.at(top, delta, followNow, drawn.shown, drawn.warmAt) !== drawn.key) return false;
    // A commit's effect keeps the idle stretch (jumpUp.ts `keepSoon`); a skipped one keeps it here.
    idleKept.current.keepSoon();
    return true;
  };
  const setScrollAt = (top: number, delta?: number) => {
    const next = { top, delta: delta ?? top - scrollRef.current.top };
    scrollRef.current = next;
    setScroll(next);
    scheduleScrollLeadReset();
  };
  /// The offset a chat switch's placement pass kept (reset, then open) renders only when its commit did
  /// not already draw the rows there (`projectedTop`). Forcing it was a sync whole-transcript render of
  /// the same rows in every switch's long task (test/transcript-return-keeps-layout.test.tsx). Within a
  /// pixel of the drawn offset counts as drawn (`drew`).
  const renderSwitchScroll = () => {
    const drew = drewScroll.current;
    if (!drew || Math.abs(scrollRef.current.top - drew.top) >= 1) setScroll(scrollRef.current);
    scheduleScrollLeadReset();
  };
  /// The view follows the latest row (scrolledTo.atLatest at last scroll). Jump to latest shows when it
  /// does not and the latest message is over JUMP_LATEST_DISTANCE below, read each render so a growing
  /// reply or session switch updates it without a scroll.
  const [following, setFollowing] = useState(true);
  /// The follow state last asked of React: asking again asks nothing. The same value after a commit was
  /// a sync whole-transcript render changing nothing (React bails out only on an idle fiber), twice per
  /// chat switch (`follow` "session", "open"; test/transcript-return-keeps-layout.test.tsx).
  const followingAsked = useRef(following);
  followingAsked.current = following;
  /// Jump to latest is shown (`behind`): set past JUMP_LATEST_DISTANCE, cleared only at the latest message.
  const jumpShown = useRef(false);
  /// Jump up (jumpUp.ts): the reader's idle stretch, the pinned mark (per chat, kept across reloads),
  /// the way back a press holds (second press or Esc returns), and row lookup hints.
  const [idle] = useState(() => new IdleTracker());
  /// The same tracker for scroll handlers (a ref keeps them free of render values).
  const idleKept = useRef(idle);
  // This chat's stretch (the last chat's is kept first, so coming straight back reads it).
  idle.open(sessionId, jumpButton);

  const jumpBack = useRef<JumpBack | undefined>(undefined);
  const [jumpBackHeld, setJumpBackHeld] = useState(false);
  const jumpBackHeldRef = useRef(jumpBackHeld);
  jumpBackHeldRef.current = jumpBackHeld;
  /// Lets go of the way back a Jump up press holds.
  const dropJumpBack = useCallback(() => {
    jumpBack.current = undefined;
    setJumpBackHeld(false);
  }, [setJumpBackHeld]);
  const [promptScan] = useState<{ current: PromptScan }>(() => ({
    current: { length: 0 },
  }));
  const [jumpUpHint] = useState(() => ({ current: -1 }));
  /// The turns the unread line holds back (sinceNews.ts `SinceTurnHold`).
  const [sinceHold] = useState(() => new SinceTurnHold());
  /// The offset Jump up just set, so its scroll event is not taken for the reader's stop.
  const placedTop = useRef<number | undefined>(undefined);
  /// Jump up's glide is in flight (`placeView`): its steps are not the reader's stops.
  const placing = useRef(false);
  const [sinceHint] = useState(() => ({ current: -1 }));
  // Without the folder's GitHub remote, a bare `#N` means the repository the transcript mentioned last
  // (conversation/transcriptRepositories.ts); each row's text is read once per change.
  const rowRepositories = useRowRepositories(rows, githubRepository, fallbackRepository);
  // Which repository each row's bare `#N` names (conversation/bareReferences.ts): one scope object per
  // turn, kept while nothing new is named; a streaming reply rereads only its own row.
  const scopeAt = useMemo(
    () => (index: number) => references.scopeOf(turnOpener(references.cache, rows, index)),
    [rows, references],
  );
  /// The follow motion's arm (followMotion.experiment.ts), read once. Every arm but `eased`
  /// (followGlide) chases each move of the rows in view (followChase.ts).
  const [followArm] = useState(() => experimentArm(followMotion));
  /// The chat render pipeline's arm (chatRenderPipeline.experiment.ts), read once, or its setting
  /// (`experiments.chat_render_pipeline`): `off` (default) changes no row.
  const [pipelineArm] = useState(() => experimentArm(chatRenderPipeline));
  const skipSettledRows = useChatRenderPipeline() || pipelineArm === "on";
  /// Jump up's arm (jumpUp.experiment.ts), read once: `off` (default) draws no Jump up and keeps no
  /// place on scroll.
  const [jumpUpOn] = useState(() => experimentArm(jumpUpButton) === "on");
  const chasing = followArm !== "eased";
  /// The `send` arm (the product's): only a send's rise chases; a streaming reply, arriving row and
  /// turn end move rows at once, as Claude Code's transcript only appends (Leo, 2026-11-09: "these
  /// animations all slosh around and it's not cohesive / i previously sent the claude code one, just look at how they do it").
  const slimFollow = followArm === "send";
  /// The `steady` arm (the product's since Leo, 2026-11-22: "it's just not great design to have the
  /// jolts. esp in tandem with how aggressively we're folding claude code chats. it's not smooth"):
  /// a send is the slim arm's, but streaming replies, arriving tool rows and folds drift on the chase
  /// at the stream's pace (followChase.ts `steadyStep`).
  const slimSend = slimFollow || followArm === "steady";
  const followChase = useRef<FollowChase>(undefined);
  if (followChase.current == null) followChase.current = createFollowChase(slimFollow ? "blocks" : followArm);
  /// Freezes the composer growth's row rise where painted (the dock's effect sets it).
  const freezeGrowthRise = useRef<() => void>(() => {});
  // `scroll` events also fire for layout-driven scrollTop writes. Keep the user's intent in a ref so
  // they cannot turn a pinned transcript into a one-frame jump when the composer height changes.
  const followingRef = useRef(true);
  /// The current gesture's upward wheel travel (`nudgeAtEnd`), when it last moved, and the followed
  /// scroll offset it started from (so slow upward scrolling past the deadband always releases follow).
  const endNudge = useRef<{ up: number; at: number; base: number | undefined }>({
    up: 0,
    at: Number.NEGATIVE_INFINITY,
    base: undefined,
  });
  /// Tells the client the oldest row in view (`keepFromInView`). Following again tells it at once: the
  /// client sheds while following (direct.ts `setFollowing`), and a record before the next commit shed
  /// by count alone, cutting on-screen rows (#44776 F1).
  const keepFromNow = useRef<() => void>(() => {});
  const followDeferred = useRef(false);
  /// A send or move toward the latest row asks to follow now, through the input hold that defers
  /// follow-bottom, until the reader's next input (userScroll.ts `request`).
  const followRequest = useRef<(() => boolean) | undefined>(undefined);
  /// Upward reader input whose scroll event is pending: the live offset already holds it, so the anchor
  /// pass keeps it. After the event, later live changes are layout work (#26718); the stored offset is the base.
  const [followResume, resumeDeferredFollow] = useReducer((count: number) => count + 1, 0);
  /// "New since you looked": reaching the latest message ends its banner (`reachedLatest`).
  const sinceMark = useRef(sinceKey);
  useInsertionEffect(() => {
    sinceMark.current = sinceKey;
  });
  /// The reader's move back to following (scroll, End, Jump to latest, send) leaves the unread banner
  /// nothing to offer, and a line seen on the way is read (conversation/unreadState.ts `sinceDone`, as
  /// #40072 has it for #40065). A chat that opens follows from the start, so its banner still shows.
  const reachedLatest = () => {
    if (sinceMark.current !== undefined) sinceDone(sinceMark.current, true);
  };
  /// `path` names what turned following on, for the trace (followTrace.ts `arms`).
  const follow = (next: boolean, path = "other") => {
    if (next && !followingRef.current) followTrace.armed(path);
    // Switching chats opens at the latest message: not the reader going there.
    if (next && !followingRef.current && path !== "session") reachedLatest();
    // Followed again: a chase the reader's input held goes on home, layout pass or not (followChase `resume`).
    if (next && !followingRef.current) resumeFollowMotion();
    if (next) {
      heldPlace.current = undefined;
      endNudge.current = { up: 0, at: Number.NEGATIVE_INFINITY, base: undefined };
    }
    // Follow start/stop goes to the host at once, apart from the settled report (`onAnchor`): Toggle
    // Terminal and Chat reads it on the next key.
    if (next !== followingRef.current && onFollowingAnchor) queueMicrotask(() => reportAnchorRef.current(next));
    const was = followingRef.current;
    followingRef.current = next;
    if (next && !was) keepFromNow.current();
    onFollowingChange?.(next);
    if (followingAsked.current === next) return;
    followingAsked.current = next;
    setFollowing(next);
  };
  const followRef = useRef(follow);
  followRef.current = follow;
  // The layout watcher's streaming read (conversation/layoutWatch.ts): a growing last row is no move.
  const workingRef = useRef(working);
  workingRef.current = working;
  // The list the motion owner drives (set by the scroller's effect), and the fold the click's capture
  // already declared a transition for (`declareFold`).
  const motionListRef = useRef<MotionList | undefined>(undefined);
  /// The list's FLIP of rows under a disclosure (rowFlip.ts), read before the change, played after each
  /// placement until its clock ends.
  const rowFlip = useRef<RowFlip | undefined>(undefined);
  const declaredFold = useRef<string | undefined>(undefined);
  // A disclosure's change (useDisclosure.ts, transcriptDisclosureModel.ts) is one motion-owner
  // transition anchored on its row. A fold toggle click already declared one in capture: the change plays
  // inside it, never a second.
  const runDisclosure = useCallback<RunDisclosure>((anchorRow, apply) => {
    const list = motionListRef.current;
    if (!list) return apply();
    const playing = runningTransition(list);
    if (declaredFold.current === anchorRow && playing && !playing.ended) return apply();
    transition(list, {
      cause: "disclosure",
      anchorRow,
      ms: FOLD_HOLD_MIN_MS + FOLD_SETTLE_MS,
      apply,
    });
  }, []);
  const transcriptMounted = useRef(true);
  // Read once, by the mount effect (`rehearsal`).
  const rehearsalAtMount = useRef(rehearsal);
  /// The offset and follow state the last commit drew at (written in layout).
  const drewScroll = useRef<{ top: number; following: boolean } | undefined>(undefined);
  const scrollPacer = useRef<ReturnType<typeof createScrollPacer> | undefined>(undefined);
  const [scrollPacerArm] = useState(() => experimentArm(transcriptScrollPacer));
  /// The scroller height the last commit drew the followed view at, at layout's end (`projectedTop`,
  /// reads no offset); undefined otherwise.
  const drewFollowedEnd = useRef<number | undefined>(undefined);
  /// A frame staying at the latest row, where the last commit drew the followed view at layout's end,
  /// not the offset: a render for the offset draws the same rows. Each streamed chunk's follow write
  /// fires a scroll event, and its forced whole-transcript render ran ahead of the reader's key (Leo,
  /// 2026-11-22: "the interactive/visible parts of cmux are not prioritized enough"). The offset is kept
  /// for the next render. A resized scroller (window regrown while hidden) has an undrawn end: it
  /// renders. The pacer has read the live offset by then, so the height costs no extra layout.
  const followedFrameDrawn = (node: HTMLDivElement, atLatest: boolean) =>
    atLatest &&
    followingRef.current &&
    drewFollowedEnd.current !== undefined &&
    node.clientHeight === drewFollowedEnd.current &&
    jumpTarget.current === undefined &&
    !userScrollIntent(node).isHeld();
  const pacedScroll = (frame: ScrollFrame) => {
    if (!transcriptMounted.current) return;
    // A wheel/default write or rail jump may move the live scroller after an event queued this frame.
    // The queued state is stale, but dropping it starves virtualization until motion stops: commit the
    // live offset and keep the synchronous reader/jump intent.
    if (ref.current && Math.abs(ref.current.scrollTop - frame.top) > 0.5) {
      const node = ref.current;
      const top = node.scrollTop;
      const atLatest = authoritativeScrollIntent({
        top,
        scrollHeight: node.scrollHeight,
        clientHeight: node.clientHeight,
        following: followingRef.current,
        jumping: jumpTarget.current !== undefined,
        deadband: FOLLOW_BOTTOM_DEADBAND_PX,
      });
      scrollRef.current = {
        top,
        delta: top - scrollRef.current.top || scrollRef.current.delta,
      };
      if (followedFrameDrawn(node, atLatest)) return;
      // The live offset draws what the last commit drew: intent goes through, no render.
      if (scrollUnchanged(atLatest)) {
        followRef.current(atLatest, "pacer");
        return;
      }
      // Route recovery through the authoritative setter so the parent callback and intent ref agree; a
      // stale queued `atLatest` must not retake a parked reader.
      flushSync(() => {
        followRef.current(atLatest, "pacer");
        setScroll(scrollRef.current);
      });
      return;
    }
    // A scroll frame that mounts no other row and moves nothing React draws commits nothing; each was a
    // synchronous full-transcript render under load (Leo's NIGHTLY, 2026-11-16: 4 fps).
    if (scrollUnchanged(followingRef.current)) return;
    // A frame at the offset the last commit drew, following as drawn, changes nothing: a followed
    // reply's growth already pinned the view to its new end (`projectedTop`), so its scroll event redrew
    // the transcript for no change, ~1 pass in 4 of a streamed reply (test/agent-pane-stream-renders.test.ts).
    // The browser floors offsets to whole pixels (Chrome: 512112.75 -> 512112), so within 1px is the same.
    const drew = drewScroll.current;
    if (drew && Math.abs(frame.top - drew.top) < 1 && drew.following === followingRef.current) return;
    if (ref.current && followedFrameDrawn(ref.current, frame.atLatest)) return;
    // Counted for the test that a followed stream forces none (agent-pane-follow-stream-no-flush.test.ts).
    acpmuxPerf.render("transcript:scroll-flush");
    if (scrollUnchanged(followingRef.current)) return;
    acpmuxPerf.timed("flush.scroll", () => {
      flushSync(() => {
        setScroll(scrollRef.current);
        // Upward intent can arrive before the browser moves the offset; even at the queued frame's exact
        // position, its old follow state must not replace that live intent.
        followingAsked.current = followingRef.current;
        setFollowing(followingRef.current);
      });
    });
  };
  if (scrollPacer.current == null) scrollPacer.current = createScrollPacer(pacedScroll);
  const queueScroll = (
    top: number,
    atLatest: boolean,
    immediate = false,
    path = "scroll",
    input: string | null = null,
  ) => {
    if (atLatest && !followingRef.current) followTrace.armed(path, input, top);
    if (atLatest && !followingRef.current) resumeFollowMotion();
    if (atLatest && !followingRef.current) reachedLatest();
    // Synchronous intent ref: a second scroll event before the next frame sees the latest state;
    // React work is coalesced by scrollPacer.
    const was = followingRef.current;
    followingRef.current = atLatest;
    if (atLatest && !was) keepFromNow.current();
    onFollowingChange?.(atLatest);
    // The pacer may already have committed this offset (a frame-driven scroll precedes its event): an
    // event with no new offset keeps the scroll's direction. A delta of 0 left the next render no lead
    // and a fling painted blank frames (transcript-fling on the CI runner).
    scrollRef.current = {
      top,
      delta: top - scrollRef.current.top || scrollRef.current.delta,
    };
    scheduleScrollLeadReset();
    if (immediate || scrollPacerArm === "sync") scrollPacer.current!.flush({ top, atLatest });
    else scrollPacer.current!.enqueue({ top, atLatest });
  };
  /// The chat's frame budget (frameBudget.ts): frames are read while busy; past budget every chat
  /// motion goes minimal until healthy.
  const frameBudget = useRef<FrameBudget>(undefined);
  useEffect(() => {
    // Mark the chat's own pane, never the page, so the rest of the app keeps its motion.
    const node = ref.current;
    if (!node) return;
    const budget = shareFrameBudget(node.closest(".acpmux-shell") ?? node);
    frameBudget.current = budget;
    budget.poke();
    return () => {
      budget.dispose();
      if (frameBudget.current === budget) frameBudget.current = undefined;
    };
  }, []);
  // A commit that moves the rows is chat work: frames are read briefly after. Fresh row objects that
  // change no row are not (frameBudget.ts `rowsMoved`).
  const pokedRows = useRef<readonly AcpmuxRow[]>([]);
  useEffect(() => {
    const before = pokedRows.current;
    pokedRows.current = rows;
    if (rowsMoved(before, rows)) frameBudget.current?.poke();
  }, [rows]);
  useEffect(() => {
    transcriptMounted.current = true;
    guard.connect({
      read: () => guardRead.current(),
      // An offset handled a frame ago has had its scroll event by now (or never gets one).
      frame: () => {
        frameGuard.current.handled = undefined;
      },
      node: () => (transcriptMounted.current ? ref.current : null),
    });
    // Flicker detector's remount count (flickerLog.ts): a second mount on one page is a remount.
    if (!rehearsalAtMount.current) noteTranscriptMount();
    return () => {
      transcriptMounted.current = false;
      scrollPacer.current?.cancel();
      scrollLeadTimer.current?.stop();
      guard.stop();
    };
  }, [guard]);
  /// Where Jump to latest's glide is headed while in flight: its steps are the view following, not
  /// the reader's scroll, and nothing snaps to the end before it arrives.
  const jumpTarget = useRef<number | undefined>(undefined);
  const wheelGlide = useRef<ReturnType<typeof installWheelGlide>>(undefined);
  /// Eases followed-view steps with a streaming reply on the compositor (followGlide.ts).
  const followGlide = useRef<ReturnType<typeof createFollowGlide>>(undefined);
  if (followGlide.current == null) followGlide.current = createFollowGlide();
  /// Rows under what changed glide to their new place while the chase follows (tailGlide.ts), rather
  /// than jumping by what landed above (the live line, a steer under its new footer).
  const tailGlide = useRef<TailGlide>(undefined);
  if (tailGlide.current == null) tailGlide.current = createTailGlide();
  /// A row in view and its layout top (box less the chase's translate) as of the last followed pass;
  /// the next pass measures how far the seen rows moved from it.
  const chaseAnchor = useRef<{ id: string; top: number } | undefined>(undefined);
  /// Jump to latest landed: what streams on keeps the latest row over the bottom stack (the chase
  /// draws it down at most the live line's room, in every arm). Cleared by a send, any stop of the jump
  /// (reader input, chat switch), and away from the latest row.
  const chaseHeld = useRef(false);
  /// The tail row (id, version) the chat opened on, until something new follows: earlier passes are
  /// the open's settle (measured heights, a late read) and land at once, like the open
  /// (chat-open-long.test.ts). Undefined once armed.
  const chaseOpenTail = useRef<{ id: string; version: number } | undefined>(undefined);
  /// Until when (performance.now) the ended turn still draws its reply: the reveal drains what
  /// arrived within StreamReveal.finishMs of the end, and those lines ride the chase.
  const chaseDrainUntil = useRef(Number.NEGATIVE_INFINITY);
  /// When (performance.now) a row last arrived at the tail of a followed running turn
  /// (`arrivedAtTail`): the chase holds what it brings back up to the trail bound.
  const arrivedAt = useRef(Number.NEGATIVE_INFINITY);
  /// The reply's drawn height while the turn's end folds and its last lines reveal (`chaseDrainUntil`).
  const drainReply = useRef<{ id: string; height: number } | undefined>(undefined);
  /// The turn's reply (last assistant row near the end) and its drawn height. O(1): a few rows from
  /// the end, one element's height.
  const replyHeight = (shown: readonly AcpmuxRow[]) => {
    for (let index = shown.length - 1; index >= Math.max(0, shown.length - 6); index -= 1) {
      const row = shown[index]!;
      if (row.kind !== "assistant") continue;
      const name = cssEscape(row.id);
      const node = thread.current?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${name}"]`);
      return node ? { id: row.id, height: node.offsetHeight } : undefined;
    }
    return undefined;
  };
  /// Ends the follow motion in flight where rows lay out, and forgets where they were. Called when
  /// followed again after reader input held it: the chase and row glides go on.
  const resumeFollowMotion = useCallback(() => {
    followChase.current?.resume();
    tailGlide.current?.resume();
  }, []);
  const stopFollowMotion = useCallback(() => {
    followGlide.current?.stop();
    followChase.current?.stop();
    tailGlide.current?.stop();
    chaseAnchor.current = undefined;
  }, []);
  /// The scroller's physical offset and height as the placement pass last read or wrote them, while
  /// it runs, so its chase need not read the scroller after the pass wrote to the page. Undefined
  /// outside it (a send's chase reads).
  const pinView = useRef<{ top: number; height: number } | undefined>(undefined);
  /// The followed view's pass moved (or may have moved) the rows: how far the row noted in the last
  /// pass moved on screen is one chase move, drawing the thread back by it and chasing home; then the
  /// row now in view is noted. O(1): one id lookup, one box read. A row that left (or none) moves nothing.
  const chaseFollow = (
    node: HTMLElement,
    placed: Parameters<typeof visibleLayoutRange>[0],
    shown: readonly AcpmuxRow[],
    below = Number.POSITIVE_INFINITY,
    moveAtOnce = false,
    held = false,
    arrived = false,
    sent = false,
  ) => {
    const chase = followChase.current!;
    // An at-once pass cannot shift a chase: rows already landed, so the next animated pass needs a
    // fresh anchor. Skip row geometry reads; the old path paid two getBoundingClientRect() calls per
    // streamed update that `moveAtOnce` never used.
    if (moveAtOnce) {
      chaseAnchor.current = undefined;
      resumeFollowMotion();
      chase.fit(below);
      return;
    }
    // A row's layout position: drawn top less all the thread is drawn by, i.e. the chase's offset plus
    // any added motion (the bottom stack's resize as the composer clears after a send, `resized`).
    // Less the chase's offset alone, an anchor taken while that motion drew the thread 46.75 px up read
    // rows as moved 8 px down when the reply's first row scrolled them 38.75 px up, and rows jumped
    // 46 px in one frame (send-stream-motion.test.ts, steady arm).
    // With no computed style (a DOM with no layout) it is the chase's own offset.
    const drawnBy = () => {
      const view = thread.current?.ownerDocument.defaultView;
      if (!thread.current || typeof view?.getComputedStyle !== "function") return chase.outstanding();
      const translate = view.getComputedStyle(thread.current).translate;
      if (!translate || translate === "none") return 0;
      // A one-component translate ("10px") moves x only: y is 0.
      const parts = translate.trim().split(/\s+/);
      if (parts.length < 2) return 0;
      const y = Number.parseFloat(parts[1]!);
      return Number.isFinite(y) ? y : 0;
    };
    const rowOf = (id: string) =>
      thread.current?.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${cssEscape(id)}"]`) ?? undefined;
    const rowTop = (row: HTMLElement | undefined, drawn: number) =>
      row ? row.getBoundingClientRect().top - drawn : undefined;
    const before = chaseAnchor.current;
    // Read only for a move it chases; an at-once pass never uses it.
    const drawnNow = before && !moveAtOnce ? drawnBy() : 0;
    const now = before && !moveAtOnce ? rowTop(rowOf(before.id), drawnNow) : undefined;
    // The row in view now, the next pass's anchor, read with `now` before the chase below writes the
    // thread's translate: a row's top less the thread's translate is its layout top either side of that
    // write, so reading it after cost the frame a forced style recalc and layout on every streamed
    // commit (bench/orchestrator-16.bench.ts ORCH_LAYOUT=1: chaseFollow's second read, 132 forced passes
    // in 15 s, 13 ms/s of style). A row the pin draws on its own (pinnedLiveLine.ts) is read after.
    const view = pinView.current;
    const first = visibleLayoutRange(
      placed,
      view ? view.top - scrollOrigin(node) : layoutScrollTop(node),
      view ? view.height : node.clientHeight,
      0,
    ).first;
    const id = shown[Math.min(first, shown.length - 1)]?.id;
    const anchorRow = id === undefined ? undefined : rowOf(id);
    let top = anchorRow ? rowTop(anchorRow, before && !moveAtOnce ? drawnNow : drawnBy()) : undefined;
    // Followed again after reader input held it: go on home from where it is drawn.
    resumeFollowMotion();
    chase.fit(below);
    // A turn's end folding moves rows itself (turnEndFold.ts): that motion is not a move to chase.
    const turnEnding = thread.current?.hasAttribute(TURN_END_ATTR) === true;
    if (before && now !== undefined && !moveAtOnce && !turnEnding)
      chase.shift(thread.current, now - before.top, below, held, arrived, sent);
    if (anchorRow && pinMovesRow(thread.current, anchorRow)) top = rowTop(anchorRow, drawnBy());
    chaseAnchor.current = id !== undefined && top !== undefined ? { id, top } : undefined;
  };
  /// When the view last changed size: passes settling rows after it never glide.
  const resizedAt = useRef(Number.NEGATIVE_INFINITY);
  /// A live resize (divider or window edge dragged): the box's width changed again within
  /// LIVE_RESIZE_MS of its last change. Each frame measures only rows around the view (layoutConversation
  /// `resizing`); the whole chat is measured once the width holds.
  /// `flow`: the row width rows were placed at when the drag began to flow. While set, mounted rows sit
  /// in normal flow (`FLOW_CLASS`) and the browser lays them out per width like a web page; React places
  /// nothing until the width holds (Leo, 2026-11-11: "the
  /// dragging responsiveness is slow for agent chat but fast for browser hmmm").
  const liveResize = useRef<{
    at: number;
    live: boolean;
    /// Width steps in a row, each promptly after the previous was served.
    steps: number;
    /// When the last width step's own work finished (conversation/liveResizeStep.ts): the next width is
    /// judged against this, never against when the step began, which is the cost being avoided.
    served?: number;
    /// When the width last held (conversation/liveResizeStep.ts `resumesLiveResize`).
    settled?: number;
    flow?: number;
    /// The chat the rows flow in: another chat ends the flow.
    flowSession?: string;
    /// The box's effect was cleaned up inside a live resize (inputs changed): its next run restarts the
    /// settle timer the cleanup cleared, so the width's settle is not lost.
    rearm?: boolean;
    /// While rows flow from their top: the row the reader looks at, where it showed in the view, and the
    /// thread padding that keeps it there (`holdFlow`).
    /// `top` is the scroll offset `at` was read at: a reader scroll moves the row with it.
    hold?: {
      row: HTMLElement;
      at: number;
      pad: number;
      first: number;
      top: number;
    };
    /// The flow lengths as last written on the thread (`writeFlow`).
    wrote?: FlowWritten;
  }>({
    at: Number.NEGATIVE_INFINITY,
    live: false,
    steps: 0,
  });
  /// `liveResize.flow` as render reads it: set and cleared in the same update as the ref that handlers
  /// and effects read (render reads no ref).
  const [flowWidth, setFlowWidth] = useState<number | undefined>();
  const [resizeSettled, settleResize] = useReducer((count: number) => count + 1, 0);
  /// The last commit's chat, for a flow started from the box's observer.
  const sessionIdRef = useRef(sessionId);
  // The last transcript box on this page until this one is measured (before first paint, below).
  const [height, setHeight] = useState(() => {
    transcriptBoxFromCopy();
    return lastTranscriptBox.height;
  });
  // The native pane's width, distinct from the scroller's when Push always reserves a Session Info
  // column; the pane-pinned rail uses it so its inset never follows that column.
  const [paneWidth, setPaneWidth] = useState(() => lastTranscriptBox.width);
  /// The scrollbar's lane (scrollers.ts SHOWN_SCROLLER_ATTRIBUTE: always there, thumb drawn while the
  /// chat overflows). Rows lay out across it, against the scroller's full width like the composer, so
  /// columns match and nothing reflows as a chat starts to scroll.
  const [lane, setLane] = useState(0);
  const ref = useRef<HTMLDivElement>(null);
  // Tab into the rows lands on one in view, never one mounted past the edge, which focusing would
  // scroll to (ui/tabReach.ts keepTabOnScreen, #38090).
  useLayoutEffect(() => (ref.current ? keepTabOnScreen(ref.current) : undefined), []);
  const stopJump = useCallback(() => {
    // Find, reveal and an asynchronous send own their new placement, even without a jump in flight.
    wheelGlide.current?.stop();
    stopFollowMotion();
    jumpTarget.current = undefined;
    chaseHeld.current = false;
    // A footnote also owns the shared runner and must end on session/send/Find transitions.
    if (ref.current) stopScroll(ref.current);
  }, [stopFollowMotion]);
  // The shared animation owns one RAF and its input listeners; leaving this chat or unmounting
  // cancels the ride before the next session reuses this scroller.
  useLayoutEffect(() => stopJump, [sessionId, stopJump]);
  /// The bottom stack's height over the view's foot: room under the last row, out of the view.
  const [dockSpace, setDockSpace] = useState(0);
  /// The view mask's holes behind the stack's clear rows (conversation/dockClear.ts).
  const [dockHoles, setDockHoles] = useState("");
  const dockSpaceRef = useRef(0);
  dockSpaceRef.current = dockSpace;
  const topInsetRef = useRef(topInset);
  topInsetRef.current = topInset;
  /// The room rows keep over a floating stack: its height plus the rest gap's share past the last
  /// row's turn gap (model.ts `restRoom`), so the newest row rests the same gap whatever the stack's
  /// top. Read once per transcript; masks, Jump to latest and scroll-into-view clearance use the
  /// stack's own height (`dockSpace`).
  const [restExtra] = useState(restRoom);
  const dockRoom = dockSpace > 0 ? dockSpace + restExtra : 0;
  const dockRoomRef = useRef(0);
  dockRoomRef.current = dockRoom;
  /// The room the saved copy's bottom stack took under its last row (chatSnapshot/live.ts
  /// `chatSnapshotDock`): its reach over the view's foot less notices over the foot (`noticeHold`,
  /// within the rest gap), read as the transcript mounts under the copy. The copy draws the queue but
  /// the live first frame does not until acpmux's list comes (direct.ts `drawTailWhileConnecting`), so
  /// rows jumped by the queue's height at the swap (chat-copy-dock-swap test, queued). Gone once the
  /// stack has acpmux's state.
  const [copyDock, setCopyDock] = useState(() => {
    const copy = chatSnapshotDock(DOCK_NOTICE);
    return Math.max(0, copy.space - Math.min(copy.notice, restExtra));
  });
  /// Released only once the copy is off screen: letting go while it still showed moved every row by
  /// the dock height difference in the swap's frame (chat-copy-dock-swap test, queue sent meanwhile).
  useEffect(() => {
    if (dockPending || copyDock <= 0) return;
    let frame = 0;
    const release = () => {
      if (showsChatSnapshot()) frame = requestAnimationFrame(release);
      else setCopyDock(0);
    };
    release();
    return () => cancelAnimationFrame(frame);
  }, [dockPending, copyDock]);
  // Full stack height differs from the overlap room: a tall dock can extend beyond the viewport,
  // while an after-latest tray still needs the whole stack reserved in stage flow.
  const [dockHeight, setDockHeight] = useState(0);
  const dockHeightRef = useRef(0);
  dockHeightRef.current = dockHeight;
  /// The composer card's height in that stack: grows a line at a time (Shift-Return, a wrap).
  const [dockCard, setDockCard] = useState(0);
  const dockCardRef = useRef(0);
  dockCardRef.current = dockCard;
  /// The running tray's height in that stack: its header, View all and a command's live tail open and
  /// fold. What the reader opens or folds is taken by the room only once rows move anyway (`trayHold`).
  const [dockTray, setDockTray] = useState(0);
  const dockTrayRef = useRef(0);
  dockTrayRef.current = dockTray;
  /// The reader opened or folded something in the tray, not yet taken by the room.
  const trayToggled = useRef(false);
  /// Notices in that stack (noticeSlotModel.ts `DOCK_NOTICE`): the host's line (HostError.tsx:
  /// "Reconnecting…", or a refusal and Retry) that comes and goes while the pane finds acpmux, an app
  /// notice (PaneNotices.tsx), the daemon's Retrying… (AutoResumeNotice.tsx) and others a relaunch can
  /// bring late. The room takes them only once rows move anyway (`noticeHold`).
  const [dockNotice, setDockNotice] = useState(0);
  /// The same, as the stack's observer last measured it (it writes both), for the handlers below.
  const dockNoticeRef = useRef(0);
  /// The host line's height the room last took (`noticeHold` below). State, not a ref read in render:
  /// the pass changing it renders once more before paint with the same hold, so nothing moves. It
  /// changes only when the line comes taller than the room lets it lie over, goes and rows move, or
  /// Jump to latest takes it.
  const [noticeBase, setNoticeBase] = useState(0);
  /// The same, for the handlers below.
  const noticeBaseRef = useRef(0);
  /// The tray height the room under the last row was last given (`trayHold`), and the rows' height as of the last pass, which tells a pass whose rows grew.
  const foldBase = useRef(0);
  const rowsSeen = useRef(0);
  /// The running turn's tail as the last pass drew it, and the room held for what it gave back
  /// (conversation/roomUnder.ts `tailHoldFor`).
  const tailBase = useRef<TailBase | undefined>(undefined);
  /// A queued prompt left the bottom stack this frame: a sent one is about to come in as the latest
  /// row; a withdrawn one (deleted from the queue) never does.
  const queueLeft = useRef(false);
  const queuedIds = useRef(new Set<string>());
  /// Prompts whose cards left, which the room under the last row is kept for (`floor`).
  const heldFor = useRef(new Set<string>());
  /// The rows as of the last render, which tell a card whose prompt's row already landed.
  const landedRows = useRef(rows);
  landedRows.current = rows;
  const withdrawnSet = useMemo(() => new Set(queueWithdrawn), [queueWithdrawn]);
  const withdrawn = useRef(withdrawnSet);
  withdrawn.current = withdrawnSet;
  const dockRef = useRef(dock);
  dockRef.current = dock;
  const stackOutsideRef = useRef(stackOutside);
  stackOutsideRef.current = stackOutside;
  /// Puts a following view's end back on the last row after a viewport resize (set below, where its layout is in scope).
  const holdEndRef = useRef<(node: HTMLElement) => void>(() => {});
  const holdEndOnViewResize = (node: HTMLElement) => holdEndRef.current(node);
  // Wheel over the stack's parts scrolls nothing (wheelPassThrough.ts installDockWheelHold).
  useEffect(() => (dock ? installDockWheelHold(dock) : undefined), [dock]);
  const queueSession = useRef(sessionId);
  queueSession.current = sessionId;
  /// The chat and the stack `queuedIds` were noted in.
  const notedIn = useRef<{ sessionId?: string; dock?: HTMLElement | null }>({});
  /// Notes the stack's queued prompts; called first by each size observer (the stack's, and the view's for a stack under the transcript) and on each queue change (below). A prompt the queue's fold hides (ComposerQueue `data-folded-ids`) is still queued: closing the fold is not a card leaving, and no room is kept for it (Leo 2026-10-21: the queue closed left a hole over the stack, then the rows dropped).
  const noteQueue = useCallback(() => {
    const dock = dockRef.current;
    const now = new Set([
      ...[...(dock?.querySelectorAll<HTMLElement>(".acpmux-queued") ?? [])].map((card) => card.dataset.promptId ?? ""),
      ...[...(dock?.querySelectorAll<HTMLElement>("[data-folded-ids]") ?? [])].flatMap((list) =>
        (list.dataset.foldedIds ?? "").split(" "),
      ),
      ...(queueIds ?? []),
    ]);
    // Another chat's queue, or another stack, starts over: the last one's prompts never left this one (#24182: after switching chats, the last chat's prompts read as cards that left, and a later withdrawn prompt kept room as a sent one).
    if (notedIn.current.sessionId !== queueSession.current || notedIn.current.dock !== dock) {
      notedIn.current = { sessionId: queueSession.current, dock };
      queuedIds.current = now;
      heldFor.current.clear();
      queueLeft.current = false;
      return;
    }
    // A card whose prompt's row already landed above (possible a pass before the card leaves) brings nothing more: no room is held for it.
    const left = [...queuedIds.current].filter((id) => !now.has(id) && !promptLanded(landedRows.current, id));
    queuedIds.current = now;
    if (!left.length) return;
    for (const id of left) heldFor.current.add(id);
    if (queueLeft.current) return;
    queueLeft.current = true;
    // Only the size change of this frame is the card leaving.
    requestAnimationFrame(() => requestAnimationFrame(() => (queueLeft.current = false)));
  }, [queueIds]);
  // The rows beside the stack stay in sight (conversation/useBesideStack.ts).
  useBesideStack(dock, ref, TRAY_GHOST);
  useLayoutEffect(() => {
    if (!dock) {
      setDockSpace(0);
      setDockHoles("");
      setDockHeight(0);
      setDockCard(0);
      setDockTray(0);
      dockNoticeRef.current = 0;
      setDockNotice(0);
      return;
    }
    // Before paint, like the viewport's own size, so a grown composer or new queue never draws a frame with the latest row under it. The room is how far the stack reaches over the view: none for a stack in the flow under it, or with no box (display: contents).
    const over = () => {
      const stack = dock.getBoundingClientRect();
      const view = ref.current?.getBoundingClientRect();
      return stack.height > 0 && view ? Math.max(0, Math.min(stack.height, view.bottom - stack.top)) : 0;
    };
    const height = () => Math.max(0, dock.getBoundingClientRect().height);
    // Where the stack's clear rows let the transcript show, while it reaches over the view.
    const holes = (space: number) => {
      const view = ref.current?.getBoundingClientRect();
      return space > 0 && view ? dockClearStops(dockClearSpans(dock, view.bottom)) : "";
    };
    // The composer card's height, while the stack reaches over the view.
    const card = (space: number) =>
      space > 0 ? (dock.querySelector(".acpmux-composer-box")?.getBoundingClientRect().height ?? 0) : 0;
    // The tray at its drawn height while what it opens plays (useFold animates it); not a leaving tray's copy (trayMotion.tsx), which fades over the stack and takes no room.
    const tray = (space: number) =>
      space > 0
        ? (dock.querySelector(`:scope > .acpmux-running-tray:not(.${TRAY_GHOST})`)?.getBoundingClientRect().height ?? 0)
        : 0;
    // The stack's notices (host line, app notice, Retrying…: noticeSlotModel.ts DOCK_NOTICE) while it reaches over the view: each box plus vertical margins.
    const notice = (space: number) => {
      if (space <= 0) return 0;
      let height = 0;
      for (const line of dock.querySelectorAll(DOCK_NOTICE)) {
        const style = getComputedStyle(line);
        height +=
          line.getBoundingClientRect().height +
          (parseFloat(style.marginTop) || 0) +
          (parseFloat(style.marginBottom) || 0);
      }
      return height;
    };
    // A click on one of its disclosures (header, View all, a command's line) is the reader's. One that changes no height (or a tray that goes) holds nothing: the flag goes after two frames unless the tray's height changed or its fold is still to move (useFold's motion can sit at its start height for those frames: the hat's fold starts at 0px).
    const folding = () =>
      dock
        .querySelector(`:scope > .acpmux-running-tray:not(.${TRAY_GHOST}) > .acpmux-running-tray__fold`)
        ?.getAnimations()
        .some((animation) => animation.playState !== "finished") ?? false;
    const toggled = (event: MouseEvent) => {
      const target = event.target instanceof Element ? event.target : null;
      const toggle = target?.closest("[aria-expanded]");
      if (!toggle || toggle.closest(".acpmux-running-tray")?.parentElement !== dock) return;
      trayToggled.current = true;
      const at = tray(1);
      requestAnimationFrame(() =>
        requestAnimationFrame(() => {
          if (Math.abs(tray(1) - at) < 0.5 && Math.abs(dockTrayRef.current - foldBase.current) < 0.5 && !folding())
            trayToggled.current = false;
        }),
      );
    };
    dock.addEventListener("click", toggled, { capture: true });
    // The prompt field's growth motion (composer/fieldGrowth.ts), while it runs: the field, its end height, and the rows' move on its curve. The stack is measured as it will be once the field lands (drawn height plus what the field has yet to grow), so the motion's frames render nothing here: the room takes the end height once, at the start, and the rows go home on the compositor with the field.
    let growth: { field: HTMLElement; to: number } | undefined;
    let rowsMove: Animation | undefined;
    // perf-hot: no render in the key's frame composer-field-growth. A view that follows its latest row and overflows by the growth takes no room in the key's frame (chat-render-pipeline.md stage 7): the rows ride the field's curve up by the growth on `translate` (the compositor, R6), and the room takes the end height once, in the idle lane after the field lands (R11), or at once when anything else moves (`takeRoom`). The render in the key's frame cost the growth its frames under load (Leo, 2026-12-08: "the composer growing animation loses frames under load"). As list/listDockMotion.ts plays it for the anchored and TanStack lists.
    let deferred: { detail: FieldGrowthDetail; from: number } | undefined;
    const roomKey = `transcript:growth-room:${++growthRoomKeys}`;
    // The reader's input wins over the rise: the rows freeze where painted (the rise's part handed to the follow chase) and the card grows on over them, as `cardHold` does. Played on, the rise moved rows while the reader scrolled up. Two style reads, only while a rise plays. The stack's own moves (below) freeze the same way.
    const stackMoves = new Set<Animation>();
    freezeGrowthRise.current = () => {
      // The room first: a rise whose room waits holds nothing the chase can carry.
      takeRoom();
      const rows = thread.current;
      const move = rowsMove;
      const playing = (one: Animation | undefined) => one && one.playState !== "finished" && one.playState !== "idle";
      // The thread's one motion (motionTransaction.ts) stops where drawn too, handed to the chase.
      const held = rows ? threadTransaction(rows) : undefined;
      if (held?.active()) followChase.current?.carry(rows!, held.freeze());
      if (!rows || (!playing(move) && stackMoves.size === 0)) return;
      const drawnY = () => {
        const value = getComputedStyle(rows).translate;
        return value && value !== "none" ? Number.parseFloat(value.split(" ")[1] ?? "") || 0 : 0;
      };
      const before = drawnY();
      move?.cancel();
      rowsMove = undefined;
      for (const one of stackMoves) one.cancel();
      stackMoves.clear();
      followChase.current?.carry(rows, before - drawnY());
    };
    /// What the field has yet to grow (px); 0 once it rests.
    const toGrow = () => {
      if (!growth) return 0;
      if (growth.field.isConnected && growth.field.getAnimations().length > 0)
        return growth.to - growth.field.getBoundingClientRect().height;
      growth = undefined;
      // A motion cut short (Reduce Motion on, chat left) lands the rows with the field.
      rowsMove?.cancel();
      rowsMove = undefined;
      return 0;
    };
    const take = () => {
      noteQueue();
      const rest = toGrow();
      const drawn = over();
      const next = drawn > 0 ? drawn + rest : 0;
      const nextHeight = height() + rest;
      const nextCard = card(drawn) + (drawn > 0 ? rest : 0);
      const nextTray = tray(drawn);
      setDockHoles(holes(drawn));
      const nextNotice = notice(drawn);
      const noticeChanged = Math.abs(nextNotice - dockNoticeRef.current) >= 0.5;
      dockNoticeRef.current = nextNotice;
      // A tray that went holds nothing: the room is the stack's again.
      if (nextTray <= 0) trayToggled.current = false;
      if (
        Math.abs(next - dockSpaceRef.current) >= 0.5 ||
        Math.abs(nextHeight - dockHeightRef.current) >= 0.5 ||
        Math.abs(nextCard - dockCardRef.current) >= 0.5 ||
        noticeChanged
      )
        flushSync(() => {
          setDockSpace(next);
          setDockHeight(nextHeight);
          setDockCard(nextCard);
          setDockTray(nextTray);
          setDockNotice(nextNotice);
        });
    };
    // The stack changed height on its own (an ask came or left, the trust question answered over the permission card): the room takes the new height at once, and the rows it moved start where drawn and glide home on the fold's clock, one move for all rows (as the field's growth does). A move the room did not make (tray, notice, card holds) has no delta and plays nothing. A second change mid-glide adds its own move (composite add), so rows never jump.
    // An ask folding or resizing on the fold's clock (trust question folding out, a permission card's full command: `clipFold` marks the box) moves the stack frame by frame: the room takes each frame's height and the rows ride with it. A glide on top would trail the stack's edge by a fold.
    const asksFolding = () => dock.querySelector(":scope > .acpmux-asks-stack [data-fold-clip]") !== null;
    // The running tray also moves the stack on its own clock: it grows in from 0 per frame (subagents.css `--acpmux-tray-enter`), its fold uses useFold, and on chat load it arrives whole in its first frame. The rows rest REST_GAP over it on every frame (agent-pane-composer-rest-gap); a glide on top trailed the tray's top edge (gap 22px for two frames on load, down to 38px while entering). So a tray height change takes the room at once, with no glide.
    // The queue above the composer is the same: its fold uses the structural motion (ComposerQueue) and a leaving row shrinks it at once. The latest row rests on the stack every frame (agent-pane-queue-scroll-bottom: a glide floated the last row a card's height over the stack, then slid it down).
    const queue = () => dock.querySelector(".acpmux-composer-queue")?.getBoundingClientRect().height ?? 0;
    let ownClockDrawn = [tray(over()), queue()];
    const ownClockMoved = () => {
      const now = [tray(over()), queue()];
      const moved = now.some((height, part) => Math.abs(height - ownClockDrawn[part]!) >= 0.5);
      ownClockDrawn = now;
      return moved;
    };
    // A typed edit's growth starts in the field's own observer (fieldGrowth.ts, deferred): told first in that round, the dock already holds the field at natural height. Taken here, rows glided on the fold's curve and led the field by 5 to 7 px (transcript-composer-grow-anchor). The growth event in the same round takes it on the field's curve instead; a change no growth claims by the next frame is taken then.
    let waitedForGrowth = 0;
    const resized = () => {
      if (!growth && growthPendingIn(dock)) {
        if (!waitedForGrowth)
          waitedForGrowth = requestAnimationFrame(() => {
            waitedForGrowth = 0;
            if (!growth) resized();
          });
        return;
      }
      const rows = thread.current;
      const ownClock = ownClockMoved();
      // The field's own frames while its room waits for it to land (`deferred`): the rows ride it, and nothing renders. Anything else that moved, or a resize once the field landed, takes the room now.
      if (deferred && growth && !ownClock && !asksFolding()) {
        if (growth.field.getAnimations().length > 0) return;
        // perf-hot: no render in the growth's last frame composer-field-growth. The field landed where its growth went and the rise (fill forwards) draws the rows where the room puts them: the room waits for the idle lane, as the rise's finish does (chat-render-pipeline.md R11), or for whatever measures first.
        if (growth.field.isConnected && Math.abs(growth.field.getBoundingClientRect().height - growth.to) < 0.5) {
          const move = rowsMove;
          pageLanes().idle(roomKey, () => {
            if (rowsMove === move && deferred) takeRoom();
          });
          return;
        }
      }
      takeRoom();
      if (!rows || growth || asksFolding() || ownClock) {
        take();
        return;
      }
      const before = rows.getBoundingClientRect().top;
      const trayBefore = dockTrayRef.current;
      const cardBefore = dockCardRef.current;
      take();
      // The tray coming, going or taking a line makes room at once (`trayHold` below): the frame it first draws places the rows above it in that frame.
      if (Math.abs(dockTrayRef.current - trayBefore) >= 0.5) return;
      const delta = before - rows.getBoundingClientRect().top;
      // A send clearing a tall prompt gives its room back in the send's own frame (field height changes at once, fieldGrowth.ts), and on the 0 send clock the send's rows land in that frame too (placement pass, `sendLands`). A glide would move the rows a second time after the composer collapsed. Leo, 2026-11-22: "when i send it collapses the compser then sends it to you... but i think we should be able to calculate it out to be like one smooth motion."
      const sendGaveRoom =
        dockCardRef.current < cardBefore - 0.5 && performance.now() < sendRiseUntil.current && !(sendRiseMs(rows) > 0);
      // With the transaction (motionTransaction.ts) a send is one glide: room given back while the send's hold is open joins it, not a frame of its own.
      if (sendGaveRoom && transactionOn(rows) && threadTransaction(rows).expecting()) {
        threadTransaction(rows).settle("stack");
        return;
      }
      const ms = Math.abs(delta) < 0.5 || sendGaveRoom ? 0 : foldMs(rows);
      if (!(ms > 0)) return;
      // One motion for every mover in the frame (motionTransaction.ts): a send's rows, a field's growth, another stack change join this plan instead of playing alone.
      if (transactionOn(rows)) {
        threadTransaction(rows).move(delta, "stack");
        return;
      }
      const move = rows.animate([{ translate: `0 ${delta}px` }, { translate: "0 0" }], {
        duration: ms,
        easing: foldMotion.easing(rows),
        composite: "add",
      });
      stackMoves.add(move);
      move.addEventListener("finish", () => stackMoves.delete(move));
    };
    const observer = new ResizeObserver(resized);
    /// The rise's keyframes from `start` px to `end` px on the growth's curve.
    const riseFrames = (detail: FieldGrowthDetail, start: number, end: number): Keyframe[] =>
      (detail.progress ?? [0, 1]).map((value) => ({ translate: `0 ${start + (end - start) * value}px` }));
    /// The keyframes the rise plays, so a room taken mid-growth replays them laid over (`takeRoom`).
    let riseKeys: Keyframe[] | undefined;
    const playRise = (rows: HTMLElement, detail: FieldGrowthDetail, frames: Keyframe[], fill: FillMode) => {
      const move = rows.animate(frames, {
        duration: detail.duration,
        easing: detail.progress ? "linear" : detail.easing,
        composite: "add",
        fill,
      });
      if (detail.animation.startTime !== null) move.startTime = detail.animation.startTime;
      rowsMove = move;
      riseKeys = frames;
      move.addEventListener("finish", () => {
        if (rowsMove !== move) return;
        if (!deferred) {
          rowsMove = undefined;
          return;
        }
        // The landed rows draw where the room puts them, so taking it shows nothing new: it waits for the idle lane, out of the field's last frame. Anything that takes the room first (a resize, the reader's input) takes it then.
        pageLanes().idle(roomKey, () => {
          if (rowsMove === move && deferred) takeRoom();
        });
      });
      return move;
    };
    /// The room takes the field's height now, in one render: the rows' rise is dropped in the same task, so the frame draws them where the rise left them. A growth still moving goes on on its own curve from where the rows are drawn.
    function takeRoom() {
      const growing = deferred;
      if (!growing) return;
      deferred = undefined;
      const rows = thread.current;
      if (!rows) return take();
      const before = rows.getBoundingClientRect().top;
      const riding = rowsMove;
      const keys = riseKeys;
      // The room is taken under the rise as drawn, so what the render moved is the room's alone.
      take();
      if (riding && rowsMove === riding && keys && riding.playState === "running" && growth) {
        // Mid-growth (a wheel, a resize): the same rise on the same clock, laid over by the room, draws the rows where they were in this frame and goes on with the field.
        const delta = before - rows.getBoundingClientRect().top;
        riding.cancel();
        playRise(rows, growing.detail, shiftTranslate(keys, delta), "none");
        return;
      }
      if (rowsMove === riding) {
        riding?.cancel();
        rowsMove = undefined;
      }
      const delta = before - rows.getBoundingClientRect().top;
      if (Math.abs(delta) < 0.5) return;
      if (growth && growth.field.getAnimations().length > 0) {
        playRise(rows, growing.detail, growthTranslate(growing.detail, delta), "none");
        return;
      }
      // Landed: the rise drew the rows where the room puts them, so this moves nothing; a stack that read otherwise (a row that came meanwhile) glides the rest on the fold's clock.
      const ms = foldMs(rows);
      if (!(ms > 0)) return;
      const move = rows.animate([{ translate: `0 ${delta}px` }, { translate: "0 0" }], {
        duration: ms,
        easing: foldMotion.easing(rows),
        composite: "add",
      });
      stackMoves.add(move);
      move.addEventListener("finish", () => stackMoves.delete(move));
    }
    /// Whether the room this growth makes moves the rows up by exactly `rise` px, so the rows can ride that far on the compositor and the room wait for the field to land: the view follows its latest row, overflows already (taking the room scrolls it to the end by as much), and the stack stays inside the view.
    const riseFirst = (rise: number) => {
      const view = ref.current;
      if (!view || !followingRef.current || jumpTarget.current !== undefined || Math.abs(rise) < 0.5) return false;
      if (view.scrollHeight - view.clientHeight - view.scrollTop > 1) return false;
      if (view.scrollHeight - view.clientHeight < Math.abs(rise) + 1) return false;
      const stack = dock.getBoundingClientRect();
      const box = view.getBoundingClientRect();
      return stack.height > 0 && stack.top - rise >= box.top && stack.top < box.bottom;
    };
    // perf-hot: one render and two layout reads per growth (not per frame) composer-field-growth
    const grew = (event: Event) => {
      const { detail, target } = event as FieldGrowthEvent;
      if (!(target instanceof HTMLElement)) return;
      if (detail.outside) {
        // A send cleared a tall prompt. Under the transaction, from the latest row, its collapse is part of the send's one motion: the hold opens now (rows come later, `sendMoves` renews it), the field stays drawn tall while held, then shrinks on the rows' clock, landing with them. Leo, 2026-11-22: "when i send it collapses the compser then sends it to you... but i think we should be able to calculate it out to be like one smooth motion." Otherwise the field lands at once.
        const rows = thread.current;
        if (
          !rows ||
          !transactionOn(rows) ||
          !followingRef.current ||
          jumpTarget.current !== undefined ||
          !(foldMs(rows) > 0)
        )
          return;
        // A send during a turn goes to the queue: no prompt row lands to release the hold (sendMoves, #50851), so holding the field drew the tall composer for the hold's bound (266 ms measured, 15-lines-busy-latest), then dropped it 149 px in one frame (Leo, 2026-11-22: the collapse of the composer took too long, and the send jumped). A queued send's collapse plays as a growth does: field on its own spring, rows on its clock.
        if (!workingRef.current) {
          const tx = threadTransaction(rows);
          tx.expect("send");
          tx.ride(detail.animation);
        }
        detail.outside.claim();
      }
      growth = { field: target, to: detail.to };
      // After the edit's own task (ProseMirror update, composer render), before the frame.
      queueMicrotask(() => {
        const rows = thread.current;
        if (!rows || growth?.field !== target) return;
        const tx = transactionOn(rows) ? threadTransaction(rows) : undefined;
        // No render in the key's frame: the rows ride the field up on `translate`, and the room waits for it to land (`deferred` above). A retarget of a growth whose room is still to take rides on from where the rows are drawn.
        const start = deferred?.from ?? target.getBoundingClientRect().height;
        const whole = detail.to - start;
        if (!detail.outside && !tx?.active() && stackMoves.size === 0 && (!rowsMove || deferred) && riseFirst(whole)) {
          const top = rows.getBoundingClientRect().top;
          let drawn = 0;
          if (rowsMove) {
            rowsMove.cancel();
            drawn = top - rows.getBoundingClientRect().top;
          }
          rowsMove = undefined;
          deferred = { detail, from: start };
          playRise(rows, detail, riseFrames(detail, drawn, -whole), "forwards");
          return;
        }
        // Else as it always played: the room takes the end height now and the rows go home from where they are drawn.
        takeRoom();
        const before = rows.getBoundingClientRect().top;
        rowsMove?.cancel();
        rowsMove = undefined;
        take();
        // Where the rows lie against where they were drawn: they start there and go home.
        const delta = before - rows.getBoundingClientRect().top;
        if (Math.abs(delta) < 0.5) return;
        // A move already in flight (a send's, the stack's): the growth joins its plan, one curve.
        if (tx?.active()) {
          tx.move(delta, "field");
          return;
        }
        playRise(rows, detail, growthTranslate(detail, delta), "none");
      });
    };
    dock.addEventListener(FIELD_GROWTH_EVENT, grew);
    observer.observe(dock);
    noteQueue();
    const space = over();
    const fullHeight = height();
    setDockSpace(space);
    setDockHoles(holes(space));
    setDockHeight(fullHeight);
    setDockCard(card(space));
    setDockTray(tray(space));
    dockNoticeRef.current = notice(space);
    setDockNotice(dockNoticeRef.current);
    return () => {
      observer.disconnect();
      dock.removeEventListener("click", toggled, { capture: true });
      dock.removeEventListener(FIELD_GROWTH_EVENT, grew);
      deferred = undefined;
      if (waitedForGrowth) cancelAnimationFrame(waitedForGrowth);
      rowsMove?.cancel();
      for (const move of stackMoves) move.cancel();
      freezeGrowthRise.current = () => {};
    };
  }, [dock, noteQueue]);
  // And on each queue change, in the commit that draws it. A change that leaves the stack's size as it was (a prompt the fold hides, or an opened list's cap cuts off, run by another client) runs neither observer: still noted as queued, the next resize took it for a card that left, and kept room for FLOOR_HOLD_MS that then glided away (#24182).
  useLayoutEffect(() => noteQueue(), [sessionId, queueIds, noteQueue]);
  const [width, setWidth] = useState(() => lastTranscriptBox.width);
  /// The width the box last measured at, for its ResizeObserver to tell a width change.
  const widthRef = useRef(width);
  // Page zoom the column's cap is divided by: a new one re-measures every row.
  const { scale: chatScale } = useChatSizing();
  // The user's chat look (chatDisplay.ts): a new one re-measures every row.
  const chatLook = useChatDisplay();
  // A sent prompt scrolls to the view's top (Settings, off by default; roomUnder.ts `sendTop`).
  const sendScrollsToTop = useSendScrollsToTop();
  const measuredLook = useRef(chatLook);
  // The attachment view moves attachments between a prompt's bubble and the band above it (UserBubble.tsx), so a new one re-estimates every prompt (model.ts).
  const { attachmentView } = useComposerSettings();
  const measuredView = useRef(attachmentView);
  // Rows place by drawn height once drawn, by estimate until then; a layered map (conversation/layeredMap.ts) so a measured row changes its layer, not a copy of every entry.
  const [drawn, setDrawn] = useState(LayeredMap.empty<DrawnHeight>);
  /// The last update asked of `drawn`: whether React ran it, and what it gave. If ran and its result is what is drawn, nothing waits: an equal report changes nothing, so `flushDrawn` asks nothing (`askDrawn`).
  const drawnAsk = useRef<{ ran: boolean; result?: DrawnHeights }>({
    ran: false,
  });
  /// `setDrawn(update)`, noted in `drawnAsk`.
  const askDrawn = useCallback((update: (current: DrawnHeights) => DrawnHeights) => {
    const ask: { ran: boolean; result?: DrawnHeights } = { ran: false };
    drawnAsk.current = ask;
    setDrawn((current) => {
      const next = update(current);
      ask.ran = true;
      ask.result = next;
      return next;
    });
  }, []);
  const pendingDrawn = useRef(new Map<string, DrawnHeight>());
  const pendingMeasures = useRef(new Map<HTMLElement, () => void>());
  // Rows committed by an observer's synchronous catch-up join its post-commit read. Ordinary token commits still defer height to ResizeObserver, with no layout read.
  const observerCatchUpRows = useRef<Set<HTMLElement> | undefined>(undefined);
  /// This render draws a scroll that outruns the warm rows (a fling: `warmOutrun`). Its rows are measured by their observer in the browser's layout pass, not read in the commit: ~30 new rows a frame made the commit's read lay them all out inside React's work, then again for placement (cmuxterm-hq docs/findings/2026-11-20-cmux-scroll-frame-cost.md).
  const flingMount = useRef(false);
  const measurementCache = useRef(new Map<string, import("./model").PreparedRow>());
  // This transcript's layout arrays, reused across estimates (model.ts LayoutBuffers).
  const [layoutBuffers] = useState(() => new LayoutBuffers());
  /// The last estimate, whose unchanged leading rows the next keeps.
  const lastEstimate = useRef<LastEstimate | undefined>(undefined);
  /// Estimated heights by row object, for the registry they were measured with.
  const rowHeights = useRef<{ registry: NativeRegistry; heights: RowHeights }>({
    registry,
    heights: new WeakMap(),
  });
  const measurementSession = useRef(sessionId);
  if (measurementSession.current !== sessionId) {
    // Row ids and versions are local to an acpmux session and a new session can reuse both, so old prepared markdown and DOM heights must never place the new one.
    // A chat shown takes the layout it left in this page, if any: rows place at their drawn heights and estimates re-measure none (conversation/keptLayouts.ts).
    measurementSession.current = sessionId;
    measurementCache.current.clear();
    rowHeights.current = { registry, heights: new WeakMap() };
    pendingDrawn.current.clear();
    const shown =
      sessionId === undefined
        ? undefined
        : keptLayouts.show(sessionId, chatLook, attachmentView, registry, gridScale());
    // Drawn heights name their session (`DrawnHeight.sessionId`), so they place only its rows. Noted as last asked (`askDrawn`): the commit's report of each row at its kept height asks nothing (`flushDrawn`).
    if (shown && shown !== drawn) {
      drawnAsk.current = { ran: true, result: shown };
      setDrawn(shown);
    }
  }
  const drawnRef = useRef(drawn);
  drawnRef.current = drawn;
  // A newly mounted row whose first measured box equals its estimate is already placed. Keep its report pending for a later size change rather than force a synchronous placement render.
  const estimatedLayoutRef = useRef<ConversationLayout | undefined>(undefined);
  const pendingAtEstimate = useRef(new Set<string>());
  const endReserve = Math.max(cardReserve, minimapBeside ? minimapReserve(width) : 0);
  // During a drag rows keep the width they were placed at: nothing is estimated or placed again
  // until the width holds (`flowWidth`, the render's copy of `liveResize.flow`).
  const scaledRowWidth = flowWidth ?? transcriptRowWidth(width, chatColumnOf(chatLook, chatScale), endReserve);
  /// Whether the last commit flowed: its rows are at a width it did not place at, so no height is
  /// read until a non-flowing render commits, even if the flow ended in between.
  const renderedFlowing = useRef(false);
  const flowing = flowWidth !== undefined;
  // Written as the render commits, before any layout effect setup or ref attach of that commit:
  // every reader runs from one of those. A layout effect's CLEANUP still sees the previous commit.
  useInsertionEffect(() => {
    renderedFlowing.current = flowing;
    sessionIdRef.current = sessionId;
  });
  /// A flow ended from a commit: the first non-flowing commit reads the mounted rows.
  const readAfterSettle = useRef(false);
  const rowWidthRef = useRef(scaledRowWidth);
  rowWidthRef.current = scaledRowWidth;
  const rowsRef = useRef(rows);
  /// The previous render's rows, for a turn's end (turnEndFold.ts).
  const rowsBefore = rowsRef.current;
  rowsRef.current = rows;
  /// Whether the previous render's rows were a copy (`rowsAreCopy`), read at hand-over: an attach
  /// answering with the copy's own rows leaves them the copy's.
  const copyRef = useRef(rowsAreCopy);
  const rowsBeforeCopy = copyRef.current;
  if (rows !== rowsBefore) copyRef.current = rowsAreCopy;
  /// Whether these rows are the last ones changed only by a streamed token (same rows, a reply or
  /// live thinking row at a new version: `arrivedAtTail`), which `queueDrawn` leaves to the rows'
  /// observer. Anything else reads its rows in the commit so the placement pass sees their heights;
  /// otherwise the turn's end moved rows at once (send-stream-motion tools and steer, 29 px). O(1).
  /// Kept per rows list (`TokenRows`); `queueDrawn` reads the latest (`rowsRef`).
  const [tokenRows] = useState(() => new TokenRows(rows));
  tokenRows.draw(rows);
  /// Whether the previous render drew any row: a send into a chat with none (a new chat's first
  /// prompt) has no latest row to become and fades in place (conversation/sendMorph.ts).
  const drewRowsBefore = useRef(false);
  drewRowsBefore.current = rowsBefore.length > 0;
  const sessionBefore = useRef(sessionId);
  const sameChat = sessionBefore.current === sessionId;
  sessionBefore.current = sessionId;
  // Keyboard focus is a roving tab stop. A range is kept as row ids, not DOM nodes, because the
  // transcript virtualizes and can unmount either end while the reader moves.
  const [activeRowId, setActiveRowId] = useState(rows[0]?.id);
  const [transcriptRange, setTranscriptRange] = useState<TranscriptRange | undefined>();
  const activeRowRef = useRef(activeRowId);
  const transcriptRangeRef = useRef(transcriptRange);
  useInsertionEffect(() => {
    activeRowRef.current = activeRowId;
    transcriptRangeRef.current = transcriptRange;
  });
  /// End rows of a margin-drag selection (gutterSelect.ts): held mounted so the selection keeps its
  /// ends when scrolled out (at most two), each with its distance from the last row, which older
  /// history paging in above keeps.
  const [heldRows, setHeldRows] = useState<{ session: string; rows: (HeldRow & { fromEnd: number })[] } | undefined>();
  /// The chat a hold is for: a hold from another chat (sessions reuse row ids) mounts nothing.
  const heldSession = useRef("");
  /// Ends a margin drag and lets its held rows go (gutterSelect.ts `release`).
  const gutterRelease = useRef<(() => void) | undefined>(undefined);
  const pendingFocus = useRef<string | undefined>(undefined);
  const sessionKey = sessionId ?? "";
  useInsertionEffect(() => {
    heldSession.current = sessionKey;
  });
  // Key kept in state so a StrictMode render cannot consume the session transition before the reset
  // effect commits; keyed values below make the first new-session paint fresh too.
  const [selectionSessionKey, setSelectionSessionKey] = useState(sessionKey);
  const sessionChanged = selectionSessionKey !== sessionKey;
  /// A new chat taking the session its first prompt started is the same chat: that prompt's row and
  /// Thinking line (startingSends.ts) finish their entrance across it.
  const tookSession = sessionChanged && selectionSessionKey === "";
  /// The session a row frame's key names: the chat's own, except a new chat keeps the sessionless
  /// key of its first prompt once it takes a session, so those frames stay mounted (a remount would
  /// redraw with no entrance). A later switch keys afresh. Derived from the last render (React's
  /// "storing information from previous renders"), not a ref read in render.
  const [frameSession, setFrameSession] = useState({
    session: sessionKey,
    key: sessionKey,
  });
  const frameKey = frameSession.session === sessionKey || frameSession.session === "" ? frameSession.key : sessionKey;
  if (frameSession.session !== sessionKey) setFrameSession({ session: sessionKey, key: frameKey });
  /// A newly arrived row can be outside the mounted virtual range. Pending entrances are
  /// page-scoped: hiding or switching chats drops them. Each keeps its arrival time; a row mounting
  /// long after (scrolled back to) draws in place (conversation/pendingEntrances.ts).
  const enteringRows = useRef(new PendingEntrances());
  /// Where the tab stop and selection ends were found last (rowPresence `hints`).
  const presenceHints = useRef<RowPresenceHints>({});
  useEffect(() => {
    if (sessionChanged) {
      // A transition: the switch's render already draws the new chat as reset (`sessionChanged` gates
      // tab stop, selection, held rows, entrances), so this changes nothing the first frame shows. Sync,
      // it was a second whole-transcript render inside the switch's long task, ahead of the frame and
      // the attach answer; now it runs after that frame with the answer's rows
      // (test/transcript-return-keeps-layout.test.tsx; Leo, 2026-11-21:
      // "chat switch ... reach a settled page ... within 2x of a derived bound").
      startTransition(() => {
        setSelectionSessionKey(sessionKey);
        setActiveRowId(rows[0]?.id);
        setTranscriptRange(undefined);
        setHeldRows(undefined);
      });
      // A margin drag, or its selection, belongs to the chat it was made in.
      gutterRelease.current?.();
      pendingFocus.current = undefined;
      if (!tookSession) enteringRows.current.clear();
      return;
    }
    const currentRange = transcriptRangeRef.current;
    const presence = rowPresence(
      rows,
      activeRowRef.current,
      currentRange?.anchorId,
      currentRange?.focusId,
      presenceHints.current,
    );
    // Asked only when the answer moves: an updater returning the current value still costs a discarded
    // render and a commit on every rows change (0.9 per streamed delta in a long chat,
    // bench/render-counts.bench.ts STARTS `TranscriptView bailed`).
    const active = activeRowRef.current;
    if (!(active && presence.active) && active !== rows[0]?.id)
      setActiveRowId((current) => (current && presence.active ? current : rows[0]?.id));
    if (currentRange && !(presence.anchor && presence.focus))
      setTranscriptRange((current) => {
        if (!current) return current;
        return presence.anchor && presence.focus ? current : undefined;
      });
  }, [rows, sessionChanged, sessionKey, tookSession]);
  useEffect(() => {
    const clearHiddenEntrances = () => {
      if (document.visibilityState === "hidden") enteringRows.current.clear();
    };
    document.addEventListener("visibilitychange", clearHiddenEntrances);
    return () => document.removeEventListener("visibilitychange", clearHiddenEntrances);
  }, []);
  // HIDDEN RELEASE (transcript/useHiddenRelease.ts): a hidden page's chat releases its mounted rows and
  // keeps the rows, drawn heights, layout and scroller offset over a spacer holding the layout's
  // height. Shown again, rows mount at the same offset in the `visibilitychange` inside `flushSync`,
  // so placement and measures run before the first frame (`anchorNow` reads that place throughout).
  // That `flushSync` mounts only the rows the view shows (`ahead`, like a cold open's
  // first frame with `deferHistory` below); warm rows and history above stay stand-ins at their
  // drawn boxes until that frame paints, then mount in full (effect below). Mounting all ~71 in the
  // show was a 26 ms synchronous render that missed vsync (settled-page bench PROFILE=1,
  // workspace_switch idle; Leo, 2026-11-21:
  // "workspace switch ... reach a settled page ... within 2x of a derived bound").
  const [showingView, setShowingView] = useState(false);
  const rowsReleased = useHiddenRelease(ref, () => setShowingView(true));
  // Rows arriving live (a reply, tool call, status line) enter once. Rows at first render, and many
  // at once (session switch, older history), are a load and do not.
  const knownRows = useRef<Set<string> | null>(null);
  /// A "Worked for" (or subagent group) the reader toggled while its rows slide and fade
  /// (conversation/turnFold.ts), and drawn copies of rows a close hid while they fade out.
  const turnFold = useRef<TurnFold | undefined>(undefined);
  const foldGhosts = useRef(new Set<HTMLElement>());
  const knownFor = useRef<readonly AcpmuxRow[] | null>(null);
  /// Where this snapshot first differs from the last, found once; the rail reads it instead of
  /// comparing rows (model.ts minimapTurns).
  const rowsChange = useRef<RowsChange | undefined>(undefined);
  /// The minimap's hook for this commit's settled offset (ThreadMinimap `placed`).
  const minimapPlaced = useRef<((top?: number) => void) | undefined>(undefined);
  const [olderRows] = useState(() => new OlderRowFade(() => ref.current));
  /// Mounted rows' frame elements, kept while their sources hold (`RowFrameCache`).
  const [rowFrameCache] = useState(() => new RowFrameCache());
  // Row ids are local to a session: one waiting to fade belongs to the previously shown chat.
  if (sessionChanged) olderRows.clear();
  /// Room above the rows for unloaded history, and the row it is held against.
  const olderRoom = useRef<OlderReserve | undefined>(undefined);
  /// Room under the view's top keeping a short first page at the view's foot (placement pass).
  const footRoom = useRef(0);
  const olderDragPending = useRef(false);
  const [scrollbarRange, setScrollbarRange] = useState<{ session: string; height: number } | undefined>(undefined);
  const scrollbarRangeRef = useRef(scrollbarRange);
  scrollbarRangeRef.current = scrollbarRange;
  const draggedHeight = scrollbarRange?.session === sessionKey ? scrollbarRange.height : undefined;
  useLayoutEffect(() => {
    if (olderDragPending.current) {
      olderDragPending.current = false;
      if (scrollbarRangeRef.current !== undefined) setScrollbarRange(undefined);
    }
  }, [sessionKey]);
  /// Total the reader has scrolled up among rows while room was owed (olderReserve.ts `rose`), and
  /// the offset the last scroll event read: each rise pays some of what is owed.
  const [roomRose, setRoomRose] = useState(0);
  const roomPaidFrom = useRef<number | undefined>(undefined);
  /// What the reader rose since room last took a rise, paid once input is quiet
  /// (`payRoomWhenQuiet`): nothing changes room mid-scroll (transcript-motion-model.md step 3).
  const roomRosePending = useRef(0);
  const roomRoseTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  useEffect(() => () => clearTimeout(roomRoseTimer.current), []);
  useLayoutEffect(() => {
    clearTimeout(roomRoseTimer.current);
    roomRoseTimer.current = undefined;
    roomRosePending.current = 0;
  }, [sessionKey]);
  /// Rows arriving while the chat loads (blank or partly blank, then text) fade in once on first
  /// mount (Leo, 2026-11-07, ask-69299b9711: "blank to fast fade in to text").
  const [loadFade] = useState(() => new LoadFadeWindow());
  if (sessionChanged) loadFade.clear();
  loadFade.phase(loading);
  /// What row frames read entrance and fades from (`drawRowFrames`); the entering ref is read there.
  const [rowFrameSources] = useState<RowFrameSources>(() => ({
    entering: enteringRows,
    loadFade,
    older: olderRows,
  }));
  // The tick the reader opened this chat (a click, a restart's first load): what it held before is
  // history and never enters; only later arrivals do (openBreakpoint.ts). One per open: the page's
  // record is read here and written only on commit.
  const opened = useMemo(() => openChat(sessionKey), [sessionKey]);
  const chatRowsDrawn = opened.drawn;
  // A switched chat starts over: its row ids may repeat the last chat's.
  // Keyed by frame (model.ts `rowFrameKey`): a row in an already-drawn frame is not new.
  if (knownRows.current === null || sessionChanged) {
    const mounting = knownRows.current === null;
    knownRows.current = new Set(rows.map(rowFrameKey));
    // An empty chat draws no transcript: it mounts with the first prompt just sent (and its thinking
    // line), entering on the send's clock like later prompts (conversation.css SEND-ENTRANCE). A
    // transcript remounted over an older chat does not. A prompt drawn while its chat still starts
    // (startingSends.ts, harnessSwitch.ts: pending, `queued`) is this pane's send too, drawn before
    // the send counted in `sends` goes.
    if (
      mounting &&
      // A transcript remounted over rows this page drew for the chat is not a first send.
      !opened.drewBefore &&
      (sends > 0 || rows.some((row) => row.kind === "user" && row.pending === true && row.queued !== undefined)) &&
      coldOpen === undefined &&
      rows.length <= LIVE_ROWS_PER_UPDATE &&
      rows.some((row) => row.kind === "user" && Date.now() - row.at < FIRST_SEND_FRESH_MS) &&
      entranceAllowed()
    )
      for (const row of rows) enteringRows.current.add(rowFrameKey(row));
  }
  // Scroll frames render the same rows: only a new row list can bring new rows.
  else if (knownFor.current !== rows) {
    // Rows before the first changed one were all there last time.
    const previous = knownFor.current ?? [];
    let from = 0;
    while (from < rows.length && from < previous.length && rows[from] === previous[from]) from += 1;
    rowsChange.current = { base: previous, rows, from };
    // A page of older history lands above the first already-present row (a date divider moves to the
    // page's first turn, so use the first known row): those rows never take a live entrance. They draw
    // in place, unless the page came late: the reader reached the top of loaded rows and stopped, and
    // only then they fade in as first seen (Leo 2026-10-31: no fade unless it's the worst case). A page
    // landing under a scroll draws in full ink.
    const oldFirst = rows.findIndex((row) => knownRows.current!.has(rowFrameKey(row)));
    const arrived: AcpmuxRow[] = [];
    let olderLate: boolean | undefined;
    // The chat still loads (or its read just landed): arrivals fill a blank view, so they fade in. A
    // cold open's first rows fade with the whole transcript (fadeInOpenedChat), taking no row fade.
    // During a reader gesture, history draws settled so its first frame is complete. Only new
    // arrivals need this snapshot; a gesture ending must not reanimate an existing row.
    const readerIsMoving = readerScroll.read();
    const loadArrival = loadFade.open && coldOpen === undefined && !readerIsMoving;
    // The running turn's live line keeps one id across turns (turns.ts LIVE_THINKING): a line the last
    // rows did not end with is new, with its prompt, so it enters on the send's clock
    // (conversation.css SEND-ENTRANCE). O(1): last rows' tail only.
    const liveBefore = previous.at(-1)?.below ? rowFrameKey(previous.at(-1)!) : undefined;
    // A page of older history keeps every existing row as the same objects below it, so only the span
    // between kept head and kept tail is read. Walking every loaded row (frame key and drawn-key
    // lookup) per fling page cost O(loaded history) in the page's frame (Leo 2026-11-19: "we need to
    // be able to have infinite chats, infinitely long chats").
    let to = rows.length;
    for (let kept = previous.length; to > from && kept > from && rows[to - 1] === previous[kept - 1]; kept -= 1)
      to -= 1;
    for (let index = from; index < to; index += 1) {
      const row = rows[index]!;
      const key = rowFrameKey(row);
      // A row taking over a frame on screen (OrderedRows `adoptFrames`) is drawn all the same.
      const redrawn = chatRowsDrawn.has(drawnKey(row));
      if (knownRows.current.has(key) && !(row.below && index === rows.length - 1 && key !== liveBefore)) continue;
      knownRows.current.add(key);
      // A row this page already drew for the chat, under another frame now (reconnect replay, cleared
      // and refilled transcript), draws in place: not news, no fade.
      if (redrawn) continue;
      if (index < oldFirst) {
        // A page landing while the reader scrolls is part of that motion: it draws in full ink, no 0.35 start
        // (motion model step 3: "no 0.35 fade for rows mounted while scrolling"). Only a page landing at rest at the top fades in.
        olderLate = olderLate ?? (!readerIsMoving && readerAtLoadedTop(ref.current, olderRoom.current?.room ?? 0));
        if (olderLate) olderRows.add(row.id);
        else if (loadArrival) loadFade.arrive(row.id);
      } else if (loadArrival) loadFade.arrive(row.id);
      // History the chat held before the reader opened it (the read behind the first slice, a
      // reconnect's replay) is not live: it draws in place (Leo, 2026-11-12: "you don't bother
      // trying to replay the animations").
      else if (!readerIsMoving && happenedAfterOpen(row, opened.at, clockOffset)) arrived.push(row);
    }
    // Rows the client shed (direct/heldRecords.ts) leave for good, so their keys go too, or this set grows
    // by every row a chat ever had (20,000 keys, 0.6 MB a page at 10,000 turns; Leo 2026-11-14:
    // "memory and cpu staying flat on infinite chats"). A shed row returning is older history (above
    // `oldFirst`, drawn in place) or one this page drew (`redrawn`). Rebuilt only past twice the rows held: amortized O(1).
    if (knownRows.current.size > 2 * rows.length + KNOWN_ROWS_SLACK) knownRows.current = new Set(rows.map(rowFrameKey));
    // A row arriving while the chat is hidden, or before its first frame back, came while the user was away:
    // it draws in place. WebKit suspends a hidden page's animations, so its entrance would play on return
    // (shared/pageReveal.ts). Rows a reader-opened "Worked for" reveals fade in with its fold (turnFold.ts).
    if (entranceAllowed() && !turnFold.current?.opening) {
      // A live update's rows all enter.
      const live = arrived.length <= LIVE_ROWS_PER_UPDATE;
      // A turn ending and the next starting in one update (other agents' messages run as the next turn:
      // "Received 2 messages", then "Thinking") brings more rows than a live update, and none entered: new
      // lines at the end popped in under the reply (Leo, 2026-11-11: "the animation system is so borked and
      // unintegrated"). End lines that open nothing of the turn's work (a received message's line, the live
      // line) still enter on the live fade; regrouped work stays the turn end's fold's (turnEndFold.ts). O(arrived).
      // A prompt in such an update (queued while the reply streamed, sent as that turn ends) pops in as a sent
      // one does (conversation.css SEND-POP; Leo 2026-11-22, "oh you better probably also watch that
      // attachments and such are good too when the pop is there"). Not a message another agent sent
      // (`incoming`), nor any prompt with the pop off (Settings > Agent Chat > Pop In Sent Prompts, chatDisplay.ts SEND_POP_KEY).
      const entering = enteringRows.current;
      const popping = sendPopEnabled();
      for (const row of arrived)
        if (live || row.below || isLineRow(row) || (popping && row.kind === "user" && !row.incoming))
          entering.add(rowFrameKey(row));
    }
  }
  knownFor.current = rows;
  // Rows a commit drew are the page's (openBreakpoint.ts `ChatDrawn`): from the first that differs from
  // the last commit's on, so a render React drops leaves no trace and a StrictMode second render records
  // what the first did. O(changed rows).
  const committedRows = useRef<{ drawn: ChatRows; rows: readonly AcpmuxRow[] } | undefined>(undefined);
  useLayoutEffect(() => {
    const last = committedRows.current?.drawn === chatRowsDrawn ? committedRows.current.rows : NO_ROWS;
    let from = 0;
    while (from < rows.length && from < last.length && rows[from] === last[from]) from += 1;
    for (let index = from; index < rows.length; index += 1) chatRowsDrawn.add(drawnKey(rows[index]!));
    committedRows.current = { drawn: chatRowsDrawn, rows };
  }, [rows, chatRowsDrawn]);
  const onEntered = useCallback((id: string) => enteringRows.current.delete(id), []);
  const onLoadFaded = useCallback((id: string) => loadFade.shown(id), [loadFade]);
  const onOlderShown = useCallback((id: string) => olderRows.shown(id), [olderRows]);
  useEffect(() => () => olderRows.disconnect(), [olderRows]);
  const reportDrawn = useCallback<ReportDrawn>(
    (id, version, drawnHeight, actions, status, collapsing, row) => {
      // A flowing drag's rows are at a width they were not placed at: read nothing until it holds.
      if (liveResize.current.flow !== undefined || renderedFlowing.current) return;
      // A row not laid out (hidden) has no height yet; 0 is one (drawnHeightOf).
      if (drawnHeight === undefined) return;
      const open = row ? rowOpenState(sessionId, row) : undefined;
      pendingDrawn.current.set(id, {
        sessionId,
        version,
        width: rowWidthRef.current,
        height: drawnHeight,
        ...(actions ? { actions } : {}),
        ...(status ? { status } : {}),
        ...(collapsing ? { collapsing: true as const } : {}),
        ...(open ? { open } : {}),
      });
    },
    [sessionId],
  );
  const queueDrawn = useCallback<QueueDrawn>(
    (node, id, version, actions, status, versionOnly, row) => {
      // A streamed token: no height read in the commit (a forced layout after React's writes, the top one per
      // token in a long chat). The row's observer reports a resized row before paint (`observer` below); one
      // left at its height keeps the placed height. Read here only when no height is kept for the row as drawn.
      // A fling's row (`flingMount`) is also read by its observer (first size on mount, or a change from the
      // placed height). Read here only when the placed entry is for another width or footer, which the
      // observer's size alone does not change.
      const fling = flingMount.current;
      if (
        (fling || (versionOnly && tokenRows.get(rowsRef.current) === true)) &&
        typeof ResizeObserver !== "undefined"
      ) {
        const known = drawnRef.current.get(id);
        if (fling && !known) return noQueue;
        if (
          known &&
          known.sessionId === sessionId &&
          known.width === rowWidthRef.current &&
          Boolean(known.actions) === Boolean(actions) &&
          known.status === (status || undefined) &&
          (row === undefined || (known.open ?? "") === rowOpenState(sessionId, row))
        ) {
          observerCatchUpRows.current?.add(node);
          return noQueue;
        }
      }
      const measure = () => {
        if (!node.isConnected || node.dataset.rowId !== id) return;
        reportDrawn(
          id,
          version,
          acpmuxPerf.timed("row.measure", () => drawnHeightOf(node)),
          actions,
          status,
          collapsingRow(node),
          row,
        );
      };
      pendingMeasures.current.set(node, measure);
      // A changed row or an unmount cannot leave an old version queued for a later commit.
      return () => {
        if (pendingMeasures.current.get(node) === measure) pendingMeasures.current.delete(node);
      };
    },
    [reportDrawn, sessionId, tokenRows],
  );
  // All of a commit's reports land in one update, before the frame paints.
  /// Rows whose drawn height changed since the last placement, which places again from the first.
  const changedDrawn = useRef(new Map<string, DrawnHeight | undefined>());
  /// The last placement and the mounted range it was drawn with.
  const lastPlaced = useRef<
    | {
        rows: readonly AcpmuxRow[];
        drawn: DrawnHeights;
        layout: PlacedLayout;
        width: number;
        sessionId?: string;
        /// A new registry estimates every row again: nothing kept.
        registry: NativeRegistry;
        /// A new chat look (Minimal Mode included) also estimates every row again.
        look: ReturnType<typeof useChatDisplay>;
        /// So does a new attachment view (inline or strip, UserBubble.tsx).
        view: typeof attachmentView;
        /// Placed over a live resize's partial estimate (rows out of view at the last width's heights).
        partial: boolean;
        first: number;
        last: number;
        /// Rows mounted outside that range because a margin drag's selection holds them (at most two).
        held: readonly number[];
      }
    | undefined
  >(undefined);
  const flushDrawn = useCallback(() => {
    if (!pendingDrawn.current.size) return;
    const updates = pendingDrawn.current;
    pendingDrawn.current = new Map();
    // Every report equal to what is drawn, with nothing asked pending: no update. An ask anyway was a sync
    // render of the whole transcript that changed nothing, after every commit re-measuring a row at its
    // height (bench/render-counts.bench.ts `STARTS`, `(nothing)`).
    const ask = drawnAsk.current;
    if (ask.ran && ask.result === drawnRef.current && !changesDrawn(drawnRef.current, updates)) return;
    // An equal report can correct a different height still queued at lower priority, so compare in the
    // updater against the state React rebases onto, not drawnRef.
    askDrawn((current) => {
      let changes: Map<string, DrawnHeight> | undefined;
      for (const [id, entry] of updates) {
        if (sameDrawn(current.get(id), entry)) continue;
        changedDrawn.current.set(id, entry);
        changes = changes ?? new Map();
        changes.set(id, entry);
      }
      return changes ? current.with(changes) : current;
    });
  }, [askDrawn]);
  /// Where a flowing drag's rows hang from (`FLOW_CLASS`). A view following the latest row hangs the rows
  /// from the end of a box ending where the latest row rests when the chat fills the view; a strut above
  /// takes the box's free room first, up to the room above the first row of a chat the view holds whole.
  /// So a fitting chat keeps its first row in place (#41170 F1), one that stops fitting goes up from its
  /// end, one that starts fitting comes down to its top only. The strut is for the chat's first row only:
  /// with older rows unmounted above, rows hang from the end. Any other view hangs from the first mounted
  /// row's placed top, `holdFlow` keeping the row the reader looks at in place. Set by every commit while
  /// rows flow, so an arriving or mounting row moves the anchor. A placement over a live resize's partial
  /// estimate flows too; the settle places every row again (#41170 F2). False when mounted rows cannot
  /// flow (more than one range, a held row, a fold riding, thread rows not the placed ones).
  const anchorFlow = useCallback((): boolean => {
    const placed = lastPlaced.current;
    const threadNode = thread.current;
    const scroller = ref.current;
    if (!placed || !threadNode || !scroller) return (acpmuxPerf.span("flow.refused.unplaced", 1), false);
    if (placed.held.length > 0) return (acpmuxPerf.span("flow.refused.held", 1), false);
    if (placed.last <= placed.first) return (acpmuxPerf.span("flow.refused.empty", 1), false);
    const mounted = threadNode.querySelectorAll<HTMLElement>(":scope > .acpmux-row");
    if (mounted.length !== placed.last - placed.first) return (acpmuxPerf.span("flow.refused.mounted", 1), false);
    acpmuxPerf.span("flow.anchored", 1);
    const geometry = placed.layout.geometry;
    // Each mounted row's gap under it (its margin in the flow; none for the last). Written here, not by the
    // row's render: outside a drag an arriving row must cost what it did before rows could flow. A length
    // on every row's style made the page restyle the row before an arriving reply in the arrival's commit,
    // and in WebKit under load the reply then drew over that row's fold for a frame more often
    // (test/agent-pane-stream-row-overlap.test.ts: 8 of 15 first tries against 1 of 15). Rows keep the
    // length after the drag (no rule reads it); the next drag writes only changed ones.
    for (let at = 0; at < mounted.length; at += 1) {
      const gap = at + 1 < mounted.length ? `${geometry.gapAt(placed.first + at + 1)}px` : "0px";
      const style = mounted[at]!.style;
      if (style.getPropertyValue(FLOW_ROW_GAP) !== gap) style.setProperty(FLOW_ROW_GAP, gap);
    }
    const end = followingRef.current;
    // Read before a length is written below, where it chose the anchor.
    const scrolled = end ? scroller.scrollTop : 0;
    const live = liveResize.current;
    if (end) {
      live.hold = undefined;
      const at = geometry.topAt(placed.last - 1) + geometry.heightAt(placed.last - 1);
      // Room under the latest row at rest, from the scroll content's own height (100%: the taller of placed
      // height and view). Over a taller chat that is the latest row's placed bottom; over one that fits, the
      // same room above the view's lower edge.
      const under = latestLayout.current.layout.totalHeight - THREAD_TOP - at;
      writeFlow(live, threadNode, "end", `calc(100% - ${under}px)`);
      // The first row's place when the view holds the whole chat, in thread coordinates at this scroll
      // offset. None while older rows are unmounted above: the strut then gets the box's own length, leaving
      // the rows at its end.
      const whole = placed.first === 0 ? geometry.topAt(0) + scrolled : at;
      writeFlow(live, threadNode, "start", `${THREAD_TOP + whole}px`);
    } else {
      // The same mounted rows under the same held row keep the padding `holdFlow` gave them.
      if (live.hold?.row.isConnected && live.hold.first === placed.first && threadNode.classList.contains(FLOW_CLASS))
        return true;
      // Row to hold: the one held so far while mounted, else the first the view shows, read where it shows now
      // (before this sets the padding).
      if (!live.hold?.row.isConnected) {
        const view = scroller.getBoundingClientRect().top;
        live.hold = undefined;
        for (const row of mounted) {
          const box = row.getBoundingClientRect();
          if (box.bottom <= view) continue;
          live.hold = {
            row,
            at: box.top - view,
            pad: 0,
            first: placed.first,
            top: scroller.scrollTop,
          };
          break;
        }
      }
      const pad = THREAD_TOP + geometry.topAt(placed.first);
      if (live.hold) Object.assign(live.hold, { pad, first: placed.first });
      writeFlow(live, threadNode, "start", `${pad}px`);
      writeFlow(live, threadNode, "end", undefined);
    }
    threadNode.classList.toggle(FLOW_END_CLASS, end);
    return true;
  }, []);
  /// Keeps the held row (`anchorFlow`) where the view showed it: rows above that rewrapped taller or
  /// shorter take their difference from the thread's padding, so it holds still instead of drifting and
  /// snapping back once the width holds. Run in each width step's commit layout effect, so one row's box
  /// is read once a frame. Never below 0: at the chat's top the rows above grow down.
  const holdFlow = useCallback(() => {
    const hold = liveResize.current.hold;
    const threadNode = thread.current;
    const scroller = ref.current;
    if (liveResize.current.flow === undefined || !hold || !threadNode || !scroller) return;
    if (!hold.row.isConnected) return;
    // A scroll during the drag (wheel, coasting fling) moves the held row by its own distance: the
    // reader's, not a rewrap, so the padding keeps it.
    hold.at -= scroller.scrollTop - hold.top;
    hold.top = scroller.scrollTop;
    const shift = hold.row.getBoundingClientRect().top - scroller.getBoundingClientRect().top - hold.at;
    if (Math.abs(shift) < 0.5) return;
    const pad = Math.max(0, hold.pad - shift);
    if (pad === hold.pad) return;
    hold.pad = pad;
    writeFlow(liveResize.current, threadNode, "start", `${pad}px`);
  }, []);
  // A live drag's rows go into normal flow from where they were placed, so the browser rewraps them at
  // each width in its own layout pass, with no React pass or height read (Leo, 2026-11-11:
  // "the dragging responsiveness is slow for agent chat but fast for browser hmmm").
  const startFlow = useCallback(() => {
    if (!anchorFlow()) return;
    acpmuxPerf.span("flow.started", 1);
    thread.current!.classList.add(FLOW_CLASS);
    liveResize.current.flow = rowWidthRef.current;
    liveResize.current.flowSession = sessionIdRef.current;
    setFlowWidth(rowWidthRef.current);
    holdFlow();
  }, [anchorFlow, holdFlow]);
  /// Reports the height `target` (a drawn row) lays out at now.
  const reportRow = useCallback(
    (target: HTMLElement) => {
      const shown = rowsRef.current;
      const index = Number(target.getAttribute("aria-posinset")) - 1;
      const row = shown[index];
      // With the frame's own flag: a height reported without it is taken for a stale one.
      if (row && row.id === target.dataset.rowId) {
        const measured = drawnHeightOf(target);
        reportDrawn(
          row.id,
          row.version,
          measured,
          keepsReplyRoom(row, nextDrawnRow(shown, index)),
          statusEdge(row, nextDrawnRow(shown, index), prevDrawnRow(shown, index)),
          collapsingRow(target),
          row,
        );
        const estimate = estimatedLayoutRef.current?.heights[index];
        const pending = pendingDrawn.current.get(row.id);
        if (
          !drawnRef.current.has(row.id) &&
          estimate === measured &&
          pending !== undefined &&
          pending.actions === undefined &&
          pending.status === undefined &&
          pending.collapsing === undefined &&
          pending.open === undefined
        )
          pendingAtEstimate.current.add(row.id);
      }
    },
    [reportDrawn],
  );
  const discardEstimatedReports = useCallback(() => {
    for (const id of pendingAtEstimate.current) {
      if (!drawnRef.current.has(id)) pendingDrawn.current.delete(id);
    }
    pendingAtEstimate.current.clear();
  }, []);
  /// Places `target` at its current height in this task, before the browser scrolls: a fold that just
  /// landed (`settleFoldsIn`) must not wait for the observer's next delivery.
  const placeRowNow = useCallback(
    (target: HTMLElement) => {
      reportRow(target);
      discardEstimatedReports();
      if (changesDrawn(drawnRef.current, pendingDrawn.current)) flushSync(flushDrawn);
    },
    [reportRow, discardEstimatedReports, flushDrawn],
  );
  // Motion callbacks outlive a render; they report through the current session's `reportRow`.
  const reportRowRef = useRef(reportRow);
  reportRowRef.current = reportRow;
  /// Every row motion ends here (cmuxterm-hq docs/design/transcript-motion-model.md rule 8: "Every
  /// transition ends in one `settle`: no transform left, every mounted row measured again"): a "Worked for"
  /// fold, a turn's end fold, the follow chase and tail glide coming to rest, a held chase handed to the
  /// offset (`settleHeldFollowMotion`). No row keeps an inline translate or transform (except the pinned
  /// live line's, held while the reader has the view, pinnedLiveLine.ts); every MOUNTED row (O(mounted),
  /// never O(chat)) is read at its current height and open state, and placed before paint when any
  /// changed. Reading only folded rows left a row whose height changed under the motion at its old height:
  /// a hole between activity rows (Leo, 2026-11-17: "why is there this big gap when i have stuff expanded").
  /// Call outside a commit (task, frame, animation event, microtask): it may render.
  const settleMotion = useCallback(() => {
    endRowFlip(rowFlip.current);
    rowFlip.current = undefined;
    const threadNode = thread.current;
    if (threadNode) {
      const pinnedRow = pinnedLiveRow(threadNode);
      for (const row of threadNode.querySelectorAll<HTMLElement>(":scope > .acpmux-row")) {
        if (row !== pinnedRow) {
          if (row.style.translate) row.style.removeProperty("translate");
          if (row.style.transform) row.style.removeProperty("transform");
        }
        reportRowRef.current(row);
      }
    }
    if (changesDrawn(drawnRef.current, pendingDrawn.current)) flushSync(flushDrawn);
    else pendingDrawn.current = new Map();
  }, [flushDrawn]);
  const settleMotionRef = useRef(settleMotion);
  settleMotionRef.current = settleMotion;
  /// One settle for all motion ends in a task, after it (`settleMotion`): a chase and glide resting
  /// together, or a motion ending inside a commit, settle once, outside it.
  const settleQueued = useRef(false);
  const queueSettle = useCallback(() => {
    if (settleQueued.current) return;
    settleQueued.current = true;
    queueMicrotask(() => {
      settleQueued.current = false;
      settleMotionRef.current();
    });
  }, []);
  // The follow chase and tail glide coming to rest settle the rows (rule 8).
  useEffect(() => {
    const chase = followChase.current;
    const glide = tailGlide.current;
    chase?.onRest(queueSettle);
    glide?.onRest(queueSettle);
    return () => {
      chase?.onRest(undefined);
      glide?.onRest(undefined);
    };
  }, [queueSettle]);
  // The rows leave the flow and are placed at the width that holds, measured before the frame
  // paints, in this one task: no frame draws them at their old places at the new width.
  /// Reads every mounted row at the committed width, placing again only for a height that changed.
  const readMounted = useCallback(() => {
    const threadNode = thread.current;
    if (threadNode)
      for (const row of threadNode.querySelectorAll<HTMLElement>(":scope > .acpmux-row")) reportRowRef.current(row);
    if (changesDrawn(drawnRef.current, pendingDrawn.current)) flushDrawn();
    else pendingDrawn.current = new Map();
  }, [flushDrawn]);
  /// Ends a flowing drag: rows leave the flow and are placed at the width that holds. From its timer (a
  /// task) that is one synchronous render before paint, rows read once it committed. From a commit
  /// (`inCommit`) no render can run: the settle is scheduled, and the first non-flowing commit reads the
  /// rows (`readAfterSettle`).
  const endFlow = useCallback(
    (inCommit: boolean) => {
      const live = liveResize.current;
      const from = live.flow;
      if (from === undefined) return;
      acpmuxPerf.span("flow.ended", 1);
      live.flow = undefined;
      live.flowSession = undefined;
      live.hold = undefined;
      const threadNode = thread.current;
      threadNode?.classList.remove(FLOW_CLASS, FLOW_END_CLASS);
      threadNode?.style.removeProperty(FLOW_VARS.end);
      threadNode?.style.removeProperty(FLOW_VARS.start);
      live.wrote = undefined;
      if (inCommit) {
        readAfterSettle.current = true;
        setFlowWidth(undefined);
        settleResize();
        return;
      }
      // At a new width the settle's render measures rows at it (RowFrame's rowWidth). A width that came back
      // to the placed one renders nothing new: read them then.
      flushSync(() => {
        setFlowWidth(undefined);
        settleResize();
      });
      if (rowWidthRef.current === from) flushSync(readMounted);
    },
    [readMounted],
  );
  // A transcript unmounting mid-drag leaves no flow (the box's effect cleared the settle's timer). The
  // render's copy goes too, for a transcript whose effects stop and restart.
  useEffect(
    () => () => {
      liveResize.current.flow = undefined;
      liveResize.current.hold = undefined;
      setFlowWidth(undefined);
    },
    [],
  );
  const rideOptions: FoldRideOptions = {
    placed: (row) => {
      const id = row.dataset.rowId;
      return id === undefined ? undefined : drawnRef.current.get(id)?.height;
    },
    height: drawnHeightOf,
    drawn: () => drawnRef.current,
    held: () => (foldHolding(foldAnchor.current) ? foldAnchor.current : undefined),
    finish: (rows) => {
      for (const row of rows) reportRowRef.current(row);
      if (changesDrawn(drawnRef.current, pendingDrawn.current)) flushSync(flushDrawn);
      else pendingDrawn.current = new Map();
    },
  };
  if (foldRide.current == null) foldRide.current = new FoldRide(rideOptions);
  // Another chat's rows ride nothing of this one's.
  useEffect(() => () => foldRide.current?.reset(), [sessionId]);
  /// Whether the row a held line sits in is drawn at a height the transcript has not measured yet (its
  /// observer reports it after the browser lays it out, which under load comes long after the click).
  /// One row, one read.
  const heldRowUnplaced = (line: HTMLElement): boolean => {
    const row = line.closest<HTMLElement>(".acpmux-row");
    if (!row) return false;
    const known = row.dataset.rowId ? drawnRef.current.get(row.dataset.rowId)?.height : undefined;
    const height = drawnHeightOf(row);
    return known !== undefined && height !== undefined && Math.abs(height - known) >= 0.5;
  };
  const observer = useMemo(
    () =>
      typeof ResizeObserver === "undefined"
        ? undefined
        : new ResizeObserver((entries?: ResizeObserverEntry[]) => {
            // A flowing drag's rows rewrap every frame at an unplaced width: read heights once, when the width
            // holds (`endFlow`).
            if (liveResize.current.flow !== undefined || renderedFlowing.current) return;
            const targets = (entries ?? []).map((entry) => entry.target as HTMLElement);
            const measuredTargets = new Set(targets);
            const measure = () => {
              for (const target of measuredTargets) if (target.isConnected) reportRow(target);
            };
            measure();
            discardEstimatedReports();
            // A late size change (a font loading) must not paint a frame of overlap first. Sizes
            // that did not change render nothing: a synchronous render here for nothing was the
            // "ResizeObserver loop completed with undelivered notifications" while streaming.
            // While the view follows the latest row the rows are placed before paint, and measured
            // again after each render until they hold: a height that moved under that render (a row the
            // placement drew anew) the observer (a target at the same depth once a frame) would report
            // a frame late. The observer fires only when a row's size changes (a streaming reply: once
            // a new line, not once a chunk). Batched (#24602), the render landed after the paint
            // whenever the main thread was busy: the frame drew the reply a line taller over the live
            // line under it, and the view a line short (agent-pane-stream-jitter's settle, 23px on the
            // CI runner). A reader scrolled up keeps the batch; a disclosure's height animation is
            // placed before paint too, or the rows below overlap its body. A disclosure's body takes
            // its height in one frame (cmuxterm-hq docs/design/transcript-motion-model.md rule 7), so
            // this is one placement per toggle, not one per frame of a height animation (Leo,
            // 2026-11-09: "It just, like, lags pretty heavily").
            if (!changesDrawn(drawnRef.current, pendingDrawn.current)) pendingDrawn.current = new Map();
            // A reader scrolled up keeps the batch only while the row that changed is out of sight:
            // a reply growing on screen while the view does not follow it (the reader scrolled up a
            // little to read it, or a jump or chase let go of the bottom) was placed in a task after
            // the paint, so the frame drew its new line over the tool call or live line under it,
            // and on a busy main thread for as long as that task waited (Leo, 2026-11-11: "esp when
            // it's lagging, there's a breif moment where ther'es overlapping text between the sent
            // out text (from you) and the subequent tool calls/thinking"). A row in sight is placed
            // before paint, as a followed view's is.
            // Not while a key or pointer event waits: a synchronous render here holds the typed
            // character behind it, so the frame's own commit places the rows instead.
            else if (
              !inputPending() &&
              (followingRef.current ||
                targets.some(heightFoldInFlight) ||
                foldHolding(foldAnchor.current) ||
                inSight(ref.current, targets))
            ) {
              // Placed, then re-read until heights hold (at most 3 passes): this observer (rows are one depth) reports a height the placement's render moved only next frame. A streaming reply's reveal follows its text in the same render (revealedMarkdownModel.ts), so the chunk drawn this pass is whole. Left to a post-paint commit, a moved height shifted rows at turn end (turn-transition-jumps `end`, 29 px; send-stream-motion).
              // A second pass runs only if a height moved under the first, never while input waits (above): a streamed token still places once. Still moving, or input came: the next commit places it.
              // The streamed chunk waiting on its transition joins the same pass, so its own pass commits nothing. Before, a reply's line took two transcript passes (test/agent-pane-stream-renders.test.ts: 1.33 passes a chunk, about 1.03 now).
              const placeAndCatchUp = () => {
                flushDrawn();
                catchUpLive();
              };
              // Later passes read rows at the chunk already taken in: a version alone moved nothing, and placing again was a wasted third pass.
              for (let pass = 0; pass <= 3; pass += 1) {
                if (!(pass > 0 ? movesDrawn : changesDrawn)(drawnRef.current, pendingDrawn.current)) {
                  pendingDrawn.current = new Map();
                  break;
                }
                if (pass === 3 || (pass > 0 && inputPending())) {
                  flushDrawn();
                  break;
                }
                // Catch-up can grow a different reply than the entries delivered this frame, and its observer may not deliver again before paint. Collect its skipped token measurement during the commit and read it in this bounded observer pass.
                observerCatchUpRows.current = measuredTargets;
                try {
                  acpmuxPerf.timed("flush.drawn", () => flushSync(placeAndCatchUp));
                } finally {
                  observerCatchUpRows.current = undefined;
                }
                measure();
              }
            } else flushDrawn();
            // A synchronous placement can grow another row before its observer entry arrives. Refresh only the active glide's bounded clearance span before paint.
            tailGlide.current?.refresh(thread.current, () => ref.current?.getBoundingClientRect());
            // The pinned live line owns its clearance outside the tail glide. Re-read only its active span; ordinary token commits keep cached geometry.
            refreshPinned(thread.current, true);
          }),
    [reportRow, discardEstimatedReports, flushDrawn, catchUpLive],
  );
  useEffect(() => () => observer?.disconnect(), [observer]);
  // A CSS motion starting out of view draws at its end (cmuxterm-hq docs/design/transcript-animation-rules.md, rule 1): unseen overscan rows play nothing (conversation/offscreenMotion.ts).
  useLayoutEffect(() => endOffscreenMotion(ref.current), []);
  const previousRowList = useRef<readonly AcpmuxRow[] | undefined>(undefined);
  const previousTail = useRef<readonly AcpmuxRow[]>(NO_ROWS);
  useEffect(() => {
    const previous = previousRowList.current;
    previousRowList.current = rows;
    // This render's tail against the previous rows' tail (kept with them: another view's rows in between are not this tail).
    const tail = queuedTail ?? NO_ROWS;
    const lastTail = previousTail.current;
    previousTail.current = tail;
    // Rows that only grew below the previous ones (a streaming turn) left none behind, even when the running turn's line stays last (`below`, conversation/turns.ts).
    if (previous && previous.length <= rows.length) {
      // Same for waiting agent messages after it (conversation/queuedMessages.ts): the same tail array while the queue holds, checked by identity. A changed tail scans.
      const keptTail = lastTail === tail ? tail.length : 0;
      const before = previous.length - 1 - keptTail;
      const line =
        keptTail +
        (before >= 0 &&
        previous[before]!.below === true &&
        rows[rows.length - 1 - keptTail]?.id === previous[before]!.id
          ? 1
          : 0);
      // `rowsChange` already found the first changed object while preparing this render. Reuse that boundary instead of re-walking the unchanged prefix per streamed snapshot; only the changed suffix can lose a row id.
      const change = rowsChange.current;
      const start = change?.base === previous && change.rows === rows ? change.from : 0;
      let sameIds = true;
      for (let index = Math.min(start, previous.length - line); index < previous.length - line; index += 1) {
        if (previous[index]!.id !== rows[index]?.id) {
          sameIds = false;
          break;
        }
      }
      if (sameIds) return;
      // A page of older history above (or rows inserted between): every previous row is still here, the same objects in the kept head and tail, so no id left. Before, each prepend built a set of all loaded ids and swept the cache per page of a fling.
      let tailKept = 0;
      while (
        tailKept < previous.length - start &&
        rows[rows.length - 1 - tailKept] === previous[previous.length - 1 - tailKept]
      )
        tailKept += 1;
      if (start + tailKept >= previous.length) return;
    }
    const ids = new Set(rows.map((row) => row.id));
    const cache = measurementCache.current;
    for (const id of cache.keys()) if (!ids.has(id)) cache.delete(id);
    // No row gone and nothing asked still waiting: no update. An unneeded ask was a sync render of the whole transcript inside every chat switch (test/transcript-return-keeps-layout.test.tsx).
    const ask = drawnAsk.current;
    const current = drawnRef.current;
    if (ask.ran && ask.result === current && current.retain((id) => ids.has(id)) === current) return;
    askDrawn((current) => current.retain((id) => ids.has(id)));
  }, [rows, queuedTail, askDrawn]);
  useLayoutEffect(() => {
    // Child layout effects enqueue; sibling DOM writes finish before this parent effect. Read dirty rows together, then apply the pre-paint placement correction. No frame/task deferral, no scan of the mounted window or transcript.
    // A flowing drag keeps them for the render that ends it: a height read now is at another width.
    if (liveResize.current.flow !== undefined || renderedFlowing.current) return;
    const measures = pendingMeasures.current;
    pendingMeasures.current = new Map();
    for (const measure of measures.values()) measure();
    flushDrawn();
  });
  // Minimal Mode draws another agent's closed message as its line alone (IncomingMessageCard.tsx): a toggle forgets those rows' drawn heights so offscreen rows place by the new estimate, and marks them changed so placement starts from the first (the toggle's render places every row: `look` above). One O(rows) pass per toggle, never per event or token; a mounted row reports its new height as usual.
  const drawnMinimal = useRef(chatLook.minimal);
  useLayoutEffect(() => {
    if (drawnMinimal.current === chatLook.minimal) return;
    drawnMinimal.current = chatLook.minimal;
    const incoming = new Set<string>();
    for (const row of rowsRef.current) if (row.incoming?.kind === "message") incoming.add(row.id);
    if (!incoming.size) return;
    for (const id of incoming) pendingDrawn.current.delete(id);
    askDrawn((current) => {
      let changes: Map<string, undefined> | undefined;
      for (const id of incoming) {
        if (!current.has(id)) continue;
        changes = changes ?? new Map();
        changes.set(id, undefined);
        changedDrawn.current.set(id, undefined);
      }
      return changes ? current.with(changes) : current;
    });
  }, [chatLook.minimal, askDrawn]);
  const didOpenAtLatest = useRef(false);
  /// Sends this chat's view has taken in (`sends`): a new one puts the view at the latest message.
  const seenSends = useRef(sends);
  /// Prompt identities captured on the send's first snapshot. Separate from enteringRows: a burst can exceed the live-entry threshold while its thinking row still belongs to the send.
  const [sentPromptIds, setSentPromptIds] = useState(() => new Set<string>());
  /// Sends are counted before the async client registers its optimistic prompt. Keep a bounded number waiting so a later thinking row still gets the send marker. Render-phase state beside `sendsAt`, avoiding a ref read in render (React Doctor's no-ref-current-in-render).
  const [pendingSentPromptCount, setPendingSentPromptCount] = useState(0);
  /// A prompt sent before the chat opened (while its tail still fits) opens at the latest message, not the reader's old place.
  const sentBeforeOpen = useRef(false);
  /// Until when arriving rows move the followed view on a send's glide (`followGlide.sent`): the prompt's row and its reply's first rows can land a commit or two after the send.
  const sendRiseUntil = useRef(Number.NEGATIVE_INFINITY);
  /// Until when arriving rows join the send's rise on the bubble's clock (`followChase` `sent`): the send motion's length. A row landing later in `sendRiseUntil` (delayed thinking or tool row) uses the arrival step, not restarting the send curve after the bubble rested.
  const sendClockUntil = useRef(Number.NEGATIVE_INFINITY);
  /// A send whose rows have not landed: the clock starts when they do. Timed from the commit alone, a page that drew the prompt's row after the clock's end (240 ms on `quick`) moved rows above by the whole room in one frame (agent-pane.send-rise on CI).
  const sendRowsPending = useRef(false);
  /// The latest send came while a turn ran (a steer): its row lands above the running work, an ordinary arrival (followChase's arrival step), not the send's rise. Set while rendering (React's prop-change state adjustment) so later passes read it (`sendsAt`: the sends it was last set for).
  const [sendsAt, setSendsAt] = useState(sends);
  const [steered, setSteered] = useState(false);
  if (sends !== sendsAt) {
    setSendsAt(sends);
    setSteered(working);
  }
  /// A send's window for the room its cleared card gives back (`sendHeldPx` below): open from the
  /// render a send comes in until SEND_RISE_MS later, as `sendRiseUntil` is. Render-phase state, set
  /// as `sendsAt` is, so the lift reads no ref or clock for it. Another chat's count opens none.
  const [sendWindowFor, setSendWindowFor] = useState(() => ({ sends, sessionId, open: false }));
  if (sends !== sendWindowFor.sends || sessionId !== sendWindowFor.sessionId)
    setSendWindowFor({ sends, sessionId, open: sessionId === sendWindowFor.sessionId });
  useEffect(() => {
    if (!sendWindowFor.open) return;
    const timer = setTimeout(
      () => setSendWindowFor((current) => (current === sendWindowFor ? { ...current, open: false } : current)),
      SEND_RISE_MS,
    );
    return () => clearTimeout(timer);
  }, [sendWindowFor]);
  // Under the scrollbar fade (host theme, applyPaneTheme), the scrollbar fades with the scrolling marks, and to its near look as the pointer reaches its bar (scrollers.ts; thumbMotion.experiment.ts).
  useEffect(
    () =>
      ref.current ? followShownScrollerFade(ref.current, SHOWN_INK_PROPERTIES, experimentArm(thumbMotion)) : undefined,
    [],
  );
  // Read aloud speaks one of this chat's answers: switching session (or closing the transcript) stops it, so it neither talks over the next chat nor shows Stop reading on return.
  useEffect(() => () => stopReadingAloud(), [sessionId]);
  // A cold open's rows fade in on the first frame that draws them, before paint.
  const fadedOpen = useRef<number | undefined>(undefined);
  /// The open (`opened` above) whose cold fade played: a later cold open of it does not.
  const fadedSession = useRef<ChatOpen | undefined>(undefined);
  /// The chat switch motion's arm, read once per transcript (a change applies on reload).
  const [switchArm] = useState(() => experimentArm(chatSwitchMotion));
  /// The fade running on this transcript. It stays mounted across a switch, so a fade ends with its chat: a cached chat opened mid-fade shows whole at once, and an unmounting transcript leaves none running.
  const openFade = useRef<Animation | undefined>(undefined);
  /// A cold-opened chat held unseen until its parts settle (unsettledHeights.ts `holdUntilSettled`): it also ends with its chat, so a newly opened chat is not held or faded for it.
  const openHold = useRef<(() => void) | undefined>(undefined);
  useLayoutEffect(
    () => () => {
      openFade.current?.cancel();
      openFade.current = undefined;
      openHold.current?.();
      openHold.current = undefined;
    },
    [sessionId],
  );
  // CHAT SWITCH MOTION (experiment chat-switch-motion, off by default): opening another chat plays its rows, title and Session Info in as one movement, on the first frame its rows draw (cached: the switch frame; cold: when rows arrive). Not the page's first chat, nor an empty chat's first send. This effect only notes the switch (before the cold-open fade reads it); the play runs in the transcript's last layout effect, after rows are placed and scrolled (search "CHAT SWITCH PLAY"). Animations end on their own; the next switch starts from where they are, and unmounting cancels them.
  const switchPlay = useRef<ChatSwitchPlay | undefined>(undefined);
  const switchFrom = useRef(sessionId);
  const switchPending = useRef(false);
  const hasRows = rows.length > 0;
  useLayoutEffect(() => {
    if (switchArm === "off" || switchFrom.current === sessionId) return;
    // A chat with no rows and none coming (coldOpen undefined) is empty: its first send is not a switch.
    switchPending.current =
      switchFrom.current !== undefined && sessionId !== undefined && (hasRows || coldOpen !== undefined);
    switchFrom.current = sessionId;
  }, [sessionId, hasRows, coldOpen, switchArm]);
  useLayoutEffect(
    () => () => {
      switchPlay.current?.stop();
      switchPlay.current = undefined;
    },
    [],
  );
  /// Ends the hold of an opening chat whose parts are still settling (`holdUntilSettled`).
  useLayoutEffect(() => {
    if (coldOpen === undefined || rows.length === 0 || fadedOpen.current === coldOpen) return;
    fadedOpen.current = coldOpen;
    openFade.current?.cancel();
    openHold.current?.();
    // A switch under a chat switch motion (chatSwitch.ts) is drawn by its own play. A chat already drawn or faded in since opening shows at once: a reload over it (reconnect, cleared and refilled transcript) is not a first load (openBreakpoint.ts).
    const shownBefore = opened.drewBefore || fadedSession.current === opened;
    fadedSession.current = opened;
    const show = () => {
      openHold.current = undefined;
      openFade.current = switchPending.current || shownBefore ? undefined : fadeInOpenedChat(ref.current);
      onColdOpenShown?.(coldOpen);
    };
    // A cold-read chat shows once late-drawing parts (math, diagrams, host-read images) have their height, so its first shown frame is its last: held unseen, placed at its latest row as they land, then faded in once in place (https://github.com/manaflow-ai/cmux/issues/48498). One shown before is not held again.
    if (shownBefore || switchPending.current) show();
    else openHold.current = holdUntilSettled(ref.current, show);
  }, [coldOpen, rows.length, onColdOpenShown, opened]);
  const previousSession = useRef(sessionId);
  // Layout effect: the first measure lands before first paint, so a mounted transcript (page load, new chat's first send, back from Harnesses) never draws at a guessed size.
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const live = liveResize.current;
    /// The settle's timer: this run's own, cleared by its cleanup.
    let timer: ReturnType<typeof setTimeout> | undefined;
    const settle = () => {
      timer = undefined;
      live.live = false;
      live.settled = performance.now();
      if (live.flow !== undefined) endFlow(false);
      // Settle whatever left a partial layout, even a step that came late enough to end the drag.
      else if (lastEstimate.current?.partial) settleResize();
    };
    if (live.rearm) {
      // The previous run had a settle on the way: keep its time, LIVE_RESIZE_MS after the last width.
      live.rearm = false;
      timer = setTimeout(settle, Math.max(0, (live.served ?? live.at) + LIVE_RESIZE_MS - performance.now()));
    }
    /// A new width from the box's observer or the page's show (never the first measure). A second width within LIVE_RESIZE_MS of the last served one is a live resize: frames measure rows in view, and the whole chat is measured LIVE_RESIZE_MS after the last width was served. Judged from when serving finished, so a chat whose frame costs more than the window cannot read its own drag as one-off resizes (conversation/liveResizeStep.ts).
    const widthStep = () => {
      const now = performance.now();
      live.live = continuesLiveResize(live, now);
      const next = stepLiveResize(live, now);
      live.steps = next.steps;
      live.at = next.at;
      // A width soon after a settle resumes the paused drag, straight back into flow.
      if (!live.live && resumesLiveResize(live, now)) {
        live.live = true;
        live.steps = LIVE_FLOW_STEPS;
      }
      // The settle waits from the end of this step's work (`servedWidth` below): a 120 ms timer here fired between a long chat's 300 ms frames, ending the drag's flow once a frame.
      clearTimeout(timer);
      timer = undefined;
      // Rows flow from the drag's third step: two close width changes can be a scrollbar or column settling, never a drag.
      if (live.steps >= LIVE_FLOW_STEPS && live.flow === undefined) startFlow();
    };
    /// Closes a width step once its work is done (the forced render and its measuring). The settle and the next width's judgement run from here (conversation/liveResizeStep.ts), independent of serving cost. `stepped` is false when only height changed, which starts no live resize.
    const servedWidth = (stepped: boolean) => {
      if (!stepped) return;
      live.served = performance.now();
      clearTimeout(timer);
      timer = setTimeout(settle, LIVE_RESIZE_MS);
    };
    /// This transcript's box as last measured (`shown` below compares the box on show with it).
    const box = { height: -1, width: -1 };
    /// `resized`: the box changed (not the first measure); `stepped` then hears a new width.
    const measure = (resized: boolean, stepped?: () => void) => {
      // No layout box at all (hidden view in a shared document, display:none ancestor): keep the last box. Taking 0x0 dropped every row's window and width, so the show re-measured all in its first frame (~140 ms for a 100-turn chat, bench/chat-pages-memory.bench.ts SHARED=1). A zero-high box that is laid out still counts.
      if (resized && node.getClientRects().length === 0) return;
      box.height = node.clientHeight;
      box.width = node.offsetWidth;
      // A box not laid out yet (hidden, 0 high) keeps the last height rather than showing no rows.
      if (resized || node.clientHeight > 0) setHeight(node.clientHeight);
      // The column's width is the scroller's plus its scrollbar's lane (`lane`): the box past the content width, never below 0, so a box with no layout (jsdom) keeps its content width.
      const nextLane = Math.max(0, node.offsetWidth - node.clientWidth);
      const nextWidth = node.clientWidth + nextLane;
      if (resized && nextWidth !== widthRef.current) stepped?.();
      widthRef.current = nextWidth;
      setWidth(nextWidth);
      setLane(nextLane);
      const shellWidth = node.closest<HTMLElement>(".acpmux-shell")?.clientWidth;
      setPaneWidth(shellWidth && shellWidth > 0 ? shellWidth : node.clientWidth + nextLane);
      if (node.clientHeight > 0) lastTranscriptBox.height = node.clientHeight;
      if (node.clientWidth > 0) lastTranscriptBox.width = node.clientWidth + nextLane;
    };
    // Before paint: a resized pane (tab strip showing or hiding) otherwise drew the transcript at its old offset and caught up a frame later.
    const observer = new ResizeObserver(() => {
      noteQueue();
      let stepped = false;
      const viewWas = box.height;
      runThen(
        () =>
          flushSync(() =>
            measure(true, () => {
              stepped = true;
              widthStep();
            }),
          ),
        // Even if the pass threw: widthStep cleared the settle's timer, and only this re-arms it.
        () => servedWidth(stepped),
      );
      if (stackOutsideRef.current && node.clientHeight !== viewWas) holdEndOnViewResize(node);
    });
    observer.observe(node);
    measure(false);
    // Shown again (workspace switch back): the host sized the page while away, and the ResizeObserver reports that size only after the first frame's callbacks. If nothing committed at the new size, that frame drew rows at the old offset, then the observer moved them (shorter pane: 80 px up, newest lines under the composer for a frame; agent-pane-reveal-in-place.test.ts "hidden, shorter"). The box is read as the page shows, so placement runs before any frame draws (Leo, 2026-11-11: "a sliver of space at the bottom that the newest few lines started from the top").
    const doc = node.ownerDocument;
    const shown = () => {
      if (doc.visibilityState === "hidden" || node.clientHeight <= 0) return;
      if (node.clientHeight === box.height && node.offsetWidth === box.width) return;
      noteQueue();
      let stepped = false;
      runThen(
        () =>
          flushSync(() =>
            measure(true, () => {
              stepped = true;
              widthStep();
            }),
          ),
        () => servedWidth(stepped),
      );
    };
    doc.addEventListener("visibilitychange", shown);
    return () => {
      observer.disconnect();
      doc.removeEventListener("visibilitychange", shown);
      // The timer is this run's; a next run (new inputs in a live resize) restarts it.
      live.rearm = timer !== undefined;
      clearTimeout(timer);
    };
  }, [noteQueue, startFlow, endFlow]);
  const previousLayout = useRef<PlacedLayout | null>(null);
  const previousRows = useRef<readonly AcpmuxRow[]>(rows);
  /// Rows of the latest pass when it brought a sent prompt: a send whose prompt landed before its
  /// own effect ran (one commit, loaded host) has nothing left to hold for.
  const promptLandedRows = useRef<readonly AcpmuxRow[] | undefined>(undefined);
  let sentPromptIdsForRender = sentPromptIds;
  if (sessionChanged) {
    if (sentPromptIds.size !== 0) {
      sentPromptIdsForRender = new Set();
      setSentPromptIds(sentPromptIdsForRender);
    }
    if (pendingSentPromptCount !== 0) setPendingSentPromptCount(0);
  } else {
    let pending = pendingSentPromptCount;
    let promptIds = sentPromptIds;
    const observedSends = sendsAt;
    if (sends > observedSends) {
      pending = Math.min(SENT_PROMPT_ID_LIMIT, pending + sends - observedSends);
    } else if (sends < observedSends) {
      pending = 0;
    }
    // Only a send still waiting for its prompt row has anything to match; otherwise this window was
    // built and walked on every streaming commit for an unusable result.
    if (pending > 0) {
      // Rows that arrived since the last drawn pass: the rows the placement pass last committed
      // (`previousRows`, set in its layout effect, so it lags a commit). A prompt row landing in the
      // same commit that raises `sends` (a harness switch holds it) or later reads as an arrival. A row
      // drawn a commit *before* `sends` rises is not one, so a new chat's first prompt (startingSends
      // draws it before `chat.new` answers) gets its send entrance from the mount path. A snapshot of
      // the send's own rows missed the same-commit case; one per row change was a render-phase setState.
      const previous = previousRows.current;
      const first = Math.max(0, previous.length - ARRIVAL_TAIL);
      const last = Math.min(rows.length, previous.length + ARRIVAL_TAIL);
      const indexes = new Set<number>();
      for (let index = first; index < last; index += 1) indexes.add(index);
      for (let index = Math.max(0, rows.length - ARRIVAL_TAIL); index < rows.length; index += 1) indexes.add(index);
      for (const index of indexes) {
        const row = rows[index];
        // A later send can arrive before the row snapshot changes: a prompt already matched to an
        // earlier send must not consume the later send's pending slot again.
        if (
          pending > 0 &&
          row?.kind === "user" &&
          !isLineRow(row) &&
          row.id !== previous[index]?.id &&
          !promptIds.has(row.id)
        ) {
          if (promptIds === sentPromptIds) promptIds = new Set(sentPromptIds);
          rememberSentPromptId(promptIds, row.id);
          pending -= 1;
        }
      }
    }
    sentPromptIdsForRender = promptIds;
    if (promptIds !== sentPromptIds) setSentPromptIds(promptIds);
    if (pending !== pendingSentPromptCount) setPendingSentPromptCount(pending);
  }
  const previousViewport = useRef({ height, width, dockSpace, dockCard });
  /// The placement pass's other inputs as the last pass took them (`unmovedPass`).
  const passedWith = useRef<{ first: number; room: number; lift: number; followResume: number } | undefined>(undefined);
  /// `room`: room kept under the last row (`room` below) as of the last placement pass.
  /// `reader`: the room the reader scrolled back down to (`readerKept` below): what the room held
  /// while they were scrolled up, kept under the last row once following resumes, with the newest
  /// prompt it was kept under. Cutting it back to the stack's room moved every row in view down
  /// (Leo, 2026-11-20: "And then like we cut it out. We cut out the extra space. And so that is the
  /// jump."). It stays until a send, Jump to latest or the next prompt's turn.
  /// `followed`: whether the last pass followed the latest row. `left`: the reader's own input
  /// (wheel, key up, scrollbar drag, touch) let it go since. Only then is there room they came back
  /// to: a layout pass that lets go and re-follows (queue closing at the latest row) leaves none
  /// (agent-pane-queue-scroll-bottom). One ref, read once by the pass (`roomUnderRows`).
  const heldRoom = useRef<HeldRoom>({
    room: dockRoom,
    reader: { followed: false },
  });
  /// Composer card height the room under the last row was last made for (`grown` below).
  const cardRest = useRef(0);
  /// Overlay dock (composer/dockMotion.experiment.ts): composer card height the room under the last
  /// row last took (`cardHold` below). Growth past it lies over the transcript's foot.
  const cardBase = useRef(0);
  /// How far the composer's growth drew the rows up (`lift` below) as of the last pass.
  const appliedLift = useRef(0);
  /// As of the last pass (its layout effect writes it, render reads it once): the room a send's
  /// cleared card gave back that the rows were not drawn down by (`held`, `sendHeldPx` below; what
  /// comes next fills it), and the lift the rows were drawn by (`lift`, as `appliedLift`).
  const sendPass = useRef({ held: 0, lift: 0 });
  /// Composer growth kept out of the room under the last row (`lifted` below) as of that pass.
  const liftedBefore = useRef(0);
  /// Runs before the offset is written where rows lay out, not where a lift draws them: the view
  /// stops following, and the next commit (before paint) drops the lift without moving the offset.
  const unlift = useCallback(() => {
    if (!appliedLift.current) return;
    appliedLift.current = 0;
    followRef.current(false);
  }, []);
  const [, roomTaken] = useReducer((count: number) => count + 1, 0);
  /// Gives the room under the last row the stack's height again at once, before Jump to latest
  /// follows (`room` below).
  const takeRoom = useCallback(() => {
    const held =
      Math.abs(foldBase.current - dockTrayRef.current) > 0.5 ||
      Math.abs(cardBase.current - dockCardRef.current) > 0.5 ||
      Math.abs(noticeBaseRef.current - dockNoticeRef.current) > 0.5;
    foldBase.current = dockTrayRef.current;
    cardBase.current = dockCardRef.current;
    noticeBaseRef.current = dockNoticeRef.current;
    trayToggled.current = false;
    const kept = heldRoom.current.reader.kept !== undefined;
    heldRoom.current.reader = { followed: heldRoom.current.reader.followed };
    if (!held && !kept && Math.abs(heldRoom.current.room - dockRoomRef.current) <= 0.5) return;
    heldRoom.current.room = dockRoomRef.current;
    flushSync(() => {
      setNoticeBase(dockNoticeRef.current);
      roomTaken();
    });
  }, []);
  const thread = useRef<HTMLDivElement>(null);
  /// A turn's end folds its work in one motion (turnEndFold.ts). The rows drawn at its end are read
  /// in the render that ends it, since the commit replaces them before any effect; the fold plays
  /// after placement (layout effect). Only within one chat: another chat in their place is a switch,
  /// drawn whole on its first frame, never a fold.
  const turnEndCapture = useRef<TurnEndCapture | undefined>(undefined);
  const turnEnd = useRef<TurnEndFold | undefined>(undefined);
  // A turn that ended while the reader was away (its end among the frames held while hidden) draws
  // ended in place: folding from the rows drawn before they left moved its rows by all since.
  // A Worked for held open while the reader was scrolled up closes once they are back at the latest
  // row (App.tsx `heldWorked`). Closed in one frame it dropped everything above the reply by the
  // work's height (Leo, 2026-11-14: "a resizing/re-adjustment of all chats after tool calls get
  // folded"), so it folds in the turn's end motion instead.
  const closingHeld = heldWorkedClosing?.current === true && rows !== rowsBefore;
  // A turn whose running rows were a copy (restored tab, kept tail) ended before this page's attach
  // heard of it: the reader saw those messages before the relaunch, so its end draws in place.
  const turnEnds = !rowsBeforeCopy && endsTurn(rowsBefore, rows);
  if (sameChat && (turnEnds || closingHeld) && !pageAway())
    turnEndCapture.current = captureTurnEnd(thread.current, ref.current, rows, sessionId, !turnEnds);
  else if (!sameChat) turnEndCapture.current = undefined;
  // What floats over the transcript's top (Jump to new, a subagent view's corner) starts at its
  // clear line: the lower of where the transcript shows (scroller top, plus the part a one-tab
  // pane's row floats over) and the header's bottom. The stage's own top is the tab strip, so
  // nothing placed from the clear line can reach it at any width or header line count
  // (https://github.com/manaflow-ai/cmux/issues/40021). A resizing header or scroller moves the
  // line before paint.
  const overTop = corner !== undefined || (sinceKey !== undefined && onJumpToSince !== undefined);
  const [clearTop, setClearTop] = useState(topInset);
  useLayoutEffect(() => {
    const scroller = ref.current;
    if (!overTop || !scroller) return;
    const header = scroller.parentElement?.querySelector<HTMLElement>(":scope > .acpmux-header") ?? null;
    const measure = () => {
      const below = header ? header.offsetTop + header.offsetHeight : 0;
      const line = Math.max(scroller.offsetTop + topInset, below);
      setClearTop((now) => (now === line ? now : line));
    };
    const observer = new ResizeObserver(() => flushSync(measure));
    observer.observe(scroller);
    if (header) observer.observe(header);
    measure();
    return () => observer.disconnect();
  }, [overTop, topInset]);
  /// Footer of the turn the pointer is over (a turnSummary row's id).
  const pointedTurn = useRef<string | undefined>(undefined);
  /// Pointerover bubbles from every markdown descendant: moving between spans in the same row does
  /// not rescan for its turn's footer.
  const pointedRow = useRef<string | undefined>(undefined);
  // Rows the cached footer was found in: a footer can appear, or stop being the last turn's, while
  // the pointer rests on the same row.
  const pointedRows = useRef<readonly AcpmuxRow[] | undefined>(undefined);
  const scrolledTo = useRef({ top: 0, atLatest: false });
  /// Scroller offset and height as the placement pass last read them, until its next write
  /// (`scrollWrites`) or frame. Checks after the pass in the same commit (the row the view keeps
  /// from, older pages) read these: reading the scroller after the pass's own writes (chase, live
  /// line translate) laid out again each time, the fifth of up to six layouts in a streaming frame
  /// (bench/orchestrator-16.bench.ts ORCH_LAYOUT=1).
  const passView = useRef<{ node: HTMLElement; top: number; height: number; writes: number } | undefined>(undefined);
  /// The disclosure line the reader just clicked, held in place while its fold plays
  /// (conversation/foldAnchor.ts).
  const foldAnchor = useRef<FoldAnchor | undefined>(undefined);
  // A disclosure at the very bottom keeps the bottom pinned while it opens or closes. A body in its
  // row (a tool group, a command, a received message) plays its own height (fold.ts), and each frame
  // of it is placed before paint with the offset moved to the new end, so the text above glides up
  // (or down) as one stack, on the fold's own clock, and the rows under the line keep their pixels
  // (Leo, 2026-10-31: "ANIMATION FOR IT GRACEFULLY ALL MOVING UP AS A STACK TOO FAST NO FLICKER
  // SMOOTH"). A toggle that adds or removes whole rows ("Worked for", `rows`) has no height to play:
  // that lays out once and the thread slides to it, its row marked so useFold settles at once. The
  // rows under it hold their pixels against that slide, and what rises is cut at the line they hold
  // (Leo 2026-11-03: "you guys adding fake space or whatever / it grows and shrinks right").
  type BottomStackFold = {
    toggle: HTMLElement;
    row: HTMLElement;
    beforeTop: number;
    delta: number;
    from: number;
    /// Each drawn row's viewport top at the click.
    drawn: Map<Element, number>;
    /// The toggle adds or removes whole rows (toggleRow), or changes its row with no height fold
    /// (Show all output, Details): the thread slides instead.
    rows?: boolean;
    animation?: Animation;
    /// Line the held rows start at, in the thread's coordinates.
    line?: number;
    /// Rows that keep their pixels, each sliding against the thread.
    held?: Animation[];
    /// Rows rising with the thread that would cross the line, each cut at it.
    cuts?: Map<HTMLElement, Animation>;
    /// Scroller offset as the stack last left it (the click, then each pass).
    pinned: number;
    cleanupTimer?: ReturnType<typeof setTimeout>;
  };
  const bottomStackFold = useRef<BottomStackFold | undefined>(undefined);
  const stopBottomStackFold = useCallback(() => {
    const stack = bottomStackFold.current;
    if (!stack) return;
    bottomStackFold.current = undefined;
    foldAnchor.current = undefined;
    stack.row.removeAttribute("data-bottom-fold");
    stack.row.removeAttribute("data-bottom-stack-fold");
    clearTimeout(stack.cleanupTimer);
    if (stack.animation) {
      stack.animation.onfinish = null;
      stack.animation.oncancel = null;
      stack.animation.cancel();
    }
    for (const held of stack.held ?? []) held.cancel();
    for (const cut of stack.cuts?.values() ?? []) cut.cancel();
  }, []);
  useEffect(() => stopBottomStackFold, [stopBottomStackFold]);
  /// The content end a clicked disclosure keeps (foldAnchor.ts `foldRoomFor`): 0, or the view's end
  /// when the line was clicked. Closing a body at the transcript's end leaves that much room under
  /// the rows instead of letting the browser clamp the offset, which brought every row down by what
  /// closed (Leo, ask-a736047107: "WHEN I COLLAPSE IT JUMPS ME UP"). The room shrinks with the view's
  /// end as the reader scrolls up; a send or Jump to latest releases it. A close at the very bottom
  /// keeps none: it pins the bottom instead (`beginBottomStackFold`, Leo 2026-11-03).
  const [foldRoom, setFoldRoom] = useState(0);
  const foldRoomRef = useRef(0);
  foldRoomRef.current = foldRoom;
  /// Content end without that room, as of the last render.
  const rowsEndRef = useRef(0);
  /// Shrinks the kept room to the view's end at `node`'s offset; lets it go once nothing holds it
  /// (no fold in flight, rows reach the view's end). O(1). A send or Jump to latest lets it go too;
  /// `now` commits it before the caller reads layout (Jump to latest's target).
  const dropFoldRoom = useCallback(
    (now = false) => {
      if (!foldRoomRef.current) return;
      foldRoomRef.current = 0;
      if (now) flushSync(() => setFoldRoom(0));
      else setFoldRoom(0);
    },
    [setFoldRoom],
  );
  // Another chat starts with none (its first render leaves it out, `keptEnd`).
  useLayoutEffect(() => dropFoldRoom(), [sessionId, dropFoldRoom]);
  /// Pins the bottom for what closes under `line`, its row's disclosure: the content end stays at
  /// the view's end as the body shrinks and rows above come down (the pass's `bottomStacking`). A
  /// close at the very bottom starts at the click (`beginBottomStackFold`); a close a little over
  /// the end holds its line until the rows' end reaches the view's end, then pins from that pass on
  /// (`folding` below), so the line comes down only as far as the close would leave blank.
  const startBottomStack = useCallback(
    (node: HTMLElement, line: HTMLElement): boolean => {
      const row = line.closest<HTMLElement>(".acpmux-row");
      if (!row) return false;
      stopFollowMotion();
      stopJump();
      // The body supplies the height: room kept by an older collapse goes, so no second gap opens or
      // stays after the close.
      dropFoldRoom();
      const drawn = new Map<Element, number>();
      for (const each of thread.current?.children ?? []) drawn.set(each, each.getBoundingClientRect().top);
      const stack: BottomStackFold = {
        toggle: line,
        row,
        beforeTop: layoutScrollTop(node),
        delta: 0,
        from: 0,
        drawn,
        pinned: node.scrollTop,
      };
      bottomStackFold.current = stack;
      // The gallery's shift gate reads this: text above this row rises or falls on purpose.
      row.setAttribute("data-bottom-stack-fold", "");
      // An explicit toggle reacquires follow even a few pixels from the end. Streaming never does.
      followRef.current(true, "fold-close");
      stack.cleanupTimer = setTimeout(
        () => {
          if (bottomStackFold.current === stack) stopBottomStackFold();
        },
        Math.max(FOLD_HOLD_MIN_MS, foldMs(line) + FOLD_SETTLE_MS),
      );
      return true;
    },
    [dropFoldRoom, stopBottomStackFold, stopFollowMotion, stopJump],
  );
  /// The reader took the view (wheel, key, drag up) from a fold at the very bottom: the fold lands
  /// at once and its row is placed at that height in this task, so the browser clamps to the new
  /// end before the reader's scroll applies. A closing body's leftover shrink never pulls a short
  /// scroll back to the end, and no blank room stays.
  const landForReader = useCallback(
    (row: HTMLElement) => {
      settleFoldsIn(row);
      placeRowNow(row);
    },
    [placeRowNow],
  );
  /// A scroll from code (scrollIntoView, Find, a link to a row) that moved the view off the end
  /// during a fold at the very bottom: the fold lands there as for the reader's input
  /// (`cancelProgrammatic`) and the view stops following, or the stack's next pass or the follow
  /// pass pinned it back to the end (#34780). The stack's own pins, a closing body's clamp, and the
  /// clamp to 0 when a close leaves the transcript shorter than the view never count.
  const releaseBottomStackFold = (node: HTMLElement): boolean => {
    const stack = bottomStackFold.current;
    if (
      !stack ||
      Math.abs(node.scrollTop - stack.pinned) <= FOLLOW_BOTTOM_DEADBAND_PX ||
      node.scrollHeight - node.clientHeight <= FOLLOW_BOTTOM_DEADBAND_PX ||
      atFoldBottom(node.scrollTop, node.clientHeight, node.scrollHeight, FOLLOW_BOTTOM_DEADBAND_PX)
    )
      return false;
    stopBottomStackFold();
    // Before the landing: it can lay out again in its own pass (placeRowNow), which must not follow.
    if (followingRef.current) follow(false);
    scrolledTo.current = { top: node.scrollTop, atLatest: false };
    landForReader(stack.row);
    return true;
  };
  /// Scroller offset as a held line (foldAnchor) last left it: the click, then each pass that put
  /// the line back.
  const holdTop = useRef<number | undefined>(undefined);
  /// A scroll from code (scrollIntoView, Find, a link to a row) while a clicked line is held
  /// (foldAnchor; an open at the very end holds too, Codex parity): the view is where the code put
  /// it, so the hold lets go or its next pass restores the line (#34780, like
  /// `releaseBottomStackFold`). Only the offset moving off where the hold left it counts: a layout
  /// change moves the line, and a closing body's clamp lands at the end. A view still following
  /// moves its offset down until the hold's first pass lets go, so only a move up counts. A code
  /// scroll landing before that first pass (open height reaches layout a frame late under load) was
  /// put back by the hold, `put 736 -> 1408` (hq#10958).
  const releaseFoldHold = (node: HTMLElement): boolean => {
    const left = holdTop.current;
    if (
      !foldAnchor.current ||
      bottomStackFold.current ||
      left === undefined ||
      Math.abs(node.scrollTop - left) <= FOLLOW_BOTTOM_DEADBAND_PX ||
      (followingRef.current && node.scrollTop > left) ||
      atFoldBottom(node.scrollTop, node.clientHeight, node.scrollHeight, FOLLOW_BOTTOM_DEADBAND_PX)
    )
      return false;
    foldAnchor.current = undefined;
    holdTop.current = undefined;
    if (followingRef.current) follow(false);
    return true;
  };
  const trimFoldRoom = useCallback((node: HTMLElement) => {
    const kept = foldRoomRef.current;
    if (!kept) return;
    const holding = foldHolding(foldAnchor.current);
    // A view that follows the latest row again (reader scrolled back) ends at the rows.
    if (followingRef.current && !holding) {
      foldRoomRef.current = 0;
      setFoldRoom(0);
      return;
    }
    const next = trimmedFoldRoom(
      kept,
      node.scrollTop + node.clientHeight,
      rowsEndRef.current,
      holding,
      node.clientHeight,
    );
    if (next === kept) return;
    foldRoomRef.current = next;
    setFoldRoom(next);
  }, []);
  /// Where the reader last saw it rest, measured in view; undefined until then.
  const seenAnchor = useRef<ScrollAnchor | null | undefined>(undefined);
  /// The reader's place when the rows they were reading left the transcript while scrolled up (a
  /// reconnect or rebuild drew a shorter tail, or no rows for a frame): held until those rows return,
  /// then restored (`heldReaderPlace`). Leo (2026-11-12): "THE
  /// PAGINATION/WHATEVER INFINITE SCROLL UP DOESN'T [...] WORK IT JUST [...] SENDS ME TO THE BOTTOM".
  /// The rows' going clamped the offset to the shorter tail's end and nothing found the row again.
  /// Only the reader's input, Jump to latest or a send lets it go.
  const heldPlace = useRef<ScrollAnchor | undefined>(undefined);
  /// When the reader last moved the transcript themselves (wheel, pointer, touch or key).
  const readerAt = useRef(Number.NEGATIVE_INFINITY);
  /// The last upward input is not yet acknowledged by a native scroll event. A tiny real wheel at the old
  /// end must not be mistaken for the browser's clamp window during a layout correction.
  const readerUpPending = useRef(false);
  /// The reader's last downward scroll input, until an upward one (wheel down on the transcript, a
  /// down-scrolling key, a scrollbar or touch drag down). Only a scroll within READER_SCROLL_MS of it that
  /// reaches the end resumes following. Presses, sideways wheels, inner-scroller wheels, up keys and stray
  /// pointer moves after a lost release don't count; a layout change landing at the end during their
  /// input leaves the reader in place (Leo, 2026-11-07).
  const readerDown = useRef<{ at: number; input: string } | undefined>(undefined);
  // The room held above the loaded rows for unloaded history (conversation/olderReserve.ts) goes once the
  // view comes within a viewport of the loaded rows' top before a page has filled it (`giveRoomNearTop`),
  // until the next page lands. The scroller then ends where the rows do, so scrolling up stops there. Held,
  // a scroll up went into the room and was put back at the rows' top, which on a short tail is the bottom,
  // at every wheel step (Leo, 2026-11-06: "it, like, thinks that I can, and then it doesn't
  // actually let me scroll up ... it pushes me back to the bottom"). `room` keeps a tail shorter than the
  // view at the view's foot.
  const [roomGone, setRoomGone] = useState<
    { sessionId?: string; firstId: string; room: number; end: number } | undefined
  >();
  // A chat whose rows were drawn at the view's foot (shorter than the view, older turns still to load)
  // keeps them there for as long as it is shown, also once nothing older is left (#69184). Conversely:
  // - A chat with zero older turns (`noOlderTurns`, or `promptCount` already met with `earlier` empty —
  //   e.g. a brand-new or 1-turn local/Cloud chat whose `available_commands_update` exceeded 16 KB)
  //   starts at the top immediately on frame 1.
  // - A short cut chat (e.g. 2-3 turns whose first 16 KB page was cut by a file read) holds out of sight
  //   briefly (transcript/openHold.ts) until the fill read decides whether the whole chat fits at the top
  //   or fills the view, then paints once in place with no jump and no bottom-anchoring.
  const [restHold, setRestHold] = useState<OpenHold | undefined>();
  const [footAnchor, setFootAnchor] = useState<{ sessionId: string; foot: boolean } | undefined>();
  let loadedUserPrompts = 0;
  if (canLoadOlder && !noOlderTurns && rows.length <= 64) {
    for (let index = 0; index < rows.length; index += 1) {
      const row = rows[index]!;
      if (row.kind === "user" && !row.steer && !row.pending) loadedUserPrompts += 1;
    }
  }
  const knownUnloadedTurns =
    !canLoadOlder || noOlderTurns
      ? 0
      : earlier && earlier.length > 0
        ? earlier.length
        : promptCount !== undefined && rows.length <= 64
          ? Math.max(0, promptCount - loadedUserPrompts)
          : undefined;
  const olderTurnsToLoad =
    canLoadOlder && !noOlderTurns && (knownUnloadedTurns === undefined || knownUnloadedTurns > 0);
  if (
    rows.length > 0 &&
    sessionId !== undefined &&
    footAnchor?.sessionId !== sessionId &&
    openShown(restHold, sessionId)
  )
    setFootAnchor({ sessionId, foot: olderTurnsToLoad && !openRestsAtTop(sessionId) });
  const anchorsAtFoot =
    sessionId !== undefined && footAnchor?.sessionId === sessionId
      ? footAnchor.foot
      : olderTurnsToLoad && !openRestsAtTop(sessionId);
  // The view's height and saved place for a cold open's estimate (`roughAbove`), read without becoming inputs.
  const coldView = useRef({ height, openAt });
  coldView.current = { height, openAt };
  // Scroll frames re-render with the same rows; only rows, width or the registry change an estimate.
  const estimated = useMemo(() => {
    const layoutStart = acpmuxPerf.enabled ? performance.now() : 0;
    // Session is a memo input: its cache is cleared synchronously above even when a host reuses the same rows array for a newly selected chat.
    const sameSession = measurementSession.current === sessionId;
    const cache = sameSession ? measurementCache.current : new Map();
    const lookChanged = measuredLook.current !== chatLook || measuredView.current !== attachmentView;
    measuredLook.current = chatLook;
    measuredView.current = attachmentView;
    const fresh = rowHeights.current.registry !== registry || !sameSession || lookChanged;
    if (rowHeights.current.registry !== registry || lookChanged) {
      rowHeights.current = { registry, heights: new WeakMap() };
      // A kept layout was measured with the old look and registry: none of it places a row now.
      if (sessionId !== undefined) keptLayouts.forget(sessionId);
    }
    const rowWidth = scaledRowWidth;
    // A live resize frame at a new width measures only rows around the mounted ones; the rest keep the last
    // heights (O(rows in view)). Its settle (`resizeSettled`) measures near-view rows at the width that held.
    // A partial layout is never a base to keep rows from.
    void resizeSettled;
    const last = fresh ? undefined : lastEstimate.current;
    const { kept, resizing, partial } = estimateFrom(
      last,
      lastPlaced.current,
      liveResize.current.live,
      rowWidth,
      sessionId,
      rows.length,
    );
    // At a new width, rows away from the view keep their last height until mounted or measured near the view
    // (layoutConversation `near.all`): O(rows in view), not O(rows) of text layout.
    const near = nearView(lastPlaced.current, rows, sessionId);
    const newWidth = widthChanged(last, sessionId, rowWidth);
    const layout = layoutConversation(
      rows,
      rowWidth,
      cache,
      (row, measureWidth) => registry[rowKind(row)]?.measure?.(row, measureWidth),
      // A chat shown again takes row heights from the layout it left, by id, version and text, or from
      // the disk-backed per-turn render cache by content hash (conversation/turnRenderCache.ts).
      sameSession
        ? keptLayouts.seed(sessionId, rows, rowHeights.current.heights, gridScale(), {
            width: rowWidth,
            lookKey: heightLook({ look: chatLook, attachments: attachmentView }),
          })
        : undefined,
      kept,
      sessionId,
      resizing,
      near && newWidth ? { ...near, all: true } : near,
      coldOpenRoughAbove(cache, kept, resizing, rows, coldView.current),
      layoutBuffers,
    );
    lastEstimate.current = {
      rows,
      layout,
      width: rowWidth,
      sessionId,
      partial,
    };
    // Prepared text is kept for the PREPARED_ROWS most recently measured rows (model.ts), whatever the chat's length.
    return {
      layout,
      partial,
      ms: acpmuxPerf.enabled ? performance.now() - layoutStart : 0,
    };
  }, [rows, registry, sessionId, chatLook, attachmentView, scaledRowWidth, resizeSettled, layoutBuffers]);
  estimatedLayoutRef.current = estimated.layout;
  // A cold open's rough estimate is laid out whole after its first frame paints (a frame, then a task), so the full layout never lands before that paint.
  useEffect(() => {
    if (!estimated.layout.rough) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const frame = requestAnimationFrame(() => {
      timer = setTimeout(settleResize, 0);
    });
    return () => {
      cancelAnimationFrame(frame);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [estimated]);
  // Record what this chat laid out for its next show (conversation/keptLayouts.ts): references only, O(1) per commit.
  useLayoutEffect(() => {
    const last = lastEstimate.current;
    if (sessionId === undefined || last?.sessionId !== sessionId) return;
    keptLayouts.record(sessionId, {
      drawn,
      rows: last.rows,
      heights: rowHeights.current.heights,
      look: chatLook,
      view: attachmentView,
      registry: rowHeights.current.registry,
    });
    turnRenderCache.putRowHeights(
      last.rows,
      rowHeights.current.heights,
      last.width,
      gridScale(),
      heightLook({ look: chatLook, attachments: attachmentView }),
    );
  }, [sessionId, drawn, estimated, chatLook, attachmentView]);
  // Batch-hydrate finished turns' parsed markdown and measured heights from IndexedDB on chat open / older page.
  useEffect(() => {
    if (scaledRowWidth <= 0 || rows.length === 0) return;
    void turnRenderCache.hydrateRows(
      rows,
      scaledRowWidth,
      gridScale(),
      heightLook({ look: chatLook, attachments: attachmentView }),
    );
  }, [sessionId, rows, scaledRowWidth, chatLook, attachmentView]);
  // Chats offered ahead (`layoutAhead`) are measured here, one per idle slot, with the current look, so a
  // first show measures none of the unchanged rows (settled-page bench, chat_switch: the estimate measured every row's text).
  const aheadWith = useRef({ sessionId, chatLook, attachmentView, registry, width: scaledRowWidth });
  aheadWith.current = { sessionId, chatLook, attachmentView, registry, width: scaledRowWidth };
  useEffect(() => {
    let idle: number | undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const measure = () => {
      idle = timer = undefined;
      const now = aheadWith.current;
      if (now.width <= 0) return;
      const next = keptLayouts.takeAhead(now.sessionId);
      if (!next) return;
      const heights: RowHeights = new WeakMap();
      layoutConversation(
        next.rows,
        now.width,
        new Map(),
        (row, measureWidth) => now.registry[rowKind(row)]?.measure?.(row, measureWidth),
        heights,
        undefined,
        next.sessionId,
      );
      keptLayouts.recordAhead(next.sessionId, {
        rows: next.rows,
        heights,
        look: now.chatLook,
        view: now.attachmentView,
        registry: now.registry,
      });
      schedule();
    };
    const schedule = () => {
      if (idle !== undefined || timer !== undefined) return;
      if (typeof requestIdleCallback === "function") idle = requestIdleCallback(measure, { timeout: 2000 });
      else timer = setTimeout(measure, 0);
    };
    const stop = keptLayouts.onAhead(schedule);
    schedule();
    return () => {
      stop();
      if (idle !== undefined && typeof cancelIdleCallback === "function") cancelIdleCallback(idle);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, []);
  // A row that draws moves only the rows below it: place them again, measuring none.
  const measured = useMemo(() => {
    const layoutStart = acpmuxPerf.enabled ? performance.now() : 0;
    const rowWidth = scaledRowWidth;
    const last = lastPlaced.current;
    // Ids flushed into `drawn` since the last placement; kept until `drawn` changes.
    const drawnChanged = drawn !== last?.drawn;
    const changed = drawnChanged ? changedDrawn.current : new Map<string, DrawnHeight | undefined>();
    // Rows before the first changed one (by object or drawn height) keep their places. A drawn height comes
    // from a mounted row, so its index is searched around the mounted range.
    let kept = 0;
    let rowsKept = 0;
    const changedAt: number[] = [];
    if (
      last &&
      last.width === rowWidth &&
      last.sessionId === sessionId &&
      last.registry === registry &&
      last.look === chatLook &&
      last.view === attachmentView &&
      // A placement over a live resize's partial estimate keeps nothing once every row is measured.
      !last.partial &&
      drawn.size > 0
    ) {
      const limit = Math.min(rows.length, last.rows.length);
      while (kept < limit && rows[kept] === last.rows[kept]) kept += 1;
      // A row after the kept ones can give the last kept reply its own action row (a steer or message after
      // it), so that reply is placed again, as layoutConversation estimates it again.
      let reply = kept - 1;
      while (reply >= 0 && rows[reply]!.incoming?.kind === "hidden") reply -= 1;
      if (
        reply >= 0 &&
        rows[reply]!.kind === "assistant" &&
        keepsReplyRoom(rows[reply]!, nextDrawnRow(rows, reply)) !==
          keepsReplyRoom(last.rows[reply]!, nextDrawnRow(last.rows, reply))
      )
        kept = reply;
      // Rows from here on are new or follow a new row: all placed again. Before it, only rows whose drawn
      // height changed are (placeRowsIndexed's `from` and `changed`).
      rowsKept = kept;
      if (changed.size > 0) {
        let found = 0;
        const from = Math.max(0, last.first - DRAWN_SEARCH_ROWS);
        const to = Math.min(rows.length, last.last + DRAWN_SEARCH_ROWS);
        for (let index = from; index < to && found < changed.size; index += 1)
          if (changed.has(rows[index]!.id)) {
            kept = Math.min(kept, index);
            if (index < rowsKept) changedAt.push(index);
            found += 1;
          }
        // A held row (a margin drag's selection end) is mounted far from that range: looked up itself.
        for (const index of last.held)
          if ((index < from || index >= to) && rows[index] && changed.has(rows[index]!.id)) {
            kept = Math.min(kept, index);
            if (index < rowsKept) changedAt.push(index);
            found += 1;
          }
        if (found < changed.size) kept = 0;
      }
    }
    // Place at the room the last pass held (conversation/olderReserve.ts) so kept rows keep their places; the
    // room moves below only when a page lands or a row above the pin draws.
    const placedOrigin =
      last && last.sessionId === sessionId && last.width === rowWidth ? (last.layout.origin ?? 0) : 0;
    // Placed through the gap-aware index (placedHeightIndex.ts): a streamed token or drawn height reads only
    // the rows it changed, O(log rows) each, and copies no row's place.
    // Copy out what the closures read of the last pass first: a closure naming `last` would keep it in scope,
    // which the placed layout's index retains, so each layout kept the one before it and its rows (a long
    // chat's heap went 40 -> 117 MB; repository-cache-held.cost.test.ts).
    const lastHere = last && last.sessionId === sessionId ? last : undefined;
    const mountedFirst = lastHere?.first ?? 0;
    const mountedLast = lastHere?.last ?? 0;
    const mountedHeld = lastHere?.held ?? [];
    const mountedRows = lastHere?.rows ?? [];
    const placed =
      drawn.size === 0
        ? placedFromEstimate(estimated.layout, placedOrigin)
        : placeRowsIndexed(
            estimated.layout,
            // A row keeps its last drawn height until its new version is drawn. A streaming reply's text appears
            // after the version holding it, so an estimate ran ahead of the drawn text and its drawn height then
            // pulled the view back a line or more per chunk (agent-pane-chat-column.test.ts under load). Growth comes from what is drawn.
            (index) => {
              const row = rows[index]!;
              const known = drawn.get(row.id);
              if (!known || known.sessionId !== sessionId || known.width !== rowWidth) return undefined;
              // A reply drawn before (or after) the row that gives it its own action row keeps its estimate until
              // drawn again (`hasReplyActions` reads only the next drawn row).
              const next = nextDrawnRow(rows, index);
              if (
                (row.kind === "assistant" && Boolean(known.actions) !== keepsReplyRoom(row, next)) ||
                known.status !== statusEdge(row, next, prevDrawnRow(rows, index))
              )
                return undefined;
              // A row drawn in another open state while outside the mounted range, where nothing re-measures it, is
              // placed by its estimate, which reads the same stores (rowOpenState.ts). A mounted row is measured in its
              // drawn state before the frame paints.
              const mounted =
                ((index >= mountedFirst && index < mountedLast) || mountedHeld.includes(index)) &&
                mountedRows[index]?.id === row.id;
              if (!drawnOpenStateHolds(known, sessionId, row, mounted)) return undefined;
              return known.height;
            },
            last && kept > 0
              ? {
                  layout: last.layout,
                  kept,
                  from: rowsKept,
                  changed: changedAt,
                }
              : undefined,
            placedOrigin,
            (index) => {
              const known = drawn.get(rows[index]!.id);
              return known?.collapsing === true && known.sessionId === sessionId && known.width === rowWidth;
            },
          );
    // Rows that left the top of a window the reader scrolls down (direct.ts `shedWindowTop`): their height goes
    // into the room above, so rows in view and the scrollbar thumb stay put.
    const leftAbove =
      last && last.sessionId === sessionId && last.width === rowWidth
        ? heightLeftAbove(last.rows, last.layout.geometry, rows)
        : 0;
    // A rail jump made another page the held window (direct.ts `jumpWindow`): no row is the last pass's, so the
    // room above is re-estimated for the new rows.
    let nextOlderRoom = olderRoom.current;
    if (last && last.sessionId === sessionId && canLoadNewer && rowsReplaced(last.rows, rows))
      nextOlderRoom = undefined;
    else if (leftAbove > 0 && nextOlderRoom)
      nextOlderRoom = roomWithLeftAbove(nextOlderRoom, leftAbove, placed.totalHeight - placedOrigin);
    // Gone until a page lands above the first row (a new first row), then re-estimated from that page's rows.
    const gone =
      canLoadOlder && roomGone && roomGone.sessionId === sessionId && rows[0]?.id === roomGone.firstId
        ? roomGone
        : undefined;
    // What is left once the room went: rows drawing shorter than they were then (`giveRoomNearTop`) give the
    // difference back above them, so a short tail's end stays at the view's foot. A fixed room let a tail 13 px
    // under the view's height fall to the top, and the view then followed the latest row down 13 px when the
    // first older page landed (bench/settled-page.bench.ts chat_switch, stream). Growing rows keep the room
    // as it was: taken from it, each streamed token moved every row above (workspace_switch).
    const reserved = gone
      ? {
          reserve: Math.max(gone.room, gone.end - (placed.totalHeight - placedOrigin)),
          state: undefined,
        }
      : olderReserve(nextOlderRoom, {
          sessionId,
          rows,
          rowTop: (index) => placed.geometry.topAt(index) - placedOrigin,
          rowsHeight: placed.totalHeight - placedOrigin,
          canLoadOlder,
          earlier: earlier?.length,
          promptCount,
          rose: roomRose,
          dragging: draggedHeight !== undefined,
          // Exact where this chat was held whole before at this width (transcriptHeights.ts).
          knownAbove: hasPromptTops(sessionId, rowWidth)
            ? (row) => knownPromptTop(sessionId, rowWidth, row.id)
            : undefined,
        });
    // A first page shorter than the view, with older history still to load, sits at the view's foot from its
    // first paint, where the end-pinned view puts it once the older room arrives. Drawn from the top, every
    // visible row dropped by the slack then (22 px in chat-open-breakpoint-harness; Leo, 2026-11-12: nothing
    // visible moves after the first paint). A chat that started empty here (a new chat) keeps its
    // rows at the top (`anchorsAtFoot`).
    const rowsHeight = placed.totalHeight - placedOrigin;
    const footFill = anchorsAtFoot && height > 0 ? Math.max(0, height - rowsHeight) : 0;
    // Only the part over the held room is the foot's: `giveRoomNearTop` never gives it up.
    const nextFootRoom = Math.max(0, footFill - reserved.reserve);
    const layout = placedWithOrigin(placed, Math.max(reserved.reserve, footFill));
    const placement = {
      rows,
      drawn,
      layout,
      width: rowWidth,
      sessionId,
      registry,
      look: chatLook,
      view: attachmentView,
      // A placement over a cold open's rough estimate keeps nothing either, once every row is measured.
      partial: estimated.partial || estimated.layout.rough === true,
      first: last?.first ?? 0,
      last: last?.last ?? 0,
      held: last?.held ?? [],
    };
    return {
      layout,
      placement,
      olderRoom: reserved.state,
      footRoom: nextFootRoom,
      rowsHeight,
      ms: acpmuxPerf.enabled ? performance.now() - layoutStart : 0,
    };
  }, [
    estimated,
    drawn,
    registry,
    rows,
    sessionId,
    chatLook,
    attachmentView,
    scaledRowWidth,
    canLoadOlder,
    anchorsAtFoot,
    height,
    earlier,
    promptCount,
    roomGone,
    roomRose,
    canLoadNewer,
    draggedHeight,
  ]);
  // Decide whether a short cut chat waits out of sight for its fill read before painting (transcript/openHold.ts).
  const nextOpenHold = openHoldNext(restHold, {
    sessionId,
    rowCount: rows.length,
    viewHeight: height,
    rowsHeight: measured.rowsHeight,
    olderTurnsToLoad,
    knownUnloaded: knownUnloadedTurns,
    working,
  });
  if (nextOpenHold !== restHold) setRestHold(nextOpenHold);
  const openIsHeld = openHeld(nextOpenHold, sessionId);
  useEffect(() => {
    if (!openIsHeld || sessionId === undefined) return;
    // timeout: an older read slower than this shows the rows at the foot; cleared when the hold ends.
    const timer = setTimeout(
      () => setRestHold((held) => (openHeld(held, sessionId) ? openHoldRanOut(sessionId) : held)),
      OPEN_HOLD_MS,
    );
    return () => clearTimeout(timer);
  }, [openIsHeld, sessionId]);
  const wasOpenHeld = useRef<string | undefined>(undefined);
  useLayoutEffect(() => {
    const held = wasOpenHeld.current;
    wasOpenHeld.current = openIsHeld ? sessionId : undefined;
    if (!openIsHeld && held !== undefined && held === sessionId) openFade.current = fadeInOpenedChat(ref.current);
  }, [openIsHeld, sessionId]);
  useLayoutEffect(() => {
    // A render can suspend after placing rows. Only a committed placement may seed the next pass: an urgent
    // append must not reuse a shorter height from an abandoned render (CMUX-896).
    const drawnCommitted = lastPlaced.current?.drawn !== measured.placement.drawn;
    lastPlaced.current = measured.placement;
    olderRoom.current = measured.olderRoom;
    footRoom.current = measured.footRoom;
    // Keep corrections skipped by an urgent commit: React can reuse an eagerly computed updater result later
    // without rerunning its dirty-ID write.
    if (drawnCommitted)
      for (const [id, expected] of changedDrawn.current)
        if (
          expected === undefined
            ? !measured.placement.drawn.has(id)
            : expected.sessionId !== measured.placement.sessionId ||
              sameDrawn(measured.placement.drawn.get(id), expected)
        )
          changedDrawn.current.delete(id);
  }, [measured]);
  // A chat held whole keeps each prompt's measured place (transcriptHeights.ts) so the next open on its tail
  // holds exactly the older history's room. Runs in idle time once rows stop changing for
  // PROMPT_TOPS_QUIET_MS: one O(rows) pass per settled placement, never per frame. Armed on every placement,
  // it cost about 3 ms per streamed token in a 35,000-row chat (bench/transcript-replay.bench.ts, god).
  useEffect(() => {
    // Rows away from the view still at another width's height (layoutConversation `near`) would keep tops
    // that are not this width's.
    if (canLoadOlder || canLoadNewer || !sessionId || rows.length === 0 || estimated.layout.remembered) return;
    const placed = measured.layout;
    const width = scaledRowWidth;
    const keep = () => {
      const origin = placed.origin ?? 0;
      const prompts: { id: string; top: number }[] = [];
      for (let index = 0; index < rows.length; index += 1)
        if (rows[index]!.kind === "user")
          prompts.push({
            id: rows[index]!.id,
            top: placed.geometry.topAt(index) - origin,
          });
      keepPromptTops(sessionId, width, prompts);
    };
    let idle: number | undefined;
    const quiet = setTimeout(() => {
      if (typeof requestIdleCallback === "function") idle = requestIdleCallback(keep, { timeout: 2000 });
      else keep();
    }, PROMPT_TOPS_QUIET_MS);
    return () => {
      clearTimeout(quiet);
      if (idle !== undefined) cancelIdleCallback(idle);
    };
  }, [canLoadOlder, canLoadNewer, sessionId, rows, measured, estimated, scaledRowWidth]);
  // The transcript's height is the rows' as drawn under the thread's top padding; the rows' total alone
  // placed the latest row's bottom that far under the view. The bottom stack's room follows the rows.
  // A followed view does not move down when a queued prompt's card leaves the stack: the offset stays and
  // the card's room stays under the last row for the prompt, which arrives as the latest row a moment later.
  // Dropping it moved the view down a card's height and the prompt moved it back. Holds for a stack over the
  // view's foot (room shrinks) and under it (view grows). The room goes once rows grow into it, the reader
  // leaves the latest row, rows rewrap, or after FLOOR_HOLD_MS (a deleted queued prompt never arrives).
  // `rows`: the rows' own height the last pass held it over (`rowsShrank` below).
  const floor = useRef({ height: 0, width, sessionId, rows: 0 });
  const [, releaseFloor] = useReducer((count: number) => count + 1, 0);
  const floorTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  useEffect(() => () => clearTimeout(floorTimer.current), []);
  // Kept for a sent prompt, or while the reply streams, which fills it. A prompt withdrawn with nothing
  // streaming brings nothing: the room goes now (the queue's update can precede acpmux's `queue_removed`).
  const keptFor = working || [...heldFor.current].some((id) => !withdrawn.current.has(id));
  const kept = following && keptFor && floor.current.width === width && floor.current.sessionId === sessionId;
  const box = previousViewport.current;
  const footDropped = height - dockSpace > box.height - box.dockSpace;
  // Held as the end the view would have with all the stack's room (composer growth not taken out, `lifted`
  // below); the content end the reader sees is that less the lift on screen. The room held is the stack's,
  // never the rows': rows that got shorter under it (older history folding the completed turn, a rebuild
  // redrawing the tail) bring the end up with them. Held at the old end, the view kept its offset over the
  // shorter rows and showed the room instead of the latest rows until FLOOR_HOLD_MS (agent-pane-settled-load,
  // cold open after restart: last turn's rows 3,221 px over the view for a second while the queue came back).
  const floorHeight = floorEnd({
    kept,
    height: floor.current.height,
    rowsBefore: floor.current.rows,
    rows: measured.layout.totalHeight,
    queueEnd:
      queueLeft.current && footDropped && previousLayout.current
        ? previousLayout.current.totalHeight + liftedBefore.current - box.height + height
        : undefined,
  });
  // While the view follows the latest row, the room under the last row is the stack's height, so the latest
  // row ends above a growing composer. Scrolled up, the room stays as it was, so a composer growing or
  // shrinking a line (Shift-Return, a wrap) leaves the scroller's height, offset and scrollbar alone (Leo
  // 2026-10-20: a newline made the transcript's scrollbar jump). Back at the latest row, the room is the
  // stack's again. Followed, the composer card's own growth since following began stays out of the room
  // (`lifted`): rows are drawn up by it (`lift`) instead. The rest of the stack (queue, ask) still makes room.
  const sessionSwitched = previousSession.current !== sessionId;
  // Overlay (the default; composer/dockMotion.experiment.ts, Leo, 2026-11-11: "do we even want stuff
  // to push up vs just simple... covering stuff?"): composer growth reflows no layout. While following, rows
  // are drawn up with the card (`lift`) in the frame it grows, on its own curve, so the rest gap holds and
  // the line being read stays in sight; covering it while a reply streams hid it
  // (agent-pane-composer-rest-gap, two lines grown: 10.5 px). A rise on the card's clock is the fast version
  // Leo asked about ("if we can get it fast, MAYBE"). Scrolled up, growth lies over the foot as glass and
  // moves no row; the room stays (`heldRoom`). Where the view follows but cannot lift (`cardHold`: no rest
  // height yet), growth is held out of the room until rows move anyway; Jump to latest or the reader's wheel
  // past the end gives it (`takeRoom`, `giveTrayRoom`). Push lifts the same way.
  const overlayDock = experimentArm(composerDockMotion) === "overlay";
  // Last pass's layout-effect values, read once per pass.
  const openedAtLatest = didOpenAtLatest.current;
  // The room under the last row is one number with one owner (conversation/roomUnder.ts, model rule 9):
  // the stack's holds (`trayHold`, `cardHold`, `noticeHold`), the composer's `lifted`, the reader's
  // `heldRoom`, the sent prompt's `floor` and the collapse's `foldRoom` are its terms, and a hold the
  // stack keeps goes in the pass whose rows move (`rowsMoved`). What each term is for:
  // The content's end with all the stack's height as room, as the view would hold it unlifted.
  // The last row's turn gap and the rest gap's share (`dockRoom`) make the rest gap over the
  // floating stack, which the room keeps however tall the stack grows. The old permanent TRANSCRIPT_RUNWAY (removed after #23094) kept an extra blank
  // band here; the pinned-bottom layout below already follows streaming growth before paint.
  // What the reader opens or folds in the running tray moves no row (Leo, 2026-11-01: "there's a
  // layout shift when i expand it"): what it opens lies over the transcript's foot, as a menu over
  // the composer would, and the room under the last row keeps what it was (`trayHold`, the tray's
  // change since the room last took it). The room takes it once the rows move anyway: the next pass
  // whose rows grow (a reply streaming on, a send) gives it all (what opened) or as far as they grew
  // (what folded, whose room the rows fill), and Jump to latest or the reader's wheel past the end
  // gives it at once (`takeRoom`, `giveTrayRoom`). A line that joins the tray, and the tray coming,
  // make room as before; a line that leaves on its own, and the tray going, keep their room under the
  // last row until the rows move anyway, so a background command that ends and the next that runs move
  // no row (issue 66758); scrolled up the room is held anyway.
  // The rows' own growth: room taken or given above them for older history is none.
  // Never over the running turn's live line, though: while it is the last row, what the reader opens
  // lies over at most half the line's rest gap, and the rows make room for the rest at once, so the
  // line stays in sight over the stack from the send to the reply (Leo, 2026-11-04: "why does it
  // not display Thinking or anything here???", then "it appears and disappears????", the line under
  // a tray he had opened). What folds still moves no row.
  // The host's line above the composer moves no row either (Leo, 2026-11-16, after a restart: "it said
  // something went wrong with a retry button just above the composer ... and then it layout shifted"):
  // the line lies over the transcript's foot, within the rest gap the newest row keeps over the stack
  // (`restExtra`), so a line covers no row. A taller notice (its Details open, an app notice card)
  // moves no row either (Leo, 2026-11-22: "that message should not shift layout"): it lies over the
  // newest row's foot too, and the room takes all of it only once the rows move anyway (`noticeHold`,
  // the notice's height the room has not taken). So too at the chat's
  // first draw: after a restart the chat's saved copy drew without the line, and the live page that took
  // over with it as room drew every row up by it (first-load-after-restart.bench.ts MODE=refused). The
  // room a line leaves when it goes stays under the last row (a negative hold) until the rows move anyway
  // (they grew: a reply streaming on, a send) or Jump to latest gives it back (`takeRoom`).
  // Another chat starts from none taken: the last chat's base is not this one's.
  // Scrolled up the room is held anyway (`heldRoom`), and the base waits for the view to follow again.
  // Over a floating stack the newest line rests the rest gap over it (`dockRoom`, model.ts `restRoom`);
  // a turn footer's action row lies in the band under its reply, so that band comes first
  // (transcriptGrid.ts `restBand`). Docked in flow, the composer gap is the rows' own (`tailGap`).
  // A grown card draws rows up by at most what the offset can take back: the view keeps more than the
  // follow deadband to scroll, so scrolling up still leaves the latest row (and lift) in a
  // screen-tall transcript; the rest is room. While a room held for a sent prompt (`floor`) reaches
  // past the rows it covers the card: the lift stays put (shrinking it drew every row down by the
  // departed queue card, then up again) and growth never adds to it. A shorter card draws rows down
  // within the room it left. The lift is the card's exact growth, unrounded: a composer line is
  // fractional (22.75px, #26523) and rounding moved the content height and followed offset a pixel.
  // The cap is whole pixels, as the offset.
  // Back at the latest row by the reader's own scroll, the room held while scrolled up stays
  // (`heldRoom.reader`) rather than being cut to the stack's. A send or Jump to latest gives the
  // stack's room before following (`takeRoom`), so theirs keeps none.
  // Content end without the collapse's room (`foldRoom`), which it is released against.
  // Held room less the lift, as the rows' end is: what the reader sees stays where drawn.
  // A collapse near the end keeps content as tall as the view's end (`foldRoom`), so the offset never
  // clamps and the clicked line stays on its pixel.
  // Draw offset against layout offset: the followed offset of this layout minus the unlifted one.
  // Negative draws rows up, positive down.
  const tailGap =
    dockSpace > 0
      ? (measured.layout.restBand ?? 0)
      : (measured.layout.tailGap ?? TRANSCRIPT_COMPOSER_GAP * (measured.layout.scale ?? 1));
  // Rows' own growth: room taken or given above for older history is none.
  const rowsGrew = measured.layout.totalHeight - (measured.layout.origin ?? 0) - rowsSeen.current;
  // Room under the rows for newer history a far-scrolled-up reader let go of (conversation/newerReserve.ts).
  const newerRoomState = useRef<NewerReserve | undefined>(undefined);
  const newerRoom = useMemo(() => {
    const next = newerReserve(newerRoomState.current, {
      sessionId,
      height: measured.layout.totalHeight,
      canLoadNewer,
    });
    newerRoomState.current = next;
    return next.room;
  }, [measured, sessionId, canLoadNewer]);
  // No room is held under a sent prompt (https://github.com/manaflow-ai/cmux/issues/51841): a send
  // keeps the view at the latest row, earlier turns stay above the new prompt, and the reply grows
  // the chat under it. Holding the prompt at the view's top
  // (https://github.com/manaflow-ai/cmux/pull/47801) scrolled the history out of view on send.
  // Last pass's rows (its layout effect writes them), read once.
  const placedRows = previousRows.current;
  const keptAt = following && !sessionSwitched ? newestPromptIndex(rows) : -1;
  const promptTail = () =>
    measured.layout.totalHeight - (keptAt >= 0 ? layoutGeometry(measured.layout).topAt(keptAt) : 0) + tailGap;
  const under = roomUnder({
    following,
    sessionSwitched,
    openedAtLatest,
    overlayDock,
    dockSpace,
    dockRoom,
    dockTray,
    dockCard,
    dockNotice,
    restExtra,
    lineLast: rows.length > 0 && isLiveLine(rows[rows.length - 1]!),
    copyDock,
    rowsGrew,
    rowsHeight: measured.layout.totalHeight,
    over: THREAD_TOP + topInset + tailGap,
    height,
    floor: floorHeight,
    liftedBefore: liftedBefore.current,
    deadband: FOLLOW_BOTTOM_DEADBAND_PX,
    held: heldRoom.current,
    prompt: keptAt >= 0 ? rows[keptAt]!.id : undefined,
    // From the prompt's top, so older history landing above it takes none of the room.
    promptTail,
    // Opt-in (Leo, cmux#56827: "sent message scrolls to top"): a prompt this view sent sits at the
    // view's top, THREAD_TOP under it, with room under it for the reply. A chat opened on an old prompt
    // keeps its end: only prompts sent here (`sentPromptIds`) go to the top.
    sendTop:
      sendScrollsToTop && keptAt >= 0 && sentPromptIdsForRender.has(rows[keptAt]!.id)
        ? () => height - promptTail() - THREAD_TOP
        : undefined,
    foldRoom,
    newerRoom,
    dragged: draggedHeight,
    bases: {
      tray: foldBase.current,
      trayToggled: trayToggled.current,
      card: cardBase.current,
      cardRest: cardRest.current,
      notice: noticeBase,
    },
    running: working === true,
    tailBase: tailBase.current,
  });
  const { room, lifted, lifting, lift: unheldLift, rowsHeight, rowsEnd, kept: readerKept } = under;
  // A send clears the composer's card in a pass of its own, before or after the pass that brings its
  // prompt's rows (an optimistic row draws first; the field clears once acpmux takes the prompt).
  // Drawn down by the lines the cleared card gave back in one pass and up by the prompt in the other,
  // the rows bounced: 46 px down and 175 up for a three-line draft (the frame judge's `follow
  // reversed` in every state that sends, #46151). Within a send's window the room the cleared card
  // gives back stays where the rows are drawn (`sendPass`) until the rows move anyway: the pass that
  // brings a prompt's row gives it all back in its rise (one move, 129 px up), and before that what
  // grows (the reply's lines, a prompt that drew first) fills it, so the rows never move down for it.
  const sendHeldPx = sendHoldPx(sendPass.current, placedRows, rows, {
    unheldLift,
    rowsGrew,
    following,
    sessionSwitched,
    sendWindow: sendWindowFor.open,
  });
  const lift = unheldLift - sendHeldPx;
  rowsEndRef.current = rowsEnd;
  const totalHeight = under.total;
  const layout = useMemo(() => ({ ...measured.layout, totalHeight }), [measured, totalHeight]);
  // Each commit records what this pass kept for the reader (`readerKept`) and whether it followed.
  useLayoutEffect(() => {
    const followed = following && !sessionSwitched;
    heldRoom.current.reader = {
      followed,
      kept: readerKept,
      ...(!followed && heldRoom.current.reader.left ? { left: true as const } : {}),
    };
  });
  const liftRef = useRef(lift);
  liftRef.current = lift;
  const reportedLayout = useRef<typeof measured | null>(null);
  const reportedEstimate = useRef<typeof estimated | null>(null);
  // Old scroll state persists until the transition layout effect runs. Render the new session from
  // the top once so its first paint can't reuse the previous chat's mounted rows.
  const unplacedScroll = sessionSwitched ? { top: 0, delta: 0 } : scrollRef.current;
  const origin = !sessionSwitched && ref.current ? scrollOrigin(ref.current) : 0;
  // Select rows at this commit's anchored position before React reconciles; correcting scrollTop
  // only in the placement effect unmounted visible rows and flashed new copies on prepend.
  // Reader intent is synchronous; React's following state may lag the wheel a frame.
  // Followed, that position is the new layout's end, where placement settles before paint. Reading
  // the old offset picked rows far down the new layout when older history landed above a followed
  // open: visible rows unmounted, a frame drew none, and they returned as new nodes (Leo,
  // 2026-11-11: "they just appear and disappear, and then they constantly load and reload"). A
  // follow placement leaves in place (a jump's glide, held scroll input) keeps the old offset.
  // Each ref read once: last pass's layout and rows, and the scroller's input state.
  const placedBefore = previousLayout.current;
  const scroller = ref.current;
  const followHeld =
    jumpTarget.current !== undefined ||
    (scroller !== null && userScrollIntent(scroller).isHeld() && !followRequest.current?.());
  // A switched-to chat (or an already-selected chat whose first overflowing rows just arrived) opens
  // where placement will put it (`didOpenAtLatest`): at its `openAt` row, else its latest row, or the
  // top when it fits. The first commit mounts the rows shown there instead of mounting from the top
  // and remounting at the end after `anchorPass`.
  const openingFirstOverflow = !openedAtLatest && height > 0 && layout.totalHeight > height && !foldAnchor.current;
  const openingAt =
    (sessionSwitched || openingFirstOverflow) && openAt && !sentBeforeOpen.current
      ? rows.findIndex((row) => row.id === openAt.rowId)
      : -1;
  const openingLatest = Math.max(0, layout.totalHeight - height);
  const projectedTop =
    sessionSwitched || openingFirstOverflow
      ? layout.totalHeight <= height || draggedHeight !== undefined
        ? undefined
        : openingAt < 0
          ? openingLatest
          : Math.min(openingLatest, layout.geometry.topAt(openingAt) + openAt!.offset)
      : placedBefore === layout || draggedHeight !== undefined
        ? undefined
        : followingRef.current
          ? openedAtLatest && !followHeld
            ? Math.max(0, layout.totalHeight - height)
            : undefined
          : placedBefore
            ? preserveScrollAnchorTop({
                oldLayout: placedBefore,
                newLayout: layout,
                oldRows: placedRows,
                newRows: rows,
                liveTop: unplacedScroll.top - origin,
                anchorTop: unplacedScroll.top - origin,
              })
            : undefined;
  const renderScroll = projectedTop === undefined ? unplacedScroll : { ...unplacedScroll, top: projectedTop + origin };
  const followedEnd = projectedTop !== undefined && followingRef.current && following;
  useLayoutEffect(() => {
    drewFollowedEnd.current = followedEnd ? height : undefined;
  });
  const renderFollowing = sessionSwitched || followingRef.current;
  // What this commit draws at, for the scroll pacer (`pacedScroll`).
  useLayoutEffect(() => {
    drewScroll.current = { top: renderScroll.top, following: renderFollowing };
  });
  // Content in view starts at the offset less `lift`: rows drawn up by it show content that far down.
  const shownTop = renderScroll.top - lift - origin;
  const ahead = scrollLeadRanges(
    layout,
    shownTop,
    renderScroll.delta,
    height,
    SCROLL_LEAD_STEPS,
    height * MAX_SCROLL_LEAD_VIEWPORTS,
    height * SCROLL_TRAIL_VIEWPORTS,
  );
  // The run of mounted rows the reader sees.
  const view = visibleLayoutRange(layout, shownTop, height);
  // Overscan rows are mounted for smooth scrolling but unseen by the reader.
  const onScreen = visibleLayoutRange(layout, shownTop, height, 0);
  useLayoutEffect(() => {
    reportSeenRows(onScreen, rows, sessionId, onSeenRows);
  });
  const range = ahead.find((each) => each.first <= view.first && view.first < each.last) ?? view;
  // Rows a viewport either side of the reader also mount, in a deferred render between frames, so a
  // scroll finds them drawn and measured. A jump past them mounts only what it shows.
  // The deferred offset moves in steps of WARM_STEP_VIEWPORTS: a per-pixel offset gave each scroll
  // frame a second whole-transcript render drawing the same warm rows. Warm rows reach half a step
  // past WARM_VIEWPORTS either side, so at least WARM_VIEWPORTS stay warm: the scroll trail
  // (SCROLL_TRAIL_VIEWPORTS) stays inside, and a follow's rise no longer unmounted the row over the
  // view.
  // The deferred place is a row plus a step into it (warmAnchor): a deferred offset into the stack
  // named rows far down the new stack after older history landed above or a followed reply grew, so
  // warm rows churned at the view's edge.
  // A scroll whose lead outruns the warm rows (a fling: half a viewport a frame or more) holds them
  // in place: each deferred render built rows around a view already left, a second transcript render
  // and up to three viewports of rows a frame that none showed. They catch up once the lead decays
  // (SCROLL_LEAD_IDLE_MS).
  const warmStep = Math.max(1, height * WARM_STEP_VIEWPORTS);
  const liveWarmAt = Math.round((renderScroll.top - origin) / warmStep) * warmStep;
  const warmOutrun = Math.abs(unplacedScroll.delta) * SCROLL_LEAD_STEPS > height * WARM_VIEWPORTS;
  const heldWarmBefore = heldWarmAt.current;
  // A held place whose row is gone is held as no place (heldWarmAnchor, `warmLost` below).
  const warmAt =
    warmOutrun && heldWarmAt.current !== undefined
      ? heldWarmAnchor(layout, rows, heldWarmAt.current)
      : warmAnchor(layout, rows, liveWarmAt, warmStep);
  heldWarmAt.current = sessionSwitched ? undefined : warmAt;
  flingMount.current = warmOutrun && !sessionSwitched;
  // A chat's first followed frame (cold open, at its latest row) mounts only the rows it shows;
  // history above and warm rows are stand-ins at estimated boxes until that frame paints, then mount
  // in full (effect below). Built in the first commit they were about 3/4 of its render and page
  // layouts, for rows no one sees. They are there a frame later to scroll into (Leo, 2026-11-12:
  // "if you try to scroll up, you can't really scroll much of anything up at all"). A stand-in
  // reports no drawn height, so estimates stay as they were.
  const deferHistory = renderFollowing && historySession !== sessionKey && rows.length > 0 && height > 0;
  useEffect(() => {
    if (!deferHistory) return;
    // Two frames, then a task: the view's frame paints, the next starts (where the chat-open bench
    // marks it painted), then history rows build.
    let timer: ReturnType<typeof setTimeout> | undefined;
    let second: number | undefined;
    const first = requestAnimationFrame(() => {
      second = requestAnimationFrame(() => {
        timer = setTimeout(() => setHistorySession(sessionKey), 0);
      });
    });
    return () => {
      cancelAnimationFrame(first);
      if (second !== undefined) cancelAnimationFrame(second);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [deferHistory, sessionKey]);
  // A released transcript shown again mounts the rest after its first frame back paints
  // (`showingView`, HIDDEN RELEASE above): two frames, then a task, as `deferHistory` waits.
  useEffect(() => {
    if (!showingView) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let second: number | undefined;
    const first = requestAnimationFrame(() => {
      second = requestAnimationFrame(() => {
        timer = setTimeout(() => setShowingView(false), 0);
      });
    });
    return () => {
      cancelAnimationFrame(first);
      if (second !== undefined) cancelAnimationFrame(second);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [showingView]);
  const deferredWarmTop = warmAnchorTop(layout, rows, useDeferredValue(warmAt));
  const warmTop = deferredWarmTop ?? liveWarmAt;
  // A scroll outrunning the warm rows with no held place mounts none. Falling back to the live offset
  // built 4.7 viewports around each fling frame once the first older page landed: 105 rows mounted
  // where 18 drew the view, and 18.6 rows a 1,000 px against 8 in a never-paged chat
  // (bench/transcript-scroll-up.bench.ts MOUNT_RUNS=1, 100,000 rows against 1,000).
  const warmLost = warmOutrun && deferredWarmTop === undefined;
  // Above the view the warm rows reach HISTORY_VIEWPORTS: history to scroll into, built between frames.
  const warm = visibleLayoutRange(
    layout,
    warmTop - height * HISTORY_VIEWPORTS - warmStep / 2,
    height * (1 + HISTORY_VIEWPORTS + WARM_VIEWPORTS) + warmStep,
  );
  // A followed view (a chat as it opens, at its latest row) mounts that history in the commit that
  // draws it, not a deferred render later: a first commit's deferred anchor is the top of its rows,
  // nowhere near the view, so the first frame had nothing to scroll up into. A followed view is
  // anchored at its end, so rows above drawn at estimate then measured move the offset, never a
  // visible row. Scrolled up, the warm rows hold it.
  const history =
    renderFollowing && !deferHistory && !showingView
      ? visibleLayoutRange(layout, shownTop - height * HISTORY_VIEWPORTS, height * HISTORY_VIEWPORTS, 0)
      : undefined;
  const rangesWanted = mergeRowRanges([
    ...(deferHistory || showingView || warmLost || warm.last < range.first || warm.first > range.last
      ? ahead
      : [...ahead, warm]),
    ...(history ? [history] : []),
  ]);
  // A followed commit that would let many rows in above the view (a turn ending folds its steps, so the
  // history above reaches further up) takes only the few nearest; stand-ins cover the rest, a few per frame.
  const aboveBase =
    mountedForAbove.current.frame === aboveFrame ? mountedForAbove.current.ids : mountedForAbove.current.next;
  const enteringAbove =
    renderFollowing && !sessionSwitched && !sessionChanged && mountedForAbove.current.above
      ? clipEnteringAbove(rangesWanted, onScreen.first, (index) => rows[index]?.id, aboveBase)
      : undefined;
  const scrolledRanges = enteringAbove ?? rangesWanted;
  const aboveWaiting = enteringAbove !== undefined;
  const historyOpen = history !== undefined;
  useEffect(() => {
    if (!aboveWaiting) return;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const frame = requestAnimationFrame(() => {
      timer = setTimeout(() => setAboveFrame((count) => count + 1), 0);
    });
    return () => {
      cancelAnimationFrame(frame);
      if (timer !== undefined) clearTimeout(timer);
    };
  }, [aboveWaiting, aboveFrame]);
  // A held row (gutterSelect.ts) is at its index, or as far from the end as before when older history
  // pages in above it. At most two. Only when rows came in at both ends at once is it found by id; the
  // effect below then stores where it was found (or drops a gone row).
  const held = heldRows?.session === sessionKey && !sessionChanged ? heldRows.rows : [];
  const heldAt = held.map(({ id, index, fromEnd }) =>
    rows[index]?.id === id
      ? index
      : rows[rows.length - fromEnd]?.id === id
        ? rows.length - fromEnd
        : rows.findIndex((row) => row.id === id),
  );
  const heldIndices = heldAt.filter((index) => index >= 0);
  // Where the moved rows were found, so the writeback reruns if rows move again before it commits.
  const heldMoved = held.some((each, at) => heldAt[at] !== each.index) ? `${rows.length}:${heldAt.join(",")}` : "";
  useEffect(() => {
    if (!heldMoved) return;
    setHeldRows(
      (current) =>
        current && {
          session: current.session,
          rows: current.rows.flatMap((each) => {
            const at = rowsRef.current.findIndex((row) => row.id === each.id);
            return at < 0 ? [] : [{ ...each, index: at, fromEnd: rowsRef.current.length - at }];
          }),
        },
    );
  }, [heldMoved]);
  // The row whose line a fold holds stays mounted while the hold lasts: a body that shrank under the
  // old offset (Show less on a long prompt) would otherwise drop the row and the hold (foldAnchor.ts).
  const foldAt = Number(foldAnchor.current?.toggle.closest(".acpmux-row")?.getAttribute("aria-posinset")) - 1;
  if (foldAt >= 0 && foldAt < rows.length && !heldIndices.includes(foldAt)) heldIndices.push(foldAt);
  // A hidden page's released transcript mounts no row (HIDDEN RELEASE above); its layout stays.
  const mountedRanges = rowsReleased
    ? []
    : heldIndices.length === 0
      ? scrolledRanges
      : mergeRowRanges([...scrolledRanges, ...heldIndices.map((index) => ({ first: index, last: index + 1 }))]);
  // A viewport either side of the view is never bare spacer: unmounted rows there are stand-ins at their
  // placed box (conversation/standIns.ts). Not during a drag flow (rows leave placed tops) or chat load.
  const standIns =
    flowing || sessionChanged || rowsReleased
      ? []
      : standInRanges(standInRun(layout, shownTop, height, warmStep), mountedRanges);
  // Find highlights repaint only when the query/target, row content, or mounted DOM window changes. A
  // primitive signature keeps scroll/layout updates that leave mounted rows alone from rewalking text nodes.
  const mountedRangeKey = mountedRanges.map(({ first, last }) => `${first}:${last}`).join(",");
  useLayoutEffect(() => {
    const ids = new Set<string>();
    for (const { first, last } of mountedRanges) {
      for (let index = first; index < last; index += 1) {
        const id = rows[index]?.id;
        if (id !== undefined) ids.add(id);
      }
    }
    const above = historyOpen;
    const kept = mountedForAbove.current;
    mountedForAbove.current = !aboveWaiting
      ? { frame: aboveFrame, ids, next: ids, above }
      : kept.frame !== aboveFrame
        ? { frame: aboveFrame, ids: aboveBase, next: ids, above }
        : { ...kept, next: ids, above };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- keyed on the ranges' contents (mountedRangeKey).
  }, [mountedRangeKey, rows, aboveWaiting, aboveFrame, aboveBase, historyOpen]);
  // The live line is mounted: a call's row entering beside it waits the line's roll out (conversation.css
  // `data-live-line`). A mark the render writes, not `.acpmux-scroll:has(.acpmux-row[data-row-id=...])`: a
  // `:has()` on the scroller over its whole subtree is checked again for every node a commit inserts into
  // any row, and each check restyles every element under the scroller that some `X:has(...) Y` rule names
  // (test/agent-pane-stream-composer-still.test.ts), about 1.5 ms of forced layout per tool call in a long chat.
  const liveLineMounted = mountedIndexOf(rows, mountedRanges, LIVE_THINKING) >= 0;
  // Scrolled rows only: a far held row would widen every drawn-height search (`measured`). Held rows are
  // looked up by index instead.
  useLayoutEffect(() => {
    if (!lastPlaced.current) return;
    lastPlaced.current.first = scrolledRanges[0]?.first ?? 0;
    lastPlaced.current.last = scrolledRanges.at(-1)?.last ?? 0;
    lastPlaced.current.held = heldIndices;
  });
  // Runs after publishing the committed layout and mounted range: the flow's anchor must describe the rows
  // this commit mounted, including a held row or a second range that ends the flow.
  useLayoutEffect(() => {
    const live = liveResize.current;
    if (live.flow !== undefined) {
      if (live.flowSession !== sessionId || !anchorFlow()) endFlow(true);
      else holdFlow();
      return;
    }
    if (readAfterSettle.current && !renderedFlowing.current) {
      readAfterSettle.current = false;
      readMounted();
    }
  });
  // A session can reuse row ids. Until the reset effect commits, render the new session as fresh so a
  // stale focus or range never flashes.
  const effectiveActiveRowId = sessionChanged ? rows[0]?.id : activeRowId;
  const effectiveTranscriptRange = sessionChanged ? undefined : transcriptRange;
  const selectedBounds = useMemo(() => {
    if (!effectiveTranscriptRange) return undefined;
    const anchor = rows.findIndex((row) => row.id === effectiveTranscriptRange.anchorId);
    const focus = rows.findIndex((row) => row.id === effectiveTranscriptRange.focusId);
    if (anchor < 0 || focus < 0) return undefined;
    return { first: Math.min(anchor, focus), last: Math.max(anchor, focus) };
  }, [rows, effectiveTranscriptRange]);
  const selectedRows = useMemo(() => {
    if (!selectedBounds) return new Set<number>();
    const selected = new Set<number>();
    for (let index = selectedBounds.first; index <= selectedBounds.last; index += 1) selected.add(index);
    return selected;
  }, [selectedBounds]);
  const selectedRowIds = useMemo(
    () => (selectedBounds ? rows.slice(selectedBounds.first, selectedBounds.last + 1).map((row) => row.id) : []),
    [rows, selectedBounds],
  );
  const focusRow = useCallback(
    (index: number) => {
      if (rows.length === 0) return;
      const nextIndex = Math.max(0, Math.min(rows.length - 1, index));
      const id = rows[nextIndex]!.id;
      setActiveRowId(id);
      pendingFocus.current = id;
      const node = ref.current;
      if (!node) return;
      const mounted = [...node.querySelectorAll<HTMLElement>(".acpmux-row")].find((row) => row.dataset.rowId === id);
      if (mounted) {
        focusRoute(mounted, "system", "a transcript row mounted");
        pendingFocus.current = undefined;
        return;
      }
      unlift();
      const top = layout.geometry.topAt(nextIndex);
      const maximum = Math.max(0, layout.totalHeight - node.clientHeight);
      const nextTop = Math.max(0, Math.min(maximum, top));
      const physicalTop = physicalScrollTop(node, nextTop);
      const before = node.scrollTop;
      writeScrollTop(node, physicalTop, "reveal");
      const delta = node.scrollTop - before;
      scrollPacer.current?.cancel();
      setScrollAt(node.scrollTop, delta || node.scrollTop - scrollRef.current.top);
    },
    [layout, rows, unlift],
  );
  useLayoutEffect(() => {
    const id = pendingFocus.current;
    if (!id) return;
    const node = ref.current;
    const target = [...(node?.querySelectorAll<HTMLElement>(".acpmux-row") ?? [])].find(
      (row) => row.dataset.rowId === id,
    );
    if (target) {
      // focusRow already put the row in view; End's last row is in view at the end of its ride.
      focusRoute(target, "system", "the transcript's pending focus", {
        preventScroll: true,
      });
      pendingFocus.current = undefined;
    }
  }, [range, effectiveActiveRowId]);
  const copyRows = useCallback(
    async (rowIds: string[]) => {
      // What streamed since the last draw (a thought, a running command's output) is in the rows' own
      // stores, not `rows`.
      const text = transcriptRangeText(rowsDrawnNow(rows), rowIds);
      if (text && !(await copyTextResult(text))) throw new Error("copy.failed");
    },
    [rows],
  );
  /// Jump to latest (below), for the keys that go to the end.
  const jumpToLatestRef = useRef<(focused: boolean, path?: string) => void>(() => {});
  /// A Jump to latest asked while rows end in history (canLoadNewer); runs once the newest page is in.
  const latestAfterReturn = useRef<{ focused: boolean; path: string } | undefined>(undefined);
  const rowKeyDown = useCallback(
    (index: number, event: React.KeyboardEvent<HTMLElement>) => {
      // Buttons and links own their keys. A focused row owns only navigation and copy keys, so selecting
      // prose never toggles a disclosure.
      if (event.target !== event.currentTarget) return;
      // End and Cmd-Down go to the latest message like Jump to latest; the last row takes the keys, and the
      // streaming reply is followed again.
      if (toLatestKey(event)) {
        event.preventDefault();
        setTranscriptRange(undefined);
        const lastId = rows.at(-1)?.id;
        if (lastId) {
          setActiveRowId(lastId);
          const mounted = [...(ref.current?.querySelectorAll<HTMLElement>(".acpmux-row") ?? [])].find(
            (row) => row.dataset.rowId === lastId,
          );
          if (mounted)
            focusRoute(mounted, "system", "the transcript's pending focus", {
              preventScroll: true,
            });
          else pendingFocus.current = lastId;
        }
        jumpToLatestRef.current(false, "end-key");
        return;
      }
      const move = event.key === "ArrowDown" ? 1 : event.key === "ArrowUp" ? -1 : 0;
      const jump = event.key === "Home" ? 0 : event.key === "End" ? rows.length - 1 : undefined;
      if (move || jump !== undefined) {
        event.preventDefault();
        const nextIndex = jump ?? index + move;
        const clamped = Math.max(0, Math.min(rows.length - 1, nextIndex));
        const nextId = rows[clamped]?.id;
        if (!nextId) return;
        setTranscriptRange((current) =>
          event.shiftKey
            ? {
                anchorId: current?.anchorId ?? rows[index]!.id,
                focusId: nextId,
              }
            : undefined,
        );
        focusRow(clamped);
        return;
      }
      if (event.key === "Escape") {
        if (effectiveTranscriptRange) {
          event.preventDefault();
          setTranscriptRange(undefined);
        }
        return;
      }
      if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === "c") {
        const native = window.getSelection?.();
        if (native && !native.isCollapsed) return;
        event.preventDefault();
        const rowIds = selectedRowIds.length > 0 ? selectedRowIds : [rows[index]!.id];
        void copyRows(rowIds).catch(() => undefined);
      }
    },
    [copyRows, effectiveTranscriptRange, focusRow, rows, selectedRowIds],
  );
  const rowFocus = useCallback((id: string) => setActiveRowId(id), [setActiveRowId]);
  // Keep the keyboard callback stable across transcript snapshots.
  const rowKeyDownRef = useRef(rowKeyDown);
  useInsertionEffect(() => {
    rowKeyDownRef.current = rowKeyDown;
  });
  const handleRowKeyDown = useCallback(
    (index: number, event: React.KeyboardEvent<HTMLElement>) => rowKeyDownRef.current(index, event),
    [],
  );
  // A direct scan over the bounded mounted range avoids allocating a slice on every scroll/follow
  // commit, which can fire several times per frame.
  let activeVisible = false;
  if (effectiveActiveRowId) {
    for (let index = range.first; index < range.last; index += 1) {
      if (rows[index]?.id === effectiveActiveRowId) {
        activeVisible = true;
        break;
      }
    }
  }
  const tabStopId = activeVisible ? effectiveActiveRowId : rows[range.first]?.id;
  useLayoutEffect(() => {
    const spans = mountedRanges.map(({ first, last }): MountedSpan => [
      layout.geometry.topAt(first),
      layout.geometry.topAt(last - 1) + layout.geometry.heightAt(last - 1),
    ]);
    acpmuxPerf.mounted = spans;
    // A memo hit spent no time in geometry this render.
    const freshLayout = reportedLayout.current !== measured;
    reportedLayout.current = measured;
    const freshEstimate = reportedEstimate.current !== estimated;
    reportedEstimate.current = estimated;
    const layoutMs = (freshLayout ? measured.ms : 0) + (freshEstimate ? estimated.ms : 0);
    if (acpmuxPerf.enabled && freshLayout) acpmuxPerf.addLayout(layoutMs);
    if (acpmuxPerf.enabled && renderStart > 0) {
      const now = performance.now();
      acpmuxPerf.commit(now - renderStart, layoutMs, spans, now);
    }
  });
  /// Whether the placement pass has nothing to place: the view follows the latest row and this commit moved
  /// no row nor changed the pass's other inputs. Usually a streamed chunk: the reply keeps its drawn height
  /// until the row's observer reports a new one, which runs its own pass. Nothing is recorded, so the next
  /// pass measures from the last that ran (`previousRows`, `previousLayout`) as if skipped commits were
  /// one. O(log rows).
  const unmovedPass = (): boolean => {
    const old = previousLayout.current;
    const with_ = passedWith.current;
    const view = previousViewport.current;
    const oldRows = previousRows.current;
    if (!old || !with_ || previousSession.current !== sessionId || !didOpenAtLatest.current) return false;
    if (!followingRef.current || followDeferred.current || readerUpPending.current) return false;
    // Anything in flight that the pass drives or hands over: a held or bottom-stacked fold, a ride, a jump,
    // a live resize, the turn's end, a send's window, a drain.
    if (foldAnchor.current || bottomStackFold.current || jumpTarget.current !== undefined) return false;
    if (turnEndCapture.current !== undefined || liveResize.current.flow !== undefined) return false;
    if (heightFoldPlaying()) return false;
    const now = performance.now();
    if (sends !== seenSends.current || now < sendRiseUntil.current || now < chaseDrainUntil.current) return false;
    if (view.height !== height || view.width !== width || view.dockSpace !== dockSpace || view.dockCard !== dockCard)
      return false;
    if (with_.first !== range.first || with_.room !== room || with_.lift !== lift) return false;
    if (with_.followResume !== followResume || appliedLift.current !== lift || liftedBefore.current !== lifted)
      return false;
    // The same rows at the same places: count, first and last ids, content end, and the tops of the first
    // mounted row and the last row.
    const geometry = layout.geometry;
    const was = old.geometry;
    const count = geometry.count;
    if (count === 0 || was.count !== count || rows.length !== oldRows.length) return false;
    if (rows[0]?.id !== oldRows[0]?.id || rows[count - 1]?.id !== oldRows[count - 1]?.id) return false;
    if (old.totalHeight !== layout.totalHeight || was.totalHeight !== geometry.totalHeight) return false;
    if (was.topAt(count - 1) !== geometry.topAt(count - 1) || was.heightAt(count - 1) !== geometry.heightAt(count - 1))
      return false;
    const first = Math.min(range.first, count - 1);
    if (was.topAt(first) !== geometry.topAt(first)) return false;
    if (thread.current?.hasAttribute(TURN_END_ATTR) || thread.current?.classList.contains(FLOW_CLASS)) return false;
    return !pageAway(ref.current?.ownerDocument ?? document);
  };
  // Reads `openAt` and the rest of this render as they are, run only on the inputs below.
  const anchorPass = useCommittedEvent(() => {
    // A streamed chunk that moved no row has nothing to place. Running, its scroller reads (`live`, the
    // pinned line's top) forced a relayout in every chunk's commit, ahead of the key typed.
    if (unmovedPass()) {
      // Unchanged virtual tops do not imply unchanged DOM heights: streamed content can settle before its
      // observer publishes a placement. Keep existing motion clear on this fast path.
      tailGlide.current?.refresh(thread.current, () => ref.current?.getBoundingClientRect());
      acpmuxPerf.render("transcript:anchor-skipped");
      return;
    }
    acpmuxPerf.render("transcript:anchor-pass");
    // What the pinned live line is drawn held back by, before this pass's chase moves the thread.
    notePinPass(thread.current);
    // A send whose prompt's rows came in their own commit (a loaded host draws the composer's collapse and
    // the prompt in one frame): the send's hold opens here, before the pass moves rows, so both moves play
    // as one glide (sendMoves releases it).
    if (
      sends !== seenSends.current &&
      followingRef.current &&
      jumpTarget.current === undefined &&
      thread.current &&
      transactionOn(thread.current) &&
      broughtSentPrompt(previousRows.current, rows)
    )
      threadTransaction(thread.current).expect("send");
    /// This pass is the follow chase's (last branch below): rows under a change glide, against the row the
    /// chase measured from.
    let tailGlides = false;
    let tailAnchor: string | undefined;
    const switched = previousSession.current !== sessionId;
    if (switched) {
      if (ref.current) clearScrollOrigin(ref.current);
      // One VirtualTranscript is reused across chat switches. Discard every scroll anchor from the old
      // session before placement picks the new one's openAt or latest row.
      readerUpPending.current = false;
      readerDown.current = undefined;
      previousSession.current = sessionId;
      followDeferred.current = false;
      followRequest.current = undefined;
      wheelGlide.current?.stop();
      didOpenAtLatest.current = false;
      // Another chat's count (the subagent view takes none) is not a send in this one.
      seenSends.current = sends;
      // Already cleared as the switch rendered (`sentPromptIdsForRender`): only a set left asks a render.
      if (sentPromptIds.size !== 0) setSentPromptIds(new Set());
      sentBeforeOpen.current = false;
      sendRiseUntil.current = Number.NEGATIVE_INFINITY;
      sendClockUntil.current = Number.NEGATIVE_INFINITY;
      previousLayout.current = null;
      layoutBuffers.hold(null);
      previousRows.current = rows;
      scrolledTo.current = { top: 0, atLatest: false };
      seenAnchor.current = undefined;
      heldPlace.current = undefined;
      scrollPacer.current?.cancel();
      stopJump();
      stopBottomStackFold();
      // Kept, and rendered after the open below if the commit drew elsewhere (`renderSwitchScroll`).
      scrollRef.current = { top: 0, delta: 0 };
      follow(true, "session");
    }
    const old = switched ? null : previousLayout.current;
    const oldRows = previousRows.current;
    const node = ref.current;
    // The scroller's offset and height as this pass last read or wrote them, so it never reads back after
    // writing: each such read relaid the page out, per streamed token. Undefined where a branch moved the
    // offset without keeping it here; the pass reads then.
    let passTop: number | undefined;
    let passHeight: number | undefined;
    /// The scroller's write count as `passTop` was read (`passView`).
    let passWrites: number | undefined;
    pinView.current = undefined;
    // Code that scrolled the view since the last pass wins over a held line (releaseFoldHold).
    if (old && node) releaseFoldHold(node);
    // The view stopped following with rows drawn up by the composer's growth (`lift`): that growth is room
    // now (`heldRoom`) and the offset moves by it in this frame, so nothing the reader sees moves.
    if (old && node && !following && appliedLift.current) {
      writeScrollBy(node, -appliedLift.current, "lift");
      scrolledTo.current = {
        ...scrolledTo.current,
        top: scrolledTo.current.top - appliedLift.current,
      };
      // Rows mounted for this frame read the offset too, before its scroll event.
      const moved = node.scrollTop;
      scrollPacer.current?.cancel();
      setScrollAt(moved);
    }
    // A clicked disclosure stays where it was clicked while what it opens lays out: this pass neither
    // follows the latest row nor keeps the top row, it puts the clicked line back.
    if (old && node) releaseBottomStackFold(node);
    const stack = bottomStackFold.current;
    const bottomStacking = Boolean(old && node && stack && foldAnchor.current?.toggle === stack.toggle);
    // Only a held line reads it: a pass with none (each streamed token's) never does.
    const heldFrom = !bottomStacking && old && node && foldAnchor.current ? node.scrollTop : 0;
    // Under load the click's change reaches this pass late (the row's ResizeObserver runs after layout, with
    // no pass between): the hold waits for it, then runs its span (foldAnchor.ts `notePlacement`), so a slow
    // render never finds it over and follows the latest row.
    if (old && node && foldAnchor.current)
      notePlacement(foldAnchor.current, heldRowUnplaced(foldAnchor.current.toggle));
    const folding = Boolean(!bottomStacking && old && node && foldAnchor.current && keepFold(foldAnchor.current, node));
    if (!folding && !bottomStacking) foldAnchor.current = undefined;
    if (folding && node) holdTop.current = node.scrollTop;
    if (folding && node && Math.abs(node.scrollTop - heldFrom) >= 0.5) {
      // Rows mounted for this frame read the held offset too, before its scroll event.
      const moved = node.scrollTop;
      scrollPacer.current?.cancel();
      setScrollAt(moved);
    }
    if (bottomStacking && node && stack) {
      // The body takes its final height before paint. Pin the scroller there, then play the difference on the
      // compositor. A late measure updates that same effect on its original clock: no new animation, no
      // per-frame layout/scroll loop.
      const latest = Math.max(0, layout.totalHeight - height);
      const pinned = settleFollowBottomAt(node, latest).top;
      const delta = pinned - scrollOrigin(node) - stack.beforeTop;
      const host = thread.current;
      // A control with no height fold of its own (a shell block's Show all output, a failure's Details, Raw,
      // Wrap lines) lays out in one step: the thread slides to it, as whole rows do.
      if (!stack.rows && !heightFoldInFlight(stack.row) && Math.abs(delta - stack.delta) > 0.5) {
        stack.rows = true;
        stack.row.setAttribute("data-bottom-fold", "");
      }
      // A body's own height fold: this pass, run on each of its frames before paint, already moved the
      // offset with it. Nothing else plays.
      if (host && stack.rows && Math.abs(delta - stack.delta) > 0.5) {
        if (stack.animation) {
          const effect = stack.animation.effect as KeyframeEffect;
          const progress = effect.getComputedTiming().progress;
          // The new layout moved the thread by -(delta - previousDelta). Add that displacement to the current
          // transform without restarting the animation clock.
          if (typeof progress === "number" && progress < 1) {
            stack.from += (delta - stack.delta) / (1 - progress);
            setEffectKeyframes(effect, [{ translate: `0 ${stack.from}px` }, { translate: "0 0" }]);
            // What grew late grew above the held rows: their line moves down the thread with it.
            if (stack.line !== undefined) stack.line += delta - stack.delta;
            holdUnderStack(host, stack, effect.getTiming(), stack.animation.currentTime);
          }
        } else {
          // Only what this pass added slides; what the fold's own frames moved is drawn where it is. A call
          // joining the group after its fold ended slid the whole fold again from the row's first height and the
          // row jumped back (Leo, 2026-11-06: "things clash with other things with animations going haywire").
          stack.from = delta - stack.delta;
          const frames = [{ translate: `0 ${stack.from}px` }, { translate: "0 0" }];
          const duration = foldMs(host);
          if (duration > 0) {
            const timing = { duration, easing: foldMotion.easing(host) };
            holdUnderStack(host, stack, timing);
            stack.animation = host.animate(frames, timing);
            stack.animation.onfinish = () => {
              if (bottomStackFold.current === stack) stopBottomStackFold();
            };
            stack.animation.oncancel = stack.animation.onfinish;
          } else stopBottomStackFold();
        }
      }
      // Every pass takes the offset it pinned as its base, a height fold's frames too: a late measure after
      // that fold ends slides only by what it adds.
      stack.delta = delta;
      stack.pinned = pinned;
      passTop = pinned;
      scrollPacer.current?.cancel();
      setScrollAt(pinned);
    } else if (
      folding &&
      node &&
      foldAnchor.current &&
      !bottomStackFold.current &&
      foldRoomRef.current > Math.max(rowsEndRef.current, node.clientHeight) + 1 &&
      rowsEndRef.current < node.scrollTop + node.clientHeight - 1
    ) {
      // A close a little over the end: its line held this far, and the rows now end above the view's end, so
      // holding on would leave blank room under the last row (Leo, 2026-11-07: the closed ones "didn't have
      // the wherewithal to ... remove the space at the bottom"). From here the bottom is pinned, as for a
      // close at the very bottom.
      startBottomStack(node, foldAnchor.current.toggle);
    } else if (folding && node) {
      // What opened pushed the latest row out of view, or what closed left room under it (`foldRoom`): the
      // view is the reader's now, not following, so a streaming reply grows below the view instead of being
      // followed past blank room.
      if (
        followingRef.current &&
        (node.scrollTop < layout.totalHeight - height - FOLLOW_BOTTOM_DEADBAND_PX ||
          foldRoomRef.current > rowsEndRef.current + 0.5)
      )
        follow(false);
    } else if (old && node && userScrollIntent(node).isScrollbarDragging()) {
      // The native thumb owns its offset until release; row anchoring must not write over it.
      scrollPacer.current?.cancel();
      if (Math.abs(scrollRef.current.top - node.scrollTop) > 0.5) setScrollAt(node.scrollTop, 0);
    } else if (old && node) {
      // Content that shrank under the viewport already clamped the live offset to the new end; the offset
      // recorded before this commit is where the reader was. A clamp lands exactly on the scroller's own end
      // (which rounds the layout's fractional height), so compare with that. A viewport that grew clamps at
      // the end the content had then: the room a queued prompt's card leaves (`floor`) can make the content
      // taller again in this commit.
      const live = node.scrollTop;
      const previousOrigin = scrollOrigin(node);
      // The scroller as it is now, not as last measured: a chat shown again after its workspace was away
      // (hidden, parked) draws what landed meanwhile in the first frame back, before its ResizeObserver
      // reports a size change (window or sidebar moved). The browser already clamped the offset to the new
      // box, so against the old height that read as the reader scrolling up: following stopped and the turn
      // went on under the composer behind Jump to latest, or a smaller box moved rows on the follow chase,
      // leaving a sliver at the bottom (Leo, 2026-11-11: "a new message from you seemed to come down from
      // the heavens ... a sliver of space at the bottom that the newest few lines started from the top";
      // agent-pane-reveal-in-place.test.ts). That pass is a resize: the offset is held to the box as it is,
      // nothing reads as the reader's, nothing glides. One read; this pass already laid out.
      const liveHeight = node.clientHeight;
      const unmeasured = liveHeight > 0 && Math.abs(liveHeight - height) > 0.5;
      const viewHeight = unmeasured ? liveHeight : height;
      // The browser rounds the height it clamps to, so the old end allows a pixel either way. The live extent
      // may already have shrunk and clamped the offset, so bound by it as well as the old total: the clamp
      // never reads as upward input.
      const end = Math.min(node.scrollHeight, old.totalHeight) - viewHeight;
      // The pass's read phase ends here; it knows the offset and height it reads below.
      passTop = live;
      passHeight = liveHeight;
      passWrites = scrollWrites(node);
      const recentUp = readerUpPending.current && live < scrolledTo.current.top;
      const clamped = !recentUp && live < scrolledTo.current.top - 0.5 && live >= end - 1;
      // A reader's move can reach the live offset before its scroll event. Layout changes alone never
      // release or reacquire follow; the input window only identifies this event race. A parked reader's
      // recent upward input keeps the live offset authoritative; gating on `following` reused the stale
      // acknowledged top and jumped one frame when an unseen row remeasured. When parked, only an
      // unacknowledged upward input may explain a live offset above the stored one. A click or downward
      // input also refreshes readerAt but must not turn a layout correction into a reader move.
      const inputAt = followingRef.current || readerUpPending.current ? readerAt.current : Number.NEGATIVE_INFINITY;
      // A followed view whose offset rose past the deadband, with viewport unchanged and no clamp to explain it,
      // was moved by the reader even before their input reached the page. WebKit scrolls a passive-wheel scroller
      // on its scrolling thread and delivers the wheel later; a streamed snapshot committing in between pinned
      // the reader back to the bottom (Lawrence, 2026-11-07: "scrolling up is broken"). The transcript never
      // moves its own offset up while following (overflow-anchor: none), so only a reader or code can.
      const viewport = previousViewport.current;
      const unseenReaderMove =
        followingRef.current &&
        !clamped &&
        !unmeasured &&
        jumpTarget.current === undefined &&
        viewport.height === height &&
        viewport.width === width &&
        scrolledTo.current.top - live > UNSEEN_READER_MOVE_PX;
      // A parked view whose live offset is neither the last handled one nor the last one the transcript wrote
      // or committed (`scrollRef`) was moved by someone else: a reader's scroll step whose event has not come
      // yet (scrollbar thumb, fling frame). Anchoring from the handled offset instead let a pass that measured
      // rows put the view back where the step began, so rows stood still then leapt (transcript-scroll-up MODE=drag).
      // Not the browser's own scroll anchoring: a changed row above moves the live offset before the scroll event,
      // and taking that as the reader's applied the shrink twice (transcript-jump-latest.test.tsx, Astra P2 on #26718).
      const browserAnchored = () => {
        if (!old) return false;
        const handled = scrolledTo.current.top - previousOrigin;
        const anchored = preserveScrollAnchorTop({
          oldLayout: old,
          newLayout: layout,
          oldRows,
          newRows: rows,
          liveTop: handled,
          anchorTop: handled,
        });
        return anchored !== undefined && Math.abs(anchored - (live - previousOrigin)) <= 1;
      };
      const unhandledMove =
        !followingRef.current &&
        !unmeasured &&
        Math.abs(scrolledTo.current.top - live) > 0.5 &&
        Math.abs(scrollRef.current.top - live) > 0.5 &&
        !browserAnchored();
      const nudgeBase = endNudge.current.base ?? scrolledTo.current.top;
      const readerLeft =
        !clamped &&
        (unseenReaderMove ||
          unhandledMove ||
          (performance.now() - inputAt <= READER_SCROLL_MS &&
            scrolledTo.current.top - live > 0 &&
            // A followed view still inside the follow deadband of its end is at the end: a nudge of a
            // pixel or two there (a resting finger, the trackpad's settle) is no leaving, or it turned
            // following off and the reply streamed away below (Leo, 2026-11-29: "it is too much of a
            // cue condition instead of just being a thing"; agent-pane-bottom-plain-state D).
            !(
              followingRef.current &&
              ((live >= end - FOLLOW_BOTTOM_DEADBAND_PX && !readerUpPending.current) ||
                // Measured from the followed offset where the gesture began, not the end a chunk just grew:
                // a nudge that came as a streamed row landed stays followed, while repeated slow upward steps
                // past NUDGE_AT_END_PX release follow instead of snapping back.
                (endNudge.current.up <= NUDGE_AT_END_PX && nudgeBase - live <= NUDGE_AT_END_PX + 0.5))
            )));
      if (readerLeft) follow(false);
      if (readerUpPending.current && readerLeft) readerUpPending.current = false;
      // A real wheel can move the live offset before its scroll event reaches React. Keep that movement for
      // this pass and mark the view away from the latest row, or the stored bottom offset snaps the reader back.
      // Once the event is acknowledged, layout-only corrections use the stored offset, since WebKit may already
      // include a resize adjustment in `live`.
      const top = scrollAnchorBase(live, scrolledTo.current.top, readerLeft);
      // Following is reader intent, not proximity: a token must not recapture a parked reader just because
      // the recorded offset is inside the bottom deadband.
      const atLatest = followingRef.current;
      // At the latest row also at offset 0: a new chat's first pass can overshoot on estimated heights and
      // settle back, and its reply must still be followed once it overflows (cx-ubd1y). Away from it, at the
      // first row nothing above can move it.
      if (didOpenAtLatest.current && atLatest) {
        // At the latest row: stay there as rows settle and content grows, in this pass before paint. No glide:
        // a glide held new text below the foot for its 180 ms at every chunk, and on open slid from an unpainted
        // estimated layout to the drawn one (Leo 2026-10-21: "IMMEDIATELY ... at the bottom every single time").
        const latest = Math.max(0, layout.totalHeight - viewHeight);
        // Jump to latest's glide in flight heads for the new end instead of snapping there.
        const jumping = jumpTarget.current !== undefined;
        // The shared animation reads the moving end every frame on its original clock; retargeting a native
        // smooth-scroll here restarted its easing at every measurement.
        if (jumping) jumpTarget.current = latest;
        followDeferred.current = !jumping && userScrollIntent(node).isHeld() && !followRequest.current?.();
        const settle = jumping || followDeferred.current ? undefined : settleFollowBottomAt(node, latest);
        if (settle?.moved) endNudge.current = { up: 0, at: Number.NEGATIVE_INFINITY, base: undefined };
        // Where the view is from here: the settle's landed offset, else the one this pass read.
        const viewTop = settle ? settle.top : live;
        passTop = viewTop;
        passWrites = scrollWrites(node);
        // The offset a render reads before this write's scroll event (`unplacedScroll`): a render in between
        // with the same layout drew rows at the old offset. One streamed line is nothing, but a cold open's rough
        // estimate (`roughAbove`) moves the end by thousands of px, drawing turns far above and unmounting the
        // live reply. Past a view's height the offset is committed with the write, like an anchor correction.
        if (settle?.moved && Math.abs(viewTop - scrollRef.current.top) > viewHeight) {
          scrollPacer.current?.cancel();
          setScrollAt(viewTop, scrollRef.current.delta);
        }
        // The chase below reads where the view is from here, not from the scroller it just wrote.
        pinView.current = { top: viewTop, height: liveHeight };
        const settled = jumping ? clamped : settle?.moved || clamped;
        if (settled) followTrace.set(latest);
        // The rise this pass took is eased on screen (followGlide.ts): the same rows, the reply's new line landing
        // in the room the live line keeps. Anything else (row came or went, resize, fall) moves at once.
        // In layout coordinates: the sub-pixel origin a settle keeps (scrollCoordinates.ts) also moves rows, so a
        // rise that only re-rounds the physical offset is no rise.
        const box = previousViewport.current;
        const rose = viewTop - scrollOrigin(node) - (scrolledTo.current.top - previousOrigin);
        const room = followRoom(rows, layout);
        // A resize rewraps rows, which settle to drawn heights over the next passes at the same size; that is
        // resize, not growth, so nothing glides until the view holds its size for a motion step (cx-sqj3h).
        // The bottom stack changing (composer growing or clearing, queue card leaving) rewraps no row: rows move
        // with the stack at once (the lift keeps the latest row over a growing card), and the chase goes on.
        // The composer card clearing on send gives the room back with the send's rows as one chase; only the
        // stack growing or the rest of it shrinking moves at once.
        const sendWindow = sends !== seenSends.current || performance.now() < sendRiseUntil.current;
        // Read only in a send's window: one style read per pass for at most SEND_RISE_MS.
        const sendLands = sendWindow && !(sendRiseMs(node) > 0);
        const cardCleared = dockCard < box.dockCard && box.dockSpace - dockSpace <= box.dockCard - dockCard + 0.5;
        const dockMoved = box.dockSpace !== dockSpace && !((sendWindow || cardCleared) && dockSpace < box.dockSpace);
        const now = performance.now();
        if (unmeasured || box.height !== height || box.width !== width || (!chasing && box.dockSpace !== dockSpace)) {
          resizedAt.current = now;
          stopFollowMotion();
        }
        const resizing = now - resizedAt.current < MOTION_MS.standard;
        // What came while the reader was away (chat hidden behind another workspace, held frames landing together
        // on show: shared/pageReveal.ts) or a burst of rows in one update is a load, not live: placed at once.
        // Chased or glided, rows started where drawn before the reader left and slid into a gap at the bottom
        // (Leo, 2026-11-11: "a new message from you seemed to come down from the heavens ... austin was
        // navigating between workspaces").
        const caughtUp = pageAway(node.ownerDocument) || rows.length - oldRows.length > LIVE_ROWS_PER_UPDATE;
        // The turn ending folds its work in one motion (turnEndFold.ts) from the rows as drawn, on its own frames,
        // so nothing chases or glides with it (a chase drawn back by the swap and then the fold moved rows twice).
        const turnEnding = turnEndCapture.current !== undefined || Boolean(thread.current?.hasAttribute(TURN_END_ATTR));
        // Every arm but `eased`: whatever moved the rows in view this pass (a line, new rows, the composer's room)
        // is one move of one chase (followChase.ts). A disclosure's fold, the bottom stack's fold and Jump to
        // latest move the thread on their own frames and end it.
        if (chasing) {
          // Those move rows between passes on their own frames: the chase ends and nothing is noted, so the next
          // pass measures no move from a row they moved (it drew the thread back by the ride's last step, under the card).
          // The turn ending (live line leaves for the footer, work folds above the reply) joins the chase, which lands
          // (followChase `land`: at once if within a landing frame's move, else within 50 ms at a line a frame max):
          // nothing settles on after the turn rests.
          const lineLeft = Boolean(oldRows.at(-1)?.below) && !rows.at(-1)?.below;
          // Only a live turn moves on the chase: a reply streaming, a send's rows, what a running turn brings.
          // The open's settle and an idle chat's passes (measured heights, a late read) land at once before paint.
          const tail = rows.at(-1);
          const opened = chaseOpenTail.current;
          if (opened && (sendWindow || !tail || tail.id !== opened.id || tail.version !== opened.version))
            chaseOpenTail.current = undefined;
          // The reply's last lines still revealing after the turn ended are the turn's too: they chase, so the
          // turn ending never moves rows by them at once (send-stream-motion).
          const draining = now < chaseDrainUntil.current;
          const live = (working || sendWindow || draining) && chaseOpenTail.current === undefined;
          const riding = jumping || bottomStacking || heightFoldPlaying() || turnEnding;
          // The fold plays on after the pass that ended the turn and moves rows on its frames; the chase that took
          // the reply's last lines lands on its own (stopping it moved what it held back at once).
          const foldRiding =
            turnEnding && turnEndCapture.current === undefined && !jumping && !bottomStacking && !heightFoldPlaying();
          const folding = Boolean(thread.current?.hasAttribute(TURN_END_ATTR));
          // The slim arm is the send's (Leo, 2026-11-09: "the scroll up is extremely sluggish"): the turn's end
          // still drains here on every arm, so its reply never steps at the end.
          if (folding && draining && !jumping && !bottomStacking && !heightFoldPlaying() && !resizing && !caughtUp) {
            // The fold plays and the reply's last lines still reveal: the fold takes every move but theirs (taking a
            // late one from its curve's remaining share moved the rest at once, 12 to 18 px a frame), and the chase
            // takes the reply's growth, drawn back by it, at a line a frame max. The fold reads rows over the thread
            // drawn back, so it sees only the rest.
            const reply = replyHeight(rows);
            const grew = reply && drainReply.current?.id === reply.id ? reply.height - drainReply.current.height : 0;
            drainReply.current = reply;
            chaseAnchor.current = undefined;
            const chase = followChase.current;
            if (chase && grew > 0.5) {
              chase.resume();
              // After Jump to latest the reply's lines keep to the room (chaseHeld) as while the turn runs: an
              // unbounded draw-back drew the folded line under the card.
              const held = chaseHeld.current;
              chase.shift(thread.current, -grew, held ? room : Number.POSITIVE_INFINITY, held);
              chase.land();
            }
            // The rows under the reply (the fold's turn footer) would move down by its growth at once; they glide
            // instead (tailGlide.ts), in every pass of the drain, not only the one that read the growth. The reply's
            // drawn height can grow a pass before the layout takes it (mounted-range pass), and the footer then moved
            // at once (turn-transition-jumps `tool-group`, end step: 19.2 and 32.2 px in a frame). Only a move against
            // the reply glides, so a pass where nothing moved plays nothing.
            if (reply) {
              tailGlides = true;
              tailAnchor = reply.id;
            }
          } else if (foldRiding && !resizing && !caughtUp) {
            // The fold plays on: nothing noted, and a chase still landing lands on its own.
            chaseAnchor.current = undefined;
          } else if (riding || resizing || caughtUp) {
            stopFollowMotion();
            // The turn's end rides on its fold (turnEndFold.ts) or rests where nothing moved: the reply's last lines
            // still revealing are the turn's, and chase (send-stream-motion), never moving rows at once. Its height
            // now is where they start.
            if (turnEnding && lineLeft) chaseDrainUntil.current = now + StreamReveal.finishMs;
            // Whatever the reply grew by while a ride moved the rows (Jump to latest heads for the moving end) is the
            // ride's, not the drain's to chase: the drain measures from rows as this pass leaves them (a jump landing
            // mid-fold drew the reply's whole glide back at once, 100 to 200 px under the card).
            if ((turnEnding && lineLeft) || draining) drainReply.current = replyHeight(rows);
            // A resize settles in this pass: the next pass measures from rows as they lie now (none noted, so the first
            // move after an idle resize, a prompt landing, moved at once). A ride, a fold and a jump move rows on
            // their own frames: nothing noted.
            if (!riding) chaseFollow(node, layout, rows, Number.POSITIVE_INFINITY, true);
          } else if (
            sendLands &&
            (broughtSentPrompt(oldRows, rows) ||
              (dockSpace < box.dockSpace &&
                rows.length === oldRows.length &&
                rows.at(-1)?.id === oldRows.at(-1)?.id &&
                rows.at(-1)?.version === oldRows.at(-1)?.version))
          ) {
            // A send on a 0 clock (the product's): its own rows (prompt, live line) and the room the composer gives
            // back are in place this pass, and a chase still drawing the thread back ends where it lands. Anything
            // else in the send's window (reply streaming, tool row, dock growing) moves on the chase as ever.
            stopFollowMotion();
            chaseFollow(node, layout, rows, Number.POSITIVE_INFINITY, true);
          } else if (lineLeft) {
            // What the pass also brought (the reply's next revealed line) joins the trail first, and the landing
            // takes it home with the rest at a line a frame max.
            chaseDrainUntil.current = now + StreamReveal.finishMs;
            chaseFollow(node, layout, rows, Number.POSITIVE_INFINITY, slimFollow);
            followChase.current?.land();
          } else {
            // New text lands in the room the quiet live line keeps under the reply, and at most a line under the
            // bottom stack while catching up (followGlide.ts kept it to the room and moved the rest at once). A send's
            // rows rise from behind the composer: no cap. Only passes bringing the send's own rows (`sendRows`
            // below); a reply streaming right after keeps to the room.
            const sentRows =
              (sends !== seenSends.current || now < sendRiseUntil.current) && rows.length > oldRows.length;
            // After Jump to latest what streams on keeps to the room (chaseHeld) until the reader sends, when the
            // send's rows rise from behind the composer again.
            if (sentRows) chaseHeld.current = false;
            const held = chaseHeld.current;
            // A prompt row arriving at the tail (before the live line) outside a send's window (reader's other
            // device, queued prompt sent) rises from behind the composer like a sent one: kept to a line under the
            // stack, since moving its rise at once and drawing rows down after the composer gave room back was wrong
            // (`spring`, `chunk`, `linear`). O(rows that came).
            let promptCame = false;
            for (let index = rows.length - 1; index >= Math.max(0, oldRows.length - 2) && !sentRows; index -= 1) {
              const row = rows[index]!;
              if (row.kind === "user" && !isLineRow(row) && row.id !== oldRows[index]?.id) promptCame = true;
            }
            const below = held ? room : sentRows || promptCame ? Number.POSITIVE_INFINITY : room + CHASE_UNDER_STACK_PX;
            // The reply growing with no live line under it (no room: a call-naming line, queue cards last, a view
            // drawing none) steps as before (followRoom), like base's glide; rows that come and go, the send's
            // included, still chase.
            // Only the newest row's own growth (its version moved). A pass moving rows by the bottom stack alone
            // (composer clearing on send before the turn's rows land: stepped them 46 px at once) is the send's
            // move, and a row settling to its drawn height (tool call measured shorter than estimate: stepped the
            // reply 15 px while the chase held it) is the chase's too.
            const tailOld = oldRows.at(-1);
            const tailNew = rows.at(-1);
            const grewOnly =
              rows.length === oldRows.length &&
              rows.at(-2)?.id === oldRows.at(-2)?.id &&
              (tailNew?.id !== tailOld?.id || tailNew?.version !== tailOld?.version);
            const stepped = grewOnly && !(room > 0) && !held && !cardCleared;
            // The slim arm moves every pass's rows at once, the send's own included: the sent prompt is in place in the frame after Return (Leo, 2026-11-09: "the
            // scroll up is extremely sluggish").
            // The steady arm moves a send's own rows (the prompt and the rows it brings) at once too, but not reply text landing in the send's window: a steer's next reply segment within SEND_RISE_MS moved 40.69 px in one frame, a send's first reply row 38.75 px (send-stream-motion.test.ts); those drift with the stream.
            // The turn's closing recap card (wrapUp.ts) arrives in place: with the shipped `place` entrance the pass moves rows at once. On the chase the view followed it up 109 px over 100 ms (fold-variants-record, big-claude-recap). Leo, 2026-11-22: "i think the fade in from the bottom is pretty awkward sometimes when you
            // finish chats." `open` and `hold` keep the chase.
            // O(last rows): the card lands at the tail or just above the live line.
            let recapCame = false;
            for (let index = rows.length - 1; index >= Math.max(0, rows.length - 3) && !recapCame; index -= 1) {
              const row = rows[index]!;
              if (row.kind === NEXT_STEP && !oldRows.slice(-4).some((old) => old.id === row.id)) recapCame = true;
            }
            if (recapCame && turnEndRecap(node) !== "place") recapCame = false;
            // With the send pop on, the send's own rows rise on the pop's clock in either arm (SEND-RISE, Leo, 2026-11-22: "the chat transcript above doesn't quite smoothly
            // account for things"). Pop only: off, a page's own send clock still lands at once.
            // The clock restarts when the send's first rows land (`sendRowsPending`), before `rising` reads it: otherwise rows a loaded page drew 350-600 ms after Return read the clock as spent and moved 140-175 px in one frame (agent-pane.send-rise, quick/settle).
            if (sentRows && sendRowsPending.current) {
              sendRowsPending.current = false;
              sendClockUntil.current = Math.max(
                sendClockUntil.current,
                now + Math.max(sendMotionMs(node), sendRiseMs(node)),
              );
            }
            const rising = sentRows && now < sendClockUntil.current && popRiseMs(node) > 0;
            const atOnce =
              dockMoved ||
              !live ||
              stepped ||
              recapCame ||
              (!rising &&
                (slimFollow || (followArm === "steady" && (promptCame || (sentRows && noReplyCame(oldRows, rows))))));
            // A row that came above the live line (not the reply's growth) holds back up to the trail bound while the live line glides under it (followChase CHASE_ARRIVAL_HOLD_LINES).
            // Its room often lands a pass later (measured height), so passes within ARRIVAL_PASS_MS count too.
            if (arrivedAtTail(oldRows, rows)) arrivedAt.current = now;
            const arrived = now - arrivedAt.current < ARRIVAL_PASS_MS;
            tailAnchor = chaseAnchor.current?.id;
            // A send's own rows rise on the send motion, one clock with the bubble's entrance; later rows use the arrival step.
            const sentClock = sentRows && (sends !== seenSends.current || now < sendClockUntil.current);
            chaseFollow(node, layout, rows, below, atOnce, held, arrived, sentClock && !steered);
            // In a send's window the steady arm's live line moves with the rows it chases: its own glide under a newly arrived reply segment drew it above that row for two frames
            // (turn-transition-jumps.test.ts, steer-tools).
            tailGlides =
              !atOnce && !slimFollow && followChase.current?.arm !== "instant" && !(followArm === "steady" && sentRows);
          }
        }
        // A glide holding rows back further than the room under the last row (the live line came into view to name a call) rests at once.
        if (!chasing) followGlide.current?.fit(room);
        // After a send from the latest row (this commit, or a moment ago with rows landing now), the new rows lift the thread on the send's glide, the prompt rising from behind the composer, not a one-frame jump.
        const sendRows = (sends !== seenSends.current || now < sendRiseUntil.current) && rows.length > oldRows.length;
        if (chasing) {
          // Moved above.
        } else if (
          sendRows &&
          !caughtUp &&
          !jumping &&
          !bottomStacking &&
          !resizing &&
          !heightFoldPlaying() &&
          !turnEnding &&
          rose > 0.5
        )
          followGlide.current?.sent(thread.current, rose);
        // A disclosure's height fold moves the rows on its own frames: easing them too lagged it.
        else if (
          !caughtUp &&
          !jumping &&
          !bottomStacking &&
          !resizing &&
          !heightFoldPlaying() &&
          !turnEnding &&
          rose > 0.5 &&
          rows.length === oldRows.length &&
          rows.at(-2)?.id === oldRows.at(-2)?.id
        )
          followGlide.current?.rise(thread.current, rose, room);
      } else if (top > 0 || rows[0]?.id !== oldRows[0]?.id) {
        // Away from the latest row nothing chases: the next followed pass measures from scratch.
        chaseAnchor.current = undefined;
        chaseHeld.current = false;
        // Keep the viewport's top row in place as rows above change height.
        // Arrived or left rows move indexes, so the row is found by id; at offset 0 too, when older history arrived above.
        // If older history completed the row (a turn cut at the page's edge) its id is new: use the next row that kept its anchors.
        const logicalTop = top - previousOrigin;
        const kept = heldPlace.current
          ? undefined
          : preserveScrollAnchorTop({
              oldLayout: old,
              newLayout: layout,
              oldRows,
              newRows: rows,
              liveTop: logicalTop,
              anchorTop: logicalTop,
            });
        // If the rows went from the top and none the reader saw remain (a reconnect's shorter tail, a rebuild's empty frame), hold the reader's place (`heldPlace`), not the offset clamped to the end. A row renamed in place keeps the first row.
        // Not for a rail jump that made the target's page the held window (canLoadNewer): the reader asked to leave.
        if (
          kept === undefined &&
          !heldPlace.current &&
          !canLoadNewer &&
          oldRows.length > 0 &&
          rows[0]?.id !== oldRows[0]?.id
        )
          heldPlace.current = seenAnchor.current ?? restingAnchor(logicalTop, false, old, oldRows) ?? undefined;
        const held = heldPlace.current ? heldReaderPlace(heldPlace.current, rows, layout) : undefined;
        // Found, or no older page can bring it back (history whole): the hold goes and the view stays at the oldest row, never the end.
        if (held?.found || (held && !canLoadOlder)) heldPlace.current = undefined;
        const nextTop = held ? held.top : kept;
        if (nextTop !== undefined && (clamped || held !== undefined || nextTop !== logicalTop)) {
          // Read the anchor's write back before its origin's style write (a scroll write alone leaves the page laid out); nothing after reads the scroller.
          writeScrollTop(node, nextTop, "anchor");
          passTop = node.scrollTop;
          passWrites = scrollWrites(node);
          retainScrollOrigin(node, nextTop);
          // Keep React's rendered offset in the same frame as the anchor correction, else a rounded DOM offset arrives later through scroll and can flash Jump to latest.
          // The move is the anchor's, so the reader's last move stays the lead: zeroed, a fling's next render dropped it and warm rows caught up, a deferred render of six views of rows per older page.
          scrollPacer.current?.cancel();
          setScrollAt(passTop, scrollRef.current.delta);
        }
      }
    }
    // Runs on height too: rows that fit then overflow on a height-only shrink keep the same memoized layout.
    if (!didOpenAtLatest.current && node) {
      passTop = undefined;
      passWrites = undefined;
      pinView.current = undefined;
      const latest = Math.max(0, layout.totalHeight - height);
      // Reopen a chat where the reader left it (cx-6bgzj), else at the latest message, as after a send. Only a row the pane already holds counts: a chat opens on its tail and shows what it has (Leo 2026-11-05: "you don't need to load the entire
      // thing ... Just load the recent bits and render, like, what you already have"). A row older than the tail used to hold the chat unseen while older pages loaded (cx-odzaz): seconds of blank pane on a long chat under load, and often it opened at the latest anyway.
      const at = openAt && !sentBeforeOpen.current ? rows.findIndex((row) => row.id === openAt.rowId) : -1;
      if (layout.totalHeight <= height) {
        // A tail that fits shows from the top, as before; it opens once it overflows.
      } else if (folding) {
        // A disclosure clicked in a tail that fit made it overflow: open where the reader is, the clicked line held, not at the latest row. Jumping there moved rows a frame up before the hold, or moved the thread under the clicked line (#27650, an edit's diff in a short chat).
        followTrace.set(node.scrollTop);
        follow(node.scrollTop >= latest - 1, "open");
        didOpenAtLatest.current = true;
      } else {
        const top = at < 0 ? latest : Math.min(latest, layout.geometry.topAt(at) + openAt!.offset);
        const before = node.scrollTop;
        clearScrollOrigin(node);
        // At the latest row write the end as a following view does (rounded up): floored, it rested a pixel short of a fractional end, and a switch mounting rows at the end in its first commit has no next pass.
        // Its fraction is kept so the follow pass reads the end as written.
        if (at < 0) {
          writeScrollTop(node, Math.ceil(top - 0.01), "open");
          retainScrollOrigin(node, top);
        } else writeAnchorScrollTop(node, top);
        // A send made a tail that fit overflow (Leo, 2026-11-04: "from partially empty"): the thread is drawn back by the rise and slides up on the send's glide, not one frame.
        // The send's effect runs after this pass, so a send in this commit counts.
        // On a 0 send clock (the product's) the thread is in place at once, whichever commit the prompt came in (review of #41550): no glide, no chase.
        const sentHere = sentBeforeOpen.current || sends !== seenSends.current;
        if (sentHere && at < 0 && node.scrollTop - before > 0.5 && sendRiseMs(node) > 0) {
          const sentClock = sends !== seenSends.current || performance.now() < sendClockUntil.current;
          if (chasing)
            followChase.current?.shift(
              thread.current,
              before - node.scrollTop,
              Number.POSITIVE_INFINITY,
              false,
              false,
              sentClock && !steered,
            );
          else followGlide.current?.sent(thread.current, node.scrollTop - before);
        }
        followTrace.set(node.scrollTop);
        scrollPacer.current?.cancel();
        if (switched) scrollRef.current = { top: node.scrollTop, delta: 0 };
        else setScrollAt(node.scrollTop, 0);
        follow(top >= latest - 1, "open");
        didOpenAtLatest.current = true;
        // Rows in view at open: the first move after chases from them once something new arrives (`chaseOpenTail`); a send in this commit already does.
        if (chasing && top >= latest - 1) {
          const tail = rows.at(-1);
          chaseOpenTail.current = tail && !sentHere ? { id: tail.id, version: tail.version } : undefined;
          chaseFollow(node, layout, rows);
        }
      }
    }
    // A switch's kept offset (reset, open) is rendered only where its commit drew elsewhere.
    if (switched) renderSwitchScroll();
    // The room a collapse kept follows the view's end and goes once rows reach it.
    if (node) trimFoldRoom(node);
    // The live line, the last row, holds still at the bottom against the chase while rows above grow or come (pinnedLiveLine.ts), while it stays last: a pin dropped and retaken a pass later left the line on its own glide, whose translate wins, under a reply clipped for the pin's draw (overlap). A send's rows rise with theirs and the turn's end folds them, so those release it; the reader taking the view holds it where drawn.
    const lastRow = rows.at(-1);
    const lineStays = oldRows.at(-1)?.id === LIVE_THINKING;
    // A prompt arriving over the line (a steer sent while a call runs) releases it: the prompt's rows rise with it as a send's do, and the pin retakes once they rest. Pinned, the line was held back by the prompt's whole height, which the chase brought home in a step (105 px in turn-transition-jumps steer-tools). The reply's own rows come under the pin as before.
    // Tail only: O(rows that came), never the chat's length.
    let rowsCame = false;
    for (let index = rows.length - 2; index >= Math.max(0, oldRows.length - 2); index -= 1) {
      const row = rows[index]!;
      if (row.kind === "user" && row.id !== oldRows[index]?.id) rowsCame = true;
    }
    const pinLive =
      chasing &&
      followingRef.current &&
      lineStays &&
      !rowsCame &&
      lastRow?.id === LIVE_THINKING &&
      Boolean(lastRow.below) &&
      turnEndCapture.current === undefined &&
      !thread.current?.hasAttribute(TURN_END_ATTR) &&
      // Only while the send's own motion plays (its rows rise with the line): the reply's first
      // words landing after it, still inside the 1 s window `sendRiseUntil` keeps for late rows,
      // left the line unpinned, and it jumped 30 px down and crept back (send-motion contract,
      // chromium latest message).
      !(sends !== seenSends.current || performance.now() < sendClockUntil.current);
    const carry = pinLiveLine(thread.current, pinLive, !followingRef.current);
    // The glide reads where rows lie from this placement (each frame's `top` derives from it), not every mounted row's box. Flowing rows (live resize) lie where the page puts them: read.
    const placedGeometry = layout.geometry;
    const placedRows: PlacedRows | undefined = thread.current?.classList.contains(FLOW_CLASS)
      ? undefined
      : {
          idAt: (index) => rows[index]?.id,
          indexOf: (id) => mountedIndexOf(rows, mountedRanges, id),
          topAt: (index) => THREAD_TOP + placedGeometry.topAt(index),
          heightAt: (index) => placedGeometry.heightAt(index),
          mounted: mountedRanges,
        };
    tailGlide.current?.place(
      thread.current,
      tailGlides && chasing,
      tailAnchor,
      chasing && followingRef.current,
      // A requested pin can decline a still-gliding line or stay held after the request stops: exclude only its actual owner, else the glide must keep clearing the line's path.
      pinnedLiveRow(thread.current)?.dataset.rowId,
      carry,
      placedRows,
      // The scroller's box: a row moving out of view is drawn at its place, unseen.
      () => ref.current?.getBoundingClientRect(),
    );
    refreshPinned(thread.current);
    finishCarry(thread.current, carry, (px) => {
      const style = thread.current ? getComputedStyle(thread.current) : undefined;
      const floor = cssTimeMs(style?.getPropertyValue("--agent-motion-arrive") ?? "") ?? MOTION_MS.quick;
      return {
        ms: floor > 0 ? arrivalStepMs(px, 1, floor) : 0,
        easing: ARRIVAL_EASE,
      };
    });
    // A send's hold (motionTransaction.ts `expect`): rows this pass moved at once stay drawn where the hold began; the prompt's rows landing release the shift as one motion.
    const held = thread.current && transactionOn(thread.current) ? threadTransaction(thread.current) : undefined;
    const promptLanded = held !== undefined && broughtSentPrompt(oldRows, rows);
    promptLandedRows.current = promptLanded ? rows : undefined;
    if (held?.expecting()) {
      held.settle("pass");
      if (rows.length > oldRows.length || promptLanded) held.release("send");
    }
    previousLayout.current = layout;
    // Next passes read this placement, so no estimate before them writes its arrays.
    layoutBuffers.hold(layout);
    previousRows.current = rows;
    previousViewport.current = { height, width, dockSpace, dockCard };
    passedWith.current = { first: range.first, room, lift, followResume };
    // With the composer's growth, which is room once the view stops following.
    // A hold for a vanished line is room the rows still have: it stays once scrolled up.
    heldRoom.current.room = under.next.heldRoom;
    appliedLift.current = lift;
    sendPass.current = { held: sendHeldPx, lift };
    liftedBefore.current = lifted;
    // A following view keeps the card height it began at; any other takes the card's.
    if (!lifting) cardRest.current = dockCard;
    // The room a followed view keeps (`floor` above) until rows fill it or it stops following.
    const holding = didOpenAtLatest.current && followingRef.current && floorHeight - lifted > rowsHeight;
    // Held for a sent prompt: once, until it arrives. Held only for a withdrawn one (reply working): each pass, lasting while the reply grows and ending soon after.
    const forSent = [...heldFor.current].some((id) => !withdrawn.current.has(id));
    if (holding && (!floor.current.height || !forSent)) {
      clearTimeout(floorTimer.current);
      floorTimer.current = setTimeout(
        () => {
          floorTimer.current = undefined;
          floor.current = { ...floor.current, height: 0 };
          releaseFloor();
        },
        forSent ? FLOOR_HOLD_MS : WITHDRAWN_HOLD_MS,
      );
    } else if (!holding && floorTimer.current !== undefined) {
      // Clear only a waiting timer: every pass of a scrolled-up reader came here, a native call per frame for nothing.
      clearTimeout(floorTimer.current);
      floorTimer.current = undefined;
    }
    floor.current = {
      height: holding ? floorHeight : 0,
      width,
      sessionId,
      rows: measured.layout.totalHeight,
    };
    if (!holding && !queueLeft.current) heldFor.current.clear();
    if (node && passTop !== undefined && passHeight !== undefined && passWrites !== undefined) {
      const view = { node, top: passTop, height: passHeight, writes: passWrites };
      passView.current = view;
      requestAnimationFrame(() => {
        if (passView.current === view) passView.current = undefined;
      });
    } else passView.current = undefined;
    if (node && (passHeight ?? node.clientHeight) > 0 && height > 0 && didOpenAtLatest.current) {
      const settledTop = passTop ?? node.scrollTop;
      scrolledTo.current = { top: settledTop, atLatest: followingRef.current };
      // While the reader's place is held, it is the place to reopen at, not where the view waits.
      seenAnchor.current =
        heldPlace.current ?? restingAnchor(settledTop - scrollOrigin(node), scrolledTo.current.atLatest, layout, rows);
    }
    followTrace.update(node, layout.totalHeight, scrolledTo.current.atLatest);
    pinView.current = undefined;
    // The minimap's band reads the offset this pass settled on (`scrolledTo`, if this pass took it).
    minimapPlaced.current?.(
      node && (passHeight ?? node.clientHeight) > 0 && height > 0 && didOpenAtLatest.current
        ? scrolledTo.current.top - scrollOrigin(node)
        : undefined,
    );
  });
  // openAt is read once, at the first open.
  useLayoutEffect(
    () => anchorPass(),
    [anchorPass, layout, rows, range.first, height, width, dockSpace, room, lift, sessionId, followResume],
  );
  // The turn that just ended folds from the rows drawn then to the rows placed now (turnEndFold.ts).
  useLayoutEffect(() => {
    const capture = turnEndCapture.current;
    if (!capture) return;
    turnEndCapture.current = undefined;
    const host = thread.current;
    if (!host) return;
    settleTurnEnd(host, turnEnd.current);
    // The fold alone moves rows from where they were drawn. The followed view's motion (followGlide.ts, followChase.ts) drew the thread on its own curve under the fold's rows: the sum made a reply rise past its place and drop back (3 to 13 px, agent-pane-stream-jitter). Where it drew them is already in the rows' starts. A reader who took the view keeps the thread where the held chase drew it.
    if (followingRef.current) stopFollowMotion();
    // The tail glide's held translates and clips end either way: where they drew the rows is in the
    // fold's starts too, and the fold plays its own clip from what each row drew. A held clip left on
    // under it applied again once the fold ended, hiding the reply's last lines with nothing under
    // them, until some later pass let it go (review of cmux#41034: a paused 40 px clip after
    // `settleTurnEnd`, the reader scrolled up mid-glide with the live line still in view).
    else tailGlide.current?.stop();
    turnEnd.current = playTurnEnd(host, capture, sessionId, ref.current);
    // Its end re-reads and places the mounted rows (`settleMotion`; a microtask, since the end can come from a commit's layout effect where no render may run).
    if (turnEnd.current) turnEnd.current.ended = queueSettle;
    // The reply's last lines still revealing after the turn ended chase during the fold: the chase reads the fold's move per frame and keeps the two within the fold's bound (followChase `alongside`), so rows move as one motion, not a sum.
    followChase.current?.alongside(turnEnd.current?.animations);
  }, [rows, sessionId, stopFollowMotion, queueSettle]);
  // Detector for a reply the chat holds but does not paint, for a turn this page saw end (conversation/replyJudge.ts).
  useEndedReplyCheck({
    rows,
    sessionId,
    working,
    loading,
    dockSpace,
    scroller: ref,
    host: thread,
    follow: scrolledTo,
  });
  // Another chat shown, or the transcript unmounting: a playing fold ends at once.
  useLayoutEffect(
    () => () => {
      settleTurnEnd(thread.current, turnEnd.current);
      turnEnd.current = undefined;
    },
    [sessionId],
  );
  // A fold copy no playing fold owns goes at the next commit (turnFold.ts `sweepFoldCopies`) and is flicker-logged: each fold removes its own copies at its end, so one found here was left behind. O(1) while the thread holds no copy (recorded where they go in).
  useLayoutEffect(() => {
    const end = turnEnd.current;
    const fold = turnFold.current;
    const foldActive = fold !== undefined && fold.until > 0;
    const taken = sweepFoldCopies(
      thread.current,
      (copy) => (end?.done !== true && end?.copies.has(copy) === true) || (foldActive && foldGhosts.current.has(copy)),
    );
    if (!foldActive && foldGhosts.current.size > 0) {
      for (const ghost of foldGhosts.current) ghost.remove();
      foldGhosts.current.clear();
    }
    if (taken > 0) noteFoldCopyOrphan(taken, end === undefined ? "none" : end.done ? "settled" : "running");
  });
  // What this pass gave the room of the tray's open list (`trayHold`), and the rows it measured.
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- runs after every commit on purpose (it stores what this pass gave the room); its one setState call is guarded by the compare with noticeBase.
  useLayoutEffect(() => {
    const next = under.next.bases;
    tailBase.current = under.next.tail;
    foldBase.current = next.tray;
    cardBase.current = next.card;
    if (following || dockSpace <= 0) {
      noticeBaseRef.current = next.notice;
      if (noticeBaseRef.current !== noticeBase) setNoticeBase(noticeBaseRef.current);
    }
    rowsSeen.current = measured.layout.totalHeight - (measured.layout.origin ?? 0);
    if (under.next.trayTaken) trayToggled.current = false;
  });
  // Blank room a hold keeps under the last row (`heldBlank`: rows the running turn drew shorter, a tray
  // line or notice that left) goes once rows and stack are still for HELD_ROOM_QUIET_MS, in one glide on
  // the fold's clock: rows ease down to rest over the stack, as a collapse at the end does. Growth inside
  // the window fills it first, so a swap that comes back moves nothing (issue 66758). Kept for the turn,
  // it grew in steps while the turn waited and other sessions' messages came and were taken (Leo,
  // 2026-11-30: "there's a super awkward jumpy increase in bottom space in these situtaions it just keeps
  // making extraneous space"). The reader's held input waits; scrolled up, nothing goes.
  const blank = following && !sessionSwitched ? heldBlank(under) : 0;
  const giveHeldRoomBack = useStableCallback(() => {
    const node = ref.current;
    const rows = thread.current;
    if (!node || !rows || !followingRef.current || jumpTarget.current !== undefined) return;
    if (userScrollIntent(node).isHeld()) {
      heldRoomTimer.current = setTimeout(giveHeldRoomBack, HELD_ROOM_QUIET_MS);
      return;
    }
    const before = rows.getBoundingClientRect().top;
    if (tailBase.current) tailBase.current = { ...tailBase.current, hold: 0 };
    if (foldBase.current > dockTrayRef.current) foldBase.current = dockTrayRef.current;
    const noticeLeft = noticeBaseRef.current > dockNoticeRef.current;
    if (noticeLeft) noticeBaseRef.current = dockNoticeRef.current;
    flushSync(() => {
      if (noticeLeft) setNoticeBase(dockNoticeRef.current);
      roomTaken();
    });
    const delta = before - rows.getBoundingClientRect().top;
    if (Math.abs(delta) < 0.5 || !(foldMs(rows) > 0)) return;
    if (transactionOn(rows)) {
      threadTransaction(rows).move(delta, "held-room");
      return;
    }
    rows.animate([{ translate: `0 ${delta}px` }, { translate: "0 0" }], {
      duration: foldMs(rows),
      easing: foldMotion.easing(rows),
      composite: "add",
    });
  });
  const heldRoomTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  useEffect(() => {
    if (blank <= 0.5) return;
    heldRoomTimer.current = setTimeout(giveHeldRoomBack, HELD_ROOM_QUIET_MS);
    return () => clearTimeout(heldRoomTimer.current);
  }, [blank, measured, dockSpace, dockTray, dockNotice, giveHeldRoomBack]);
  // Reader's wheel down at the end over a tray list opened on it: the room under the last row takes the list now, below the view, and the wheel scrolls into it (the view follows again at the end), so rows under the list are a scroll away, not a fold.
  useEffect(() => {
    const node = ref.current;
    if (!node) return;
    const giveTrayRoom = (event: WheelEvent) => {
      if (
        event.deltaY <= 0 ||
        !followingRef.current ||
        (dockTrayRef.current - foldBase.current <= 0.5 && dockCardRef.current - cardBase.current <= 0.5)
      )
        return;
      foldBase.current = dockTrayRef.current;
      cardBase.current = dockCardRef.current;
      trayToggled.current = false;
      // Room the reader came back down to stays under the list (`heldRoom.reader`).
      heldRoom.current.room = Math.max(dockRoomRef.current, heldRoom.current.reader.kept?.room ?? 0);
      flushSync(() => {
        followRef.current(false);
        roomTaken();
      });
    };
    node.addEventListener("wheel", giveTrayRoom, { passive: true });
    return () => node.removeEventListener("wheel", giveTrayRoom);
  }, []);
  // A toggled "Worked for" plays when its rows are placed again (watchTurnFold, started at the toggle), not every render. A render only checks in O(1) whether the fold is over or another chat shows, so nothing stays drawn over new rows.
  useLayoutEffect(() => {
    const fold = turnFold.current;
    if (!fold || (performance.now() <= fold.until && fold.sessionId === sessionId)) return;
    settleTurnFold(thread.current, fold, foldGhosts.current);
    turnFold.current = undefined;
  });
  // Unmounted or hidden: the playing fold stops, releases its rows and copies (a Cloud chat page
  // stays alive/frozen rather than being released when hidden, so a fold must not freeze with ghosts
  // still in the thread).
  useEffect(() => {
    const host = thread.current;
    const ghosts = foldGhosts.current;
    const doc = host?.ownerDocument ?? document;
    const onVisibility = () => {
      if (doc.visibilityState !== "hidden") return;
      if (turnFold.current) {
        settleTurnFold(thread.current, turnFold.current, ghosts);
        turnFold.current = undefined;
      }
      if (ghosts.size > 0) {
        for (const ghost of ghosts) ghost.remove();
        ghosts.clear();
      }
    };
    doc.addEventListener("visibilitychange", onVisibility);
    return () => {
      doc.removeEventListener("visibilitychange", onVisibility);
      settleTurnFold(host, turnFold.current, ghosts);
      turnFold.current = undefined;
      for (const ghost of ghosts) ghost.remove();
      ghosts.clear();
    };
  }, []);
  // After each commit, before paint: a placement under a disclosure plays its rows from where they
  // were drawn (O(mounted rows under the toggle), only while the flip's clock runs). Folds that move
  // rows themselves (turnFold.ts, turnEndFold.ts) land the flip at once, so no row plays two motions.
  useLayoutEffect(() => {
    const flip = rowFlip.current;
    if (!flip) return;
    if (!turnFold.current && !turnEnd.current && playRowFlip(flip, performance.now())) return;
    endRowFlip(flip);
    if (rowFlip.current === flip) rowFlip.current = undefined;
  });
  // Read at the click, so the callback is stable across snapshots (rows compare it).
  const foldInputs = useRef({ layout, expanded, sessionId });
  foldInputs.current = { layout, expanded, sessionId };
  /// The reader's toggle of a row that opens/closes other rows ("Worked for", a subagent group):
  /// motion starts from the rows as drawn now (turnFold.ts), then the pane toggles it.
  const toggleRow = useCallback(
    (id: string) => {
      const node = ref.current;
      const shown = rowsRef.current;
      const host = thread.current;
      settleTurnFold(host, turnFold.current, foldGhosts.current);
      // This fold moves the rows itself: the list's flip, read at the click's capture (`declareFold`), lands first.
      endRowFlip(rowFlip.current);
      rowFlip.current = undefined;
      // A turn's end still folding lands first, so the reader's fold starts from the drawn rows.
      settleTurnEnd(host, turnEnd.current);
      turnEnd.current = undefined;
      // At the very bottom (`beginBottomStackFold`, from this click) whole rows come or go: the thread
      // slides to their layout and a body in the row settles at once.
      const stack = bottomStackFold.current;
      if (stack) {
        stack.rows = true;
        stack.row.setAttribute("data-bottom-fold", "");
      }
      // The clicked line: its open state, and the other keys a joined run's line is open under.
      const clicked = shown.find((row) => row.id === id);
      const fold =
        node && !stack
          ? startTurnFold(
              host,
              id,
              !(clicked?.foldOpen ?? foldInputs.current.expanded.has(id)),
              {
                count: shown.length,
                idAt: (index) => shown[index]?.id,
                geometry: foldInputs.current.layout.geometry,
              },
              foldInputs.current.sessionId,
            )
          : undefined;
      turnFold.current = fold;
      // Rows as placed by the latest render, read when a pass runs.
      const read = () => {
        const placed = rowsRef.current;
        const { layout, sessionId } = foldInputs.current;
        return {
          placed: {
            count: placed.length,
            idAt: (index: number) => placed[index]?.id,
            geometry: layout.geometry,
          },
          sessionId,
        };
      };
      if (fold && host)
        watchTurnFold(fold, host, read, foldGhosts.current, () => {
          if (turnFold.current === fold) turnFold.current = undefined;
          // The fold measured nothing while sliding: rows are read and placed again at their drawn heights
          // (`settleMotion`; microtask, since the end can come from a commit's layout effect where no render may run).
          queueSettle();
        });
      onToggleActivity(id, foldCovers(clicked));
    },
    [onToggleActivity, queueSettle],
  );
  // Commit before this frame paints; deferring to the next animation frame left the edge blank.
  // The page picks adaptive rendering; the host supplies and applies the display interval.
  const renderRate = useMemo(() => new AdaptiveRenderRate(), []);
  const pacing = useMemo(
    // Read only (a guest), the owner's host takes no pacing reports.
    () =>
      new ScrollPacing((intervals) => {
        if (!readOnly) void reportScrollPacing(intervals, callNative, renderRate);
      }),
    [renderRate, readOnly],
  );
  useEffect(() => () => pacing.stop(), [pacing]);
  // Find in Chat: a new current match scrolls its row in (maybe unmounted), then the match itself once
  // drawn; every commit repaints highlights over mounted rows.
  const findQuery = find?.open ? find.query : "";
  const findTarget = find?.matches[find.active];
  const findTargetRowId = findTarget?.rowId;
  const findTargetOccurrence = findTarget?.occurrence;
  // Find matches the chat's rows; the transcript draws a match's row (or its copy in an open fold)
  // once its fold is open.
  const findIndex =
    findTargetRowId !== undefined ? findRowIndex(rows, findTargetRowId, rowHolds({ needle: findQuery })) : -1;
  const drawnId = rows[findIndex]?.id;
  const drawnCard = Boolean(rows[findIndex]?.ended);
  // Pending and delivered notice batches keep the matched member for disclosure and highlighting.
  const matchRowId = findMemberRowId(rows[findIndex], findTargetRowId);
  const inGroup = matchRowId !== undefined;
  const paintedId = matchRowId ?? drawnId;
  const revealing = useRef<string | undefined>(undefined);
  const targetKey =
    findTargetRowId !== undefined && findTargetOccurrence !== undefined && findQuery && drawnId !== undefined
      ? `${paintedId}:${drawnId}:${drawnCard}:${findTargetOccurrence}:${findQuery}`
      : undefined;
  // A group or call opening to show the match asks for a render, so highlights and scroll see its text.
  const [revealed, setRevealed] = useState(0);
  // Keyed on what it names, not the match object (new on each update while Find is open), which
  // would reopen every group the reader closed.
  const findReveal = useMemo(
    () =>
      drawnId !== undefined && findQuery
        ? {
            rowId: drawnId,
            card: drawnCard,
            needle: foldFind(findQuery),
            repaint: () => setRevealed((count) => count + 1),
            ...(matchRowId !== undefined ? { matchRowId } : {}),
          }
        : undefined,
    [drawnId, drawnCard, findQuery, matchRowId],
  );
  // Find chooses the reader's new place: drop previous scroll owners synchronously; closing Find, a
  // query edit or a measurement must never restore the old place.
  const findMoved = useCallback(
    (node: HTMLDivElement) => {
      stopJump();
      stopScroll(node);
      stopBottomStackFold();
      foldAnchor.current = undefined;
      scrollPacer.current?.cancel();
      const top = node.scrollTop;
      const { layout: placed, rows: shown } = latestLayout.current;
      // A selected Find match is an explicit opening place even if the initial transcript fit the
      // viewport. Complete the handoff now so the first later overflow keeps this place instead of
      // running the unopened-chat path to the latest row.
      if (!didOpenAtLatest.current) {
        didOpenAtLatest.current = true;
      }
      scrolledTo.current = { top, atLatest: false };
      seenAnchor.current = restingAnchor(top, false, placed, shown);
      scrollRef.current = { top, delta: top - scrollRef.current.top };
      setScroll(scrollRef.current);
      followRef.current(false);
      if (onAnchorRef.current) {
        clearTimeout(anchorTimer.current);
        anchorTimer.current = setTimeout(() => reportAnchorRef.current(), SCROLL_ANCHOR_SETTLE_MS);
      }
    },
    [stopBottomStackFold, stopJump],
  );
  // The current match's reveal window: 0 until it starts, then the window's number.
  const revealWindow = useRef(0);
  const revealWindows = useRef(0);
  const findRequest = useRef<(() => boolean) | undefined>(undefined);
  const findFrame = useRef<number | undefined>(undefined);
  /// A row put a third down the view from code stays there through a fling's momentum (holdMomentum),
  /// read by id from the latest layout so a page landing above moves it too.
  const holdRowThird = (node: HTMLDivElement, rowId: string) => {
    const hint = { current: -1 };
    holdMomentum(node, () => {
      const { layout: placed, rows: shown } = latestLayout.current;
      const index = indexOfRow(shown, rowId, hint);
      return index < 0
        ? node.scrollTop
        : physicalScrollTop(node, Math.max(0, placed.geometry.topAt(index) - node.clientHeight / 3));
    });
  };
  useLayoutEffect(() => {
    findRequest.current = ref.current ? userScrollIntent(ref.current).request() : undefined;
  }, [findTargetRowId, findTargetOccurrence, findQuery]);
  const findTargetMoves = useCommittedEvent(() => {
    revealing.current = targetKey;
    revealWindow.current = 0;
    const node = ref.current;
    if (!node || !findTarget || !targetKey || !findRequest.current?.()) return;
    const top = layout.geometry.topAt(findIndex);
    const bottom = top + layout.geometry.heightAt(findIndex);
    // In view where drawn (`lift` from its place while rows follow a grown composer).
    const drawn = layoutScrollTop(node) - liftRef.current;
    if (top >= drawn && bottom <= drawn + node.clientHeight - topInsetRef.current - dockSpaceRef.current) {
      findMoved(node);
      return;
    }
    unlift();
    writeScrollTop(node, physicalScrollTop(node, Math.max(0, top - node.clientHeight / 3)), "find");
    holdRowThird(node, rows[findIndex]!.id);
    findMoved(node);
  });
  // Only a new target scrolls, not a layout change.
  useLayoutEffect(() => findTargetMoves(), [findTargetMoves, targetKey]);
  // A row named by the running line's count scrolls in once drawn (its fold may open first), like a Find match.
  const revealIndex = reveal ? findRowIndex(rows, reveal.rowId, rowHolds({ toolId: reveal.toolId })) : -1;
  const revealKey = reveal?.key;
  const revealDrawn = revealIndex >= 0;
  // One reveal per key, once its row is drawn.
  const countReveal = useHeldPer(`${revealKey}:${revealDrawn}`, () =>
    reveal && revealDrawn
      ? {
          rowId: rows[revealIndex]!.id,
          card: false,
          needle: "",
          toolId: reveal.toolId,
          repaint: () => {},
        }
      : undefined,
  );
  const rowRequest = useRef<(() => boolean) | undefined>(undefined);
  useLayoutEffect(() => {
    rowRequest.current = ref.current ? userScrollIntent(ref.current).request() : undefined;
  }, [reveal?.key]);
  const revealMoves = useCommittedEvent(() => {
    const node = ref.current;
    if (!node || revealIndex < 0 || !rowRequest.current?.()) return;
    if (reveal?.land && !followingRef.current) return;
    const top = layout.geometry.topAt(revealIndex);
    const bottom = top + layout.geometry.heightAt(revealIndex);
    // In view where drawn (`lift` from its place while rows follow a grown composer).
    const drawn = layoutScrollTop(node) - liftRef.current;
    if (top >= drawn && bottom <= drawn + node.clientHeight - topInsetRef.current - dockSpaceRef.current) return;
    unlift();
    // The reader asked for this row: stop following the reply, or the run opening below would pull back to the latest line.
    const next = Math.max(0, top - node.clientHeight / 3);
    stopJump();
    writeScrollTop(node, physicalScrollTop(node, next), "reveal");
    holdRowThird(node, rows[revealIndex]!.id);
    scrolledTo.current = { top: node.scrollTop, atLatest: false };
    follow(false);
  });
  // Only a new reveal scrolls, not a layout change.
  useLayoutEffect(() => revealMoves(), [revealMoves, revealKey, revealDrawn]);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    if (!findQuery) return clearFindHighlights();
    const current = paintFindHighlights(
      node,
      findQuery,
      findTargetRowId !== undefined && findTargetOccurrence !== undefined && drawnId !== undefined
        ? {
            rowId: paintedId!,
            card: inGroup ? false : drawnCard,
            occurrence: findTargetOccurrence,
          }
        : undefined,
    );
    if (!current || revealing.current !== targetKey || !findRequest.current?.()) return;
    // A match in a closed group is drawn before the group opens (no size) and moves as opened parts and
    // rows above measure, so it is kept in view briefly once drawn.
    if (!revealWindow.current) {
      const opened = (revealWindow.current = ++revealWindows.current);
      const start = performance.now();
      let frames = 0;
      const nextFrame = () => (frames += 1);
      let still = 0;
      let placed: number | undefined;
      const tick = () => {
        if (revealWindow.current !== opened) return;
        // The reader's own scroll, click or key ends the hold: the match is theirs to leave.
        if (!findRequest.current?.()) {
          revealing.current = undefined;
          return;
        }
        // The match's place in the transcript content: it moves while what's above measures, and a move
        // with no render (a block that grew) is brought back here, not only on commit.
        const range = findActiveRange();
        if (range && range.getBoundingClientRect().height > 0) {
          scrollRangeInBoxes(node, range);
          const before = node.scrollTop;
          scrollRangeIn(node, range, dockSpaceRef.current);
          if (node.scrollTop !== before) findMoved(node);
        }
        const at = findMatchOffset(node);
        still = at !== undefined && placed !== undefined && Math.abs(at - placed) < 0.5 ? still + 1 : 0;
        placed = at;
        const elapsed = performance.now() - start;
        const settled = frames >= FIND_REVEAL_FRAMES && elapsed >= FIND_REVEAL_MS && still >= FIND_REVEAL_STILL_FRAMES;
        if (settled || nextFrame() >= FIND_REVEAL_MAX_FRAMES) revealing.current = undefined;
        else findFrame.current = requestAnimationFrame(tick);
      };
      findFrame.current = requestAnimationFrame(tick);
    }
    if (current.getBoundingClientRect().height === 0) return;
    // Inner scrollers first (a command's output scrolls on its own), then the transcript.
    scrollRangeInBoxes(node, current);
    const before = node.scrollTop;
    scrollRangeIn(node, current, dockSpaceRef.current);
    if (node.scrollTop !== before) findMoved(node);
    // Rows are immutable snapshots, so their identity changes when streamed text or a revealed
    // fold changes. The mounted-range signature catches virtualization entering/leaving rows.
  }, [
    drawnCard,
    drawnId,
    findQuery,
    findTargetOccurrence,
    findMoved,
    findTargetRowId,
    inGroup,
    mountedRangeKey,
    paintedId,
    revealed,
    rows,
    targetKey,
  ]);
  useEffect(() => clearFindHighlights, []);
  // Where the view rests once a scroll settles; the latest message is null.
  const reportedAnchor = useRef<string | undefined>(undefined);
  const anchorTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const latestLayout = useRef({ layout, rows });
  latestLayout.current = { layout, rows };
  // The stack outside the scroller (`stackOutside`): composer growth resizes the viewport after a
  // forced layout may have clamped the offset to a shorter end. While following, the end goes back on
  // the last row here, before paint, so the bottom edge holds every frame. Scrolled up, nothing writes.
  holdEndRef.current = (node) => {
    if (!followingRef.current || jumpTarget.current !== undefined || foldAnchor.current) return;
    const latest = Math.max(0, latestLayout.current.layout.totalHeight - node.clientHeight);
    const { top } = settleFollowBottomAt(node, latest);
    scrolledTo.current = { top, atLatest: true };
  };
  /// Releases the room above the loaded rows when they are a tail shorter than the view and the view is
  /// within a viewport of their top with no page there yet (`roomGone` above). Runs after each
  /// placement and on every scroll event.
  ///
  /// Rows that fill the view keep the room: the reader stops at the loaded top (`handleScroll`) until
  /// the page lands. Releasing there made the room return whole (the estimated height) at each page:
  /// the thumb leapt top to bottom and back, and the on-screen row jumped up to a viewport (Leo,
  /// 2026-11-15: "this is super wack the way we're scrolling up
  /// infinitely :("; test/transcript-older-pages-anchor.test.ts).
  const giveRoomNearTop = () => {
    const node = ref.current;
    // Room that only keeps a short first page at the view's foot is no history to give up.
    const room = footRoom.current > 0.5 ? 0 : (layout.origin ?? 0);
    const first = rows[0];
    if (!node || !first || !canLoadOlder || room <= 0.5 || !didOpenAtLatest.current) return;
    // Rows that fill the view keep the room, read from the placed layout and measured box before the
    // scroller: its size read lays out a streamed reply's commit once per chunk, at a cost growing with
    // mounted rows (bench/chat-100k-flat.bench.ts, grown xN streaming).
    if (height > 0 && layout.totalHeight - room >= height * OLDER_KEEP_ROOM_VIEWPORTS) return;
    if (node.clientHeight === 0) return;
    if (userScrollIntent(node).isScrollbarDragging()) return;
    if (node.scrollHeight - room >= node.clientHeight * OLDER_KEEP_ROOM_VIEWPORTS) return;
    if (layoutScrollTop(node) - room >= node.clientHeight * OLDER_LATE_VIEWPORTS) return;
    // A tail shorter than the view stays at its foot: the room left is what lies between the view's top
    // and the rows, so nothing scrolls (read from the scroller, whose height includes thread padding).
    const next = Math.max(0, Math.floor(room - Math.max(0, node.scrollHeight - node.clientHeight)));
    if (next >= room - 0.5) return;
    setRoomGone({
      sessionId,
      firstId: first.id,
      room: next,
      end: next + measured.layout.totalHeight - room,
    });
  };
  // After the placement pass: its offset is what this reads, and the state it sets renders again before paint.
  useLayoutEffect(giveRoomNearTop);
  useEffect(() => () => clearTimeout(anchorTimer.current), []);
  // A report that came due while the pane was hidden, sent once it has a viewport.
  const anchorDeferred = useRef(false);
  useEffect(() => {
    clearTimeout(anchorTimer.current);
    anchorTimer.current = undefined;
    anchorDeferred.current = false;
    reportedAnchor.current = undefined;
  }, [sessionId]);
  const onAnchorRef = useRef(onAnchor);
  onAnchorRef.current = onAnchor;
  // WEB-SWAP: the transcript reopens at its reported place (`chat.scrollAnchor`), so a web update's
  // reload waits only for a report still due (pages/shared/webSwap.ts). A hidden pane reports the
  // last-seen place (below), so it never holds the swap.
  useEffect(
    () =>
      holdWebSwap(() => (onAnchorRef.current && anchorTimer.current !== undefined ? "transcript.place-unsaved" : null)),
    [],
  );
  /// Where the reader rests now; undefined before the chat opens (its offset isn't the reader's) and
  /// while hidden with no place seen. `deferred`: hidden, so it is the last-seen place.
  /// `rowEvenAtLatest`: report the top row even at the latest message (following stopped on a key, the
  /// scroll comes next), so the place reads as not the latest.
  const anchorHere = (rowEvenAtLatest = false): { anchor: ScrollAnchor | null; deferred: boolean } | undefined => {
    const node = ref.current;
    if (!node || !didOpenAtLatest.current) return undefined;
    // A hidden pane (Home shown instead) has no viewport: nothing it reads is where the reader is.
    const deferred = node.clientHeight === 0;
    // Meanwhile it keeps where the reader last saw it (as `pane.wakeState` does).
    if (deferred) return seenAnchor.current === undefined ? undefined : { anchor: seenAnchor.current, deferred };
    const { layout: placed, rows: shown } = latestLayout.current;
    const logicalTop = layoutScrollTop(node);
    const index = visibleLayoutRange(placed, logicalTop, 0, 0).first;
    const row = shown[index];
    const anchor: ScrollAnchor | null =
      (scrolledTo.current.atLatest && !rowEvenAtLatest) || !row
        ? null
        : { rowId: row.id, offset: logicalTop - placed.geometry.topAt(index) };
    return { anchor, deferred };
  };
  /// `followingNow`: following just started (true) or stopped (false), reported to `onFollowingAnchor`
  /// at once, apart from the settled report below.
  const reportAnchor = (followingNow?: boolean) => {
    if (followingNow !== undefined) {
      const here = anchorHere(!followingNow);
      if (here) onFollowingAnchor?.(followingNow ? null : here.anchor);
      return;
    }
    anchorTimer.current = undefined;
    const node = ref.current;
    if (!node || !onAnchor || !didOpenAtLatest.current) return;
    anchorDeferred.current = node.clientHeight === 0;
    // The report comes again once a hidden pane shows.
    const here = anchorHere();
    if (!here) return;
    const { anchor } = here;
    const key = JSON.stringify(anchor);
    if (key === reportedAnchor.current) return;
    reportedAnchor.current = key;
    onAnchor(anchor);
  };
  // Find's stable callback reports through the latest sink, even if it appeared after mount.
  const reportAnchorRef = useRef(reportAnchor);
  reportAnchorRef.current = reportAnchor;
  useEffect(() => {
    if (height > 0 && anchorDeferred.current) reportAnchor();
  });
  // A page about to let go (pane.wakeState) is hidden with no viewport, so its place is where the
  // reader last saw it.
  useEffect(() => {
    if (!anchorNow) return;
    fillRef(anchorNow, () => seenAnchor.current);
    return () => fillRef(anchorNow, undefined);
  }, [anchorNow]);
  useEffect(() => {
    if (!inViewNow) return;
    fillRef(inViewNow, () => {
      const node = ref.current;
      if (!node || followingRef.current || node.clientHeight === 0) return null;
      const { layout: placed, rows: shown } = latestLayout.current;
      const view = visibleLayoutRange(placed, layoutScrollTop(node), node.clientHeight, 0);
      return shown.slice(view.first, view.last).map((row) => row.id);
    });
    return () => fillRef(inViewNow, undefined);
  }, [inViewNow]);
  // The send's motion tokens, read in a quiet moment ahead of the send: read in its commit they each
  // recalculated page style (13.5 ms of a 99 ms Enter at 2,001 rows,
  // cmuxterm-hq docs/findings/2026-11-23-agent-pane-send-paint.md). motionTokens.ts keeps them per page and theme.
  useEffect(() => {
    const stops = [ref.current, thread.current]
      .filter((node): node is HTMLDivElement => node !== null)
      .map((node) => warmMotionTokens(node, SEND_MOTION_TOKENS));
    // The motion gate's own read (motionMode, on the root).
    const root = ref.current?.ownerDocument.documentElement;
    if (root) stops.push(warmMotionTokens(root, ["--agent-motion-in", "--cmux-motion-stream"]));
    return () => stops.forEach((stop) => stop());
  }, []);
  // The reader sent a prompt: before paint the view goes to the latest message, even scrolled up, and
  // follows the prompt's row and reply in (Leo 2026-10-21). Only a reader's scroll up lets go.
  const sendMoves = useCommittedEvent(() => {
    if (sends === seenSends.current) return;
    seenSends.current = sends;
    // The send's ride and its rows are the motion the full rate is for: never cap it.
    renderRate.sent(performance.now());
    // The reader acted: the pinned Jump up mark goes, an idle stretch starts at the prompt's row once it
    // comes, and a Jump up way back goes with the ride to the latest (jumpUp.ts).
    if (jumpButton) dropJumpBack();
    if (jumpButton) idle.sent(promptScan.current.found);
    const node = ref.current;
    if (!node) return;
    if (!didOpenAtLatest.current) {
      // The chat hasn't opened (its tail still fits): it opens at the latest message once it overflows,
      // not the reader's old place (placement pass).
      sentBeforeOpen.current = true;
      // A tail that fits is at its latest row: the composer's prompt becomes the sent message
      // (conversation/sendMorph.ts). A chat with no drawn row has none: its prompt fades in place.
      noteSendFromLatest(drewRowsBefore.current, node);
      // A tail that fit and overflows with this send opens at the latest row on the send's glide
      // (placement pass); the reply's next rows rise on it too (`sendRows`).
      sendRiseUntil.current = performance.now() + SEND_RISE_MS;
      sendClockUntil.current = performance.now() + Math.max(sendMotionMs(node), sendRiseMs(node));
      sendRowsPending.current = true;
      return;
    }
    revealing.current = undefined;
    revealWindow.current = 0;
    stopBottomStackFold();
    foldAnchor.current = undefined;
    dropFoldRoom();
    // Sent from the latest row: the view moves only by what came below, and the send's glide the
    // placement pass may have started (`followGlide.sent`) keeps playing.
    const fromLatest = followingRef.current && jumpTarget.current === undefined;
    // From the latest row the composer clears now and the prompt's row lands later (the echo): rows hold
    // where drawn until then, and the composer's room and prompt's rows move them as one motion
    // (motionTransaction.ts); two moves made a one-two. A send during a running turn goes to the queue:
    // no prompt row lands to release a hold, which lapsed at its bound and played the room as a second
    // step (#50851, 15-lines-busy-latest).
    const sendTx =
      fromLatest && !working && thread.current && transactionOn(thread.current)
        ? threadTransaction(thread.current)
        : undefined;
    sendTx?.expect("send");
    // Only then does the composer's prompt become the sent message in place; scrolled up, it fades in
    // where it lands (conversation/sendMorph.ts, Leo 2026-11-08: "if you're at the bottom").
    noteSendFromLatest(fromLatest, node);
    if (fromLatest) {
      wheelGlide.current?.stop();
      stopScroll(node);
      // A send ends Jump to latest's hold here too (stopJump does it scrolled up): the placement pass
      // clears it only when send rows land on its chase branch, not on a ride, fold or resize.
      chaseHeld.current = false;
    } else stopJump();
    // Room the stack grew while scrolled up is room under the last row again (`room`); the room the
    // reader came back down to goes with the send (`heldRoom.reader`).
    heldRoom.current.room = dockRoomRef.current;
    heldRoom.current.reader = { followed: heldRoom.current.reader.followed };
    // Reuse the placement pass's latest estimated total and measured viewport to avoid forcing a
    // style/layout flush before the new row paints; the next pass reconciles drawn-height corrections.
    // A fractional end rounds up, as settleFollowBottomAt does, so WebKit's floor never rests a pixel short.
    clearScrollOrigin(node);
    const latest = Math.max(0, Math.ceil(layout.totalHeight - height - 0.01));
    const reduce = isAgentMotionOff() || globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches;
    // The prompt's rows landing in the next commits glide in too (placement pass, `sendRows`).
    sendRiseUntil.current = performance.now() + SEND_RISE_MS;
    sendClockUntil.current = performance.now() + Math.max(sendMotionMs(node), sendRiseMs(node));
    sendRowsPending.current = true;
    // Sent while scrolled up: on a page's own send clock the view glides to the latest message on Jump
    // to latest's ride (one viewport at most), the prompt's row and reply landing on the moving end. On
    // the 0 clock (Leo, 2026-11-11: "that slow settle animation is just so
    // bad. Like, just do it."), Reduce Motion and motion off, it cuts there in this pass.
    if (!fromLatest && !reduce && sendClockMs(node) > 0) {
      rideToLatest(node, latest, false, false, true);
      followRequest.current = userScrollIntent(node).request();
      follow(true, "send");
    } else {
      const before = node.scrollTop;
      writeScrollTop(node, latest, "jump");
      holdMomentum(node, () => Math.max(0, node.scrollHeight - node.clientHeight));
      const top = node.scrollTop;
      scrolledTo.current = { top, atLatest: true };
      seenAnchor.current = null;
      followTrace.set(top);
      scrollPacer.current?.cancel();
      setScrollAt(top);
      // The commit this asks for places rows with the stack's room and settles at that end, even inside
      // the hold after the reader's last input.
      followRequest.current = userScrollIntent(node).request();
      follow(true, "send");
      // Rows this commit added that the placement pass left unfollowed (a held follow) rise on the send's
      // glide too. On the 0 send clock the move to the new end lands in this pass with its rows: chasing
      // it drew the thread back by the whole rise (176 px) and took 10 frames to come home
      // (motion contract (c), `latest send`).
      if (chasing) {
        // With the send pop on, the rise uses the pop's clock (SEND-RISE, followChase.ts `sendRiseMs`): rows
        // above rise into the bubble's room on its curve instead of jumping this frame.
        if (fromLatest && !(sendRiseMs(node) > 0)) {
          stopFollowMotion();
          chaseFollow(node, layout, rows, Number.POSITIVE_INFINITY, true);
        } else if (fromLatest) chaseFollow(node, layout, rows, Number.POSITIVE_INFINITY, false, false, false, !steered);
      } else if (fromLatest && top - before > 0.5) followGlide.current?.sent(thread.current, top - before);
      // Held for the prompt's rows: the move to the new end and the ended chase stay drawn as they were.
      sendTx?.settle("send-scroll");
      // The prompt's rows came in this commit's pass, before this effect: the held shift plays now.
      if (promptLandedRows.current === rows) sendTx?.release("send");
    }
    // The kept place is the latest message again: a relaunch opens there.
    if (onAnchor) {
      clearTimeout(anchorTimer.current);
      anchorTimer.current = setTimeout(reportAnchor, SCROLL_ANCHOR_SETTLE_MS);
    }
  });
  // Only a new send moves the view.
  useLayoutEffect(() => sendMoves(), [sendMoves, sends]);
  /// Jump to latest's ride from the current view to `target` (the latest row's end), following the
  /// end as it moves, for the button and for a send while scrolled up. `flush` mounts a skipped
  /// middle's rows at once from an event handler; a layout effect already renders before paint.
  const rideToLatest = (node: HTMLDivElement, target: number, reduce: boolean, flush: boolean, send = false) => {
    // Use the rail's shared curve and distance duration, scaled by the host's move token. A send's
    // ride uses `--agent-motion-send` instead, the clock of the sent bubble and thinking row
    // (conversation.css SEND-ENTRANCE).
    const move = cssTimeMs(motionToken(node, "--agent-motion-move"));
    const sendMs = send ? (cssTimeMs(motionToken(node, "--agent-motion-send")) ?? MOTION_SEND_MS) : 0;
    jumpTarget.current = target;
    // Far from the end: skip the middle and glide only the last viewport so the rows between never
    // mount (jumpGlideStart). Set after jumpTarget so its scroll reads as a glide step.
    const glideFrom = jumpGlideStart(node.scrollTop, target, node.clientHeight);
    if (!reduce && glideFrom !== node.scrollTop) {
      writeScrollTop(node, glideFrom, "glide");
      // Mount rows at the new offset before this frame paints. Left to the scroll pacer, the frame
      // painted the old place's rows, out of view: one blank frame (transcript-cached-rows-browser "jump").
      if (flush) flushSync(() => setScrollAt(node.scrollTop));
      else setScrollAt(node.scrollTop);
    }
    const duration = reduce
      ? 0
      : send
        ? sendMs
        : jumpDuration(target - node.scrollTop) * ((move ?? MOTION_MS.standard) / MOTION_MS.standard);
    animateScroll(
      node,
      () =>
        Math.max(
          0,
          node.scrollHeight > 0
            ? node.scrollHeight - node.clientHeight
            : latestLayout.current.layout.totalHeight - node.clientHeight,
        ),
      duration,
      send ? MOTION_SEND_CURVE : JUMP_CURVE,
      () => {
        jumpTarget.current = undefined;
        // What streams in after landing keeps the latest row over the bottom stack.
        chaseHeld.current = chasing;
        scrolledTo.current = { top: node.scrollTop, atLatest: true };
        seenAnchor.current = null;
        followTrace.set(node.scrollTop);
        scrollPacer.current?.cancel();
        setScrollAt(node.scrollTop, 0);
      },
      () => {
        // A native turn/bookmark command can replace the shared ride without a DOM input event.
        // Explicit stopJump disowns first; only an external replacement releases bottom follow.
        if (jumpTarget.current === undefined) return;
        jumpTarget.current = undefined;
        scrolledTo.current = { top: node.scrollTop, atLatest: false };
        follow(false);
      },
      // A send's ride is the reader's newest input: it plays over frames the page draws, never spent
      // before its first (WebKit runs a ride started in the send's commit a frame late).
      { explicit: true, paced: send },
    );
  };
  // A scrollbar drag may cross the estimated room above the loaded rows while a page is in flight.
  // Keep that drag target and consume the room as pages land; otherwise handleScroll clamps every
  // pointer move to the same edge and a long chat seems to stop at its reserve.
  // Declared before the handlers that write it so React Compiler reads it as a ref.
  const olderScrollTarget = useRef<number | undefined>(undefined);
  /// The older-history check (below); every scroll event runs it too.
  const checkOlderNow = useRef<() => void>(() => {});
  const checkNewerNow = useRef<() => void>(() => {});
  /// The reader's speed and page latency, which move the older-history ask further ahead.
  const [olderAhead] = useState(() => new OlderAhead());
  /// The room held above the loaded rows for history still to load (conversation/olderReserve.ts); 0 once
  /// it went (`roomGone`), and never `footRoom` (which only seats a short page at the view's foot and is
  /// not unloaded history to clamp the reader out of).
  const roomWent = () => roomGone !== undefined && roomGone.sessionId === sessionId && rows[0]?.id === roomGone.firstId;
  const roomAbove = () => (roomWent() ? 0 : Math.max(0, (latestLayout.current.layout.origin ?? 0) - footRoom.current));
  /// The view is in that room, where no row is drawn, and no scrollbar drag holds it there.
  /// Bounded by the scroller's reachable logical scroll extent so an unreachable reserve never traps
  /// `guardOffset` in an infinite frame loop or clamps a short page to its bottom.
  const inRoom = (node: HTMLDivElement, room: number) =>
    room > 0 &&
    layoutScrollTop(node) <
      Math.min(room, Math.max(0, node.scrollHeight - node.clientHeight) - scrollOrigin(node) - 0.5) &&
    !userScrollIntent(node).isScrollbarDragging();
  /// The frame guard: while the reader scrolls, each frame re-reads the offset after frame callbacks
  /// and before paint and, if it moved since the last commit, handles it as its scroll event would
  /// and commits at once, so the frame paints the rows at its offset. An offset written in a frame
  /// callback (fling/drag step, wheel default) fires its scroll event only next frame, and the pacer's
  /// callback ran before that write, was cancelled (older page re-anchored), or not asked for (scroll
  /// from rest): a jump painted a view with no row, and a step into the room above was given back
  /// only after painting it empty (Leo, 2026-11-17: "scrolling.. bit of blank screening when the content
  /// loads"). It mounts nothing the pacer would not, just earlier.
  /// The read runs in a ResizeObserver callback, the one hook after every frame callback and before
  /// paint (a frame callback re-observes the scroller, delivered that frame). It runs until the offset
  /// stands still SCROLL_GUARD_IDLE_MS. `handled` is the offset it handled, so its own scroll event
  /// is not handled again (`frameGuard`, above).
  const guardOffset = (node: HTMLDivElement) => {
    const state = frameGuard.current;
    const live = node.scrollTop;
    // Only a move restarts the idle clock: an offset the handler leaves unhandled (chat not opened,
    // hidden pane) would otherwise keep the guard running.
    if (live !== state.seen) guard.moved();
    // The pacer may have committed this offset already, inside the room: given back only by the handler.
    if (Math.abs(live - scrollRef.current.top) > 0.5 || (node.clientHeight > 0 && inRoom(node, roomAbove()))) {
      motionScroll.current(node, true);
      state.handled = node.scrollTop;
    }
    state.seen = node.scrollTop;
  };
  const armFrameGuard = () => guard.arm();
  /// Room a page showed short is paid for what the reader rose (olderReserve.ts `rose`) once input is
  /// quiet, in one pass the anchor holds, never per scroll event: per-event payment changed the room
  /// and offset mid-scroll (transcript-motion-model.md audit #6, step 3). Stops once paid; a scroll
  /// meanwhile restarts the wait.
  const payRoomWhenQuiet = (node: HTMLDivElement) => {
    clearTimeout(roomRoseTimer.current);
    roomRoseTimer.current = setTimeout(() => {
      roomRoseTimer.current = undefined;
      if (userScrollIntent(node).isHeld()) {
        payRoomWhenQuiet(node);
        return;
      }
      const rise = roomRosePending.current;
      roomRosePending.current = 0;
      if (rise > 0) setRoomRose((total) => total + rise);
    }, SCROLL_GUARD_IDLE_MS);
  };
  const handleScroll = (node: HTMLDivElement, immediate = false) => {
    // The offset moved: the pass's read of it is stale (a test's or reader's scroll lands between frames too).
    passView.current = undefined;
    // A hidden scroller (no height: display:none view, cmuxterm-hq goals/memory-per-chat.md cut 2a) paints
    // no frame, so nothing for the guard to commit or the pacer to sample; armed, each kept a frame loop
    // running as long as the hidden view's offset events came (60 frames/s a view).
    const hidden = node.clientHeight === 0;
    if (!hidden) {
      armFrameGuard();
      pacing.scrolled();
    }
    // A row whose glide the reader's input held, scrolled out of view, lands now unseen so it never
    // plays on under the view when they return to the latest row (tailGlide.ts).
    if (!followingRef.current) tailGlide.current?.dropUnseen(() => node.getBoundingClientRect());
    // Before the chat opens its offset moves only as pages land unseen: none of it is the reader's.
    if (!didOpenAtLatest.current) return;
    // A hidden scroller has no height, so every offset would read as scrolled up (cx-t0zqt): the view
    // keeps following until the reader scrolls a visible one.
    if (hidden) return;
    paintScrolled(node);
    // The room above the loaded rows holds history still to load (conversation/olderReserve.ts): the
    // reader stops at the loaded rows' top, as at the chat's top, until a page lands into it; a view
    // inside it showed nothing and pages landed under it unseen. Once it went (`roomGone`), what is
    // left only keeps a short tail at the view's foot: nothing to hold the reader from.
    const gone = roomWent();
    const room = roomAbove();
    if (inRoom(node, room)) {
      // Only a pointer held on the scroller (a thumb drag the scrollbar check missed) keeps its target
      // for the page to bring into reach. A wheel's step into the room is given back and stays so: kept,
      // it replayed in one frame when the page landed and the row being read leapt by that step on top of
      // the wheel's own (test/transcript-older-pages-anchor.test.ts).
      olderScrollTarget.current = noteOlderScrollTarget(
        olderScrollTarget.current,
        layoutScrollTop(node),
        room,
        userScrollIntent(node).isPressed(),
      );
      wheelGlide.current?.stop();
      writeScrollTop(node, physicalScrollTop(node, room), "older");
    }
    // Room a page showed short (conversation/olderReserve.ts `owed`) is paid back as the reader rises,
    // under each step's height, so the thumb keeps moving up instead of stepping down once. Read among
    // the rows (less the room above), so room paid or a page landing is no rise.
    const paidAt = layoutScrollTop(node) - room;
    const paidFrom = roomPaidFrom.current;
    roomPaidFrom.current = paidAt;
    if (!gone && paidFrom !== undefined && paidFrom > paidAt && !followingRef.current && olderRoom.current?.owed) {
      roomRosePending.current += paidFrom - paidAt;
      payRoomWhenQuiet(node);
    }
    giveRoomNearTop();
    olderAhead.scrolled(paidAt, performance.now());
    checkOlderNow.current();
    checkNewerNow.current();
    const next = node.scrollTop;
    trimFoldRoom(node);
    // A step of Jump to latest's glide: the view is following toward the end, not snapped (a first step
    // inside the deadband read as layout work) and not stopped (a longer one read as the reader's scroll up).
    if (jumpTarget.current !== undefined) {
      scrolledTo.current = { top: next, atLatest: true };
      seenAnchor.current = null;
      followTrace.set(next);
      queueScroll(next, true, immediate);
      // The kept place is the latest message again (a reopened chat opens there, not where the reader was
      // before the jump).
      if (onAnchor) {
        clearTimeout(anchorTimer.current);
        anchorTimer.current = setTimeout(reportAnchor, SCROLL_ANCHOR_SETTLE_MS);
      }
      return;
    }
    const programmatic = !userScrollIntent(node).isHeld();
    // Its event can come before the stack's next pass does.
    if (programmatic && !releaseBottomStackFold(node)) releaseFoldHold(node);
    // The right-hand card holds what it shows until the reader's scroll settles
    // (summary/heldWhileScrolling.ts): older history paged in under the scroll lands once.
    if (!programmatic) noteReaderScroll();
    // ResizeObserver/layout work can emit a scroll event after the stack below the transcript changes.
    // While following, keep the viewport at the new end and don't let that event clear follow state; a
    // real wheel/touch/key event marks itself first. A layout-driven scroll keeps the previous offset;
    // a reader scroll changes it (jsdom tests dispatch that without a wheel event, so don't classify
    // every programmatic-looking event as layout). A held disclosure (foldAnchor) keeps the view put.
    // With the stack outside the scroller (`stackOutside`), a composer line going gives the viewport
    // its height back and the browser clamps the offset to the scroller's end of that moment, a line
    // up when a forced layout saw the field's end height before its motion drew. No input moved it, so
    // the chat still follows: pinned changes on the reader's input alone.
    const layoutDriven =
      followingRef.current &&
      programmatic &&
      !foldAnchor.current &&
      (stackOutsideRef.current || Math.abs(next - scrolledTo.current.top) <= FOLLOW_BOTTOM_DEADBAND_PX);
    if (layoutDriven) {
      const latest = Math.max(0, layout.totalHeight - node.clientHeight);
      // The offset it settled on, read before its origin's style write (never after).
      const resting = settleFollowBottomAt(node, latest).top;
      scrolledTo.current = { top: resting, atLatest: true };
      followTrace.set(resting);
      queueScroll(resting, true, immediate);
      return;
    }
    const was = scrolledTo.current;
    const upPending = readerUpPending.current;
    if (readerUpPending.current) readerUpPending.current = false;
    const measured = scrollPosition(node, layout.totalHeight);
    // A fall that still rests at or past the scroller's own end, with no upward input behind it, is
    // the browser's spring back, not the reader leaving: a trackpad scroll down at the end stretches
    // the scroller on macOS, WebKit reports the stretch in the offset, and its return is a run of
    // scroll events falling back to the end inside the reader's input hold. Read as the reader's
    // scroll up, each stopped following at the very end, and the reply streaming on grew under the
    // composer behind Jump to latest until the next wheel at the end armed it again (Leo, 2026-11-18:
    // "did we fix this scroll bounce at the bottom yet?"; agent-pane-bottom-rebound-follow.test.ts).
    // The layout pass reads the same fall as a clamp (`clamped`). A reader's own step up leaves the end.
    const sprangBack = !upPending && next >= node.scrollHeight - node.clientHeight - 0.5;
    // A recent upward input is authoritative even when it moved a pixel or two: the deadband absorbs
    // layout rounding, but must not turn a real trackpad step into bottom follow.
    // A followed view nudged up inside the follow deadband by a gesture whose whole travel stays
    // inside it (`nudgeAtEnd`) is still at the latest row: the bottom is a state, not a cue that a
    // pixel's settle toggles (Leo, 2026-11-29: "it is too much of a cue condition instead
    // of just being a thing. it should rarely cue up events"; agent-pane-bottom-plain-state D).
    // Measured from the offset it followed at (`was`), not from the scroller's end: a streamed chunk
    // that landed before the follow write put the end tens of pixels below, so the same nudge read as
    // the reader leaving, and the reply ran 2,000 px away below the view (agent-pane-bottom-plain-state D).
    const nudgeBase = endNudge.current.base ?? was.top;
    const nudgedAtEnd =
      followingRef.current &&
      nudgeBase - next <= NUDGE_AT_END_PX + 0.5 &&
      endNudge.current.up <= NUDGE_AT_END_PX &&
      performance.now() - endNudge.current.at <= READER_SCROLL_MS;
    const movedUp = !sprangBack && !nudgedAtEnd && next < was.top - 0.5;
    const recentUp = !programmatic && movedUp;
    // Only the reader's own downward scroll brings following back at the end; the input hold
    // (`programmatic`) covers any input of the last second, so a layout change at the end inside it
    // is not the reader's.
    const down = readerDown.current;
    const readerMovedDown = down !== undefined && performance.now() - down.at <= READER_SCROLL_MS;
    // The scroller's own end counts too (Leo, 2026-11-11: "I scroll down to the bottom. I have to,
    // like, scroll down again because it didn't realize"): a row landing as the reader arrives (thinking
    // row, tooltip room) puts the layout's end past what the browser can reach, so a later wheel at the
    // end scrolls nothing and no scroll event arms it.
    const atEnd = next >= node.scrollHeight - node.clientHeight - FOLLOW_BOTTOM_DEADBAND_PX;
    const readerReachedBottom =
      !programmatic && readerMovedDown && next > was.top + 0.5 && (measured.atLatest || atEnd);
    scrolledTo.current = {
      top: next,
      atLatest: recentUp || (movedUp && !measured.atLatest) ? false : followingRef.current || readerReachedBottom,
    };
    const latest = Math.max(0, layout.totalHeight - node.clientHeight);
    if (was.atLatest && !scrolledTo.current.atLatest)
      followTrace.stopped({
        top: next,
        previous: was.top,
        latest,
        scrollHeight: node.scrollHeight,
        clientHeight: node.clientHeight,
      });
    followTrace.update(node, layout.totalHeight, scrolledTo.current.atLatest);
    seenAnchor.current = restingAnchor(layoutScrollTop(node), scrolledTo.current.atLatest, layout, rows);
    // The reader's own scroll: an idle stretch starts where it rests, a third down the view where a
    // press puts it back (Jump up, jumpUp.ts), the pinned mark goes, and a way back Jump up held is
    // released.
    // Only an input that scrolls (userScroll.ts `scrolledByHand`): a press on text holds the view, but a
    // row settling or page landing inside that hold is not the reader moving.
    // Jump up's own move (`placeView`) lands inside the press's input hold, so it reads as the
    // reader's: its glide offsets and landing are not stops, and it keeps its way back.
    const placed = placedTop.current;
    placedTop.current = undefined;
    const byHand = !programmatic && userScrollIntent(node).scrolledByHand();
    if (byHand && !placing.current && (placed === undefined || Math.abs(next - placed) > 1)) {
      idle.scrolled(restingAnchor(layoutScrollTop(node) + node.clientHeight / 3, false, layout, rows) ?? undefined);
      if (jumpBack.current) {
        jumpBack.current = undefined;
        setJumpBackHeld(false);
      }
    }
    // A reader's scroll down that brings following back is a move toward the latest row, like a wheel
    // down while following (`cancelProgrammatic`) or at the end (`reader-end`): it asks to follow through
    // the input hold. Without it, rows landing at the end inside the hold stayed below the foot until
    // it ran out, the view following 23 px short of its end.
    if (readerReachedBottom && !followingRef.current) followRequest.current = userScrollIntent(node).request();
    queueScroll(next, scrolledTo.current.atLatest, immediate, "reader-scroll", down?.input ?? null);
    if (onAnchor) {
      clearTimeout(anchorTimer.current);
      anchorTimer.current = setTimeout(reportAnchor, SCROLL_ANCHOR_SETTLE_MS);
    }
  };
  const motionScroll = useRef(handleScroll);
  motionScroll.current = handleScroll;
  useLayoutEffect(() => {
    guardRead.current = () => {
      const node = ref.current;
      if (node && transcriptMounted.current) guardOffset(node);
    };
  });
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    // The shared motion clock emits only from RAF callbacks, after writing scrollTop. Mount the
    // visible rows before that frame paints; native scroll arrives a frame late.
    const moved = () => motionScroll.current(node, true);
    node.addEventListener(MOTION_SCROLL_EVENT, moved);
    return () => node.removeEventListener(MOTION_SCROLL_EVENT, moved);
  }, []);
  const onScroll = (event: React.UIEvent<HTMLDivElement>) => {
    const node = event.currentTarget;
    // The frame guard handled this offset in the frame that wrote it: handled again, its zero move would
    // read as the reader stopping (OlderAhead's speed) and older pages would ask late.
    const handled = frameGuard.current.handled;
    frameGuard.current.handled = undefined;
    if (handled !== undefined && Math.abs(node.scrollTop - handled) <= 0.5) return;
    handleScroll(node);
  };
  // Jump to latest: transcript/jumpWiring.ts `jumpToLatestWith`.
  const jumpToLatest = (focused: boolean, path?: string) =>
    jumpToLatestWith(
      {
        ref,
        canLoadNewer,
        onReturnToLatest,
        latestAfterReturn,
        olderScrollTarget,
        revealing,
        revealWindow,
        takeRoom,
        stopBottomStackFold,
        foldAnchor,
        dropFoldRoom,
        followRequest,
        follow,
        focusComposer,
        latestLayout,
        idle,
        dropJumpBack,
        stopJump,
        rideToLatest,
      },
      focused,
      path,
    );
  jumpToLatestRef.current = jumpToLatest;
  // Toggle Terminal and Chat (togglePlace.ts): the turn the terminal showed goes at the top of the
  // view, set before the pane shows. A cut, never a glide: the pane is hidden while it moves, so the
  // first visible frame is already there, rows mounted (`handleScroll` at once; a hidden page may not
  // get the scroll event before showing). With no viewport nothing is placed: a place kept for later
  // would land after the reader sees it, a jump.
  const placeAt = (rowId: string | null): boolean => {
    const node = ref.current;
    if (!node || node.clientHeight <= 0) return false;
    const { layout: placed, rows: shown } = latestLayout.current;
    const index = rowId === null ? -1 : indexOfRow(shown, rowId, { current: -1 });
    if (rowId !== null && index < 0) return false;
    const latest = Math.max(0, placed.totalHeight - node.clientHeight);
    revealing.current = undefined;
    stopJump();
    unlift();
    clearScrollOrigin(node);
    if (index < 0) {
      writeAnchorScrollTop(node, latest);
      scrolledTo.current = { top: node.scrollTop, atLatest: true };
      follow(true, "toggle");
    } else {
      writeAnchorScrollTop(node, Math.min(latest, placed.geometry.topAt(index)));
      scrolledTo.current = { top: node.scrollTop, atLatest: false };
      follow(false, "toggle");
    }
    handleScroll(node, true);
    // The host keeps the new place now, not after the settle: a swap straight back reads it.
    reportAnchorRef.current();
    return true;
  };
  useImperativeHandle(placeNow, () => placeAt);
  // Jump up's glide: transcript/jumpWiring.ts `placeViewWith`.
  const placeView = (top: () => number) =>
    placeViewWith(
      {
        ref,
        revealing,
        revealWindow,
        stopJump,
        unlift,
        scrolledTo,
        follow,
        placing,
        setScrollAt,
        placedTop,
      },
      top,
    );
  const pressUp = () =>
    pressUpWith({
      ref,
      jumpBack,
      setJumpBackHeld,
      followingRef,
      jumpToLatest,
      placeView,
      upTopRef,
      latestLayout,
    });
  const pressUpRef = useRef(pressUp);
  pressUpRef.current = pressUp;
  // Esc goes back while Jump up holds a way back, unless an earlier handler (composer's Stop-arming Esc, menu, picker) called preventDefault.
  useEffect(() => {
    if (!jumpBackHeld) return;
    const onKey = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented) return;
      if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return;
      pressUpRef.current();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [jumpBackHeld]);
  // Another chat: its own places (idle stretch loads with it); nothing held from this one.
  useLayoutEffect(() => {
    if (jumpBack.current || jumpBackHeldRef.current) dropJumpBack();
  }, [sessionId, dropJumpBack]);
  useEffect(() => {
    const node = ref.current;
    if (!node) return;
    const intent = userScrollIntent(node);
    // Motion-model watcher (docs/design/transcript-motion-model.md): warn-only, flags moves no transition declared; on with perf, `cmux.layoutWatch`, or dev build.
    const stopLayoutWatch = layoutWatchWanted(acpmuxPerf.enabled)
      ? startLayoutWatch(node, {
          streaming: () => workingRef.current,
          lastRowId: () => rowsRef.current.at(-1)?.id,
          onFlag: () => acpmuxPerf.render("layout.unexplained_shifts"),
          overlay: true,
        })
      : undefined;
    // The list the motion owner drives (conversation/motionOwner.ts). The fold hold still pins the line, so a fold's transition only declares its move; the anchored list takes over the scroll write at step 10.
    const motionList: MotionList = {
      offsetOf: (rowId) => {
        const row = node.querySelector<HTMLElement>(`[data-row-id="${cssEscape(rowId)}"]`);
        return row ? row.getBoundingClientRect().top - node.getBoundingClientRect().top : undefined;
      },
      scrollBy: () => {},
      rowsAfter: (rowId) => {
        const ids = rowsRef.current.map((row) => row.id);
        const at = ids.indexOf(rowId);
        return at < 0 ? [] : ids.slice(at + 1);
      },
      // Rows under a disclosure play from where they were drawn to where the list places them (rowFlip.ts), one `MOTION_MS.micro` clock, read before the change. A fold at the very bottom moves the rows above instead (`bottomStackFold`): nothing here moves.
      capture: (rowId, ids) => {
        endRowFlip(rowFlip.current);
        rowFlip.current = undefined;
        const threadNode = thread.current;
        const anchor = threadNode?.querySelector<HTMLElement>(
          `:scope > .acpmux-row[data-row-id="${cssEscape(rowId)}"]`,
        );
        if (!threadNode || !anchor || bottomStackFold.current || !(foldMs(anchor) > 0)) return;
        const moving = new Set(ids);
        const rows: HTMLElement[] = [];
        for (const row of threadNode.querySelectorAll<HTMLElement>(":scope > .acpmux-row[data-row-id]"))
          if (moving.has(row.dataset.rowId!)) rows.push(row);
        rowFlip.current = captureRowFlip(anchor, rows, {
          now: performance.now(),
          ms: MOTION_MS.micro,
          easing: foldMotion.easing(anchor),
        });
      },
      settle: () => {
        endRowFlip(rowFlip.current);
        rowFlip.current = undefined;
      },
    };
    motionListRef.current = motionList;
    // Fold writers' scroll writes (ToolGroupRow.tsx, useAnchoredCollapse.ts, KeepOpenedLine.tsx, foldAnchor.ts) go through the owner, which writes this list's scroller.
    const unregisterListScroll = registerListScroll(node, (top) => {
      writeScrollTop(node, top, "fold");
    });
    const declareFold = (line: Element | null | undefined) => {
      const rowId = line?.closest<HTMLElement>("[data-row-id]")?.dataset.rowId;
      if (!rowId) return;
      transition(motionList, { cause: "disclosure", anchorRow: rowId, ms: FOLD_HOLD_MIN_MS + FOLD_SETTLE_MS });
      // The click's own setter runs in this task (`runDisclosure`): it plays in this transition.
      declaredFold.current = rowId;
      setTimeout(() => {
        if (declaredFold.current === rowId) declaredFold.current = undefined;
      });
    };
    // First on the window, so a fling's momentum held after a jump reaches no other listener.
    const removeMomentumHold = installMomentumHold(node, scrollRunning);
    const detachIntent = attachUserScrollIntent(node);
    /// `up`: the reader's own upward move (wheel, key, touch, scrollbar drag) let the latest row go, so room they return to is theirs (`heldRoom.reader`). A click (the queue's fold) moves nothing.
    const followIntent = (next: boolean, up?: true) => {
      if (!next && up) heldRoom.current.reader = { ...heldRoom.current.reader, left: true };
      followRef.current(next);
    };
    const cancelProgrammatic = (event?: Event) => {
      if (intent.isScrollbarDragging()) {
        if (!olderDragPending.current && previousLayout.current) {
          setScrollbarRange({
            session: heldSession.current,
            height: previousLayout.current.totalHeight,
          });
        }
        olderDragPending.current = true;
        followIntent(false, true);
      }
      revealing.current = undefined;
      revealWindow.current = 0;
      // A sideways wheel (a code block's own scroll) keeps a disclosure's hold; the rest lets go.
      const held = bottomStackFold.current;
      if (!(event?.type === "wheel" && !verticalWheel(event as WheelEvent))) {
        stopBottomStackFold();
        foldAnchor.current = undefined;
      }
      if (findFrame.current !== undefined) cancelAnimationFrame(findFrame.current);
      findFrame.current = undefined;
      if (reader(event)) followIntent(false);
      // Up and away from a fold at the very bottom: it lands now, at its own height.
      if (held && !bottomStackFold.current && !followingRef.current) landForReader(held.row);
      // Moving toward the latest row while following keeps following through the hold.
      else if (followingRef.current && movingDown(event)) followRequest.current = intent.request();
      if (jumpTarget.current !== undefined) {
        stopJump();
        scrolledTo.current = { top: node.scrollTop, atLatest: false };
        followIntent(false);
      }
    };
    let pointerY: number | undefined;
    let touchY: number | undefined;
    const nudge = endNudge.current;
    /// A wheel up within the follow deadband of the end, gesture travel summed: the view is still at the latest row, so following and everything hanging on it (Jump to latest, bottom fade, rows mounted above, newest page) stay. The event whose travel passes the deadband lets go, before its scroll event.
    const nudgeAtEnd = (wheel: WheelEvent) => {
      const now = performance.now();
      const displaced = nudge.base !== undefined ? Math.max(0, nudge.base - node.scrollTop) : 0;
      if (now - nudge.at > NUDGE_GESTURE_MS && displaced <= 0.5) {
        nudge.up = 0;
        nudge.base = undefined;
      }
      if (nudge.base === undefined) nudge.base = Math.max(node.scrollTop, scrolledTo.current.top);
      nudge.at = now;
      nudge.up += Math.max(0, -wheel.deltaY);
      if (!followingRef.current || jumpTarget.current !== undefined || wheel.deltaMode !== 0) return false;
      // A followed view is at its end even when a chunk just grew the scroller below the offset it
      // followed at and the follow write has not come yet: the gesture's own travel and total
      // displacement from that followed offset decide, not the distance a chunk opened
      // (agent-pane-bottom-plain-state D), while slow upward steps past NUDGE_AT_END_PX always release.
      return nudge.up <= NUDGE_AT_END_PX && Math.max(0, nudge.base - node.scrollTop) <= NUDGE_AT_END_PX;
    };
    /// The input behind a downward scroll of the transcript itself, else undefined.
    const readerDownInput = (event: Event | undefined, pointer?: PointerEvent, touch?: Touch) => {
      if (event?.type === "wheel") {
        const wheel = event as WheelEvent;
        return wheel.deltaY > 0 && wheelScrollsDown(wheel, node) ? `wheel ${Math.round(wheel.deltaY)}` : undefined;
      }
      if (event?.type === "keydown") {
        const key = event as KeyboardEvent;
        return !key.shiftKey && !editableTarget(key.target) && movingDown(key)
          ? `keydown ${key.metaKey ? "Meta+" : ""}${key.key}`
          : undefined;
      }
      // A drag: scrollbar thumb moving down, or a finger moving up the page.
      if (
        pointer &&
        pointerY !== undefined &&
        (pointer.pointerType === "touch" ? pointer.clientY < pointerY : pointer.clientY > pointerY)
      )
        return `pointermove ${pointer.pointerType}`;
      if (touch && touchY !== undefined && touch.clientY < touchY) return "touchmove";
      return undefined;
    };
    const reader = (event?: Event) => {
      // A wheel over a self-scrolling rail scrolls the rail, not the transcript: follow and a jump in flight stay (railWheel.ts).
      if (event && railOwnsWheel(event)) return;
      const pointer = event?.type === "pointermove" ? (event as PointerEvent) : undefined;
      const touch = event?.type === "touchmove" ? (event as TouchEvent).touches[0] : undefined;
      const movingUp =
        event !== undefined &&
        ((event.type === "wheel" && (event as WheelEvent).deltaY < 0) ||
          (event.type === "keydown" && ["ArrowUp", "PageUp", "Home"].includes((event as KeyboardEvent).key)) ||
          (pointer !== undefined &&
            pointerY !== undefined &&
            (pointer.pointerType === "touch" ? pointer.clientY > pointerY : pointer.clientY < pointerY)) ||
          (touch !== undefined && touchY !== undefined && touch.clientY > touchY));
      const downInput = readerDownInput(event, pointer, touch);
      if (movingUp) readerDown.current = undefined;
      else if (downInput) readerDown.current = { at: performance.now(), input: downInput };
      // A wheel or key down at the scroller's end scrolls nothing and sends no scroll event: the reader is at the latest row, so follow again. Not a pressed drag (text selection), nor a key a control keeps (thread rail arrows): only keys on the transcript or page.
      if (
        downInput &&
        (event?.type === "wheel" ||
          (event?.type === "keydown" && (event.target === node || event.target === node.ownerDocument.body))) &&
        !followingRef.current &&
        jumpTarget.current === undefined &&
        node.clientHeight > 0 &&
        node.scrollTop >= node.scrollHeight - node.clientHeight - FOLLOW_BOTTOM_DEADBAND_PX
      ) {
        scrolledTo.current = { top: node.scrollTop, atLatest: true };
        followRef.current(true, "reader-end");
        followRequest.current = intent.request();
      }
      if (event?.type === "pointerdown") {
        pointerY = (event as PointerEvent).clientY;
      } else if (pointer) pointerY = pointer.clientY;
      if (event?.type === "touchstart") touchY = (event as TouchEvent).touches[0]?.clientY;
      else if (touch) touchY = touch.clientY;
      readerAt.current = performance.now();
      frameBudget.current?.poke();
      // The reader moved: where they are now is their place, not the one a reconnect held.
      heldPlace.current = undefined;
      // Wheeling at the top of the loaded rows scrolls nothing while older history pages in: reader input, not just scroll events, keeps the right-hand card held (summary/heldWhileScrolling.ts).
      noteReaderScroll();
      followTrace.input();
      if (slimSend) {
        // Slim and steady arm: what still glides holds where drawn, so nothing jumps under input (composer growth's rise freezes into the chase, followChase.carry); once input is quiet the whole offset goes to the scroll position (`settleHeldFollowMotion`), followed or not (Leo, 2026-11-09: "when i scroll down now there's a little readjustment sometimes that shold never happen").
        followGlide.current?.stop();
        tailGlide.current?.hold();
        freezeGrowthRise.current();
        followChase.current?.hold();
        chaseAnchor.current = undefined;
      } else {
        // Other arms: a glide still easing lands where it lays out; the chase holds where drawn, so only the reader's scroll moves anything (a snap home moved rows a frame before the scroll, streaming-parked-still.test.ts). Followed again, it goes home.
        followGlide.current?.stop();
        // Input that leaves the view followed (a wheel or key at the bottom scrolls nothing, so no layout pass may follow) goes home next frame instead of staying drawn away. Rows gliding to their place hold where drawn too (tailGlide.ts) and play on with the chase.
        tailGlide.current?.hold();
        freezeGrowthRise.current();
        followChase.current?.hold(() => {
          const followed = followingRef.current && jumpTarget.current === undefined;
          if (followed) tailGlide.current?.resume();
          return followed;
        });
        chaseAnchor.current = undefined;
      }
      // Release follow intent synchronously when the reader starts moving up: the browser can deliver input before its scroll event, and a streamed snapshot in that gap must not pin the view to the bottom. Captured so nested rows cannot commit first.
      const atEndStill = movingUp && event?.type === "wheel" && nudgeAtEnd(event as WheelEvent);
      // Only a downward vertical wheel resets upward nudge tracking: horizontal trackpad micro-drift
      // (`deltaY === 0, deltaX !== 0`) must not wipe out accumulated upward scroll travel.
      if (event?.type === "wheel" && (event as WheelEvent).deltaY > 0) {
        nudge.up = 0;
        nudge.base = undefined;
      }
      if (movingUp && !atEndStill) followIntent(false, true);
      // A new downward/neutral gesture supersedes a retained scrollbar target; otherwise the reserve-drain effect would return the reader to the loaded edge after they moved toward newer messages.
      if (
        !movingUp &&
        event !== undefined &&
        ["wheel", "keydown", "pointerdown", "pointermove", "touchstart", "touchmove"].includes(event.type)
      )
        olderScrollTarget.current = undefined;
      readerUpPending.current = movingUp && !atEndStill;
      if (jumpTarget.current !== undefined) {
        stopJump();
        scrolledTo.current = { top: node.scrollTop, atLatest: false };
        followIntent(false);
      }
      return Boolean(movingUp) && !atEndStill;
    };
    const unsubscribeIntent = intent.subscribe(cancelProgrammatic);
    // End or Cmd-Down with the page focused scrolls nothing in the browser: go to the latest message, as a row's End does (rowKeyDown). Fields keep their keys (Find's caret); the focused transcript scrolls natively (`readerDown`).
    const endKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || !toLatestKey(event) || event.target !== node.ownerDocument.body) return;
      if (editableTarget(event.target)) return;
      event.preventDefault();
      jumpToLatestRef.current(false, "end-key");
    };
    node.ownerDocument.addEventListener("keydown", endKey);
    // Reader left the latest row mid-follow-motion and input went quiet: the chase's held offset folds into the scroll offset (thread drawn back by x equals offset x less). Held, it played when the reader scrolled back down, moving rows under a view they had just placed (Leo, 2026-11-09: "when i scroll down now there's a little readjustment sometimes that shold never happen"). Nothing on screen moves here. Row glides (tailGlide.ts) are different moves, so no offset takes them back: one out of view ends here and on scroll (`dropUnseen`); one in view stays paused where drawn (cutting it snapped the row). O(1); once per quiet input.
    const settleHeldFollowMotion = () => {
      // The slim arm hands a held chase to the scroll offset in a followed view too: played on from where held, it was the "little readjustment" after the reader's scroll.
      if ((followingRef.current && !slimSend) || jumpTarget.current !== undefined) return;
      tailGlide.current?.dropUnseen(() => node.getBoundingClientRect());
      const chase = followChase.current;
      // Whole pixels only: the offset moves by exact ticks so the browser never rounds the write (WebKit drew a fractional fold 0.7 px off). Under a pixel stays drawn.
      const held = Math.round(chase?.outstanding() ?? 0);
      if (!chase || held === 0) return;
      const top = layoutScrollTop(node) - held;
      // An offset the scroller cannot take (thread drawn above its layout at the very end) stays drawn and goes home when followed again. Same inside the room held for older history: handleScroll would clamp it, drawing the released translate as a jump.
      const room = latestLayout.current.layout.origin ?? 0;
      if (top < room || top > node.scrollHeight - node.clientHeight) return;
      // The physical offset moves by whole pixels, so the origin under it (a fraction an anchor write left) stays and nothing rounds.
      const physical = node.scrollTop;
      const was = layoutScrollTop(node);
      writeScrollTop(node, physical - held, "follow");
      // Read right after the scroll write, before the origin's style write: the page is still laid out, so this read forces no layout, and nothing below reads the scroller after the style write.
      const landed = node.scrollTop;
      retainScrollOrigin(node, top);
      // A write the scroller did not take (its own scroll still easing), or a chase not held after all, keeps the chase drawn and the offset where it was.
      if (Math.abs(landed - scrollOrigin(node) - top) > 1 || !chase.release(held)) {
        writeScrollTop(node, physical, "follow");
        retainScrollOrigin(node, was);
        return;
      }
      scrolledTo.current = { top: landed, atLatest: false };
      scrollPacer.current?.cancel();
      setScrollAt(landed, 0);
      queueSettle();
    };
    const unsubscribeQuiet = intent.subscribeQuiet(() => {
      if (olderDragPending.current) {
        olderDragPending.current = false;
        setScrollbarRange(undefined);
      }
      settleHeldFollowMotion();
      if (!followDeferred.current) return;
      followDeferred.current = false;
      if (followingRef.current) resumeDeferredFollow();
    });
    // attachUserScrollIntent captures scroller and scrollbar inputs (drags outside the scroller too) and calls this through the shared subscription before layout or streaming can commit. A drag's end or canceled input leaves no upward move pending.
    const readerReleased = () => {
      readerUpPending.current = false;
      if (olderDragPending.current) {
        olderDragPending.current = false;
        setScrollbarRange(undefined);
      }
    };
    const readerCanceled = (event: Event) => {
      if (event.defaultPrevented && node.contains(event.target as Node)) readerUpPending.current = false;
    };
    const ownerDocument = node.ownerDocument;
    ownerDocument.addEventListener("pointerup", readerReleased, {
      capture: true,
    });
    ownerDocument.addEventListener("pointercancel", readerReleased, {
      capture: true,
    });
    ownerDocument.addEventListener("lostpointercapture", readerReleased, {
      capture: true,
    });
    ownerDocument.defaultView?.addEventListener("blur", readerReleased);
    const canceledInputs = ["wheel", "keydown"] as const;
    for (const name of canceledInputs) ownerDocument.addEventListener(name, readerCanceled, { passive: true });
    // A click on a disclosure line holds it in place (foldAnchor.ts) before the row's handler opens it.
    // A turn fold still sliding rows lands first, and the offset absorbs how far that moved the line, so the hold keeps its clicked pixel. Likewise another line's close that pinned the bottom part way (`startBottomStack`): its thread slide lands with its rows, never cut short.
    // The follow motion in flight (chase drawing the thread back, rows gliding home) lands the same way: the toggle is one motion owned by the fold, never fold hold and chase moving the line on alternate frames (Leo, 2026-11-06: "things clash with other things with animations going haywire").
    const settleFold = (line: HTMLElement) => {
      const playing = bottomStackFold.current;
      const stack = playing?.animation && playing.toggle !== line ? playing : undefined;
      const chasing = Math.abs(followChase.current?.outstanding() ?? 0) >= 0.5 || tailGlide.current?.moving() === true;
      if (!turnFold.current && !stack && !chasing) return;
      const before = line.getBoundingClientRect().top;
      if (chasing) stopFollowMotion();
      if (turnFold.current) settleTurnFold(thread.current, turnFold.current, foldGhosts.current);
      turnFold.current = undefined;
      if (stack) {
        for (const held of stack.held ?? []) held.finish();
        for (const cut of stack.cuts?.values() ?? []) cut.finish();
        stack.animation?.finish();
        stopBottomStackFold();
      }
      const moved = line.getBoundingClientRect().top - before;
      if (node && Math.abs(moved) >= 0.5) writeScrollBy(node, moved, "fold");
    };
    // What closes keeps the content as tall as the view's end, so the offset never clamps.
    const keepFoldRoom = () => {
      if (!node) return;
      const end = foldRoomFor(node.scrollTop, node.clientHeight, foldRoomRef.current);
      if (end === foldRoomRef.current) return;
      foldRoomRef.current = end;
      setFoldRoom(end);
    };
    // The control a click landed on, for the hold its row's collapsible asks for in the same click (holdAsked): a long prompt's Show more holds its bubble, which has no open state, so whether the click opens is Show more's.
    let clicked: HTMLElement | undefined;
    /// Whether the view was at its very end when `clicked` was clicked, before `settleFold` folded the follow motion into the offset (moving it up by what the chase still held).
    let clickedAtEnd = false;
    const atEnd = () => atFoldBottom(node.scrollTop, node.clientHeight, node.scrollHeight, FOLLOW_BOTTOM_DEADBAND_PX);
    const beginBottomStackFold = (toggle: HTMLElement, line: HTMLElement, wasAtEnd = atEnd()): boolean => {
      // At the very bottom a close pins the bottom and pulls the text above down, leaving no blank room under the rows (Leo, 2026-11-03: "it's weird to collapse and get all that empty space at the bottom"). An open never pins, as Codex opens a call at the end of a chat (Lucas, 2026-11-06: Codex parity): the line and rows above stay put, the content grows down under the composer, and following stops, so Jump to latest shows.
      if (opensBody(toggle) || !wasAtEnd) {
        stopBottomStackFold();
        return false;
      }
      if (!line.closest(".acpmux-row")) return false;
      stopBottomStackFold();
      return startBottomStack(node, line);
    };
    const holdClicked = (event: MouseEvent) => {
      const toggle = node ? foldToggleAt(event.target, node) : undefined;
      if (!toggle) return;
      // A drag or selection ending on the line opens nothing (useAnchoredCollapse `deliberateClick`): nothing to hold.
      const at = pressedAt;
      pressedAt = undefined;
      if (!deliberateClick(event, toggle, at)) {
        pressed = undefined;
        return;
      }
      const line = foldHoldTarget(toggle, node ?? undefined);
      const wasAtEnd = atEnd();
      settleFold(line);
      clicked = toggle;
      clickedAtEnd = wasAtEnd;
      setTimeout(() => {
        if (clicked === toggle) clicked = undefined;
      });
      const bottom = beginBottomStackFold(toggle, line, wasAtEnd);
      // A keyboard click (detail 0) had no press: an older, abandoned one is not its place.
      declareFold(line);
      foldAnchor.current = clickFold(line, event.detail > 0 ? pressed : undefined, undefined, toggle);
      holdTop.current = node?.scrollTop;
      pressed = undefined;
      if (!bottom) keepFoldRoom();
    };
    // The press notes the line's position: if streaming moves it before the click lands, the click's hold restores it. It holds nothing itself, so the toggle never moves or redraws under the pointer (a click needs press and release on one node).
    let pressed: FoldAnchor | undefined;
    let pressedAt: { x: number; y: number } | undefined;
    const notePressed = (event: PointerEvent) => {
      const toggle = event.button === 0 && node ? foldToggleAt(event.target, node) : undefined;
      pressedAt = toggle ? { x: event.clientX, y: event.clientY } : undefined;
      pressed = toggle ? holdFold(foldHoldTarget(toggle, node ?? undefined), undefined, toggle) : undefined;
    };
    const dropPressed = () => {
      pressed = undefined;
    };
    // A collapsible header asking to be held (useAnchoredCollapse.ts): a keyboard toggle or a header that is no disclosure button, besides the click above.
    const holdAsked = (event: Event) => {
      const header = event.target as HTMLElement | null;
      if (!node || typeof header?.closest !== "function" || !node.contains(header) || !header.closest(".acpmux-row"))
        return;
      event.preventDefault();
      // A line the reader opened that a new call's regroup moved in its row (KeepOpenedLine.tsx): held where drawn before the regroup while the row settles. Following the latest row, the view stays on it; a click's own hold already keeps its line.
      const regroup = (event as CustomEvent<unknown>).detail;
      if (isRegroupHold(regroup)) {
        if (followingRef.current || foldHolding(foldAnchor.current)) return;
        const hold = holdFold(header);
        hold.top = regroup.top;
        foldAnchor.current = hold;
        holdTop.current = node.scrollTop;
        return;
      }
      const sameClick = Boolean(clicked && clicked.closest(".acpmux-row") === header.closest(".acpmux-row"));
      const wasAtEnd = sameClick ? clickedAtEnd : atEnd();
      settleFold(header);
      const toggle = sameClick ? clicked! : header;
      const bottom = bottomStackFold.current?.toggle === header ? true : beginBottomStackFold(toggle, header, wasAtEnd);
      // The click that asked already holds this line where it was pressed: keep that.
      if (!sameClick) declareFold(header);
      foldAnchor.current = clickFold(header, foldAnchor.current, undefined, toggle);
      holdTop.current = node.scrollTop;
      if (!bottom) keepFoldRoom();
    };
    // The reader scrolling lets go of it.
    const release = (event: Event) => {
      const key = (event as KeyboardEvent).key;
      if (key === "Enter" || key === " ") return;
      if (event.type === "wheel" && !verticalWheel(event as WheelEvent)) return;
      stopBottomStackFold();
      foldAnchor.current = undefined;
    };
    const releases = ["wheel", "touchstart", "keydown"] as const;
    node?.addEventListener("click", holdClicked, { capture: true });
    node?.addEventListener("pointerdown", notePressed, { capture: true });
    node?.addEventListener("pointercancel", dropPressed, { capture: true });
    node?.addEventListener(ANCHORED_COLLAPSE_EVENT, holdAsked);
    for (const name of releases) node?.addEventListener(name, release, { passive: true });
    // The wheel over Jump to latest scrolls the transcript (wheelPassThrough.ts). The chat's own transcript only (a replay has its own screen).
    const main = node?.closest(".acpmux-stage")?.parentElement?.closest<HTMLElement>(".acpmux-main");
    const removeWheel = node && main ? installWheelPassThrough(node, main) : undefined;
    // A drag from the empty margins beside the column selects text (gutterSelect.ts); the view it scrolls past an edge is the reader's scroll. A chat change ends any drag first (`gutterRelease`, below), so a hold is always this chat's.
    const gutter =
      node && thread.current
        ? installGutterSelect(
            node,
            thread.current,
            () => intent.mark(),
            (held) =>
              setHeldRows(
                held
                  ? {
                      session: heldSession.current,
                      rows: held.map((row) => ({
                        ...row,
                        fromEnd: rowsRef.current.length - row.index,
                      })),
                    }
                  : undefined,
              ),
            main,
          )
        : undefined;
    gutterRelease.current = gutter?.release;
    wheelGlide.current = node ? installWheelGlide(node) : undefined;
    return () => {
      wheelGlide.current?.remove();
      wheelGlide.current = undefined;
      stopJump();
      unsubscribeIntent();
      node.ownerDocument.removeEventListener("keydown", endKey);
      unsubscribeQuiet();
      detachIntent();
      removeMomentumHold();
      if (findFrame.current !== undefined) cancelAnimationFrame(findFrame.current);
      findFrame.current = undefined;
      ownerDocument.removeEventListener("pointerup", readerReleased, {
        capture: true,
      });
      ownerDocument.removeEventListener("pointercancel", readerReleased, {
        capture: true,
      });
      ownerDocument.removeEventListener("lostpointercapture", readerReleased, {
        capture: true,
      });
      ownerDocument.defaultView?.removeEventListener("blur", readerReleased);
      for (const name of canceledInputs) ownerDocument.removeEventListener(name, readerCanceled);
      node?.removeEventListener("click", holdClicked, { capture: true });
      node?.removeEventListener(ANCHORED_COLLAPSE_EVENT, holdAsked);
      node?.removeEventListener("pointerdown", notePressed, { capture: true });
      node?.removeEventListener("pointercancel", dropPressed, {
        capture: true,
      });
      for (const name of releases) node?.removeEventListener(name, release);
      removeWheel?.();
      gutterRelease.current = undefined;
      gutter?.remove();
      stopLayoutWatch?.();
      unregisterListScroll();
      if (motionListRef.current === motionList) motionListRef.current = undefined;
    };
  }, [
    dropFoldRoom,
    landForReader,
    startBottomStack,
    stopBottomStackFold,
    slimSend,
    stopFollowMotion,
    stopJump,
    queueSettle,
  ]);
  // A turn's footer (TurnFooter) shows for the turn the reader points at, from after its prompt to its footer. Marked on mounted rows, so hover renders nothing.
  // The chat's one Retry (turns.ts retryScanOf, retryPlacement): the last prompt's reply footer, or the prompt if none. Its ids key the context, so a streamed token redraws no prompt or footer. Scans only the rows this snapshot kept.
  const retryScan = useRef<RetryScan | undefined>(undefined);
  const scannedRetry = useMemo(() => (retryScan.current = retryScanOf(rows, retryScan.current)).target, [rows]);
  const retryTarget = useMemo(
    () => ({
      promptId: scannedRetry.promptId,
      footerId: scannedRetry.footerId,
    }),
    [scannedRetry.promptId, scannedRetry.footerId],
  );
  const finalFooter = useMemo(() => finalFooterId(rows), [rows]);
  /// The row drawn with `data-turn-revealed` while it is the pointed turn's mounted row: a commit that leaves it so (a streamed token) costs one check, not a pass over every row (Leo, 2026-11-04: "never ... acceptable ... linear time growth degradation").
  const markedTurn = useRef<HTMLElement | null>(null);
  const markTurns = useCallback(() => {
    const id = pointedTurn.current;
    const marked = markedTurn.current;
    if (marked ? marked.isConnected && marked.dataset.rowId === id : id === undefined) return;
    marked?.removeAttribute("data-turn-revealed");
    markedTurn.current = null;
    const host = thread.current;
    if (id === undefined || !host) return;
    const name = cssEscape(id);
    const row = host.querySelector<HTMLElement>(`.acpmux-row[data-row-id="${name}"]`);
    row?.setAttribute("data-turn-revealed", "");
    markedTurn.current = row;
  }, []);
  // Mark only when mounted rows, their range, or the last turn change; a no-deps effect scanned every commit, including scroll/follow commits that cannot change these attributes. `pointAt` still calls the callback directly for pointer updates.
  useLayoutEffect(markTurns, [markTurns, rows, range.first, range.last]);
  // Older history pages in whenever the view is within six viewports of the first loaded row, even if the
  // tail is too short to fill them; anchoring above keeps the reader's row in place.
  // A read that drew no row above the first (records that draw nothing) moves historyFrom: ask again.
  const olderLoadKey = `${sessionKey}\u0000${rows[0]?.id ?? ""}\u0000${historyFrom ?? ""}`;
  const olderLoadRequested = useRef<string | undefined>(undefined);
  /// An older page ask not yet settled, and the recheck after an ask that brought nothing.
  const olderAsking = useRef(false);
  const olderRecheck = useRef<ReturnType<typeof setTimeout>>(undefined);
  /// Session whose rows have painted once; only then does it read older history ahead (`checkOlder`).
  const olderPaintedFor = useRef<string | undefined>(undefined);
  /// The latest ask: only its settling re-arms the check, so a late answer to an earlier ask (a chat
  /// switched away from) cannot cancel the recheck of the later one.
  const olderAsk = useRef(0);
  // Reads the scroller's live offset, on every scroll event and each commit: a landing page moves the view
  // and the reader's scroll to the top can land in the same frame, so the rendered offset never changed
  // and a check keyed on it stalled at the top after a few pages (perf100).
  const keptFrom = useRef<string | null | undefined>(undefined);
  /// Tells the client the oldest row in view while following (null once not): a chat streaming under load
  /// sheds oldest records only below it, so no older page is read back at the latest row. Runs where
  /// `checkOlder` does.
  /// Scroller offset and height: from the placement pass (`passView`) while held, else read now.
  const viewOf = (node: HTMLElement) => {
    const view = passView.current;
    if (view && view.node === node && view.writes === scrollWrites(node)) return view;
    return {
      get top() {
        return node.scrollTop;
      },
      get height() {
        return node.clientHeight;
      },
    };
  };
  const keepFromInView = (node: HTMLElement | null) => {
    if (!onKeepFrom) return;
    const view = node && followingRef.current ? viewOf(node) : undefined;
    // With when it begins: a fold, date line or header is a row the client holds under no id of its own.
    const row =
      node && view && view.height > 0
        ? rows[visibleLayoutRange(layout, view.top - scrollOrigin(node), 0, 0).first]
        : undefined;
    const id = row?.id ?? null;
    if (id === keptFrom.current) return;
    keptFrom.current = id;
    onKeepFrom(id, row?.at);
  };
  // Set in render like `followRef` and `motionScroll`: the placement pass and send effect run before any
  // layout effect here and turn following on, so a ref set in a layout effect would still hold the last
  // render's rows (another chat's, or none on first open) when the client is told the row to keep from.
  keepFromNow.current = () => keepFromInView(ref.current);
  // The recheck belongs to the pending ask: once the request moves on, its timer would only wake an idle
  // page for nothing (goal idle-cpu-wakeups: the god chat's one wakeup at rest was this timer).
  const setOlderRequested = (key: string | undefined) => {
    if (olderLoadRequested.current !== key) {
      clearTimeout(olderRecheck.current);
      olderRecheck.current = undefined;
    }
    olderLoadRequested.current = key;
  };
  const checkOlder = () => {
    const node = ref.current;
    keepFromInView(node);
    const view = node ? viewOf(node) : undefined;
    if (!canLoadOlder || !onLoadOlder || !node || !view || view.height === 0) {
      clearTimeout(olderRecheck.current);
      olderRecheck.current = undefined;
      olderAsk.current++;
      olderAsking.current = false;
      setOlderRequested(undefined);
      return;
    }
    // A chat's open reads ahead only after its newest rows painted (`olderPaintedFor`): the older page's fold is
    // one ~150 ms commit, and asked from the first commit it landed before the newest message's frame in 4 of 7
    // opens (goal chat-attach-p95: god p50 352 ms vs small chat's 222). Rows not reaching the view's top still
    // ask at once, so no band above is left blank.
    if (!openIsHeld && olderPaintedFor.current !== sessionKey && node.scrollHeight - (layout.origin ?? 0) > view.height)
      return;
    // Measured from the loaded rows' top, under the room held for history above them.
    const ahead = olderAhead.ahead(view.height * OLDER_AHEAD_VIEWPORTS, view.height, performance.now());
    // A chat that shed older records while following declines the read (direct.ts `loadOlder`); a chat opened
    // at its latest row still reads ahead until history fills `OLDER_AHEAD_VIEWPORTS` above the view.
    if (view.top - (layout.origin ?? 0) >= ahead) {
      // Let the next visit to the threshold request the next page even if the first row did not change.
      setOlderRequested(undefined);
      return;
    }
    if (olderLoadRequested.current === olderLoadKey) return;
    const asked = olderLoadKey;
    setOlderRequested(asked);
    olderAsking.current = true;
    const ask = ++olderAsk.current;
    const askedAt = performance.now();
    window.__cmuxOlderTrace?.("ask", askedAt, ask);
    // A landed page changes the key and the next check asks for the next. An ask that brought nothing (failed or
    // dropped) leaves the key: ask again shortly while the view is near the top. At the very top no scroll event
    // comes, and a check on every render would ask on every streamed chunk (Leo 2026-10-21: a 720-turn chat
    // stopped paging for good).
    const settled = () => {
      window.__cmuxOlderTrace?.("settled", performance.now(), ask);
      if (ask !== olderAsk.current) return;
      olderAsking.current = false;
      clearTimeout(olderRecheck.current);
      olderRecheck.current = undefined;
      if (olderLoadRequested.current !== asked) return;
      olderRecheck.current = setTimeout(() => {
        if (olderLoadRequested.current !== asked) return;
        olderLoadRequested.current = undefined;
        checkOlderNow.current();
      }, OLDER_RECHECK_MS);
    };
    // Rows not reaching the view's top leave a blank band above until the page lands
    // (Leo's NIGHTLY, 2026-11-12: the top ~40% empty above "Received 3 messages").
    // A fold (a turn's end, a send that closes its steps) can draw the held rows in less than a screen: the
    // view then reaches above them, and their page is for rows in sight (https://github.com/manaflow-ai/cmux/issues/73317).
    const fill = openIsHeld || node.scrollHeight - (layout.origin ?? 0) <= node.clientHeight;
    onLoadOlder(fill, olderAhead.rising(askedAt), fill || view.top < (layout.origin ?? 0)).then(() => {
      if (ask === olderAsk.current) olderAhead.read(performance.now() - askedAt);
      settled();
    }, settled);
  };
  useLayoutEffect(() => {
    checkOlderNow.current = checkOlder;
  });
  useLayoutEffect(() => {
    olderScrollTarget.current = undefined;
  }, [sessionId]);
  useLayoutEffect(() => {
    const node = ref.current;
    const target = olderScrollTarget.current;
    if (!node || target === undefined) return;
    if (holdOlderScrollTarget(node, target, latestLayout.current.layout.origin ?? 0))
      olderScrollTarget.current = undefined;
  }, [height, layout.origin, olderLoadKey, renderScroll.top]);
  useEffect(() => {
    checkOlderNow.current();
  }, [canLoadOlder, height, onLoadOlder, olderLoadKey, openIsHeld, renderScroll.top]);
  useEffect(() => {
    if (!hasRows || olderPaintedFor.current === sessionKey) return;
    // A frame callback runs before paint; a task queued from it runs after.
    let task: ReturnType<typeof setTimeout> | undefined;
    const frame = requestAnimationFrame(() => {
      task = setTimeout(() => {
        olderPaintedFor.current = sessionKey;
        checkOlderNow.current();
      }, 0);
    });
    return () => {
      cancelAnimationFrame(frame);
      clearTimeout(task);
    };
  }, [hasRows, sessionKey]);
  useEffect(() => () => clearTimeout(olderRecheck.current), []);
  // Newer history a far-up reader let go of (canLoadNewer) pages back in near the rows' end, mirroring older
  // history: within OLDER_AHEAD_VIEWPORTS, once per page (`newerLoadKey`), retried after an ask that brought nothing.
  const newerLoadKey = `${sessionKey}\u0000${rows.at(-1)?.id ?? ""}\u0000${historyThrough ?? ""}`;
  const newerLoadRequested = useRef<string | undefined>(undefined);
  const newerRecheck = useRef<ReturnType<typeof setTimeout>>(undefined);
  // As `setOlderRequested`: a recheck lives only while its ask is pending.
  const setNewerRequested = (key: string | undefined) => {
    if (newerLoadRequested.current !== key) {
      clearTimeout(newerRecheck.current);
      newerRecheck.current = undefined;
    }
    newerLoadRequested.current = key;
  };
  const checkNewer = () => {
    const node = ref.current;
    if (!canLoadNewer || !onLoadNewer || !node || node.clientHeight === 0) {
      setNewerRequested(undefined);
      return;
    }
    // The rows' end, under the room newer history left (conversation/newerReserve.ts).
    const rowsEnd = measured.layout.totalHeight + THREAD_TOP + topInset;
    if (rowsEnd - (layoutScrollTop(node) + node.clientHeight) >= node.clientHeight * OLDER_AHEAD_VIEWPORTS) {
      setNewerRequested(undefined);
      return;
    }
    if (newerLoadRequested.current === newerLoadKey) return;
    const asked = newerLoadKey;
    setNewerRequested(asked);
    const settled = () => {
      clearTimeout(newerRecheck.current);
      newerRecheck.current = undefined;
      if (newerLoadRequested.current !== asked) return;
      newerRecheck.current = setTimeout(() => {
        if (newerLoadRequested.current !== asked) return;
        newerLoadRequested.current = undefined;
        checkNewerNow.current();
      }, OLDER_RECHECK_MS);
    };
    onLoadNewer().then(settled, settled);
  };
  useLayoutEffect(() => {
    checkNewerNow.current = checkNewer;
  });
  useEffect(() => {
    checkNewerNow.current();
  }, [canLoadNewer, height, onLoadNewer, newerLoadKey, renderScroll.top]);
  useEffect(() => () => clearTimeout(newerRecheck.current), []);
  // The view went to the latest message (scrolled to end, a send) while rows end in history: read the chat's
  // newest page in place of the window (direct.ts `returnToLatest`). Only the view starting to follow counts.
  // A rail jump far back makes the window (`jumpWindow`) while the view still follows, a frame before the jump
  // scrolls; read as a return, it swapped in the newest page and the jump went to the end and back
  // (bench/thread-rail-jump.bench.ts, unloaded case: 872 px moved).
  const followedForReturn = useRef(following);
  useEffect(() => {
    const started = following && !followedForReturn.current;
    followedForReturn.current = following;
    if (started && canLoadNewer) void onReturnToLatest?.();
  }, [following, canLoadNewer, onReturnToLatest]);
  // A Jump to latest pressed while rows end in history waits for the newest page, then goes there.
  useEffect(() => {
    const pending = latestAfterReturn.current;
    if (canLoadNewer || !pending) return;
    latestAfterReturn.current = undefined;
    jumpToLatestRef.current(pending.focused, pending.path);
  }, [canLoadNewer]);
  useEffect(() => {
    olderAhead.reset();
  }, [olderAhead, sessionKey]);
  // A wheel up at the loaded rows' top moves nothing, so no scroll event signals it: ask here unless an ask is out.
  const onWheel = (event: React.WheelEvent<HTMLDivElement>) => {
    // Every agent page holds other chats' changes until this scroll rests (scrollQuiet.ts).
    pageScrollQuiet()?.scrolled();
    // The default moves the offset before paint (in a frame callback, as a synthetic wheel's is applied):
    // the frame guard reads it this frame.
    armFrameGuard();
    // Held at the loaded rows' top, a wheel up moves nothing: the reader is still scrolling up (`rising`).
    if (event.deltaY < 0) olderAhead.wheeledUp(performance.now(), event.deltaMode === 0 ? -event.deltaY : 0);
    const loadedTop = layout.origin ?? 0;
    if (event.deltaY >= 0 || olderAsking.current) return;
    // A fling's first wheel asks as far ahead as its step reaches while a page is read (OlderAhead), a frame
    // before its scroll event.
    if (layoutScrollTop(event.currentTarget) > loadedTop + 0.5) {
      checkOlderNow.current();
      return;
    }
    setOlderRequested(undefined);
    checkOlderNow.current();
  };
  const pointAt = (target: EventTarget | null) => {
    const row = target instanceof Element ? target.closest<HTMLElement>(".acpmux-row") : null;
    const rowId = row?.dataset.rowId;
    if (rowId === pointedRow.current && rows === pointedRows.current) return;
    pointedRow.current = rowId;
    pointedRows.current = rows;
    const from = row ? Number(row.getAttribute("aria-posinset")) - 1 : -1;
    // A prompt shows its own row, never its turn's too: one action row at a time.
    const footer = from >= 0 && rows[from]!.kind !== "user" ? turnFooterFrom(rows, from) : undefined;
    if (footer === pointedTurn.current) return;
    pointedTurn.current = footer;
    markTurns();
  };
  // Jump to latest stays shown once far behind, avoiding flicker near the threshold.
  const below = layout.totalHeight - height - (renderScroll.top - origin);
  useLayoutEffect(() => {
    scrollInputs.current = { layout, rows, height, lift, session: sessionId, onSeen: onSeenRows };
    if (ref.current) paintSoftEdges(ref.current, renderScroll.top - origin, below, renderFollowing);
  });
  // A fold closed at the very bottom pins the view to its end each frame (`beginBottomStackFold`; an open
  // grows down and stops following): a mid-fold render laid out ahead of that pin is not the reader falling
  // behind and must not bring the arrow up (Leo, 2026-11-06: "way too discontinuous", the arrow came up
  // mid-fold under load).
  const jumpShownBefore = jumpShown.current;
  if (renderFollowing || below <= FOLLOW_BOTTOM_DEADBAND_PX) jumpShown.current = false;
  else if (below > JUMP_LATEST_DISTANCE && !bottomStackFold.current) jumpShown.current = true;
  const behind = jumpShown.current;
  // Jump up (jumpUp.ts): where the reader left off, while off screen. The unread "New" line while unread,
  // else the mark their idle stretch pinned once a screen of new content came in below it. Only the
  // reader's acts move it; layout and rows just measure.
  const unreadView = useSyncExternalStore(
    jumpUpOn ? subscribeUnread : NO_SUBSCRIPTION,
    jumpUpOn ? readUnread : NO_UNREAD,
    jumpUpOn ? readUnread : NO_UNREAD,
  );
  const sinceIndex = sinceKey !== undefined ? indexOfRow(rows, SINCE_DIVIDER, sinceHint) : -1;
  const sinceRow = sinceIndex >= 0 ? rows[sinceIndex] : undefined;
  // Whether anything new is under the line (sinceNews.ts): a quiet one draws no line, banner or Jump up
  // target. Stops at the first news row. A running turn's rows are not news, nor a turn that ended with the
  // reader at its bottom (sinceNews.ts `SinceTurnHold`; Leo, 2026-11-25: "dont mark it as new if it's still going").
  const sinceHeld =
    sinceRow !== undefined
      ? sinceHold.spans(rows, sinceIndex, sinceKey, working, renderFollowing && !sessionSwitched)
      : NO_HELD;
  const sinceHasNews = sinceRow !== undefined && sinceNews(rows, sinceIndex, sinceHeld);
  // "157 new messages" (sinceNews.ts `sinceCount`): news under the line, counted from the end back, bounded;
  // only when rows change, never per scroll frame.
  const sinceHeldKey = sinceHeld.map((span) => `${span.from}-${span.to}${span.seen ? "s" : ""}`).join(",");
  const sinceMessages = useMemo(
    () => (sinceHasNews ? sinceCount(rows, sinceIndex, undefined, sinceHeld) : undefined),
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- the spans are new each render; their key is what changes
    [rows, sinceIndex, sinceHasNews, sinceHeldKey],
  );
  useLayoutEffect(() => {
    if (sinceKey === undefined || sinceRow === undefined) return;
    noteUnreadNews(sinceKey, sinceHasNews);
    noteUnreadCount(sinceKey, sinceMessages);
  }, [sinceKey, sinceRow, sinceHasNews, sinceMessages]);
  const jumpUp = jumpButton && jumpUpOn;
  const ownPrompt = jumpUp ? lastOwnPrompt(rows, promptScan, promptAuthor) : undefined;
  // The stretch's place row is read each render: its hint keeps the lookup O(1) while rows append.
  const idleNow = idle.settle({
    topOf: (place) => {
      const index = indexOfRow(rows, place.rowId, idle.hint);
      return index >= 0 ? layout.geometry.topAt(index) + place.offset : undefined;
    },
    rows,
    heightAt: (index) => layout.geometry.heightAt(index),
    indexOf: (place) => indexOfRow(rows, place.rowId, idle.hint),
    totalHeight: layout.totalHeight,
    viewHeight: height,
    lastPrompt: ownPrompt?.id,
  });
  const upTarget = jumpUp
    ? jumpUpTarget(sinceRow && unreadPending(sinceKey, unreadView) ? SINCE_DIVIDER : undefined, idleNow.mark)
    : undefined;
  // The stretch's place and mark are kept for the chat's next load (reload, update, restart): written on
  // change after a hand scroll settles (IdleTracker.keepSoon), and at once when the pane goes.
  useEffect(() => idle.keepSoon());
  useEffect(() => () => idle.keepNow(), [idle]);
  const upIndex = upTarget ? indexOfRow(rows, upTarget.rowId, jumpUpHint) : -1;
  const upTop = upIndex >= 0 ? layout.geometry.topAt(upIndex) + (upTarget?.offset ?? 0) : undefined;
  const upOff = placeOffView(upTop, {
    shownTop,
    height,
    threadTop: THREAD_TOP,
    topInset,
    dockSpace,
  });
  // One control at a time: while Jump to latest shows, Jump up waits (Leo, 2026-11-12: the two stacked are
  // "a bit extra"). A held way back is still Esc's, and Jump to latest goes there too.
  const latestShown = jumpButton && (behind || (needsYou?.elsewhere ?? 0) > 0);
  const upShown = jumpUp && !latestShown && jumpUpShown(upOff, jumpBackHeld);
  // Everything this render drew from the scroll offset, as one key, computed as the render above does it
  // (`ahead`, `view`, `onScreen`, `range`, `warmAt`, `flingMount`, `warm`, `history`, `standIns`, `behind`,
  // soft edges): a scroll frame with the same key commits nothing (`scrollUnchanged`). O(log rows). Jump up
  // reads the offset each render (`upOff`), so it never skips.
  // perf-hot: 0.1ms transcript-scroll-frame
  const scrollDrawsAt = (top: number, delta: number, followed: boolean, shownBefore: boolean, held?: string) => {
    const at = ref.current ? scrollOrigin(ref.current) : 0;
    const shown = top - lift - at;
    const lead = scrollLeadRanges(
      layout,
      shown,
      delta,
      height,
      SCROLL_LEAD_STEPS,
      height * MAX_SCROLL_LEAD_VIEWPORTS,
      height * SCROLL_TRAIL_VIEWPORTS,
    );
    const inView = visibleLayoutRange(layout, shown, height);
    const standIns = standInRun(layout, shown, height, warmStep);
    const run = lead.find((each) => each.first <= inView.first && inView.first < each.last) ?? inView;
    const liveAt = Math.round((top - at) / warmStep) * warmStep;
    const outrun = Math.abs(delta) * SCROLL_LEAD_STEPS > height * WARM_VIEWPORTS;
    const anchor =
      outrun && held !== undefined ? heldWarmAnchor(layout, rows, held) : warmAnchor(layout, rows, liveAt, warmStep);
    const lost = outrun && deferredWarmTop === undefined;
    const warmRun = visibleLayoutRange(
      layout,
      (deferredWarmTop ?? liveAt) - height * HISTORY_VIEWPORTS - warmStep / 2,
      height * (1 + HISTORY_VIEWPORTS + WARM_VIEWPORTS) + warmStep,
    );
    const deferred = followed && historySession !== sessionKey && rows.length > 0 && height > 0;
    const past =
      followed && !deferred
        ? visibleLayoutRange(layout, shown - height * HISTORY_VIEWPORTS, height * HISTORY_VIEWPORTS, 0)
        : undefined;
    const mounted = mergeRowRanges([
      ...(deferred || lost || warmRun.last < run.first || warmRun.first > run.last ? lead : [...lead, warmRun]),
      ...(past ? [past] : []),
    ]);
    const left = layout.totalHeight - height - (top - at);
    const jump =
      followed || left <= FOLLOW_BOTTOM_DEADBAND_PX
        ? false
        : left > JUMP_LATEST_DISTANCE && !bottomStackFold.current
          ? true
          : shownBefore;
    return [
      mounted.map(({ first, last }) => `${first}:${last}`).join(","),
      `${inView.first}:${inView.last}:${run.first}`,
      `${standIns.first}:${standIns.last}`,
      anchor,
      outrun,
      followed,
      jump,
    ].join("|");
  };
  const drawnScroll: ScrollDrawn | undefined =
    sessionSwitched || jumpUp
      ? undefined
      : {
          at: scrollDrawsAt,
          following,
          layout,
          // What this render held, not refs a later in-flight render has moved.
          shown: behind,
          warmAt,
          key: scrollDrawsAt(renderScroll.top, renderScroll.delta, renderFollowing, jumpShownBefore, heldWarmBefore),
        };
  useLayoutEffect(() => {
    scrollDrawn.current = drawnScroll;
    // A render begun before the reader's last scroll event commits that render's offset: recheck the live one
    // next frame. While no frame can skip (`scrollSkipHeld`), every scroll frame rendered, so nothing is owed.
    if (drawnScroll && !scrollSkipHeld() && Math.abs(scrollRef.current.top - unplacedScroll.top) > 0.5)
      scrollPacer.current?.enqueue({ top: scrollRef.current.top, atLatest: followingRef.current });
  });
  // What a press reads (`pressUp`), as of the last commit.
  const upTopRef = useRef({ top: upTop, place: upTarget });
  useLayoutEffect(() => {
    upTopRef.current = { top: upTop, place: upTarget };
  });
  // The button's own `shown` (JumpToLatest below), reported once per change so the toast deck moves in the
  // same frame the button fades.
  const jumpVisible = latestShown;
  const jumpShownReport = useRef(onJumpShownChange);
  useLayoutEffect(() => {
    jumpShownReport.current = onJumpShownChange;
  });
  useLayoutEffect(() => {
    jumpShownReport.current?.(jumpVisible);
  }, [jumpVisible]);
  useLayoutEffect(() => () => jumpShownReport.current?.(false), []);
  // CHAT SWITCH PLAY: the last layout effect, so the new chat's rows are placed and scrolled where they will
  // be drawn when the play picks visible ones (CHAT SWITCH MOTION above).
  useLayoutEffect(() => {
    if (!switchPending.current || !hasRows) return;
    switchPending.current = false;
    switchPlay.current = playChatSwitch(ref.current, switchArm, switchPlay.current);
  }, [sessionId, hasRows, switchArm]);
  // The prompt rail's box: view height less the bottom stack at its smallest for this height (composer at
  // rest). A growing composer, an opening tray or bar, or a followed view's lift leaves it; a new height,
  // chat or stack starts over.
  // Another stack's first measure comes in the layout effect after this render (`dockSpace` still holds the
  // old one), so it starts from none and takes that measure.
  const restingSpace = useRestingDock(height, sessionId, dock, dockSpace);
  // A stack not measured since it came (the latch's 0) reads as it is now.
  // Below a floating tab row (`topInset`): the rail centers in the view the row leaves (threadMinimap.css).
  // `live` is the stack's top now: the rail's foot and card stay above it (ThreadMinimap `railBox`).
  const railBox = {
    height: height - topInset,
    foot: height - topInset - (restingSpace || dockSpace),
    live: height - topInset - dockSpace,
  };
  // Each mounted row's frame, its props worked out again only for rows whose rows or inputs changed
  // (`drawRowFrames`): a streamed token redoes the live row's alone.
  /// `aria-setsize` on the mounted rows, written to the nodes instead of passed to each one. It is a
  /// whole-list number (`rows.length`, or -1 while older history can still be paged in), so a row
  /// that arrived changed it for every mounted row at once and React redrew them all: at 1,500 rows
  /// while a reply streamed, `rowprop:setSize` was the first differing prop in 34 of the p95 frame's
  /// 41 row renders (composer-typing.bench.ts, cmux#45237). A row that arrives must cost its own
  /// draw, not the mounted window's. A screen reader reads the attribute. The row writes it on its
  /// own mount, from this ref; a changed length is swept below.
  const setSize = String(canLoadOlder ? -1 : rows.length);
  // The ref is written by the sweep below, never in render: a thrown-away render must leave nothing behind.
  // A row's mount effect runs before the sweep and reads the last commit's length; if this commit changed it,
  // the sweep writes every row anyway.
  const setSizeRef = useRef(setSize);
  const rowsSettledBefore = useMemo(() => settledBefore(rows, skipSettledRows), [rows, skipSettledRows]);
  const rowFrames = drawRowFrames(rowFrameCache, rowFrameSources, {
    skipSettledRows,
    settledBefore: rowsSettledBefore,
    rows,
    mountedRanges,
    geometry: layout.geometry,
    // A followed view's offset is not where rows draw until the placement pass runs: none skipped then.
    // Scrolled up, `shownTop` is the offset this commit draws at.
    viewTop: shownTop,
    viewHeight: renderFollowing ? 0 : height,
    // A followed view shelves rows far above it (conversation/shelvedRows.ts); scrolled up, none.
    shelfAbove: shelfLine(renderFollowing && !sessionSwitched, shownTop, height),
    frameKey,
    registry,
    setSizeRef,
    rowWidth: scaledRowWidth,
    expanded,
    observer,
    queueDrawn,
    sentPromptIds: sentPromptIdsForRender,
    // A session switch is a load, not a live arrival. The reset effect runs after this render, so gate here
    // too, or a reused row id animates once.
    enters: !sessionChanged || tookSession,
    onEntered,
    loadFades: !sessionChanged,
    onLoadFaded,
    onOlderShown,
    activeRowId: effectiveActiveRowId,
    selectedRows,
    tabStopId,
    finalFooter,
    onFocus: rowFocus,
    onRowKeyDown: handleRowKeyDown,
    onToggleActivity: toggleRow,
    onLoadFold,
    onOpenDiff,
    streams,
    sessionId,
    githubRepository,
    rowRepositories,
    scopeAt,
  });
  /// Only a changed length sweeps the mounted rows; a streamed token reads none (`test/transcript-fold-anchor.test.tsx`
  /// counts passes over the rows, and a token during a fold must run none). `[data-row-id]` keeps the write off
  /// a fold's ghost copies, which keep the row class but have this attribute stripped on purpose
  /// (conversation/turnFold.ts `ghostOf`).
  useLayoutEffect(() => {
    setSizeRef.current = setSize;
    const threadNode = thread.current;
    if (!threadNode) return;
    for (const node of threadNode.querySelectorAll<HTMLElement>(":scope > .acpmux-row[data-row-id]"))
      if (node.getAttribute("aria-setsize") !== setSize) node.setAttribute("aria-setsize", setSize);
  }, [setSize]);
  // One identity for the pane's life: a wheel tick re-renders the transcript, and a new handler each time
  // redrew Jump to latest too (render-counts.bench.ts `scroll`).
  const onJumpLatest = useStableCallback((focused: boolean) => {
    // One press, one move: to the latest message if this chat's ask waits there (or none is
    // open), else to the next chat's ask. With no ask open it is Jump to latest, regardless of `behind`.
    const asks = needsYou?.count ?? 0;
    const here = asks - (needsYou?.elsewhere ?? 0);
    const scroll = asks === 0 || (behind && here > 0);
    if (scroll) jumpToLatest(focused);
    if (needsYou && asks > 0) needsYou.next(scroll);
  });
  if (renderStart > 0) acpmuxPerf.span("vt.body", performance.now() - renderStart);
  return drawTranscriptShell({
    readOnly,
    retryTarget,
    livePulse,
    runDisclosure,
    ref,
    // The steady arm's send enters like the slim arm's (bubble fades in).
    slimFollow: slimSend,
    liveLineMounted,
    onAnchor,
    t,
    onScroll,
    onWheel,
    renderScroll,
    origin,
    renderFollowing,
    jumpButton,
    behind,
    dockSpace,
    corner,
    dockHoles,
    topInset,
    showMinimap,
    rows,
    layout,
    height,
    rowsChange,
    earlier,
    canLoadNewer,
    canLoadOlder,
    footRoom: measured.footRoom,
    openHeld: openIsHeld,
    loading,
    later,
    promptCount,
    loadThrough,
    loadPromptIndex,
    loadTurnPreview,
    sessionId,
    room,
    railBox,
    paneWidth,
    width,
    minimapPlaced,
    endReserve,
    find,
    countReveal,
    findReveal,
    lane,
    lift,
    standIns,
    frameKey,
    thread,
    pointAt,
    rowFrames,
    afterLatest,
    dockHeight,
    sinceKey,
    onJumpToSince,
    sinceRow,
    clearTop,
    sinceIndex,
    jumpUp,
    upShown,
    jumpBackHeld,
    pressUp,
    working,
    onJumpLatest,
    needsYou,
  });
}

const TranscriptViewMemo = React.memo(TranscriptView);
const AnchoredListMemo = React.memo(AnchoredList);
/// Each transcript's own key for its growth room's idle task.
let growthRoomKeys = 0;
const TanStackTranscriptMemo = React.memo(TanStackTranscript);
