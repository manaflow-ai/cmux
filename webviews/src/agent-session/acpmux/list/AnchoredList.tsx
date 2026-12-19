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
import { minimapReserve } from "../chatMinimap/paint";
import { useChatDisplay } from "../chatDisplay";
import { chatColumnOf, useChatSizing } from "../chatWidth";
import { useComposerSettings } from "../composerSettings";
import { turnOpener } from "../conversation/bareReferences";
import { RowFrameCache } from "../conversation/rowFrameCache";
import { LIVE_THINKING } from "../conversation/turns";
import { useBesideStack } from "../conversation/useBesideStack";
import { useRowRepositories } from "../conversation/useRowRepositories";
import { noteTranscriptMount } from "../flickerLog";
import { fillRef } from "../heldFlag";
import { useT } from "../i18n";
import { finalFooterId, restRoom, transcriptRowWidth } from "../model";
import { acpmuxPerf } from "../perf";
import { useCountedRender } from "../perfRender";
import { defaultRegistry, readOnlyRegistry } from "../rows/registry";
import { TRAY_GHOST } from "../subagents/trayMotionModel";
import { THREAD_TOP } from "../transcript/RowFrame";
import { drawRowFrames } from "../transcript/rowFrames";
import { mountedIndexOf } from "../transcript/rowIndex";
import { type TranscriptReferences } from "../transcript/references";
import { type TranscriptMover } from "../threadMinimap/transcriptMover";
import { type TranscriptShellDeps, drawTranscriptShell } from "../transcript/transcriptShell";
import { useHiddenRelease } from "../transcript/useHiddenRelease";
import { useRestingDock } from "../useRestingDock";
import { useLiveRows } from "../transcript/useLiveRows";
import type { VirtualTranscriptProps } from "../VirtualTranscript";
import { ListEngine, type ListGlide } from "./listEngine";
import { ListEstimator } from "./listEstimate";
import { roomAround } from "./listPlacement";
import { useListArrivals } from "./useListArrivals";
import { holdWebSwap } from "../../../pages/shared/webSwap";
import { unloadedTurns, useListClient } from "./useListClient";
import { useListFrameBudget } from "./useListFrameBudget";
import { useListFolds } from "./useListFolds";
import { useListLayoutWatch } from "./useListLayoutWatch";
import { useListInput } from "./useListInput";
import { useCopyDock, useTrayToggle } from "./useListStack";
import { useListTailRoom } from "./useListTailRoom";
import { jumpGlide } from "./listGlide";
import { useListJumpUp, useListSince } from "./useListJumpUp";
import { useListKeptLayouts } from "./useListKeptLayouts";
import { useListKeys } from "./useListKeys";
import { useListOpenHold } from "./useListOpenHold";
import { useListFind, useListReveal } from "./useListReveal";
import { useListBox, useListDock, useRetryTarget, useClearTop, useQueued } from "./useListView";
import { useSentPrompts } from "./useSentPrompts";
import { useTurnPointer } from "./useTurnPointer";

const NO_RANGES: readonly { first: number; last: number }[] = [];
/// A ride the prompt rail asks for goes the whole way: it is given only for a row that is drawn, so
/// every row on the way is mounted.
const WHOLE_WAY = Number.POSITIVE_INFINITY;

/// What the prompt rail waits to be told: the row it sent the view to is drawn (its landing highlight).
type RailDrawn = { rowId: string; run: (row: HTMLElement) => void; wanted: () => boolean };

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
    noOlderTurns = false,
    canLoadNewer = false,
    onLoadOlder,
    onLoadNewer,
    onReturnToLatest,
    historyFrom,
    historyThrough,
    loadTurnPreview,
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
    working = false,
    jumpButton = false,
    needsYou,
    dock,
    dockPending = false,
    queueIds,
    queueWithdrawn,
    loading = false,
    coldOpen,
    onColdOpenShown,
    clockOffset = 0,
    heldWorkedClosing,
    rowsAreCopy = false,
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
    onScreenNow,
  } = props;
  useCountedRender("transcript");
  // Each render pass on its own, as the shipped list counts it: a pass React throws away is in this
  // count and not in the commits' (`transcript`).
  if (acpmuxPerf.enabled) acpmuxPerf.render("transcript:body");
  // The page's transcript mounted: the flicker log's remount count and the perf watch's launch span
  // (flickerLog.ts). The spare page's rehearsal is not the page's transcript.
  const rehearsed = useRef(props.rehearsal);
  useEffect(() => {
    if (!rehearsed.current) noteTranscriptMount();
  }, []);
  const { rows, livePulse } = useLiveRows(paneRows, streams);
  const registry = givenRegistry ?? (readOnly ? readOnlyRegistry : defaultRegistry);
  const t = useT();
  const scroller = useRef<HTMLDivElement>(null);
  const thread = useRef<HTMLDivElement>(null);
  const [engine] = useState(() => new ListEngine());
  // A hidden page's chat lets its rows go, and takes them back in the `visibilitychange` that shows it
  // (transcript/useHiddenRelease.ts): the engine keeps the layout and the reader's place meanwhile.
  const released = useHiddenRelease(scroller);

  // The view: the scroller's box, the bottom stack's reach, the column the look gives the rows.
  const box = useListBox(scroller);
  // The reader's wheel over a rise of the rows with the prompt field (listDockMotion.ts).
  const [riseView] = useState(() => ({
    follows: () => engine.following,
    // Blank room held under the rows (a running turn's held tail): the stack's change comes out of it first.
    floor: () => engine.blankUnder,
    moveBy: (delta: number) => engine.moveBy(delta),
  }));
  const stack = useListDock(dock, scroller, sessionId, queueIds, riseView);
  // The rows beside the stack stay in sight (conversation/useBesideStack.ts).
  useBesideStack(dock, scroller, TRAY_GHOST);
  const { scale: chatScale } = useChatSizing();
  const chatLook = useChatDisplay();
  const { attachmentView } = useComposerSettings();
  const endReserve = Math.max(cardReserve, minimapBeside ? minimapReserve(box.width) : 0);
  const rowWidth = transcriptRowWidth(box.width, chatColumnOf(chatLook, chatScale), endReserve);
  // What a row is drawn in besides its width, as one value: another one measures every row anew.
  const look = useMemo(
    () => ({ chatLook, chatScale, attachmentView, registry }),
    [chatLook, chatScale, attachmentView, registry],
  );
  const [restExtra] = useState(restRoom);
  // What the room under the last row keeps apart from the stack's reach (listStackRoom.ts): the
  // reader's toggle in the running tray, and the room the chat's saved copy took for its stack.
  useTrayToggle(dock, engine);
  const copyDock = useCopyDock(dockPending, restExtra);
  const queued = useQueued(stack, sessionId, queueIds);

  // The rows' estimate, then the engine's frame for it: the placed rows and the mounted window.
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
  const revision = useSyncExternalStore(engine.subscribe, engine.getRevision, engine.getRevision);
  // A chat shorter than the view rests at the view's foot only while turns are left to load above it,
  // and not while its open waits out of sight for the page that says whether it is whole.
  const unloaded = useMemo(
    () => unloadedTurns({ rows, canLoadOlder, noOlderTurns, earlier, promptCount }),
    [rows, canLoadOlder, noOlderTurns, earlier, promptCount],
  );
  const openHold = useListOpenHold(scroller, sessionId);
  const restsAtFoot = openHold.restsAtFoot(unloaded);
  // What the room above the rows for older history is estimated from (listOlderRoom.ts).
  const earlierCount = earlier?.length;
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
        dockTray: stack.tray,
        dockNotice: stack.notice,
        dockCard: stack.card,
        sends,
        copyDock,
        queued,
        queueWithdrawn,
        loadsOlder: canLoadOlder,
        earlier: earlierCount,
        promptCount,
        restsAtFoot,
        loadsNewer: canLoadNewer,
        heldFrom: historyFrom,
        heldThrough: canLoadNewer ? historyThrough : undefined,
        running: working,
        revision,
        openAt,
        look,
        released,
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
      stack.tray,
      stack.notice,
      stack.card,
      sends,
      copyDock,
      queued,
      queueWithdrawn,
      canLoadOlder,
      earlierCount,
      promptCount,
      restsAtFoot,
      canLoadNewer,
      historyFrom,
      historyThrough,
      working,
      revision,
      openAt,
      look,
      released,
    ],
  );
  const around = roomAround(frame.placement.layout, frame.input);
  openHold.settle({
    sessionId,
    rowCount: rows.length,
    viewHeight: box.height,
    rowsHeight: around.above + frame.placement.layout.totalHeight + around.below,
    olderTurnsToLoad: unloaded !== 0,
    knownUnloaded: unloaded,
    working,
  });

  // The engine takes the scroller, then each commit's frame. Row frames report to it before this
  // effect runs (their layout effects come first), so the frame's new rows are read in the same pass.
  useLayoutEffect(() => {
    const node = scroller.current;
    return node ? engine.attach(node) : undefined;
  }, [engine]);
  useEffect(() => () => engine.destroy(), [engine]);
  const minimapPlaced = useRef<((top?: number) => void) | undefined>(undefined);
  // The client's side of the view (useListClient.ts): what it hears of the view, and the way to the latest message.
  const { viewed, nearEnd, toLatest, keepFrom } = useListClient(engine, {
    sessionId,
    following: frame.pinned,
    canLoadNewer,
    onSeenRows,
    onKeepFrom,
    onLoadNewer,
    onReturnToLatest,
    sends,
    focusComposer,
    scroller,
    released,
  });
  /// The folds' hook for a pass's placement (useListFolds.tsx), as the minimap's above.
  const foldsPlaced = useRef<(() => void) | undefined>(undefined);
  useLayoutEffect(() => {
    engine.listen({
      placed: (top) => {
        minimapPlaced.current?.(top);
        viewed();
        foldsPlaced.current?.();
      },
      nearEnd,
      // `near`: rows not reaching the view's top leave the band above in sight, so the page is for rows in sight,
      // not read-ahead (VirtualTranscript `onLoadOlder`, https://github.com/manaflow-ai/cmux/issues/73317).
      // No client to ask (a chat not connected): the engine hears none, and asks at once when one is back.
      nearTop: onLoadOlder && ((rising, fill) => onLoadOlder(fill, rising, fill)),
      rested: (place) => onAnchor?.(place),
    });
  }, [engine, onLoadOlder, onAnchor, viewed, nearEnd]);
  /// The prompt rail's moves (threadMinimap/transcriptMover.ts): the rail asks, and the engine makes
  /// each one. Its layout effects run before the one below (it is drawn inside this list), so a jump
  /// it asks for in the commit that draws its row is taken by that commit's pass (`aimRow`).
  const railDrawn = useRef<RailDrawn | undefined>(undefined);
  const [mover] = useState<TranscriptMover>(() => ({
    toRow(rowId, under, ride, drawn) {
      // `under` counts from the tab row's foot, the engine's from the thread's first row place.
      const at = under - THREAD_TOP;
      const node = engine.node(rowId);
      const glide: ListGlide | undefined = ride && node ? { viewports: WHOLE_WAY, ...ride } : undefined;
      railDrawn.current = undefined;
      // A landing moves nothing after it: a row the content's top keeps short of its place stays there.
      if (!engine.scrollToRow(rowId, at, 0, glide, true) && !engine.aimRow(rowId, at)) return false;
      if (drawn && node) drawn(node);
      else if (drawn) railDrawn.current = { rowId, run: drawn, wanted: engine.untilInput() };
      return true;
    },
  }));
  // Another chat's rail waits for no row of the last one.
  useLayoutEffect(() => {
    railDrawn.current = undefined;
  }, [sessionId]);
  useLayoutEffect(() => {
    engine.adopt(frame);
    // Rows let go paint no frame: the client hears the row to keep from in the commit.
    if (frame.input.released) keepFrom();
    // A row the rail waits for mounts with a new frame, and its row frame reported before this effect.
    const waits = railDrawn.current;
    if (!waits) return;
    const node = waits.wanted() ? engine.node(waits.rowId) : undefined;
    if (!node && waits.wanted()) return;
    railDrawn.current = undefined;
    if (node) waits.run(node);
  }, [engine, frame, keepFrom]);
  // WEB-SWAP: the chat reopens at the place it told (`onAnchor`), so a web update's reload waits
  // only for a place still to be told (pages/shared/webSwap.ts).
  useEffect(
    () => (onAnchor ? holdWebSwap(() => (engine.placeDue ? "transcript.place-unsaved" : null)) : undefined),
    [engine, onAnchor],
  );
  // The folds (useListFolds.tsx): what the reader opens or closes in a row, and a turn's end, which
  // plays from the rows as the pass above placed them.
  const declareMove = useListLayoutWatch(scroller, { rows, working });
  const folds = useListFolds(
    engine,
    { scroller, thread, placed: foldsPlaced },
    { rows, sessionId, expanded, onToggleActivity, heldWorkedClosing, rowsAreCopy, declareMove },
  );

  // What the pane hears: whether the view follows the latest row, and whether Jump to latest shows.
  const following = frame.pinned;
  const jumpVisible = jumpButton && frame.behind;
  const followed = useRef(following);
  useLayoutEffect(() => {
    const started = following && !followed.current;
    onFollowingChange?.(following);
    // Followed again: the client hears the row to keep from in this commit. Its report waits for a frame
    // (`viewed`), and a record that lands before that frame sheds by the count alone: it cut rows the
    // view shows. After the follow, not before: a shed that waits for this row (direct.ts `setKeepFrom`)
    // runs only in a view that follows.
    if (started) keepFrom();
    // The host keeps where the reader stopped following at once, apart from the settled report: a start
    // or a stop is told, not the place a chat opens at, which the host gave.
    if (followed.current === following) return;
    followed.current = following;
    onFollowingAnchor?.(following ? null : (engine.place() ?? null));
  }, [engine, onFollowingChange, onFollowingAnchor, following, keepFrom]);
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
  useEffect(() => {
    if (!onScreenNow) return;
    fillRef(onScreenNow, () => engine.inView());
    return () => fillRef(onScreenNow, undefined);
  }, [engine, onScreenNow]);
  useImperativeHandle(
    placeNow,
    () => (rowId: string | null) => (rowId === null ? engine.pin() : engine.scrollToRow(rowId)),
    [engine],
  );
  useLayoutEffect(() => {
    onJumpShownChange?.(jumpVisible);
  }, [onJumpShownChange, jumpVisible]);
  // A list that goes shows no Jump to latest: the pane hears so (VirtualTranscript's last report).
  const jumpShownReport = useRef(onJumpShownChange);
  useLayoutEffect(() => {
    jumpShownReport.current = onJumpShownChange;
  });
  useLayoutEffect(() => () => jumpShownReport.current?.(false), []);

  const onJumpLatest = useCallback(
    (focused: boolean) => {
      // One press, one move: to the latest message if this chat's ask waits there (or none is open),
      // else to the next chat's ask.
      const asks = needsYou?.count ?? 0;
      const here = asks - (needsYou?.elsewhere ?? 0);
      const scroll = asks === 0 || (frame.behind && here > 0);
      if (scroll) toLatest(focused, jumpGlide(scroller.current));
      if (needsYou && asks > 0) needsYou.next(scroll);
    },
    [toLatest, needsYou, frame.behind],
  );

  // What the reader does besides scrolling. Each hook keeps the shipped list's rules and asks the
  // engine for every move: Find in Chat and row reveals, the keys on a focused row, the pointed turn,
  // "New since you looked" and Jump up. They come after `adopt` above, so they see this commit's rows.
  const { reveal, sinceKey, promptAuthor, onJumpToSince } = props;
  /// The go-to-end keys and Jump up's way back to the latest row: Jump to latest's ride.
  const rideToLatest = useCallback((path?: string) => toLatest(false, jumpGlide(scroller.current), path), [toLatest]);
  const found = useListFind(engine, scroller, { rows, find, viewHeight: box.height, window: frame.window });
  const countReveal = useListReveal(engine, { rows, reveal, viewHeight: box.height });
  const keys = useListKeys(engine, { rows, sessionId, window: frame.window, toLatest: rideToLatest });
  const pointAt = useTurnPointer(thread, rows, frame.window);
  const since = useListSince({ rows, sessionId, sinceKey, working, following });
  const up = useListJumpUp(engine, scroller, {
    rows,
    layout: frame.layout,
    viewHeight: box.height,
    sessionId,
    jumpButton,
    promptAuthor,
    sinceKey,
    sinceRow: since.sinceRow,
    latestShown: jumpButton && (frame.behind || (needsYou?.elsewhere ?? 0) > 0),
    sends,
    toLatest: rideToLatest,
    left: found.leave,
  });
  // The reader's page-level input (useListInput.ts): the wheel around the list, a margin drag's
  // selection, a notch's glide, End on the page, and the scroll the right-hand card holds still for.
  useListInput(engine, { scroller, thread }, { sessionId, dock, toLatest: rideToLatest });
  // Room a running turn's rows gave back eases away once the view is still (useListTailRoom.ts).
  useListTailRoom(engine, thread);
  // Motion goes minimal while the chat's frames miss their budget (useListFrameBudget.ts).
  useListFrameBudget(engine, scroller, rows);
  const floatsOverTop = corner !== undefined || (sinceKey !== undefined && onJumpToSince !== undefined);
  const clearTop = useClearTop(scroller, floatsOverTop, topInset);

  // What each row frame reads besides its row.
  const rowRepositories = useRowRepositories(rows, githubRepository, fallbackRepository);
  const scopeAt = useMemo(
    () => (index: number) => references.scopeOf(turnOpener(references.cache, rows, index)),
    [rows, references],
  );
  const retryTarget = useRetryTarget(rows);
  const finalFooter = useMemo(() => finalFooterId(rows), [rows]);
  const [rowFrameCache] = useState(() => new RowFrameCache());
  // The rows that arrive with a motion (useListArrivals.ts), and the prompts sent from here.
  const arrivals = useListArrivals(engine, scroller, {
    rows,
    sessionId,
    loading,
    sends,
    coldOpen,
    onColdOpenShown,
    clockOffset,
    foldOpening: folds.foldOpening,
  });
  const sentPromptIds = useSentPrompts(rows, sends, arrivals.switched);
  /// `aria-setsize` on the mounted rows, written to the nodes: a row that arrives does not change a
  /// prop on every other one. A row writes it on its own mount; the engine sweeps a changed length.
  const setSize = String(canLoadOlder ? -1 : rows.length);
  useLayoutEffect(() => engine.countRows(setSize), [engine, setSize]);
  const rowFrames = drawRowFrames(rowFrameCache, arrivals.sources, {
    rows,
    mountedRanges: frame.ranges,
    skipSettledRows: false,
    settledBefore: 0,
    geometry: frame.layout.geometry,
    viewTop: frame.scrollTop - frame.room.above,
    // No row skips its contents off screen, and none is shelved: every mounted row is drawn whole.
    viewHeight: 0,
    // An arrival under a scrolled-up view draws in place; a followed view brings the new tail in.
    enterViewHeight: following ? 0 : box.height,
    shelfAbove: -Infinity,
    frameKey: arrivals.frameKey,
    registry,
    setSizeRef: engine.setSize,
    rowWidth,
    expanded,
    observer: engine.observer,
    queueDrawn: engine.queueDrawn,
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
    onToggleActivity: folds.toggleRow,
    onLoadFold,
    onOpenDiff,
    streams,
    sessionId,
    githubRepository,
    rowRepositories,
    scopeAt,
  });
  const height = box.height;
  const dockSpace = stack.space;
  // The prompt rail's box ends over the bottom stack at its smallest for this height (the composer at
  // rest), as on the shipped list: a composer that grows or a tray that opens leaves the rail where it is.
  const restingSpace = useRestingDock(height, sessionId, dock, dockSpace);
  // The room under the chat's last row, as the rail and the minimap read the view's foot. Room held for
  // newer rows the client let go of (`frame.newer`) is the chat going on, not the foot: with it the view
  // read as ending above its own top, and the rail lit one prompt of those on screen.
  const room = frame.room.below - frame.newer.room;
  return (
    <>
      {folds.watch}
      <ListShell
        readOnly={readOnly}
        retryTarget={retryTarget}
        livePulse={livePulse}
        runDisclosure={folds.runDisclosure}
        ref={scroller}
        // A sent prompt fades in where it lands (conversation.css SEND-SLIM): the list only appends.
        slimFollow
        liveLineMounted={mountedIndexOf(rows, frame.ranges, LIVE_THINKING) >= 0}
        onAnchor={onAnchor}
        t={t}
        onScroll={engine.scrolled}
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
        rowsChange={arrivals.rowsChange}
        earlier={earlier}
        canLoadNewer={canLoadNewer}
        canLoadOlder={canLoadOlder}
        footRoom={Math.max(0, frame.foot - frame.older.room)}
        openHeld={openHold.held}
        loading={loading}
        later={later}
        promptCount={promptCount}
        loadThrough={loadThrough}
        loadPromptIndex={loadPromptIndex}
        loadTurnPreview={loadTurnPreview}
        sessionId={sessionId}
        room={room}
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
        findReveal={found.findReveal}
        lane={box.lane}
        lift={0}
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
