// Clean, pretext-free agent chat timeline built on @tanstack/virtual-core (anchorTo: "end"),
// shadcn MessageScroller compound primitives, and cmux's preserved visual tokens and row renderers.
import type React from "react";
import { useEffect, useLayoutEffect, useRef, useState, type MutableRefObject } from "react";
import {
  MessageScroller,
  MessageScrollerContent,
  MessageScrollerProvider,
  MessageScrollerViewport,
} from "../../../ui/chat/MessageScroller";
import { useMessageScroller } from "../../../ui/chat/messageScrollerContext";
import { useElementHeight } from "../../../ui/chat/useElementHeight";
import type { LiveLinePulseContext } from "../conversation/liveLinePulse";
import { newReferenceScopeCache, referenceScopes, type ReferenceScopeCache } from "../conversation/bareReferences";
import { stopReadingAloud } from "../conversation/readAloud";
import { writeScrollTop } from "../conversation/scrollController";
import { retryTargetIn } from "../conversation/turns";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { useStreamAppendDeclaration } from "../devMotionAudit";
import { useT } from "../i18n";
import { finalFooterId, REST_GAP, rowFrameKey, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { acpmuxPerf } from "../perf";
import { useCountedRender } from "../perfRender";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import { noteReaderScroll, releaseReaderScroll } from "../summary/heldWhileScrolling";
import { experimentArm } from "../../../experiments/experiment";
import { jumpUpButton } from "../jumpUp.experiment";
import type { ChatTimelineProps } from "./chatTimelineTypes";
import { JumpToLatest, JumpUp } from "./JumpButtons";
import { LiveTailStore } from "./liveTailStore";
import { classifyRowEntrances } from "./rowEntrance";
import {
  EMPTY_ROW_SELECTION,
  indexTimelineRows,
  resolveFindRevealTarget,
  type RowSelectionState,
} from "./rowNavigation";
import { estimateRowHeight } from "./rowSpacing";
import {
  TimelineJumpControls,
  TimelineProviders,
  TimelineShellTopChrome,
  TimelineViewportChrome,
} from "./timelineChrome";
import {
  buildTimelineViewportAttrs,
  deriveTimelineChrome,
  useStableRowHandlers,
  useTurnHoverReveal,
} from "./timelineHelpers";
import { TimelineMinimap } from "./TimelineMinimap";
import { RowContent } from "./TimelineRow";
import { TimelineRowList } from "./TimelineRowList";
import { OLDER_SPINNER_BOX } from "./transcriptLoading";
import { useLiveRows } from "./useLiveRows";
import { useOlderHistoryAsk } from "./useOlderHistoryAsk";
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
  wheelUpAtTopRef: MutableRefObject<() => void>;
};

function ChatTimelineInner(props: InnerProps) {
  const {
    rows,
    livePulse,
    rowIndexById,
    dockSpace,
    userInputSeqRef,
    wheelUpAtTopRef,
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
  const [entranceToken] = useState<object>(() => ({}));
  const entranceClasses = classifyRowEntrances(entranceToken, sessionId, rows, loading);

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

  const olderAsk = useOlderHistoryAsk({
    virtualizer,
    rows,
    totalSize,
    sessionId,
    canLoadOlder,
    historyFrom: props.historyFrom,
    onLoadOlder: props.onLoadOlder,
    canLoadNewer,
    onLoadNewer: props.onLoadNewer,
  });

  useLayoutEffect(() => {
    wheelUpAtTopRef.current = olderAsk.askOnWheelUpAtTop;
  }, [wheelUpAtTopRef, olderAsk]);

  const syncTimelineScroll = useTimelineScroll({
    virtualizer,
    rows,
    virtualItems,
    sessionId,
    sends,
    olderAsk,
    onAnchor: props.onAnchor,
    onFollowingAnchor: props.onFollowingAnchor,
    onSeenRows: props.onSeenRows,
    onKeepFrom: props.onKeepFrom,
  });

  const turnHover = useTurnHoverReveal(virtualizer, rows);
  const rowHandlers = useStableRowHandlers({
    rows,
    rowIndexById,
    selection,
    setSelection,
    virtualizer,
    onToggleActivity: props.onToggleActivity,
  });

  const showJumpUp = jumpButton && experimentArm(jumpUpButton) === "on";
  const findRevealValue = resolveFindRevealTarget(rows, rowIndexById, reveal, find, repaintFindHighlights);

  const jumpToLatestRow = (focused: boolean) => {
    if (canLoadNewer && props.onReturnToLatest) {
      void props.onReturnToLatest();
    }
    scrollToEnd();
    if (focused) props.focusComposer?.();
  };

  const { sinceRow, sinceIndex, sinceOffscreen, showOlderSpinner, liveLineMounted, scrollerStyle, tabStopId } =
    deriveTimelineChrome({
      rows,
      rowIndexById,
      virtualItems,
      sinceKey,
      canLoadOlder,
      isAtEnd,
      dockSpace,
      activeId: selection.activeId,
    });
  const handleJumpUp = () => {
    if (sinceIndex >= 0) props.onJumpToSince?.();
    else if (rows.length > 0) virtualizer.scrollToIndex(0, { align: "start" });
  };
  const showEmptyLoader = loading && rows.length === 0;
  const unreadMark = sinceOffscreen ? sinceRow : undefined;
  const viewportAttrs = buildTimelineViewportAttrs({
    liveLineMounted,
    readOnly,
    jumpShown,
    dockSpace,
    canLoadOlder,
    minimapBeside,
    hasAnchor: Boolean(props.onAnchor),
  });

  return (
    <TimelineProviders
      readOnly={readOnly}
      sessionId={sessionId}
      retryTarget={retryTarget}
      livePulse={livePulse}
      findReveal={findRevealValue}
    >
      <MessageScroller className="acpmux-transcript" data-read-only-transcript={readOnly ? "" : undefined}>
        <TimelineShellTopChrome
          corner={props.corner}
          unreadRow={unreadMark}
          sinceKey={sinceKey}
          firstNewAt={rows[sinceIndex + 1]?.at}
          onJumpToSince={props.onJumpToSince}
        />
        <MessageScrollerViewport
          className="acpmux-scroll"
          role="feed"
          aria-label={t("transcript.label")}
          style={scrollerStyle}
          onScroll={syncTimelineScroll}
          onPointerOver={turnHover.onPointerOver}
          onPointerLeave={turnHover.onPointerLeave}
          {...viewportAttrs}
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
          <TimelineViewportChrome
            find={find}
            showEmptyLoader={showEmptyLoader}
            loadingLabel={t("transcript.loading")}
            showOlderSpinner={showOlderSpinner}
            loadingOlderLabel={t("transcript.loadingOlder")}
            topInset={topInset}
          />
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
                entranceClasses={entranceClasses}
                githubRepository={props.githubRepository}
                rowRepositories={rowRepositories}
                referenceScopeCache={referenceScopeCache}
                scopeOf={scopeOf}
                onToggleActivity={rowHandlers.onToggleActivity}
                onLoadFold={props.onLoadFold}
                onOpenDiff={props.onOpenDiff}
                onFocusRow={rowHandlers.onFocusRow}
                onRowKeyDown={rowHandlers.onRowKeyDown}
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
            onJumpUp={handleJumpUp}
            onJumpLatest={jumpToLatestRow}
          />
        )}
      </MessageScroller>
    </TimelineProviders>
  );
}

export function ChatTimeline(props: ChatTimelineProps) {
  if (acpmuxPerf.enabled) acpmuxPerf.render("transcript:body");
  useCountedRender("transcript");
  useStreamAppendDeclaration(props.working === true);

  useEffect(
    () => () => {
      stopReadingAloud();
      releaseReaderScroll();
    },
    [props.sessionId],
  );

  const userInputSeqRef = useRef(0);
  const wheelUpAtTopRef = useRef<() => void>(() => undefined);
  const [internalTailStore] = useState(() => new LiveTailStore());
  const tailStore = props.liveTailStore ?? internalTailStore;
  const { rows, livePulse } = useLiveRows(props.rows, Boolean(props.streams), tailStore);
  const dockHeight = useElementHeight(props.stackOutside ? null : props.dock);
  const dockSpace = props.stackOutside ? 0 : dockHeight;

  const { rowIndexById, tailAnchorIndex, tailAnchorKey } = indexTimelineRows(rows);

  const getItemKey = (index: number) => {
    const row = rows[index];
    return row ? rowFrameKey(row) : index;
  };
  const estimateSize = (index: number) => estimateRowHeight(rows[index]);
  const getIndexById = (id: string) => rowIndexById.get(id) ?? -1;
  const isStableAnchorIndex = (index: number) => rows[index]?.kind !== "date" && rows[index]?.kind !== SINCE_DIVIDER;
  const noteUserInput = () => {
    userInputSeqRef.current += 1;
    noteReaderScroll();
  };
  const handleWheelUpAtTop = () => {
    wheelUpAtTopRef.current();
  };

  const initialIdx = props.openAt ? rowIndexById.get(props.openAt.rowId) : undefined;
  const initialIndex = initialIdx !== undefined && initialIdx >= 0 ? initialIdx : undefined;
  const olderTopReserve = props.canLoadOlder ? OLDER_SPINNER_BOX : 0;

  return (
    <MessageScrollerProvider
      key={props.sessionId ?? "__default__"}
      count={rows.length}
      items={rows}
      getItemKey={getItemKey}
      estimateSize={estimateSize}
      getIndexById={getIndexById}
      isStableAnchorIndex={isStableAnchorIndex}
      overscan={8}
      paddingStart={(props.topInset ?? 0) + THREAD_TOP_PADDING + olderTopReserve}
      paddingEnd={dockSpace + REST_GAP}
      scrollEndThreshold={SCROLL_END_THRESHOLD}
      autoScroll={true}
      onWriteScrollTop={writeTimelineScrollTop}
      onFollowingChange={props.onFollowingChange}
      onUserInput={noteUserInput}
      onWheelUpAtTop={handleWheelUpAtTop}
      tailAnchorIndex={tailAnchorIndex}
      tailAnchorKey={tailAnchorKey}
      working={Boolean(props.working)}
      seatAtBottomWhenShort={Boolean(props.canLoadOlder)}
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
        wheelUpAtTopRef={wheelUpAtTopRef}
      />
    </MessageScrollerProvider>
  );
}
