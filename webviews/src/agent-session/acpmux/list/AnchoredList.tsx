// The anchored list: a chat's transcript drawn by one engine (listEngine.ts) that places the rows,
// measures them and writes every scroll offset (cmuxterm-hq docs/design/agent-transcript-clean-slate.md).
//
// The rows, their frames and the shell around them are the shipped ones (`drawRowFrames`,
// `drawTranscriptShell`), so a chat at rest draws the same pixels as in VirtualTranscript. What is
// new is who moves them: this component renders when the rows or the mounted window change, and the
// engine does the rest without a render.

import React, {
  useCallback,
  useEffect,
  useImperativeHandle,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { LoadFadeWindow } from "../../shared/loadFade";
import { minimapReserve } from "../chatMinimap/paint";
import { useChatDisplay } from "../chatDisplay";
import { chatColumnOf, useChatSizing } from "../chatWidth";
import { useComposerSettings } from "../composerSettings";
import { turnOpener } from "../conversation/bareReferences";
import { RowFrameCache } from "../conversation/rowFrameCache";
import { type RunDisclosure } from "../conversation/transcriptDisclosureModel";
import { LIVE_THINKING, foldCovers } from "../conversation/turns";
import { useBesideStack } from "../conversation/useBesideStack";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { fillRef } from "../heldFlag";
import { useT } from "../i18n";
import { finalFooterId, restRoom, transcriptRowWidth } from "../model";
import { useCountedRender } from "../perfRender";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import { OlderRowFade } from "../transcript/OlderRowFade";
import { TRAY_GHOST } from "../subagents/trayMotionModel";
import { THREAD_TOP } from "../transcript/RowFrame";
import { type RowFrameSources, drawRowFrames } from "../transcript/rowFrames";
import { mountedIndexOf } from "../transcript/rowIndex";
import { type TranscriptReferences } from "../transcript/references";
import { type RowsChange } from "../threadMinimap/model";
import { type TranscriptShellDeps, drawTranscriptShell } from "../transcript/transcriptShell";
import { useLiveRows } from "../transcript/useLiveRows";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { ListEngine } from "./listEngine";
import { ListEstimator } from "./listEstimate";
import { useListBox, useListDock, useRetryTarget } from "./useListView";

const NO_ROWS: ReadonlySet<string> = new Set();
const NO_INDICES: ReadonlySet<number> = new Set();
const NO_RANGES: readonly { first: number; last: number }[] = [];
const nothing = () => {};

/// The shell as a component: its refs arrive as props, so the list's own render reads none.
function ListShell(deps: TranscriptShellDeps) {
  return drawTranscriptShell(deps);
}

/** A chat's transcript on the anchored list. Takes what `VirtualTranscript` takes. */
export function AnchoredList(props: VirtualTranscriptProps & { references: TranscriptReferences }) {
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
    onLoadFold,
    onOpenDiff,
    onToggleActivity,
    onFollowingChange,
    onJumpShownChange,
    githubRepository,
    fallbackRepository,
    references,
    find,
    working = false,
    jumpButton = false,
    needsYou,
    loadTurnPreview,
    dock,
    loading = false,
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
    openAt,
    onAnchor,
    onFollowingAnchor,
    anchorNow,
    placeNow,
    inViewNow,
  } = props;
  useCountedRender("transcript");
  const { rows, livePulse } = useLiveRows(paneRows, streams);
  const registry = givenRegistry ?? (readOnly ? readOnlyRegistry : defaultRegistry);
  const t = useT();
  const scroller = useRef<HTMLDivElement>(null);
  const thread = useRef<HTMLDivElement>(null);
  const [engine] = useState(() => new ListEngine());

  // The view: the scroller's box, the bottom stack's reach, the column the look gives the rows.
  const box = useListBox(scroller);
  const stack = useListDock(dock, scroller);
  // The rows beside the stack stay in sight (conversation/useBesideStack.ts).
  useBesideStack(dock, scroller, TRAY_GHOST);
  const { scale: chatScale } = useChatSizing();
  const chatLook = useChatDisplay();
  const { attachmentView } = useComposerSettings();
  const endReserve = Math.max(cardReserve, minimapBeside ? minimapReserve(box.width) : 0);
  const rowWidth = transcriptRowWidth(box.width, chatColumnOf(chatLook, chatScale), endReserve);
  const [restExtra] = useState(restRoom);

  // The rows' estimate, then the engine's frame for it: the placed rows and the mounted window.
  const [estimator] = useState(() => new ListEstimator());
  const estimate = useMemo(
    () => estimator.estimate(rows, rowWidth, { registry, sessionId, look: chatLook, attachments: attachmentView }),
    [estimator, rows, rowWidth, registry, sessionId, chatLook, attachmentView],
  );
  const revision = useSyncExternalStore(engine.subscribe, engine.getRevision, engine.getRevision);
  const frame = useMemo(
    () =>
      engine.plan({
        rows,
        estimate,
        sessionId,
        width: rowWidth,
        viewHeight: box.height,
        topInset,
        threadTop: THREAD_TOP,
        dockSpace: stack.space,
        restExtra,
        loadsOlder: canLoadOlder,
        revision,
        openAt,
      }),
    [
      engine,
      rows,
      estimate,
      sessionId,
      rowWidth,
      box.height,
      topInset,
      stack.space,
      restExtra,
      canLoadOlder,
      revision,
      openAt,
    ],
  );

  // The engine takes the scroller, then each commit's frame. Row frames report to it before this
  // effect runs (their layout effects come first), so the frame's new rows are read in the same pass.
  useLayoutEffect(() => {
    const node = scroller.current;
    return node ? engine.attach(node) : undefined;
  }, [engine]);
  useEffect(() => () => engine.destroy(), [engine]);
  const minimapPlaced = useRef<((top?: number) => void) | undefined>(undefined);
  useLayoutEffect(() => {
    engine.listen({
      placed: (top) => minimapPlaced.current?.(top),
      // `near`: rows not reaching the view's top leave the band above in sight, so the page is for rows in sight,
      // not read-ahead (VirtualTranscript `onLoadOlder`, https://github.com/manaflow-ai/cmux/issues/73317).
      nearTop: (rising, fill) => onLoadOlder?.(fill, rising, fill),
      rested: (place) => onAnchor?.(place),
    });
  }, [engine, onLoadOlder, onAnchor]);
  useLayoutEffect(() => {
    engine.adopt(frame);
  }, [engine, frame]);

  // What the pane hears: whether the view follows the latest row, and whether Jump to latest shows.
  const following = frame.pinned;
  const jumpVisible = jumpButton && frame.behind;
  useLayoutEffect(() => {
    onFollowingChange?.(following);
    // The host keeps where the reader stopped following at once, apart from the settled report.
    onFollowingAnchor?.(following ? null : (engine.place() ?? null));
  }, [engine, onFollowingChange, onFollowingAnchor, following]);
  // The reader's place for the pane: where the view rests now, the rows in view, and Toggle Terminal
  // and Chat's cut to a row or to the end.
  useEffect(() => {
    if (!anchorNow) return;
    fillRef(anchorNow, () => engine.place());
    return () => fillRef(anchorNow, undefined);
  }, [engine, anchorNow]);
  useEffect(() => {
    if (!inViewNow) return;
    fillRef(inViewNow, () => engine.inView());
    return () => fillRef(inViewNow, undefined);
  }, [engine, inViewNow]);
  useImperativeHandle(
    placeNow,
    () => (rowId: string | null) => (rowId === null ? engine.pin() : engine.scrollToRow(rowId)),
    [engine],
  );
  useLayoutEffect(() => {
    onJumpShownChange?.(jumpVisible);
  }, [onJumpShownChange, jumpVisible]);

  // A row the reader opens or closes something in stays where it is (the engine's hold).
  const toggleRow = useCallback(
    (id: string) => {
      engine.holdRow(id);
      // The clicked line, and the other keys a joined run's line is open under.
      onToggleActivity(id, foldCovers(engine.row(id)));
    },
    [engine, onToggleActivity],
  );
  const runDisclosure = useCallback<RunDisclosure>(
    (anchorRow, apply) => {
      engine.holdRow(anchorRow);
      apply();
    },
    [engine],
  );
  const onJumpLatest = useCallback(
    (_focused: boolean) => {
      // One press, one move: to the latest message if this chat's ask waits there (or none is open),
      // else to the next chat's ask.
      const asks = needsYou?.count ?? 0;
      const here = asks - (needsYou?.elsewhere ?? 0);
      const scroll = asks === 0 || (frame.behind && here > 0);
      if (scroll) engine.pin();
      if (needsYou && asks > 0) needsYou.next(scroll);
    },
    [engine, needsYou, frame.behind],
  );

  // What each row frame reads besides its row.
  const rowRepositories = useRowRepositories(rows, githubRepository, fallbackRepository);
  const scopeAt = useMemo(
    () => (index: number) => references.scopeOf(turnOpener(references.cache, rows, index)),
    [rows, references],
  );
  const retryTarget = useRetryTarget(rows);
  const finalFooter = useMemo(() => finalFooterId(rows), [rows]);
  const [rowFrameCache] = useState(() => new RowFrameCache());
  const [rowFrameSources] = useState<RowFrameSources>(() => ({
    entering: { current: NO_ROWS },
    loadFade: new LoadFadeWindow(),
    older: new OlderRowFade(() => null),
  }));
  /// `aria-setsize` on the mounted rows, written to the nodes: a row that arrives does not change a
  /// prop on every other one. A row writes it on its own mount; the engine sweeps a changed length.
  const setSize = String(canLoadOlder ? -1 : rows.length);
  useLayoutEffect(() => engine.countRows(setSize), [engine, setSize]);
  const sessionKey = sessionId ?? "";
  const rowFrames = drawRowFrames(rowFrameCache, rowFrameSources, {
    rows,
    mountedRanges: frame.ranges,
    skipSettledRows: false,
    settledBefore: 0,
    geometry: frame.layout.geometry,
    viewTop: frame.scrollTop - frame.room.above,
    // No row skips its contents off screen, and none is shelved: every mounted row is drawn whole.
    viewHeight: 0,
    shelfAbove: -Infinity,
    frameKey: sessionKey,
    registry,
    setSizeRef: engine.setSize,
    rowWidth,
    expanded,
    observer: engine.observer,
    queueDrawn: engine.queueDrawn,
    sentPromptIds: NO_ROWS,
    enters: false,
    onEntered: nothing,
    loadFades: false,
    onLoadFaded: nothing,
    onOlderShown: nothing,
    activeRowId: undefined,
    selectedRows: NO_INDICES,
    tabStopId: rows[frame.window.first]?.id,
    finalFooter,
    onFocus: nothing,
    onRowKeyDown: nothing,
    onToggleActivity: toggleRow,
    onLoadFold,
    onOpenDiff,
    streams,
    sessionId,
    githubRepository,
    rowRepositories,
    scopeAt,
  });
  const [rowsChange] = useState<{ current: RowsChange | undefined }>(() => ({ current: undefined }));
  const height = box.height;
  const dockSpace = stack.space;
  const room = frame.room.below;
  return (
    <ListShell
      readOnly={readOnly}
      retryTarget={retryTarget}
      livePulse={livePulse}
      runDisclosure={runDisclosure}
      ref={scroller}
      // A sent prompt fades in where it lands (conversation.css SEND-SLIM): the list only appends.
      slimFollow
      liveLineMounted={mountedIndexOf(rows, frame.ranges, LIVE_THINKING) >= 0}
      onAnchor={onAnchor}
      t={t}
      onScroll={engine.scrolled}
      onWheel={nothing}
      renderScroll={{ top: frame.scrollTop }}
      origin={frame.origin}
      renderFollowing={following}
      jumpButton={jumpButton}
      behind={frame.behind}
      dockSpace={dockSpace}
      corner={corner}
      dockHoles={stack.holes}
      topInset={topInset}
      showMinimap={showMinimap}
      rows={rows}
      layout={frame.layout}
      height={height}
      rowsChange={rowsChange}
      earlier={earlier}
      canLoadNewer={canLoadNewer}
      canLoadOlder={canLoadOlder}
      footRoom={frame.origin}
      openHeld={false}
      loading={loading}
      later={later}
      promptCount={promptCount}
      loadThrough={loadThrough}
      loadPromptIndex={loadPromptIndex}
      sessionId={sessionId}
      room={room}
      railBox={{ height: height - topInset, foot: height - topInset - dockSpace, live: height - topInset - dockSpace }}
      paneWidth={box.paneWidth}
      width={box.width}
      minimapPlaced={minimapPlaced}
      endReserve={endReserve}
      find={find}
      countReveal={undefined}
      findReveal={undefined}
      lane={box.lane}
      lift={0}
      standIns={NO_RANGES}
      frameKey={sessionKey}
      thread={thread}
      pointAt={nothing}
      rowFrames={rowFrames}
      afterLatest={afterLatest}
      dockHeight={stack.height}
      sinceKey={undefined}
      onJumpToSince={undefined}
      sinceRow={undefined}
      clearTop={topInset}
      sinceIndex={-1}
      jumpUp={false}
      upShown={false}
      jumpBackHeld={false}
      pressUp={nothing}
      working={working}
      onJumpLatest={onJumpLatest}
      needsYou={needsYou}
      loadTurnPreview={loadTurnPreview}
    />
  );
}
