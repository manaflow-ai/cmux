// Clean, pretext-free agent chat timeline built on @tanstack/virtual-core (anchorTo: "end"),
// shadcn MessageScroller compound primitives, and cmux's preserved visual tokens and row renderers.
import React, { useRef, useState, type CSSProperties, type MutableRefObject, type Ref } from "react";
import {
  MessageScroller,
  MessageScrollerButton,
  MessageScrollerContent,
  MessageScrollerProvider,
  MessageScrollerViewport,
} from "../../../ui/chat/MessageScroller";
import { useMessageScroller } from "../../../ui/chat/messageScrollerContext";
import { useElementHeight } from "../../../ui/chat/useElementHeight";
import { SHOWN_SCROLLER_ATTRIBUTE } from "../../../scrollers";
import { WEB_SWAP_KEPT_SCROLL } from "../../../pages/shared/webSwap";
import { ChatFindBar } from "../conversation/ChatFindBar";
import {
  findMemberRowId,
  FindReveal,
  findRowIndex,
  type ChatFind,
  type FindRevealTarget,
} from "../conversation/chatFind";
import { copyTextResult } from "../conversation/clipboard";
import { GuestActionsBoundary } from "../conversation/GuestActionsBoundary";
import { LiveLinePulseContext } from "../conversation/liveLinePulse";
import { newReferenceScopeCache, referenceScopes, type ReferenceScopeCache } from "../conversation/bareReferences";
import { writeScrollTop } from "../conversation/scrollController";
import { UnreadBanner } from "../conversation/SinceDivider";
import { transcriptRangeText } from "../conversation/transcriptCopy";
import { RetryTargetContext } from "../conversation/turnActions";
import { foldCovers, retryTargetIn } from "../conversation/turns";
import { useRowRepositories } from "../conversation/useRowRepositories";
import type { Folds } from "../conversation/viewFolds";
import { WaitSpinner } from "../conversation/WaitSpinner";
import { useStreamAppendDeclaration } from "../devMotionAudit";
import { useT } from "../i18n";
import { rowsDrawnNow } from "../liveThought";
import { finalFooterId, isLiveLine, REST_GAP, rowFrameKey, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import type { TranscriptNeedsYou } from "../needsYou/JumpPill";
import { PANE_MARK_DELAY_MS } from "../paneLoadingTiming";
import { useCountedRender } from "../perfRender";
import type { PromptHeads } from "../promptHeads";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import type { NativeRegistry, OpenDiff } from "../rows/rowProps";
import { experimentArm } from "../../../experiments/experiment";
import { jumpUpButton } from "../jumpUp.experiment";
import { JumpToLatest, JumpUp } from "./JumpButtons";
import type { LiveTailStore } from "./liveTailStore";
import { OlderLoadingMark } from "./OlderLoadingMark";
import { EMPTY_ROW_SELECTION, stepRowSelection, type RowSelectionState } from "./rowNavigation";
import { estimateRowHeight } from "./rowSpacing";
import { RowContent } from "./TimelineRow";
import { TimelineRowList } from "./TimelineRowList";
import { useLiveRows } from "./useLiveRows";
import { useTimelineBridge, type ScrollAnchor } from "./useTimelineBridge";
import { useTimelineScroll } from "./useTimelineScroll";
import "../jumpPair.css";
import "../jumpPlace.css";
import "./timeline.css";

export { JumpToLatest, JumpUp, RowContent };
export type { ScrollAnchor };

const THREAD_TOP_PADDING = 16;
const SCROLL_END_THRESHOLD = 80;

export type ChatTimelineProps = {
  rows: readonly AcpmuxRow[];
  streams?: boolean;
  liveTailStore?: LiveTailStore;
  earlier?: PromptHeads;
  promptCount?: number;
  loadThrough?: (seq: number) => Promise<boolean>;
  loadPromptIndex?: () => Promise<boolean>;
  loadTurnPreview?: (seq: number) => Promise<string | undefined>;
  sessionId?: string;
  openAt?: ScrollAnchor;
  onAnchor?: (anchor: ScrollAnchor | null) => void;
  onFollowingAnchor?: (anchor: ScrollAnchor | null) => void;
  anchorNow?: MutableRefObject<(() => ScrollAnchor | null | undefined) | undefined>;
  placeNow?: Ref<(rowId: string | null) => boolean>;
  inViewNow?: MutableRefObject<(() => readonly string[] | null) | undefined>;
  onSeenRows?: (rows: readonly AcpmuxRow[]) => void;
  heldWorkedClosing?: MutableRefObject<boolean>;
  rowsAreCopy?: boolean;
  working?: boolean;
  jumpButton?: boolean;
  needsYou?: TranscriptNeedsYou;
  dock?: HTMLElement | null;
  dockPending?: boolean;
  stackOutside?: boolean;
  queueWithdrawn?: readonly string[];
  queueIds?: readonly string[];
  queuedTail?: readonly AcpmuxRow[];
  focusComposer?: () => void;
  onToggleActivity: (id: string, covers?: readonly string[]) => void;
  onLoadFold?: (fold: number) => Promise<void>;
  onOpenDiff?: OpenDiff;
  expanded: Folds;
  registry?: NativeRegistry;
  canLoadOlder?: boolean;
  noOlderTurns?: boolean;
  historyFrom?: number;
  onLoadOlder?: (fill: boolean, rising: boolean, near: boolean) => Promise<void>;
  canLoadNewer?: boolean;
  historyThrough?: number;
  later?: PromptHeads;
  onLoadNewer?: () => Promise<void>;
  onReturnToLatest?: () => Promise<void>;
  sends?: number;
  onFollowingChange?: (following: boolean) => void;
  onKeepFrom?: (rowId: string | null, at?: number) => void;
  onJumpShownChange?: (shown: boolean) => void;
  githubRepository?: string;
  fallbackRepository?: string;
  sourceRows?: readonly AcpmuxRow[];
  find?: ChatFind;
  reveal?: { rowId: string; key: number; toolId: string; land?: true };
  coldOpen?: number;
  loading?: boolean;
  clockOffset?: number;
  onColdOpenShown?: (open: number) => void;
  afterLatest?: React.ReactNode;
  sinceKey?: string;
  promptAuthor?: string;
  onJumpToSince?: () => void;
  showMinimap?: boolean;
  readOnly?: boolean;
  rehearsal?: boolean;
  endReserve?: number;
  minimapBeside?: boolean;
  topInset?: number;
  corner?: React.ReactNode;
};

function ReadOnlyBoundary({ readOnly, children }: { readOnly: boolean; children: React.ReactNode }) {
  return readOnly ? <GuestActionsBoundary>{children}</GuestActionsBoundary> : <>{children}</>;
}

function TimelineJumpControls({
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

function resolveFindRevealTarget(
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

const writeTimelineScrollTop = (element: HTMLElement, top: number) => {
  writeScrollTop(element, top, "follow");
};

type InnerProps = ChatTimelineProps & {
  rows: readonly AcpmuxRow[];
  livePulse: React.ContextType<typeof LiveLinePulseContext>;
  rowIndexById: ReadonlyMap<string, number>;
  dockSpace: number;
  userInputSeqRef: MutableRefObject<number>;
};

function ChatTimelineInner({
  rows,
  livePulse,
  rowIndexById,
  dockSpace,
  userInputSeqRef,
  streams = false,
  liveTailStore,
  sessionId,
  onToggleActivity,
  onLoadFold,
  onOpenDiff,
  expanded,
  registry: givenRegistry,
  readOnly = false,
  canLoadOlder = false,
  historyFrom,
  canLoadNewer = false,
  onLoadOlder,
  onLoadNewer,
  onReturnToLatest,
  githubRepository,
  fallbackRepository,
  sourceRows,
  find,
  reveal,
  working = false,
  jumpButton = false,
  needsYou,
  focusComposer,
  onAnchor,
  onFollowingAnchor,
  anchorNow,
  placeNow,
  inViewNow,
  onSeenRows,
  sends = 0,
  onFollowingChange,
  onKeepFrom,
  onJumpShownChange,
  coldOpen,
  onColdOpenShown,
  loading = false,
  afterLatest,
  sinceKey,
  onJumpToSince,
  topInset = 0,
  corner,
}: InnerProps) {
  const t = useT();
  const { virtualizer, isAtEnd, scrollToEnd } = useMessageScroller();
  const { virtualItems, totalSize, jumpShown: virtualJumpShown } = virtualizer.snapshot;
  const registry = givenRegistry ?? (readOnly ? readOnlyRegistry : defaultRegistry);
  const [selection, setSelection] = useState<RowSelectionState>(EMPTY_ROW_SELECTION);

  const getIndexById = (id: string) => rowIndexById.get(id) ?? -1;

  const refSource = sourceRows ?? rows;
  const referenceScopeCache: ReferenceScopeCache = newReferenceScopeCache();
  const scopeOf = referenceScopes(refSource, referenceScopeCache);
  const rowRepositories = useRowRepositories(refSource, githubRepository, fallbackRepository);
  const retryTarget = retryTargetIn(rows);
  const finalFooter = finalFooterId(rows);
  const jumpShown = jumpButton && virtualJumpShown;

  const { repaintFindHighlights } = useTimelineBridge({
    virtualizer,
    rows,
    virtualItems,
    isAtEnd,
    canLoadOlder,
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
  });

  const syncTimelineScroll = useTimelineScroll({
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
  });
  const showJumpUp = jumpButton && experimentArm(jumpUpButton) === "on";

  const findRevealValue = resolveFindRevealTarget(rows, rowIndexById, reveal, find, repaintFindHighlights);

  const toggleActivityRow = (id: string) => {
    const idx = rowIndexById.get(id);
    const clicked = idx !== undefined ? rows[idx] : undefined;
    onToggleActivity(id, clicked ? foldCovers(clicked) : undefined);
  };

  const focusTimelineRow = (id: string) => {
    setSelection((prev) =>
      prev.activeId === id ? prev : { activeId: id, anchorId: prev.anchorId ?? id, selectedIds: prev.selectedIds },
    );
  };

  const stepRowKeyboard = (index: number, event: React.KeyboardEvent<HTMLElement>) => {
    const key = event.key;
    if ((event.metaKey || event.ctrlKey) && key.toLowerCase() === "c") {
      const nativeSelection = window.getSelection()?.toString();
      const targetIds =
        selection.selectedIds.size > 0 ? [...selection.selectedIds] : rows[index] ? [rows[index].id] : [];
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
      virtualizer.scrollToIndex(targetIndex, { align: "auto" });
    }
  };

  const jumpToLatestRow = (focused: boolean) => {
    if (canLoadNewer && onReturnToLatest) {
      void onReturnToLatest();
    }
    scrollToEnd();
    if (focused) focusComposer?.();
  };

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
    | CSSProperties
    | undefined;
  const tabStopId = selection.activeId ?? (virtualItems[0] ? rows[virtualItems[0].index]?.id : undefined);

  return (
    <ReadOnlyBoundary readOnly={readOnly}>
      <RetryTargetContext.Provider value={retryTarget}>
        <LiveLinePulseContext.Provider value={livePulse}>
          <FindReveal.Provider value={findRevealValue}>
            <MessageScroller className="acpmux-transcript" data-read-only-transcript={readOnly ? "" : undefined}>
              {find?.open && <ChatFindBar find={find} />}
              {corner && (
                <div className="acpmux-view-corner acpmux-timeline-corner" data-zone="top-end">
                  {corner}
                </div>
              )}
              {sinceOffscreen && sinceRow?.since && sinceKey && onJumpToSince && (
                <UnreadBanner
                  mark={sinceKey}
                  turns={sinceRow.since.turns}
                  firstNewAt={rows[sinceIndex + 1]?.at ?? sinceRow.at}
                  onJump={onJumpToSince}
                />
              )}
              <MessageScrollerViewport
                className="acpmux-scroll"
                role="feed"
                aria-label={t("transcript.label")}
                data-live-line={liveLineMounted || undefined}
                data-read-only-transcript={readOnly ? "" : undefined}
                data-jump-shown={jumpShown || undefined}
                data-docked={dockSpace > 0 || undefined}
                data-loads-older={canLoadOlder || undefined}
                style={scrollerStyle}
                onScroll={syncTimelineScroll}
                {...{ [SHOWN_SCROLLER_ATTRIBUTE]: "" }}
                {...(onAnchor ? { [WEB_SWAP_KEPT_SCROLL]: "kept" } : {})}
              >
                {loading && rows.length === 0 && (
                  <output className="acpmux-transcript-loading" aria-label={t("transcript.loading")}>
                    <WaitSpinner size={20} loading delayMs={PANE_MARK_DELAY_MS} />
                  </output>
                )}
                {showOlderSpinner && (
                  <OlderLoadingMark label={t("transcript.loadingOlder")} style={{ top: Math.max(4, topInset) }} />
                )}
                <MessageScrollerContent className="acpmux-thread acpmux-spacer">
                  {(visibleItems) => (
                    <TimelineRowList
                      virtualItems={visibleItems}
                      rows={rows}
                      registry={registry}
                      sessionId={sessionId}
                      streams={streams}
                      liveTailStore={liveTailStore}
                      expanded={expanded}
                      finalFooter={finalFooter}
                      selection={selection}
                      tabStopId={tabStopId}
                      githubRepository={githubRepository}
                      rowRepositories={rowRepositories}
                      referenceScopeCache={referenceScopeCache}
                      scopeOf={scopeOf}
                      onToggleActivity={toggleActivityRow}
                      onLoadFold={onLoadFold}
                      onOpenDiff={onOpenDiff}
                      onFocusRow={focusTimelineRow}
                      onRowKeyDown={stepRowKeyboard}
                    />
                  )}
                </MessageScrollerContent>
              </MessageScrollerViewport>
              {afterLatest && <div className="acpmux-transcript-after-latest">{afterLatest}</div>}
              {jumpButton && (
                <TimelineJumpControls
                  showJumpUp={showJumpUp}
                  working={working}
                  needsYou={needsYou}
                  dockSpace={dockSpace}
                  onJumpUp={() => {
                    if (sinceIndex >= 0) {
                      onJumpToSince?.();
                    } else if (rows.length > 0) {
                      virtualizer.scrollToIndex(0, { align: "start" });
                    }
                  }}
                  onJumpLatest={jumpToLatestRow}
                />
              )}
            </MessageScroller>
          </FindReveal.Provider>
        </LiveLinePulseContext.Provider>
      </RetryTargetContext.Provider>
    </ReadOnlyBoundary>
  );
}

export function ChatTimeline(props: ChatTimelineProps) {
  useCountedRender("transcript");
  useStreamAppendDeclaration(props.working === true);

  const userInputSeqRef = useRef(0);
  const { rows, livePulse } = useLiveRows(props.rows, Boolean(props.streams));
  const dockHeight = useElementHeight(props.stackOutside ? null : props.dock);
  const dockSpace = props.stackOutside ? 0 : dockHeight;

  const rowIndexById = new Map<string, number>();
  for (let i = 0; i < rows.length; i += 1) {
    rowIndexById.set(rows[i]!.id, i);
  }

  const getItemKey = (index: number) => {
    const row = rows[index];
    return row ? rowFrameKey(row) : index;
  };
  const estimateSize = (index: number) => estimateRowHeight(rows[index]);
  const getIndexById = (id: string) => rowIndexById.get(id) ?? -1;
  const noteUserInput = () => {
    userInputSeqRef.current += 1;
  };

  const initialIdx = props.openAt ? rowIndexById.get(props.openAt.rowId) : undefined;
  const initialIndex = initialIdx !== undefined && initialIdx >= 0 ? initialIdx : undefined;

  return (
    <MessageScrollerProvider
      key={props.sessionId ?? "__default__"}
      count={rows.length}
      getItemKey={getItemKey}
      estimateSize={estimateSize}
      getIndexById={getIndexById}
      overscan={8}
      paddingStart={(props.topInset ?? 0) + THREAD_TOP_PADDING}
      paddingEnd={dockSpace + REST_GAP}
      scrollEndThreshold={SCROLL_END_THRESHOLD}
      autoScroll={true}
      onWriteScrollTop={writeTimelineScrollTop}
      onFollowingChange={props.onFollowingChange}
      onUserInput={noteUserInput}
      initialIndex={initialIndex}
      initialOffsetInItem={props.openAt?.offset ?? 0}
    >
      <ChatTimelineInner
        {...props}
        rows={rows}
        livePulse={livePulse}
        rowIndexById={rowIndexById}
        dockSpace={dockSpace}
        userInputSeqRef={userInputSeqRef}
      />
    </MessageScrollerProvider>
  );
}
