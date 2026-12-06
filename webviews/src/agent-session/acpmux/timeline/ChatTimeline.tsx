// Clean, pretext-free agent chat timeline built on @tanstack/virtual-core (anchorTo: "end"),
// shadcn MessageScroller compound primitives, and cmux's preserved visual tokens and row renderers.
import React, { useRef, useState, type CSSProperties, type MutableRefObject } from "react";
import {
  MessageScroller,
  MessageScrollerContent,
  MessageScrollerProvider,
  MessageScrollerViewport,
} from "../../../ui/chat/MessageScroller";
import { useMessageScroller } from "../../../ui/chat/messageScrollerContext";
import { useElementHeight } from "../../../ui/chat/useElementHeight";
import { SHOWN_SCROLLER_ATTRIBUTE } from "../../../scrollers";
import { WEB_SWAP_KEPT_SCROLL } from "../../../pages/shared/webSwap";
import { ChatFindBar } from "../conversation/ChatFindBar";
import type { LiveLinePulseContext } from "../conversation/liveLinePulse";
import { newReferenceScopeCache, referenceScopes, type ReferenceScopeCache } from "../conversation/bareReferences";
import { writeScrollTop } from "../conversation/scrollController";
import { UnreadBanner } from "../conversation/SinceDivider";
import { foldCovers, retryTargetIn } from "../conversation/turns";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { WaitSpinner } from "../conversation/WaitSpinner";
import { useStreamAppendDeclaration } from "../devMotionAudit";
import { useT } from "../i18n";
import { finalFooterId, isLiveLine, REST_GAP, rowFrameKey, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { PANE_MARK_DELAY_MS } from "../paneLoadingTiming";
import { useCountedRender } from "../perfRender";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import { experimentArm } from "../../../experiments/experiment";
import { jumpUpButton } from "../jumpUp.experiment";
import type { ChatTimelineProps } from "./chatTimelineTypes";
import { JumpToLatest, JumpUp } from "./JumpButtons";
import { LiveTailStore } from "./liveTailStore";
import { OlderLoadingMark } from "./OlderLoadingMark";
import {
  EMPTY_ROW_SELECTION,
  handleTimelineRowKeyDown,
  resolveFindRevealTarget,
  type RowSelectionState,
} from "./rowNavigation";
import { estimateRowHeight } from "./rowSpacing";
import { TimelineJumpControls, TimelineProviders } from "./timelineHelpers";
import { TimelineMinimap } from "./TimelineMinimap";
import { RowContent } from "./TimelineRow";
import { TimelineRowList } from "./TimelineRowList";
import { OLDER_SPINNER_BOX } from "./transcriptLoading";
import { useLiveRows } from "./useLiveRows";
import { useTimelineBridge, type ScrollAnchor } from "./useTimelineBridge";
import { useTimelineScroll } from "./useTimelineScroll";
import "../jumpPair.css";
import "../jumpPlace.css";
import "./timeline.css";

export { JumpToLatest, JumpUp, RowContent };
export type { ChatTimelineProps, ScrollAnchor };

const THREAD_TOP_PADDING = 16;
const SCROLL_END_THRESHOLD = 80;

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

function ChatTimelineInner(props: InnerProps) {
  const {
    rows,
    livePulse,
    rowIndexById,
    dockSpace,
    userInputSeqRef,
    streams = false,
    liveTailStore,
    sessionId,
    readOnly = false,
    canLoadOlder = false,
    canLoadNewer = false,
    find,
    reveal,
    working = false,
    jumpButton = false,
    sends = 0,
    loading = false,
    sinceKey,
    showMinimap = true,
    minimapBeside = false,
    topInset = 0,
  } = props;
  const t = useT();
  const { virtualizer, isAtEnd, scrollToEnd } = useMessageScroller();
  const { virtualItems, totalSize, jumpShown: virtualJumpShown } = virtualizer.snapshot;
  const registry = props.registry ?? (readOnly ? readOnlyRegistry : defaultRegistry);
  const [selection, setSelection] = useState<RowSelectionState>(EMPTY_ROW_SELECTION);

  const getIndexById = (id: string) => rowIndexById.get(id) ?? -1;

  const refSource = props.sourceRows ?? rows;
  const referenceScopeCache: ReferenceScopeCache = newReferenceScopeCache();
  const scopeOf = referenceScopes(refSource, referenceScopeCache);
  const rowRepositories = useRowRepositories(refSource, props.githubRepository, props.fallbackRepository);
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
    coldOpen: props.coldOpen,
    onColdOpenShown: props.onColdOpenShown,
    onAnchor: props.onAnchor,
    onJumpShownChange: props.onJumpShownChange,
    jumpShown,
    onReturnToLatest: props.onReturnToLatest,
    anchorNow: props.anchorNow,
    placeNow: props.placeNow,
    inViewNow: props.inViewNow,
    getIndexById,
    userInputSeqRef,
  });

  const syncTimelineScroll = useTimelineScroll({
    virtualizer,
    rows,
    totalSize,
    sessionId,
    canLoadOlder,
    historyFrom: props.historyFrom,
    onLoadOlder: props.onLoadOlder,
    canLoadNewer,
    onLoadNewer: props.onLoadNewer,
    onAnchor: props.onAnchor,
    onFollowingAnchor: props.onFollowingAnchor,
    onSeenRows: props.onSeenRows,
    onKeepFrom: props.onKeepFrom,
  });
  const showJumpUp = jumpButton && experimentArm(jumpUpButton) === "on";
  const findRevealValue = resolveFindRevealTarget(rows, rowIndexById, reveal, find, repaintFindHighlights);

  const toggleActivityRow = (id: string) => {
    const idx = rowIndexById.get(id);
    const clicked = idx !== undefined ? rows[idx] : undefined;
    props.onToggleActivity(id, clicked ? foldCovers(clicked) : undefined);
  };

  const focusTimelineRow = (id: string) => {
    setSelection((prev) =>
      prev.activeId === id ? prev : { activeId: id, anchorId: prev.anchorId ?? id, selectedIds: prev.selectedIds },
    );
  };

  const stepRowKeyboard = (index: number, event: React.KeyboardEvent<HTMLElement>) => {
    handleTimelineRowKeyDown({
      index,
      event,
      rows,
      selection,
      setSelection,
      scrollToIndex: (targetIndex) => virtualizer.scrollToIndex(targetIndex, { align: "auto" }),
    });
  };

  const jumpToLatestRow = (focused: boolean) => {
    if (canLoadNewer && props.onReturnToLatest) {
      void props.onReturnToLatest();
    }
    scrollToEnd();
    if (focused) props.focusComposer?.();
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
    <TimelineProviders
      readOnly={readOnly}
      sessionId={sessionId}
      retryTarget={retryTarget}
      livePulse={livePulse}
      findReveal={findRevealValue}
    >
      <MessageScroller className="acpmux-transcript" data-read-only-transcript={readOnly ? "" : undefined}>
        {props.corner && (
          <div className="acpmux-view-corner acpmux-timeline-corner" data-zone="top-end">
            {props.corner}
          </div>
        )}
        {sinceOffscreen && sinceRow?.since && sinceKey && props.onJumpToSince && (
          <UnreadBanner
            mark={sinceKey}
            turns={sinceRow.since.turns}
            firstNewAt={rows[sinceIndex + 1]?.at ?? sinceRow.at}
            onJump={props.onJumpToSince}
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
          data-minimap-beside={minimapBeside || undefined}
          style={scrollerStyle}
          onScroll={syncTimelineScroll}
          {...{ [SHOWN_SCROLLER_ATTRIBUTE]: "" }}
          {...(props.onAnchor ? { [WEB_SWAP_KEPT_SCROLL]: "kept" } : {})}
        >
          {showMinimap && (
            <TimelineMinimap
              rows={rows}
              sessionId={sessionId}
              earlier={props.earlier}
              later={props.later}
              promptCount={props.promptCount}
              loadThrough={props.loadThrough}
              loadPromptIndex={props.loadPromptIndex}
              loadTurnPreview={props.loadTurnPreview}
              dockSpace={dockSpace}
              topInset={topInset}
              readOnly={readOnly}
            />
          )}
          {find?.open && <ChatFindBar find={find} />}
          {loading && rows.length === 0 && (
            <output className="acpmux-transcript-loading" aria-label={t("transcript.loading")}>
              <WaitSpinner size={20} loading delayMs={PANE_MARK_DELAY_MS} />
            </output>
          )}
          {showOlderSpinner && <OlderLoadingMark label={t("transcript.loadingOlder")} style={{ top: topInset + 4 }} />}
          <MessageScrollerContent className="acpmux-thread acpmux-spacer">
            {(visibleItems) => (
              <TimelineRowList
                virtualItems={visibleItems}
                rows={rows}
                registry={registry}
                sessionId={sessionId}
                streams={streams}
                liveTailStore={liveTailStore}
                expanded={props.expanded}
                finalFooter={finalFooter}
                selection={selection}
                tabStopId={tabStopId}
                githubRepository={props.githubRepository}
                rowRepositories={rowRepositories}
                referenceScopeCache={referenceScopeCache}
                scopeOf={scopeOf}
                onToggleActivity={toggleActivityRow}
                onLoadFold={props.onLoadFold}
                onOpenDiff={props.onOpenDiff}
                onFocusRow={focusTimelineRow}
                onRowKeyDown={stepRowKeyboard}
              />
            )}
          </MessageScrollerContent>
        </MessageScrollerViewport>
        {props.afterLatest && <div className="acpmux-transcript-after-latest">{props.afterLatest}</div>}
        {jumpButton && (
          <TimelineJumpControls
            showJumpUp={showJumpUp}
            working={working}
            needsYou={props.needsYou}
            dockSpace={dockSpace}
            onJumpUp={() => {
              if (sinceIndex >= 0) {
                props.onJumpToSince?.();
              } else if (rows.length > 0) {
                virtualizer.scrollToIndex(0, { align: "start" });
              }
            }}
            onJumpLatest={jumpToLatestRow}
          />
        )}
      </MessageScroller>
    </TimelineProviders>
  );
}

export function ChatTimeline(props: ChatTimelineProps) {
  useCountedRender("transcript");
  useStreamAppendDeclaration(props.working === true);

  const userInputSeqRef = useRef(0);
  const [internalTailStore] = useState(() => new LiveTailStore());
  const tailStore = props.liveTailStore ?? internalTailStore;
  const { rows, livePulse } = useLiveRows(props.rows, Boolean(props.streams), tailStore);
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
  const olderTopReserve = props.canLoadOlder ? OLDER_SPINNER_BOX : 0;

  return (
    <MessageScrollerProvider
      key={props.sessionId ?? "__default__"}
      count={rows.length}
      getItemKey={getItemKey}
      estimateSize={estimateSize}
      getIndexById={getIndexById}
      overscan={8}
      paddingStart={(props.topInset ?? 0) + THREAD_TOP_PADDING + olderTopReserve}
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
        liveTailStore={tailStore}
        livePulse={livePulse}
        rowIndexById={rowIndexById}
        dockSpace={dockSpace}
        userInputSeqRef={userInputSeqRef}
      />
    </MessageScrollerProvider>
  );
}
