// The thread minimap, as the Codex desktop app's prompt rail: one 10 px row per user prompt, pinned
// to the pane's left edge. Hovering magnifies nearby rows like the Dock and, on the same frame
// (CARD_DELAY), opens a preview card (prompt, bookmark, start of the reply). A press scrolls the
// prompt near the top and flashes its bubble, before its release; dragging scrubs; Tab walks the rows. Bookmarks show as
// a dot past the tick; the row's right spot toggles one. Geometry comes from the transcript's layout
// (`tops`), so the rail measures no transcript row. Motion is transform only (threadMinimap.css);
// numbers are in model.ts.
import React, { memo, useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { HIDDEN_SCROLLER_ATTRIBUTE } from "../../../scrollers";
import { WEB_SWAP_KEPT_SCROLL } from "../../../pages/shared/webSwap";
import { layoutGeometry, type AcpmuxRow, type TranscriptLayout } from "../model";
import { writeScrollTop } from "../conversation/scrollController";
import { useCountedRender } from "../perfRender";
import { useT } from "../i18n";
import { layoutScrollTop, physicalScrollTop } from "../conversation/scrollCoordinates";
import { MinimapTick } from "../../../ui/MinimapTick";
import { trailingTimer } from "../../../ui/trailingTimer";
import { useRailPlacement } from "./useRailPlacement";
import { learnPromptCount, seededPromptCount } from "./railCountSeed";
import { usePromptMarks } from "./promptMarks";
import { HOVER_INTENT, useHoverIntent } from "../../../ui/hoverIntent";
import { useEscapeCloses } from "../../../ui/escapeDismiss";
import {
  animateScroll,
  highlightBubble,
  MOTION_SCROLL_EVENT,
  reducedMotion,
  settleScroll,
  stopScroll,
  scrollRunning,
} from "./scrollMotion";
import { RAIL_SCROLLS_ATTRIBUTE, railOwnsWheel } from "./railWheel";
import { hideOnReaderWheel, ReaderQuiet } from "./readerWheel";
import type { MoverRide, TranscriptMover } from "./transcriptMover";
import { wheelPixels } from "../wheelPassThrough";
import { retryIndexWhileOpen } from "./indexRetry";
import { PreviewCard } from "./PreviewCard";
import { RAIL_ACCESSIBILITY_ID, useRailSide } from "./railSide";
import { ContextMenu, type ContextMenuItem } from "../../../ui/ContextMenu";
import { ScrollMap } from "./ScrollMap";
import { threadMinimapLayout } from "./layout.experiment";
import { threadMinimapHeight, railHeightConfig } from "./height.experiment";
import { LIT_OPACITY, threadMinimapLit } from "./lit.experiment";
import { MARK_OPACITY, threadMinimapMark } from "./mark.experiment";
import { threadMinimapWave } from "./wave.experiment";
import { HoverWave, ZipperWave } from "./hoverWave";
import { dropListOrigin, listOrigin } from "./listOrigin";
import { RailRevealIntent } from "./railIntent";
import { REST_REVEAL_SWITCH, threadMinimapReveal } from "./reveal.experiment";
import { INCOMING_LOOK, threadMinimapIncoming } from "./incoming.experiment";
import { experimentArm } from "../../../experiments/experiment";
import { useExperimentSwitch } from "../../../experiments/switches";
import { tickRanges } from "./tickWindow";
import { drawTicksAfterPaint } from "./ticksFrame";
import { showsChatSnapshot } from "../chatSnapshot/live";
import { bindBackbone, RailRows, tickRows, turnRows } from "./railRows";
import { PromptHeads } from "../promptHeads";
import { useThreadMinimapArm, setRailShow, useRailControl, useRailShow } from "../chatDisplay";
import { RAIL_SHOWS } from "./railShow";
import { threadMinimapReplies } from "./replies.experiment";
import { RailShowControl } from "./RailShowControl";
import { RAIL_SHOW_LABEL } from "./railShowLabels";
import { MinimapSource, useMinimapSource, type MinimapSourceValues } from "./minimapSource";
import {
  CARD_DELAY,
  JUMP_CURVE,
  jumpDuration,
  LANDING_OFFSET,
  MIN_PROMPTS,
  minimapTurns,
  railFade,
  railFadeReach,
  railFades,
  railClearHeight,
  railHeight,
  ROW_WIDTH,
  railScrollTop,
  railFitTop,
  ROW_PITCH,
  rowTopsOf,
  SETTLE_FRAMES,
  SHIFT_MS,
  STEP_CURVE,
  STEP_MS,
  TICK_BOX,
  tickLength,
  tickProgress,
  turnScrollTop,
  keptBand,
  sameBand,
  visibleTurns,
  foldIncoming,
  type MinimapTick as MinimapTickRow,
  type MinimapTurn,
  type MinimapTurns,
  type RowsChange,
  WAVE_SHAPES,
  replyMore,
  replyPreview,
  type ReplyBlock,
  keepsIndexed,
  railEntries,
  sameEntries,
  railShowsOffered,
  type RowTops,
} from "./model";
import { type Anchor, type TickRef, tickIndex, prependedBy } from "./threadMinimapModel";
import { railEdge } from "./railSide";
import { FOCUS_MODALITY_ATTRIBUTE, focusCameFromKey } from "../../../ui/focusModality";
import { focusRoute } from "../../../ui/focusRoute";
import { watchPress, type PressEnd } from "../../../ui/pressRelease";

/// How long a step's scroll counts as under way, so repeats keep stepping.
const STEP_PENDING_MS = STEP_MS + 150;
/// A pointer that moves this far after pressing a row scrubs instead of clicking.
const SCRUB_SLOP = 3;
/// A fling, for the rail's list: FLING_MOVES band moves in a row while the wheel drives the chat
/// (within FLING_REST_MS), each with the transcript going at least FLING_SPEED px a ms (200 px a
/// 60 Hz frame). A jump, a line-by-line wheel or a key's step is none. At rest once the band has
/// held FLING_REST_MS.
const FLING_SPEED = 12;
const FLING_MOVES = 3;
// motion: allow a gesture rest timer, not an animation step.
const FLING_REST_MS = 120;
/// Whether `node` holds focus from a navigation key, not a click; still true after a pointer move
/// removes its ring (focusCameFromKey).
function keyboardFocused(node: HTMLElement): boolean {
  try {
    return focusCameFromKey(node);
  } catch {
    return false;
  }
}

type Jump = "click" | "step" | "scrub" | "bookmark";
/// A step's and a bookmark jump's ride as the list's own mover takes them (`TranscriptMover`): the
/// durations and curves of the rides `jump` gives the shipped list.
const STEP_RIDE: MoverRide = { ms: () => STEP_MS, curve: STEP_CURVE };
const JUMP_RIDE: MoverRide = { ms: jumpDuration, curve: JUMP_CURVE };
/// A jump to a prompt not held yet, run once it is (ThreadMinimap `jump`). `row` is set for a pending
/// tick (model.ts `pendingCount`); `loading` while a requested page is under way; `asked` is the
/// oldest held prompt's seq at its last page request; `indexed` once it asked for `loadPromptIndex`;
/// `named` while the index named the prompts and the drawing commit is awaited; `held` once the page is held.
type Waiting = {
  id: string;
  key?: string;
  how: Jump;
  sessionId?: string;
  /// In single-source backbone mode, tracks the clicked tick's exact backbone index so jump landing
  /// never depends on `"row-N"` vs `"user-<seq>"` string matching.
  backboneIndex?: number;
  row?: number;
  loading?: boolean;
  asked?: number;
  indexed?: boolean;
  named?: boolean;
  held?: boolean;
};
/// A prompt row's seq (`user-<seq>`, or an inbox delivery's `user-<seq>:inbox:...`), as bookmarks read it.
const promptSeq = (id: string) => {
  const match = /^user-(-?\d+)/.exec(id);
  return match ? Number(match[1]) : Number.NaN;
};

/// A row the rail's state names: its index and its prompt's key.
type KeyedRow = { index: number; key: string };

/// The prompt row's element, if the virtualized transcript has it mounted.
function mountedRow(scroller: HTMLElement, id: string): HTMLElement | undefined {
  for (const node of scroller.querySelectorAll<HTMLElement>(".acpmux-row")) if (node.dataset.rowId === id) return node;
  return undefined;
}

/// Whether the pointer went to `to` inside `element` (a leave's `relatedTarget` may be no node).
const within = (element: Element | null, to: EventTarget | null) =>
  !!element && !!to && "nodeType" in to && element.contains(to as Node);

const bubbleOf = (row: HTMLElement | undefined) => row?.querySelector<HTMLElement>(".cv-user__bubble");

/// The rail's turns read from the transcript's rows (model.ts minimapTurns), by renders and
/// MinimapSource's probe. `committed` is the last commit's turns: reads continue from them without
/// changing them, so a render React drops changes nothing (#24058 review round 6). The last read is
/// kept too and continued while its turns are the committed ones, so a token the rail does not render
/// for reads only the live turn; an uncommitted changed read is not built on.
class TurnReader {
  private committed: MinimapTurns | undefined;
  private last:
    | {
        rows: readonly AcpmuxRow[];
        change?: RowsChange;
        sessionId?: string;
        earlier: PromptHeads;
        promptCount?: number;
        later: PromptHeads;
        read: MinimapTurns;
      }
    | undefined;

  read(
    rows: readonly AcpmuxRow[],
    change: RowsChange | undefined,
    session: string | undefined,
    earlier: PromptHeads,
    count: number | undefined,
    later: PromptHeads = PromptHeads.EMPTY,
  ): MinimapTurns {
    const cached = this.last;
    if (
      cached &&
      cached.rows === rows &&
      cached.change === change &&
      cached.sessionId === session &&
      cached.earlier === earlier &&
      cached.promptCount === count &&
      cached.later === later
    )
      return cached.read;
    const committed = this.committed;
    const chain = cached?.read;
    const previous =
      chain && committed && chain.turns === committed.turns && chain.loadedTurns === committed.loadedTurns
        ? chain
        : committed;
    const read = minimapTurns(rows, session, previous, change, earlier, count, later);
    this.last = { rows, change, sessionId: session, earlier, promptCount: count, later, read };
    return read;
  }

  /// The turns a commit drew.
  commit(read: MinimapTurns) {
    this.committed = read;
  }
}

/// The row tops of `source`'s latest layout, read on demand so a streamed token needs no rail
/// render. Kept per layout, so its geometry is wrapped once.
function latestTopsOf(source: MinimapSource): RowTops {
  let from: TranscriptLayout | undefined;
  let read: RowTops = () => undefined;
  const latest = (): RowTops | undefined => {
    const now = source.current?.layout;
    if (!now) return undefined;
    if (now !== from) {
      from = now;
      read = rowTopsOf(layoutGeometry(now));
    }
    return read;
  };
  const tops: RowTops = (index) => latest()?.(index);
  tops.end = (index) => latest()?.end?.(index);
  return tops;
}

/// The prompt's seq from its row id (`user-<seq>`, including negative native seqs), or undefined.
function turnSeqOf(id: string | undefined): number | undefined {
  const match = id === undefined ? null : /^user-(-?\d+)$/.exec(id);
  return match ? Number(match[1]) : undefined;
}

type ThreadMinimapProps = Parameters<typeof ThreadMinimapView>[0];
/// Props compare by value, the box by its numbers (the transcript builds a new one per render).
function sameMinimapProps(prev: ThreadMinimapProps, next: ThreadMinimapProps): boolean {
  for (const key of Object.keys(next) as (keyof ThreadMinimapProps)[])
    if (key !== "railBox" && !Object.is(prev[key], next[key])) return false;
  if (Object.keys(prev).length !== Object.keys(next).length) return false;
  const a = prev.railBox;
  const b = next.railBox;
  return a === b || (!!a && !!b && a.height === b.height && a.foot === b.foot && a.live === b.live);
}

/// Renders when its version or another prop changes, never for a streamed token alone.
export const ThreadMinimapRail = memo(ThreadMinimapView, sameMinimapProps);

/// The rail given its values as props (a mount outside the transcript): a handle of its own.
export function ThreadMinimap({
  rows,
  layout,
  scrollTop,
  scrolls,
  change,
  ...rest
}: Omit<ThreadMinimapProps, "source" | "version"> & MinimapSourceValues) {
  const source = useMinimapSource();
  const version = source.update({ rows, layout, scrollTop, scrolls, change });
  return <ThreadMinimapRail source={source} version={version} {...rest} />;
}

function ThreadMinimapView({
  source,
  earlier = PromptHeads.EMPTY,
  backbone,
  promptIndexPending = false,
  later = PromptHeads.EMPTY,
  promptCount: summaryCount,
  loadThrough,
  loadPromptIndex,
  loadTurnPreview,
  sessionId,
  scroller,
  viewportHeight,
  foot,
  railBox,
  width,
  columnWidth = width,
  placed,
  mover,
  topInset = 0,
}: {
  /// The transcript's rows, layout and offset (MinimapSource): read when the rail draws.
  source: MinimapSource;
  /// MinimapSource.update's version: a new one renders the rail.
  version: number;
  /// The chat's prompts older than `rows` (VirtualTranscript `earlier`): ticks from the first frame.
  earlier?: PromptHeads;
  /// Authoritative complete prompt backbone (`_acpmux/prompt_index` + live tail). When present,
  /// the rail derives its fixed tick list exclusively from this backbone and overlays loaded rows
  /// onto matching indices, making 2-state tick count changes structurally impossible.
  backbone?: PromptHeads;
  /// True while the full prompt index is still loading: keeps the rail unmounted until the
  /// complete user-message index arrives so a static chat's rail never shifts or grows mid-scroll.
  promptIndexPending?: boolean;
  /// The chat's prompts newer than `rows` (the snapshot's `laterPrompts`): ticks after the loaded
  /// ones, each a jump to its page by seq (`loadThrough`).
  later?: PromptHeads;
  /// The chat's prompt count (snapshot `promptCount`) while `rows` and `earlier` miss prompts: those
  /// draw as pending resting ticks above the held ones (model.ts pendingCount), so the first frame has
  /// its final length. No empty rows are reserved: the box holds only drawn ticks, centered.
  promptCount?: number;
  loadThrough?: (seq: number) => Promise<boolean>;
  /// Asks for the chat's prompt index, which names every pending tick (the pane client's
  /// `loadPromptIndex`): on hover or click of a pending tick. True once it named them.
  loadPromptIndex?: () => Promise<boolean>;
  /// Reads the start of the reply to the prompt at `seq` (the pane client's `loadTurnPreview`): the card
  /// on an indexed turn the index carried no reply head for (an older daemon) previews it from that.
  loadTurnPreview?: (seq: number) => Promise<string | undefined>;
  sessionId?: string;
  scroller: React.RefObject<HTMLElement | null>;
  viewportHeight: number;
  /// Where the transcript's mask ends its view (the bottom stack's top): rows stay above the mask's
  /// bottom band (model.ts railRoom), and the lit ticks end there (model.ts `visibleTurns`, `seen`).
  foot?: number;
  /// The rail's own vertical box, if the transcript gives one: scroller height and the foot of its
  /// resting bottom stack (VirtualTranscript `railBox`). The top reads only this, so a growing
  /// composer, an open tray or a followed view's lift never move it (Leo, 2026-11-01: "the left side
  /// scroll rail needs to not really get affected by most other layout things it shouldn't really
  /// shift much at all"). `live` is the stack's top now: a taller stack shortens the rail from its
  /// foot (model.ts railClearHeight) and the card stays above it. Else `viewportHeight` and `foot`.
  railBox?: { height: number; foot: number; live?: number };
  width: number;
  columnWidth?: number;
  /// The transcript calls this after each commit's placement pass sets its offset (VirtualTranscript),
  /// so the band reads where the reader was put. It passes the offset (layout coordinates) when known,
  /// so the rail reads no layout.
  placed?: React.MutableRefObject<((top?: number) => void) | undefined>;
  /// The transcript's own mover (transcriptMover.ts), from a list that places its rows and writes
  /// its scroll offset itself (the anchored list): every jump asks it, and the rail writes no
  /// offset of the transcript, rides none and corrects no landing. Not given (the shipped list):
  /// the rail moves the scroller itself.
  mover?: TranscriptMover;
  /// CSS pixels of the scroller's top a floating tab row covers (VirtualTranscript `topInset`): a jump
  /// lands its prompt LANDING_OFFSET below the row.
  topInset?: number;
}) {
  const t = useT();
  const topInsetNow = useRef(topInset);
  topInsetNow.current = topInset;
  /// The full-height map (ScrollMap.tsx), the compact Codex rail, or none (`off`: turn steps still
  /// run), read once per pane. The Chat Minimap setting (`agentPane.display.minimap`) wins live.
  const [experiment] = useState(() => experimentArm(threadMinimapLayout));
  const [heightArm] = useState(() => experimentArm(threadMinimapHeight));
  const arm = useThreadMinimapArm() ?? experiment;
  /// How bright on-screen prompts draw (lit.experiment.ts), read once per pane.
  const [lit] = useState(() => LIT_OPACITY[experimentArm(threadMinimapLit)]);
  /// How bright a bookmarked prompt draws at rest (mark.experiment.ts), read once per pane.
  const [mark] = useState(() => MARK_OPACITY[experimentArm(threadMinimapMark)]);
  /// How other chats' messages draw (incoming.experiment.ts), read once per pane: folded per run into
  /// one tick (default), dimmer at rest, both or neither.
  const [incomingLook] = useState(() => INCOMING_LOOK[experimentArm(threadMinimapIncoming)]);
  const full = arm === "full";
  const marks = usePromptMarks(sessionId);
  /// The turns read for the transcript's rows (TurnReader): the last commit's and the last read.
  const [turnReader] = useState(() => new TurnReader());
  /// The transcript's latest values this render draws (MinimapSource).
  const values = source.current!;
  const { rows, layout, change, scrollTop, scrolls } = values;
  /// The rows laid out while the prompt index is out: the summary's count less its overage when the
  /// index last named this chat's prompts (railCountSeed.ts). The summary counts turns, and carried or
  /// watched turns have no prompt, so otherwise ticks and band moved when the index answered after a restart.
  const promptCount = seededPromptCount(sessionId, summaryCount);
  /// The summary's count while it stood in for the index, learned against the rail's rows the frame
  /// the index (or last older page) replaces it.
  const counted = useRef<{ sessionId?: string; count: number } | undefined>(undefined);
  // Every streamed token is a new `rows`: `turns` changes with the live reply (the card reads it),
  // while `ticks` stays while the prompts do, so the tick list renders nothing.
  const read = useMemo(
    () => turnReader.read(rows, change, sessionId, earlier, promptCount, later),
    [turnReader, rows, sessionId, change, earlier, promptCount, later],
  );
  useLayoutEffect(() => {
    turnReader.commit(read);
    if (summaryCount !== undefined) {
      counted.current = { sessionId, count: summaryCount };
      return;
    }
    const was = counted.current;
    counted.current = undefined;
    // Every row the model reads, before folding or filtering: the count stands in for the same rows
    // (model.ts `withEarlier`).
    const totalSeen = (read.earlier?.length ?? 0) + read.turns.length + (read.later?.length ?? 0);
    if (was && was.sessionId === sessionId && !read.pendingCount && totalSeen > 0)
      learnPromptCount(sessionId, was.count, totalSeen);
  }, [turnReader, read, sessionId, summaryCount]);
  const loadedTurns = read.turns;
  /// What the rail shows (railShow.ts `RailShow`), one setting for every rail, picked from its
  /// right-click menu or head control.
  const show = useRailShow();
  const [repliesLook] = useState(() => experimentArm(threadMinimapReplies));
  const controlOn = useRailControl();
  const lastEntries = useRef<{ turns: readonly MinimapTurn[]; ticks: readonly MinimapTickRow[] } | undefined>(
    undefined,
  );
  // The rail ticks only the person's prompts: not another agent's message, notice, task result or
  // bookkeeping (model.ts `railEntries`, `others`; Leo, 2026-11-27: "honestly non-user messages
  // shouldnt appear in the scroll rail anymore"). Indexed prompts (`read.earlier`, railRows.ts) drop
  // those acpmux marks `others` (`PromptHeads.persons`). Only `received` ticks them. `prompts` keeps
  // the count's pending ticks. Other choices draw each kept entry as a tick and fall back to the
  // person's prompts if none, so the rail and menu stay; `keepsIndexed` says which choices keep the
  // index, which names no reply. The full-height map keeps a mark per prompt (`loadedTurns`), a run
  // of other chats' messages folded into one (model.ts `foldIncoming`).
  const named = useMemo(() => {
    const indexed = read.earlier ?? PromptHeads.EMPTY;
    const newer = read.later ?? PromptHeads.EMPTY;
    const own = (kept: { turns: readonly MinimapTurn[]; ticks: readonly MinimapTickRow[] }, filtered: boolean) => ({
      turns: sameEntries(lastEntries.current?.turns, kept.turns),
      ticks: sameEntries(lastEntries.current?.ticks, kept.ticks),
      filtered,
    });
    // The full-height map draws every loaded turn and finds its jump in these lists; never filters.
    if (full) {
      const folded = incomingLook.fold ? foldIncoming(read.turns, read.ticks, 0) : read;
      return {
        turns: folded.turns,
        ticks: folded.ticks,
        earlier: indexed,
        later: newer,
        filtered: false,
        gaps: false,
        fallbackToPrompts: false,
      };
    }
    // Default `prompts` mode renders every user/turn prompt in the trajectory (including incoming
    // messages) so the rail never drops turns or disagrees with `promptCount`; explicit `"mine"` or
    // `"received"` filters stay available from the right-click menu.
    const prompts = (fallbackToPrompts = false) => {
      const kept = railEntries(read.turns, read.ticks, 0, "prompts");
      return { ...own(kept, false), earlier: indexed, later: newer, gaps: false, fallbackToPrompts };
    };
    if (show === "prompts") return prompts(false);
    const persons = { earlier: PromptHeads.persons(indexed), later: PromptHeads.persons(newer) };
    const kept = railEntries(read.turns, read.ticks, 0, show);
    const keptIndexed = keepsIndexed(show) ? (show === "mine" ? persons.earlier : indexed) : PromptHeads.EMPTY;
    const keptNewer = keepsIndexed(show) ? (show === "mine" ? persons.later : newer) : PromptHeads.EMPTY;
    if (kept.ticks.length || keptIndexed.length || keptNewer.length)
      return { ...own(kept, true), earlier: keptIndexed, later: keptNewer, gaps: true, fallbackToPrompts: false };
    return prompts(true);
  }, [show, full, incomingLook.fold, read]);
  useLayoutEffect(() => {
    lastEntries.current = full ? undefined : named;
  }, [named, full]);
  // Single source of truth: when `_acpmux/prompt_index` provided an authoritative `backbone` and
  // we're in compact prompt mode (`prompts`, `mine`, or a filter that fell back to `prompts`),
  // derive the fixed rail directly from `backbone` and overlay loaded turns onto matching indices.
  const activeBackbone = useMemo(() => {
    if (full || !backbone || backbone.length === 0) return undefined;
    if (show === "prompts" || named.fallbackToPrompts) return backbone;
    if (show === "mine") {
      const persons = PromptHeads.persons(backbone);
      return persons.length > 0 ? persons : backbone;
    }
    return undefined;
  }, [full, backbone, show, named.fallbackToPrompts]);
  const straddled = useMemo(() => {
    if (rows.length === 0) return undefined;
    let firstRowSeq: number | undefined;
    for (const row of rows) {
      if (typeof row.seq === "number" && Number.isFinite(row.seq)) {
        firstRowSeq = row.seq;
        break;
      }
    }
    return { hasRows: true, firstRowSeq, laterCount: later.length };
  }, [rows, later.length]);
  const backboneOverlay = useMemo(
    () =>
      activeBackbone ? bindBackbone(activeBackbone, named.turns, named.ticks, sessionId ?? "", straddled) : undefined,
    [activeBackbone, named.turns, named.ticks, sessionId, straddled],
  );
  // Prompts known only by count have no sender yet: a filtered rail draws none.
  const pendingCount = backboneOverlay ? 0 : named.filtered ? 0 : (read.pendingCount ?? 0);
  const turns = useMemo(
    () =>
      backboneOverlay
        ? turnRows(named.turns, 0, sessionId, PromptHeads.EMPTY, PromptHeads.EMPTY, backboneOverlay.turns)
        : turnRows(named.turns, pendingCount, sessionId, named.earlier, named.later),
    [backboneOverlay, named.turns, pendingCount, sessionId, named.earlier, named.later],
  );
  const ticks = useMemo(
    () =>
      backboneOverlay
        ? tickRows(named.ticks, 0, sessionId, PromptHeads.EMPTY, PromptHeads.EMPTY, backboneOverlay.ticks)
        : tickRows(named.ticks, pendingCount, sessionId, named.earlier, named.later),
    [backboneOverlay, named.ticks, pendingCount, sessionId, named.earlier, named.later],
  );
  const loadedStart = turns.heldStart;
  /// The row under the pointer, or the one a scrub is on.
  const [hovered, setHovered] = useState<number | undefined>(undefined);
  /// When the pane is too narrow for the rail beside the text, the edge strip can reveal it over the
  /// text. The grace lets a pointer cross from rail to card without closing it.
  const [railRevealed, setRailRevealed] = useState(false);
  const railHideTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  /// The pointer is on the edge strip: a blur elsewhere must not hide the rail, since a still pointer
  /// sends no new enter.
  const overStrip = useRef(false);
  const revealRail = () => {
    if (railHideTimer.current !== undefined) {
      clearTimeout(railHideTimer.current);
      railHideTimer.current = undefined;
    }
    setRailRevealed(true);
  };
  // The leave grace is a hover-intent delay (HOVER_INTENT.cardGrace) off the motion scale. It fires
  // once; re-entry or focus cancels it; under Reduce Motion or a hidden page the rail hides at once.
  // The effect below clears it on unmount or page hide.
  const hideRailAfterGrace = () => {
    if (railHideTimer.current !== undefined) clearTimeout(railHideTimer.current);
    const grace = reducedMotion() || document.hidden ? 0 : HOVER_INTENT.cardGrace;
    railHideTimer.current = setTimeout(() => {
      railHideTimer.current = undefined;
      if (overStrip.current && !document.hidden) return;
      setRailRevealed(false);
      const active = rail.current?.ownerDocument.activeElement;
      const held = rail.current?.contains(active ?? null) || card.current?.contains(active ?? null);
      // Keyboard focus keeps the rail and card over the text. Focus left by a click does not: the pointer
      // is gone, so the occluded rail hides and its card closes.
      if (held && active && !keyboardFocused(active as HTMLElement)) (active as HTMLElement).blur();
      else if (held) return;
      intend(null);
    }, grace);
  };
  /// What may reveal the occluded rail from the strip (railIntent.ts): a resting pointer with no button
  /// down, never a selection drag begun in the text, which also hides an open rail. Callbacks read the
  /// latest closures via `intentCalls`.
  const intentCalls = useRef({ reveal: () => {}, hide: () => {} });
  intentCalls.current = {
    reveal: () => revealAndWarm(),
    hide: () => {
      if (railHideTimer.current !== undefined) {
        clearTimeout(railHideTimer.current);
        railHideTimer.current = undefined;
      }
      setRailRevealed(false);
    },
  };
  /// A press begun in the text (a selection drag) is under way: rail and strip take no pointer until
  /// it ends (threadMinimap.css `data-text-press`).
  const [textPress, setTextPress] = useState(false);
  /// How the strip treats a resting or dragging pointer (reveal.experiment.ts). Off by default (Leo's UI
  /// merge hold, 2026-11-24): with `experiments.threadMinimapRestReveal` (Settings > Advanced >
  /// Experiments > Prompt Rail Waits for a Resting Pointer) off, the strip keeps `immediate`; on, it
  /// takes this pane's arm (read once, `intent` unless overridden).
  const restReveal = useExperimentSwitch(REST_REVEAL_SWITCH);
  const [chosenRevealArm] = useState(() => experimentArm(threadMinimapReveal));
  const revealArm = restReveal ? chosenRevealArm : "immediate";
  const revealIntent = useRef<RailRevealIntent | undefined>(undefined);
  revealIntent.current ??= new RailRevealIntent(
    () => intentCalls.current.reveal(),
    () => intentCalls.current.hide(),
    undefined,
    chosenRevealArm === "intent" ? undefined : 0,
  );
  useEffect(() => {
    const intent = revealIntent.current;
    const page = typeof window === "undefined" ? undefined : window;
    if (!intent || !page || revealArm === "immediate") return;
    const own = (target: EventTarget | null) =>
      target instanceof Node && (rail.current?.contains(target) || card.current?.contains(target) || false);
    const press = (event: PointerEvent) => {
      if (event.button !== 0 || event.target === strip.current || own(event.target)) return;
      intent.pressOutside();
      setTextPress(true);
      setHovered(undefined);
    };
    const end = () => {
      intent.release();
      setTextPress(false);
    };
    page.addEventListener("pointerdown", press, true);
    page.addEventListener("pointerup", end, true);
    page.addEventListener("pointercancel", end, true);
    page.addEventListener("blur", end);
    return () => {
      intent.cancel();
      setTextPress(false);
      page.removeEventListener("pointerdown", press, true);
      page.removeEventListener("pointerup", end, true);
      page.removeEventListener("pointercancel", end, true);
      page.removeEventListener("blur", end);
    };
  }, [revealArm]);
  /// The row keyboard focus is on.
  const [focused, setFocused] = useState<number | undefined>(undefined);
  /// The row the card shows (stays while the pointer is in the card).
  const [cardRow, setCardRow] = useState<number | undefined>(undefined);
  // The card's hover intent (ui/hoverIntent.ts), no dwell (CARD_DELAY): it shows on the frame the
  // pointer reaches a row and follows row to row. Keyboard focus shows it at once.
  const preview = useHoverIntent<"rail">({ delay: CARD_DELAY });
  const cardOpen = preview.shown !== null;
  const intend = preview.hover;
  useEffect(() => {
    // A page that hides or loses window focus clears hover/focus state so no tick stays stuck
    // widened or highlighted when the user returns to the window.
    const clearTransient = () => {
      if (!scrub.current?.moved) {
        pointerX.current = undefined;
        pointerY.current = undefined;
        setHovered(undefined);
        setFocused(undefined);
      }
      if (railHideTimer.current !== undefined) {
        clearTimeout(railHideTimer.current);
        railHideTimer.current = undefined;
      }
      setRailRevealed(false);
      intend(null);
    };
    const onVisibility = () => {
      if (document.hidden) clearTransient();
    };
    document.addEventListener("visibilitychange", onVisibility);
    window.addEventListener("blur", clearTransient);
    return () => {
      document.removeEventListener("visibilitychange", onVisibility);
      window.removeEventListener("blur", clearTransient);
    };
  }, [intend]);
  useEffect(
    () => () => {
      if (railHideTimer.current !== undefined) clearTimeout(railHideTimer.current);
    },
    [],
  );
  const dismiss = preview.dismiss;
  const [scrubbing, setScrubbing] = useState(false);
  /// Optimistic local rail position while scrubbing or waiting for a rail-initiated jump to settle
  /// on the right-hand transcript scroller. Keeping the rail's lit position pinned to this target
  /// prevents a second lagging white `current` indicator from chasing behind the pointer while the
  /// transcript catches up.
  const [railTarget, setRailTarget] = useState<{ sessionId?: string; row: number } | undefined>(undefined);
  const railTargetTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const scrubJumpFrame = useRef<number | undefined>(undefined);
  const scrubJumpTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const scrubJumpIndex = useRef<number | undefined>(undefined);
  const clearRailTarget = useCallback(() => {
    if (railTargetTimer.current !== undefined) {
      clearTimeout(railTargetTimer.current);
      railTargetTimer.current = undefined;
    }
    setRailTarget(undefined);
  }, []);
  const pinRailTarget = useCallback(
    (row: number, armTimer: boolean) => {
      if (railTargetTimer.current !== undefined) {
        clearTimeout(railTargetTimer.current);
        railTargetTimer.current = undefined;
      }
      setRailTarget({ sessionId, row });
      if (armTimer) {
        railTargetTimer.current = setTimeout(() => {
          railTargetTimer.current = undefined;
          setRailTarget(undefined);
        }, 1_500);
      }
    },
    [sessionId],
  );
  useEffect(() => {
    if (scrubJumpFrame.current !== undefined) {
      cancelAnimationFrame(scrubJumpFrame.current);
      scrubJumpFrame.current = undefined;
    }
    if (scrubJumpTimer.current !== undefined) {
      clearTimeout(scrubJumpTimer.current);
      scrubJumpTimer.current = undefined;
    }
    scrubJumpIndex.current = undefined;
  }, [sessionId]);
  useEffect(
    () => () => {
      if (railTargetTimer.current !== undefined) clearTimeout(railTargetTimer.current);
      if (scrubJumpFrame.current !== undefined) cancelAnimationFrame(scrubJumpFrame.current);
      if (scrubJumpTimer.current !== undefined) clearTimeout(scrubJumpTimer.current);
    },
    [],
  );
  const [, setBandMoves] = useState(0);
  // Read at mount too, so the ticks' entrance (threadMinimap.css) does not run under the app's gate.
  const [reduce, setReduce] = useState(reducedMotion);
  const [listTop, setListTop] = useState(0);
  /// The list's offset as last set by the rail or its scroll event, so a commit needs no layout read
  /// (reading `scrollTop` after a commit lays out the whole transcript).
  const listOffset = useRef(0);
  /// A wheel over the rail means browsing its history: keep that offset until a tick click returns to
  /// the transcript; transcript scrolling must not snap the rail. Held per session, since the
  /// transcript is reused across chats.
  const railBrowsing = useRef<{ sessionId?: string } | undefined>(undefined);
  /// A row a key moves focus to that is not drawn yet (tickWindow.ts): drawn and focused on the next commit.
  const [reveal, setReveal] = useState<number | undefined>(undefined);
  /// The focused, hovered and card rows as of the last commit, each with its prompt's key.
  const keyed = useRef<{ focused?: KeyedRow; hovered?: KeyedRow; card?: KeyedRow }>({});
  /// The prompt key of the tick the page's focus is on, if any.
  const [domFocus, setDomFocus] = useState<{ sessionId?: string; key: string } | undefined>(undefined);
  const rail = useRef<HTMLElement>(null);
  const list = useRef<HTMLOListElement>(null);
  /// The pane-edge strip: the rail's padding toward the pane edge, part of its hover area.
  const strip = useRef<HTMLSpanElement>(null);
  const card = useRef<HTMLDivElement>(null);
  const cardId = useId();
  /// A press is under way: the focus it brings is not keyboard focus.
  const pressing = useRef(false);
  const scrub = useRef<
    { pointer: number; y: number; startRow: number; startScrollTop: number; moved: boolean; at?: number } | undefined
  >(undefined);
  /// The card a wheel of the transcript put away stays away until the pointer moves (readerWheel.ts).
  const [readerQuiet] = useState(() => new ReaderQuiet());
  /// Last clientX/clientY of the pointer over the list while on the rail: when the list scrolls under
  /// a still pointer, `listOrigin` maps `pointerY` to the exact row now under it synchronously inside
  /// `flushSync` (never hitting virtualized gap spacers or lagging a frame behind `listTop`).
  const pointerX = useRef<number | undefined>(undefined);
  const pointerY = useRef<number | undefined>(undefined);
  /// True when `followPointer` updated `hovered` because the rail list scrolled under a still
  /// pointer, so `wave` snaps onto the new row without leaving a detached shrinking wave scrolling
  /// away with the list.
  const listScrolledHover = useRef(false);
  const swallowClick = useRef(false);
  /// The prompt the press now down jumped to, by its key (the list's pointerdown). Its click, which comes at the release, does not jump again. A key, not a row: older turns that land between the two renumber the rows.
  const pressed = useRef<string | undefined>(undefined);
  /// A press that jumped is still down. The rail's own list keeps its place until the release, as in a scrub: a list that moved under the held pointer made the hand's next 3 px a scrub to another prompt.
  const [pressHeld, setPressHeld] = useState(false);
  /// Stops following the press (watchPress), so a rail gone mid-press leaves no listener.
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => () => stopPress.current?.(), []);
  /// The scroller's offset at its last scroll event. The transcript hands `scrollTop` down a frame
  /// or two late (React schedules a scroll's render), so the lit band reads it here and follows on
  /// the scroll's own frame. Another session's transcript starts from its own offset.
  const domTop = useRef<{ sessionId?: string; top: number } | undefined>(undefined);
  /// The band's first turn as of the last commit (kept by the older-turns effect below).
  const anchor = useRef<Anchor | undefined>(undefined);
  /// When a commit adds turns above the anchored one, offsets move by how far its prompt did, and
  /// the transcript restores the reader's place only after that commit, with a scroll. Until then
  /// the band reads the offset as it will be.
  const restoring = useRef<{ from: number; by: number } | undefined>(undefined);
  /// Turn tops read from the transcript's geometry, a few turns at a time (nothing copies every row).
  const tops = useMemo(() => rowTopsOf(layoutGeometry(layout)), [layout]);
  const added = prependedBy(anchor.current, ticks);
  const anchored = added === undefined ? undefined : turns.at(anchor.current!.index + added);
  const seen = domTop.current && domTop.current.sessionId === sessionId ? domTop.current.top : undefined;
  if (anchored && seen !== undefined)
    restoring.current = { from: seen, by: (tops(anchored.index) ?? 0) - anchor.current!.layoutTop };
  const shift = restoring.current && restoring.current.from === seen ? restoring.current.by : 0;
  const top = (seen ?? scrollTop) + shift;
  /// The view's foot for the lit ticks: the bottom stack's top, from the scroller's top.
  const litFoot = foot ?? viewportHeight;
  const onScreen = visibleTurns(turns, tops, layout.totalHeight, top, viewportHeight, loadedStart, topInset, litFoot);
  /// The rows the rail's own list keeps in its view: the band and a lit tick past it (model.ts keptBand).
  const { first: keptFirst, last: keptLast } = keptBand(onScreen);
  const boxHeight = railBox?.height ?? viewportHeight;
  const boxFoot = railBox?.foot ?? foot;
  /// The window the rail's 92% cap reads. Without a layout, the rail's own box stands in, not
  /// `viewportHeight`: that is less the room under the last row (stack plus rest gap, #30297), so a
  /// growing composer would shorten the rail (Leo, 2026-11-01: "the left side
  /// scroll rail needs to not really get affected by most other layout things").
  const windowHeight = globalThis.innerHeight || boxHeight;
  /// Every prompt the chat has, held or not: only decides whether there are enough for a rail.
  const known = Math.max(turns.length, promptCount ?? 0);
  /// The box holds only the ticks drawn, centered in the view (model.ts railTop), never empty rows
  /// for unheld prompts: those pushed ticks to the foot (Leo, 2026-11-01: "what a stupid choice to put the
  /// scroll rail at the bottom???"). `promptCount` (pending ticks) then the prompt index (`earlier`)
  /// give every prompt a tick from the first frame, so the box is full height and centered once and
  /// history paging never shifts it (Leo, 2026-11-03: "mostly i
  /// just don't like it when the thing shifts and whatnot trying to center itself").
  /// Fixed arm: one height; others are never shorter than the prompts on screen (railHeight).
  const heightConfig = railHeightConfig(heightArm);
  const rowPitch = heightConfig.pitch ?? ROW_PITCH;
  /// First visible row in a ref, so a scroll within one virtual range does not rerender rows.
  const listFirst = useRef(0);
  listFirst.current = Math.floor(listTop / rowPitch);
  const boxRail = railHeight(
    turns.length,
    windowHeight,
    boxHeight,
    boxFoot,
    onScreen.last - onScreen.first + 1,
    heightConfig,
  );
  /// The bottom stack's top now (VirtualTranscript `railBox.live`): the rail's foot and the card's
  /// both stay above it, so they agree on where the view ends.
  const liveFoot = railBox?.live ?? boxFoot ?? viewportHeight;
  /// A fixed rail neither moves nor changes height when the stack grows (Leo, 2026-11-04: "the height
  /// of the left scroll rail should never be affected by anything"; 2026-11-03: "i just don't like it
  /// when the thing shifts"): a tall stack lays over its foot. Other arms keep their top and shorten
  /// from the foot (railClearHeight). The shipped `fit-480-center` rail is centered, so an added
  /// prompt grows it half a row at each end; `fit-480` sits at its slot's top and grows down (railFitTop).
  const boxTop = railFitTop(boxRail, boxHeight, boxFoot, heightConfig);
  const height = heightConfig.fixed
    ? boxRail
    : railClearHeight(boxRail, boxTop, boxHeight, boxFoot ?? boxHeight, liveFoot);
  /// Where the list's first row draws in the view.
  const railTop = boxTop;
  // The compact rail is pinned to the pane's left edge, ignoring the centered transcript and Session
  // Info's chat shift; only its pane-width inset changes.
  // Right side (railSide.ts): the same rail mirrored, `placement.left` in from the right edge (past
  // the VS Code minimap's `reserve`), with strip and card on that side.
  const { side, menu: sideMenu } = useRailSide();
  // Right-click: what it shows, then which edge. A choice keeping nothing in this chat is offered
  // disabled (the rail would show every prompt).
  const offered = useMemo(() => railShowsOffered(read.turns, read.ticks), [read.turns, read.ticks]);
  const menu: ContextMenuItem[] = [
    ...RAIL_SHOWS.map((each, at) => ({
      id: `rail-show-${each}`,
      label: t(RAIL_SHOW_LABEL[each]),
      checked: show === each,
      disabled: !offered.has(each),
      separatorBefore: at === 3 || at === 5 ? true : undefined,
      onSelect: () => setRailShow(each),
    })),
    ...sideMenu.map((item, at) => (at === 0 ? { ...item, separatorBefore: true } : item)),
  ];
  const placement = useRailPlacement(scroller, width, columnWidth, side);
  const edge = placement.reserve + placement.left;
  const [cardFocus, setCardFocus] = useState(false);
  const railVisible = !placement.overlapsText || railRevealed || domFocus !== undefined || cardFocus || scrubbing;
  // A rail narrower than a magnified tick and its dot (TICK_BOX + 4 px) widens over the text while
  // in use (hovered, focused, scrubbed, revealed) so ticks draw whole; at rest it keeps its gutter.
  const inUse = railRevealed || hovered !== undefined || domFocus !== undefined || cardFocus || scrubbing;
  const widens = (placement.overlapsText && railVisible) || (inUse && placement.width < TICK_BOX + 4);
  // The rail placed anew moves the list's box with no scroll or resize event: the hover path's cached
  // origin (listOrigin.ts) measures again on its next read.
  useLayoutEffect(() => dropListOrigin(list.current), [boxTop, height, side, placement.reserve, placement.left]);
  const railWidth = widens ? ROW_WIDTH : placement.width;
  // The occluded rail's hover strip reaches the text edge, so text clicks, links and selection drags
  // stay the text's, and covers at least the resting ticks drawn there: a chat column narrower than
  // its pane (Session Info beside it) leaves the dimmed rail past the text edge, and hovering it must
  // reveal it (Leo, 2026-11-03: "when the scroll rail resizes i can no longer hover on
  // it :(" then "*when the pane gets real small horizontally").
  const stripWidth = Math.max(
    placement.left + Math.ceil(tickLength(0)),
    Math.min(placement.left + placement.width, placement.gutter),
  );
  // No room for a single row (transcript is at least 96 px tall): no rail. At narrow widths the
  // pane-edge strip stays live even while the rail is occluded by text.
  const shown =
    arm === "compact" && !promptIndexPending && known >= MIN_PROMPTS && turns.length > 0 && height >= rowPitch;
  const overflow = turns.length * rowPitch > height;

  /// What the handlers read: turns and layout as of the last commit.
  /// Handler tops: the transcript's latest layout (MinimapSource), which a streamed token changes
  /// without rendering the rail (its total height is kept by `placed` below).
  const sourceTops = useMemo(() => latestTopsOf(source), [source]);
  /// `source` for the placement effect below, set in the commit (the prop is one handle for the
  /// transcript's life).
  const sourceNow = useRef(source);
  useLayoutEffect(() => {
    sourceNow.current = source;
  }, [source]);
  const live = useRef({
    turns,
    ticks,
    tops: sourceTops,
    total: layout.totalHeight,
    marks,
    viewportHeight,
    litFoot,
    onScreen,
    top,
    sessionId,
    shown,
    hovered,
    focused,
    loadedStart,
    filtered: named.filtered || named.gaps,
  });
  useLayoutEffect(() => {
    live.current = {
      turns,
      ticks,
      tops: sourceTops,
      total: layout.totalHeight,
      marks,
      viewportHeight,
      litFoot,
      onScreen,
      top,
      sessionId,
      shown,
      hovered,
      focused,
      loadedStart,
      filtered: named.filtered || named.gaps,
    };
  });

  /// The hover wave (hoverWave.ts, wave.experiment.ts), read once per pane: the zipper (ticks ease
  /// to their length by row) or a smooth bump of pointer y. The `stepped` arm keeps the fisheye below.
  const [wave] = useState(() => {
    const waveArm = experimentArm(threadMinimapWave);
    return waveArm === "stepped"
      ? undefined
      : waveArm === "zipper"
        ? new ZipperWave(
            () => rail.current,
            () => list.current,
            () => live.current.turns.length,
            rowPitch,
          )
        : new HoverWave(
            WAVE_SHAPES[waveArm],
            () => rail.current,
            () => list.current,
            () => live.current.turns.length,
            rowPitch,
          );
  });
  useEffect(() => () => wave?.leave(), [wave]);

  // The band follows the scroll on its own frame: a scroll that moves it renders at once (only
  // changed rows redraw); otherwise nothing renders.
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    const place = () => {
      frame = undefined;
      const { turns: all, tops, total, viewportHeight: height, onScreen: drawn, sessionId: session } = live.current;
      const top = layoutScrollTop(node);
      domTop.current = { sessionId: session, top };
      restoring.current = undefined;
      // The full-height map moves its own bar; no band here.
      if (!live.current.shown) return;
      const next = visibleTurns(
        all,
        tops,
        total,
        top,
        height,
        live.current.loadedStart,
        topInsetNow.current,
        live.current.litFoot,
      );
      // Synchronous: a frame callback is outside React's batch and would draw the band after this
      // frame paints. Only a scroll that moves the band renders.
      if (!sameBand(next, drawn)) flushSync(() => setBandMoves((count) => count + 1));
    };
    // One read per frame, in the frame's callbacks, not per scroll event: a trackpad sends several a
    // frame, and each offset read laid the transcript out again (Leo,
    // 2026-11-11: "scrolling up is slow and it layout shift and everythng lag"). Asked in the event,
    // this callback precedes the transcript's own (scrollPacer.ts), so the band draws before that
    // frame's rows mount. A motion's frame callback has already run: it places at once.
    let frame: number | undefined;
    const scrolled = () => {
      if (frame === undefined) frame = requestAnimationFrame(place);
    };
    const moved = () => {
      if (frame !== undefined) cancelAnimationFrame(frame);
      place();
    };
    // Captured, so it runs before the transcript's scroll handler and that render finds the band
    // drawn. A wheel glide or jump (scrollMotion.ts) writes the offset in a frame callback whose scroll
    // event comes a frame late, so it announces its write in that frame too. Ignore events originating
    // inside the rail/strip themselves so browsing the rail never clears an active rail target.
    const manualScroll = (event: Event) => {
      if (railOwnsWheel(event) || within(rail.current, event.target) || within(strip.current, event.target)) return;
      clearRailTarget();
    };
    node.addEventListener("scroll", scrolled, { capture: true, passive: true });
    node.addEventListener("wheel", manualScroll, { capture: true, passive: true });
    node.addEventListener("touchstart", manualScroll, { capture: true, passive: true });
    node.addEventListener(MOTION_SCROLL_EVENT, moved);
    return () => {
      if (frame !== undefined) cancelAnimationFrame(frame);
      node.removeEventListener("scroll", scrolled, { capture: true });
      node.removeEventListener("wheel", manualScroll, { capture: true });
      node.removeEventListener("touchstart", manualScroll, { capture: true });
      node.removeEventListener(MOTION_SCROLL_EVENT, moved);
    };
  }, [scroller, clearRailTarget]);

  // Wheel over a self-scrolling list is the rail's (railWheel.ts). This capture listener stops it
  // before the transcript's bubbling wheel listeners (glide, fold release, older pages, step reader);
  // the transcript's capture listeners on its ancestor scroller skip it themselves (railOwnsWheel).
  // The browser still scrolls the list natively.
  useEffect(() => {
    const node = list.current;
    if (!node || !overflow) return;
    const wheel = (event: WheelEvent) => {
      railBrowsing.current = { sessionId: live.current.sessionId };
      event.stopPropagation();
    };
    node.addEventListener("wheel", wheel, { capture: true, passive: true });
    return () => node.removeEventListener("wheel", wheel, { capture: true });
  }, [overflow, shown]);

  // The padding between pane edge and rail is the rail's too (Leo, 2026-10-28: "I said me
  // scroll on it, cover area, it scroll, plus the padding"): the strip reveals the rail on hover, and
  // wheel over it scrolls the list, never the transcript. The strip is no scroll container, so this
  // listener moves the list itself; not passive, else the browser scrolls the transcript. Pinch and
  // mostly sideways wheels are left alone.
  useEffect(() => {
    const node = strip.current;
    if (!node || !overflow) return;
    const wheel = (event: WheelEvent) => {
      const target = list.current;
      if (!target || event.ctrlKey || Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
      event.preventDefault();
      event.stopPropagation();
      railBrowsing.current = { sessionId: live.current.sessionId };
      // scroll-writer-ok: the prompt rail's own list, not the transcript.
      target.scrollTop += wheelPixels(event, target.clientHeight);
      dropListOrigin(target);
    };
    node.addEventListener("wheel", wheel, { capture: true, passive: false });
    return () => node.removeEventListener("wheel", wheel, { capture: true });
  }, [overflow, shown]);

  // The transcript's placement pass (layout effect, after this rail's) has set the offset for this
  // commit: restored the reader's place over older turns, or left it. The band reads it before paint,
  // scroll event or not. It uses the offset the transcript passes, else reads once here.
  useLayoutEffect(() => {
    if (!placed) return;
    placed.current = (settled) => {
      const node = scroller.current;
      if (!node) return;
      const top = settled ?? layoutScrollTop(node);
      // The chat's height as this commit laid it out; a token the rail did not render for changed it.
      const layoutNow = sourceNow.current.current?.layout;
      if (layoutNow) live.current.total = layoutNow.totalHeight;
      const { turns: all, tops, total, viewportHeight: height, onScreen: drawn, sessionId: session } = live.current;
      domTop.current = { sessionId: session, top };
      restoring.current = undefined;
      // The band's first prompt as this layout places it; an unrendered token may have moved it (rows
      // above measured), and older turns arriving later shift the band by it.
      const held = anchor.current;
      const first = held && all.at(held.index);
      if (held && first) held.layoutTop = tops(first.index) ?? 0;
      if (!live.current.shown) return;
      const next = visibleTurns(
        all,
        tops,
        total,
        top,
        height,
        live.current.loadedStart,
        topInsetNow.current,
        live.current.litFoot,
      );
      if (!sameBand(next, drawn)) setBandMoves((count) => count + 1);
    };
    return () => {
      placed.current = undefined;
    };
  }, [placed, scroller]);

  // What the rail drew at its last commit, for checking the transcript's next values
  // (MinimapSource.probe): turns read, arm, and the props the read took.
  const committedDraw = useRef<
    | {
        read: MinimapTurns;
        full: boolean;
        sessionId?: string;
        earlier: PromptHeads;
        later: PromptHeads;
        promptCount?: number;
        firstRowSeq?: number;
      }
    | undefined
  >(undefined);
  useLayoutEffect(() => {
    committedDraw.current = { read, full, sessionId, earlier, later, promptCount, firstRowSeq: straddled?.firstRowSeq };
  });
  // Whether the transcript's next values change what the rail draws: turns, ticks, or the band of
  // on-screen prompts, read as a render would (`top` above). The full-height map draws the chat's
  // proportions, so any new layout or offset renders it. A token growing the live reply under a
  // still band changes neither, so no render.
  useLayoutEffect(() => {
    const probe = (next: MinimapSourceValues) => {
      const was = committedDraw.current;
      if (!was || was.full) return true;
      const now = turnReader.read(next.rows, next.change, was.sessionId, was.earlier, was.promptCount, was.later);
      const then = was.read;
      if (
        now.turns !== then.turns ||
        now.ticks !== then.ticks ||
        now.loadedTurns !== then.loadedTurns ||
        now.loadedTicks !== then.loadedTicks ||
        now.loadedStart !== then.loadedStart ||
        now.pendingCount !== then.pendingCount ||
        now.earlier !== then.earlier ||
        now.later !== then.later
      )
        return true;
      if (now.loadedTurns.length === 0) {
        let nextFirstRowSeq: number | undefined;
        for (const row of next.rows) {
          if (typeof row.seq === "number" && Number.isFinite(row.seq)) {
            nextFirstRowSeq = row.seq;
            break;
          }
        }
        if (nextFirstRowSeq !== was.firstRowSeq) return true;
      }
      const {
        turns: all,
        viewportHeight: height,
        onScreen: band,
        sessionId: session,
        loadedStart: start,
      } = live.current;
      const seen = domTop.current && domTop.current.sessionId === session ? domTop.current.top : undefined;
      const shift = restoring.current && restoring.current.from === seen ? restoring.current.by : 0;
      const tops = rowTopsOf(layoutGeometry(next.layout));
      const at = visibleTurns(
        all,
        tops,
        next.layout.totalHeight,
        (seen ?? next.scrollTop) + shift,
        height,
        start,
        topInsetNow.current,
        live.current.litFoot,
      );
      return !sameBand(at, band);
    };
    source.setProbe(probe);
    return () => source.clearProbe(probe);
  }, [source, turnReader]);

  // A jump still under way belongs to its chat: another chat in the reused scroller, or the rail
  // going away, ends it. Runs in the commit, before the jump's next frame.
  useLayoutEffect(() => {
    const node = scroller.current;
    return () => {
      if (node) stopScroll(node);
    };
  }, [scroller, sessionId]);

  /// Scrolls the transcript to turn `index`. A click or scrub lands at once, in the input's frame
  /// (Leo, 2026-10-29: "faster scrttoll"; a pointed-at jump needs no travel, and the 200-400 ms glide
  /// was the slowest step of a click). Previous/Next Turn steps and bookmark jumps glide on the
  /// measured curve when the row is mounted; any jump lands at once if its row is not drawn or under
  /// Reduce Motion. Lands the prompt's row (sent images, else bubble) top LANDING_OFFSET down. A click
  /// or bookmark jump flashes the bubble. Returns where the scroll goes.
  /// A click on an unloaded prompt: the jump runs once its row is held, in that chat.
  /// A pending tick (model.ts `pendingCount`) waits by its row instead: rows stay put as history
  /// arrives, so the row is the prompt's once anything names it.
  const waiting = useRef<Waiting | undefined>(undefined);
  const loadThroughNow = useRef(loadThrough);
  loadThroughNow.current = loadThrough;
  const loadPromptIndexNow = useRef(loadPromptIndex);
  loadPromptIndexNow.current = loadPromptIndex;
  const moverNow = useRef(mover);
  moverNow.current = mover;
  /// The rail's one prompt-index ask per chat, shared by a hover sweep over a hundred pending ticks
  /// and a click. One that named the prompts is kept; one that did not may be asked again (the client
  /// backs off a failed read).
  const indexAsk = useRef<{ sessionId?: string; read: Promise<boolean>; named?: boolean } | undefined>(undefined);
  const askPromptIndex = useRef((): Promise<boolean> | undefined => {
    const read = loadPromptIndexNow.current;
    if (!read) return undefined;
    const session = live.current.sessionId;
    const asked = indexAsk.current;
    if (
      asked &&
      asked.sessionId === session &&
      (asked.named === undefined || (asked.named === true && live.current.turns.pendingCount === 0))
    )
      return asked.read;
    const ask: { sessionId?: string; read: Promise<boolean>; named?: boolean } = {
      sessionId: session,
      read: read().then(
        (named) => {
          ask.named = named;
          return named;
        },
        () => {
          ask.named = false;
          return false;
        },
      ),
    };
    indexAsk.current = ask;
    return ask.read;
  }).current;
  /// The pointer reaching the rail asks for the prompt index while pending ticks are drawn, so a
  /// later click on a far-back tick waits on one read (its page), not two. It is the one ask per chat
  /// (askPromptIndex), so a pointer coming and going costs nothing more (Leo, 2026-11-21: "the problem is that it lags ... make sure that that can
  /// load fast").
  const revealAndWarm = () => {
    revealRail();
    if (live.current.turns.pendingCount > 0) void askPromptIndex();
  };
  const [{ jump, advance }] = useState(() => {
    /// Moves a pending-tick jump on: the jump itself once its row is a named prompt (index answered or
    /// a page held it), else one more page before the oldest held prompt (Leo, 2026-11-03:
    /// "with the scroll thing and whatever to be able to go way up?"). One step at a time; a commit or
    /// finished read asks again. A read that stops short (no history, failed page), another chat, or a
    /// page with no older prompt drops the jump.
    const advance = (pending: Waiting, commit = false) => {
      if (waiting.current !== pending || pending.loading || pending.row === undefined) return;
      const { turns, loadedStart, sessionId: session } = live.current;
      const turn = turns.at(pending.row);
      if (pending.sessionId !== session || !turn) {
        waiting.current = undefined;
        return;
      }
      if (!turn.pending) {
        waiting.current = undefined;
        // The list's own mover lands on a row in the commit that draws it: no frame to wait for.
        if (moverNow.current) {
          jump(pending.row, pending.how);
          return;
        }
        // Next frame: the commit that held the prompt prepended rows above the reader, and the transcript
        // restores the reader's place after it with a scroll that would undo a jump made now. One frame,
        // once; a newer jump, another chat or an unmount drops it.
        const row = pending.row;
        requestAnimationFrame(() => {
          if (waiting.current || !rail.current?.isConnected || live.current.sessionId !== pending.sessionId) return;
          jump(row, pending.how);
        });
        return;
      }
      // One read names every pending prompt (the prompt index), however far back: ask before paging
      // (Leo, 2026-11-03: "i need to be able to jump to them/the stuff should load
      // after"). Once it names them, the commit that draws them runs this again; a commit still drawing
      // the row pending (count named more prompts than the index) pages on.
      if (!pending.indexed) {
        const ask = askPromptIndex();
        pending.indexed = true;
        if (ask) {
          pending.loading = true;
          void ask.then((named) => {
            pending.loading = false;
            pending.named = named;
            advance(pending);
          });
          return;
        }
      }
      if (pending.named) {
        if (!commit) return;
        pending.named = false;
      }
      const oldest = turns.at(loadedStart);
      const seq = oldest ? promptSeq(oldest.id) : Number.NaN;
      const load = loadThroughNow.current;
      // Records numbered 1 or less: all history is held, nothing to page.
      if (!Number.isFinite(seq) || seq <= 1 || !load) {
        waiting.current = undefined;
        return;
      }
      // The asked page is held but its rows have not committed (a snapshot renders in a later task than
      // the read's answer): the commit runs this again. Asking again answered at once in a microtask and
      // looped without letting the page render. A commit after the page was held that still has this
      // oldest prompt means the page held no older prompt (capped read, turn longer than a page), so the
      // jump drops rather than wait on a commit that never comes (cmux#33585).
      if (pending.asked === seq) {
        if (commit && pending.held) waiting.current = undefined;
        return;
      }
      pending.loading = true;
      pending.asked = seq;
      pending.held = false;
      const drop = () => {
        if (waiting.current === pending) waiting.current = undefined;
      };
      void load(seq - 1).then((held) => {
        pending.loading = false;
        pending.held = held;
        if (held) advance(pending);
        else drop();
      }, drop);
    };
    const jump = (index: number, how: Jump): number | undefined => {
      const node = scroller.current;
      const turn = live.current.turns.at(index);
      if (!node || !turn) return undefined;
      if (turn.pending) {
        const pending: Waiting = { id: turn.id, row: index, how, sessionId: live.current.sessionId };
        waiting.current = pending;
        advance(pending);
        return undefined;
      }
      if (turn.index < 0) {
        const seq = live.current.turns.seqAt(index) ?? Number(turn.id.slice(turn.id.indexOf("-") + 1));
        const load = loadThroughNow.current;
        if (!Number.isFinite(seq) || !load) return undefined;
        const pending: Waiting = {
          id: turn.id,
          key: turn.key,
          how,
          sessionId: live.current.sessionId,
          ...(live.current.turns.backbone ? { backboneIndex: index } : {}),
        };
        waiting.current = pending;
        // A read that stops short of the prompt (no history left, a failed page) drops the jump so it can't fire later.
        const drop = () => {
          if (waiting.current === pending) {
            waiting.current = undefined;
            clearRailTarget();
          }
        };
        void load(seq).then((held) => {
          if (!held) {
            drop();
            return;
          }
          pending.held = true;
          if (waiting.current !== pending) return;
          // Resolve immediately if `load(seq)` returned `true` without triggering a new `turns`
          // commit (e.g. v2 window already holds the seq range, or turns committed synchronously).
          const { turns: now } = live.current;
          if (pending.backboneIndex !== undefined) {
            const bound = now.at(pending.backboneIndex);
            if (bound && bound.index >= 0) {
              waiting.current = undefined;
              jump(pending.backboneIndex, pending.how);
              return;
            }
            if (now.boundIndices && now.boundIndices.length > 0) {
              // Wait one microtask/frame for a pending React commit before falling back to nearest bound.
              requestAnimationFrame(() => {
                if (waiting.current !== pending || !rail.current?.isConnected || live.current.sessionId !== pending.sessionId)
                  return;
                const latest = live.current.turns;
                const exact = latest.at(pending.backboneIndex!);
                if (exact && exact.index >= 0) {
                  waiting.current = undefined;
                  jump(pending.backboneIndex!, pending.how);
                  return;
                }
                if (latest.boundIndices && latest.boundIndices.length > 0) {
                  let nearest = latest.boundIndices[0]!;
                  let bestDist = Math.abs(nearest - pending.backboneIndex!);
                  for (const candidate of latest.boundIndices) {
                    const dist = Math.abs(candidate - pending.backboneIndex!);
                    if (dist < bestDist) {
                      bestDist = dist;
                      nearest = candidate;
                    }
                  }
                  waiting.current = undefined;
                  pinRailTarget(nearest, true);
                  jump(nearest, pending.how);
                  return;
                }
                drop();
              });
              return;
            }
            if (!bound) drop();
            return;
          }
          const foundHeld =
            now.findHeld(
              (item) =>
                (item.id === pending.id ||
                  (pending.key !== undefined && item.key === pending.key) ||
                  item.members?.includes(pending.id) === true) &&
                item.index >= 0,
            ) >= 0;
          const stillUnloaded =
            !foundHeld &&
            ((pending.key !== undefined && now.keyIndex(pending.key) !== undefined) ||
              now.keyIndex(`${pending.sessionId ?? ""}#${pending.id}`) !== undefined);
          if (!foundHeld && !stillUnloaded) drop();
        }, drop);
        return undefined;
      }
      const own = moverNow.current;
      if (own) {
        // The list moves itself and keeps the row at its landing. A click and a scrub cut; a step and
        // a bookmark jump ride to a row that is drawn, and cut to one that is not or under Reduce Motion.
        const ride = how === "step" ? STEP_RIDE : how === "bookmark" ? JUMP_RIDE : undefined;
        const flash = how === "click" || how === "bookmark";
        const moved = own.toRow(
          turn.id,
          LANDING_OFFSET,
          ride && !reducedMotion() ? ride : undefined,
          flash ? (drawn) => highlightBubble(bubbleOf(drawn)) : undefined,
        );
        return moved ? turnScrollTop(turn, live.current.tops) : undefined;
      }
      const targetRef: TickRef = { key: turn.key, id: turn.id };
      // Prepended history moves the turn's index; read its top by key so the landing tracks it.
      const target = () => {
        const currentIndex = tickIndex(live.current.ticks, targetRef);
        const currentTurn = (currentIndex >= 0 ? live.current.turns.at(currentIndex) : undefined) ?? turn;
        return physicalScrollTop(
          node,
          Math.min(turnScrollTop(currentTurn, live.current.tops), Math.max(0, live.current.total - node.clientHeight)),
        );
      };
      let row = mountedRow(node, turn.id);
      // Keep the mounted target through the settle; re-look it up if virtualization replaced it, so frames never scan all mounted rows.
      const targetRow = () => {
        if (!row || !node.contains(row) || row.dataset.rowId !== turn.id) row = mountedRow(node, turn.id);
        return row;
      };
      const to = target();
      // Layout tops are estimates for undrawn rows, so a long jump can land off its mark once rows mount and measure (297 px off for 50 turns up). Correct from the prompt's row frame by frame until it holds. Use the row's top, not the bubble's: sent images draw above the bubble, and settling on the bubble slid the landing past them (Leo, 2026-10-25: "it jumps all the way up to the attachment area ... Then it just sends me back down to the, like, only the text area"). Image growth goes below the row's top, so it doesn't move.
      const settle = () =>
        settleScroll(
          node,
          () => {
            const box = targetRow()?.getBoundingClientRect();
            // Not drawn yet, or no layout to measure (a hidden pane).
            if (!box || box.height === 0) return undefined;
            return box.top - node.getBoundingClientRect().top - LANDING_OFFSET - topInsetNow.current;
          },
          SETTLE_FRAMES,
          {
            explicit: true,
            // Until the row is drawn, follow the prompt's top in the transcript's current layout. A jump to a prompt a just-loaded older page brought in read the pre-measure layout (32,000 px down a 300-turn chat) and nothing corrected it: a click on prompt 60 left the reader on prompt 245 (Leo, 2026-11-10: "The scroll rail isn't working right now. ... I don't know where my last chat just went").
            unmeasured: () => target() - node.scrollTop,
          },
        );
      if (how === "scrub" || how === "click" || !row || reducedMotion()) {
        stopScroll(node);
        writeScrollTop(node, to, "minimap");
        if (how !== "scrub") settle();
      } else if (how === "step")
        animateScroll(node, target, STEP_MS, STEP_CURVE, settle, undefined, { explicit: true });
      else
        animateScroll(node, target, jumpDuration(to - node.scrollTop), JUMP_CURVE, settle, undefined, {
          explicit: true,
        });
      if (how === "click" || how === "bookmark") {
        if (row) highlightBubble(bubbleOf(row));
        // An unmounted row mounts once the transcript draws its new place.
        else requestAnimationFrame(() => requestAnimationFrame(() => highlightBubble(bubbleOf(targetRow()))));
      }
      return to;
    };
    return { jump, advance };
  });
  useLayoutEffect(() => {
    const pending = waiting.current;
    if (!pending) return;
    if (pending.sessionId !== sessionId) {
      waiting.current = undefined;
      return;
    }
    if (pending.row !== undefined) {
      advance(pending, true);
      return;
    }
    const findPendingIndex = (all: RailRows<MinimapTurn>): number => {
      if (pending.backboneIndex !== undefined) {
        const bound = all.at(pending.backboneIndex);
        if (bound && bound.index >= 0) return pending.backboneIndex;
      }
      return all.findHeld(
        (turn) =>
          (turn.id === pending.id ||
            (pending.key !== undefined && turn.key === pending.key) ||
            turn.members?.includes(pending.id) === true) &&
          turn.index >= 0,
      );
    };
    const index = findPendingIndex(turns);
    if (index < 0) {
      if (pending.held) {
        // The seek page landed cleanly, yet the exact target index didn't bind (e.g. a rewritten
        // prompt or filtered turn): land on the nearest bound turn in the loaded window rather than
        // wedging `waiting.current`, or drop if no bound turn exists.
        if (pending.backboneIndex !== undefined && turns.boundIndices && turns.boundIndices.length > 0) {
          let nearest = turns.boundIndices[0]!;
          let bestDist = Math.abs(nearest - pending.backboneIndex);
          for (const candidate of turns.boundIndices) {
            const dist = Math.abs(candidate - pending.backboneIndex);
            if (dist < bestDist) {
              bestDist = dist;
              nearest = candidate;
            }
          }
          waiting.current = undefined;
          pinRailTarget(nearest, true);
          if (moverNow.current) {
            jump(nearest, pending.how);
          } else {
            requestAnimationFrame(() => {
              if (waiting.current || !rail.current?.isConnected || live.current.sessionId !== pending.sessionId) return;
              jump(nearest, pending.how);
            });
          }
          return;
        }
        waiting.current = undefined;
        clearRailTarget();
      }
      return;
    }
    waiting.current = undefined;
    // The list's own mover takes the jump in this commit, the one that draws the prompt's row: the
    // view is there before the frame paints.
    if (moverNow.current) {
      jump(index, pending.how);
      return;
    }
    // Run on the next frame: the commit holding the prompt prepended rows, and the transcript's place-restore undid a jump made now, so the click stayed put. A newer jump, another chat or an unmount drops it; the row is re-found by its prompt.
    requestAnimationFrame(() => {
      if (waiting.current || !rail.current?.isConnected || live.current.sessionId !== pending.sessionId) return;
      const at = findPendingIndex(live.current.turns);
      if (at >= 0) jump(at, pending.how);
    });
  }, [turns, jump, advance, sessionId, clearRailTarget, pinRailTarget]);

  // Previous/Next Turn (Ctrl-Opt-Up/Down) and Previous/Next Bookmarked Prompt (palette) are bridge commands raising these events. They work with the rail hidden too.
  useEffect(() => {
    /// An earlier step's turn by key (older turns renumber rows) while its scroll and landing are under way.
    const pending = { tick: undefined as TickRef | undefined, until: 0 };
    /// From the turn being read (an in-flight step's, else the last landing at or above the view's top): forward goes to the next match; back goes to its own prompt if above the view and matching, else the previous match.
    const target = (by: -1 | 1, matches: (index: number) => boolean) => {
      const node = scroller.current;
      const { turns: all, ticks: keys, tops, total, filtered } = live.current;
      if (!node || !all.length) return undefined;
      const stepping =
        pending.tick !== undefined && performance.now() < pending.until ? tickIndex(keys, pending.tick) : -1;
      const top = Math.min(layoutScrollTop(node), Math.max(0, total - node.clientHeight));
      let reading: number;
      let startOverride: number | undefined;
      if (stepping >= 0) {
        reading = stepping;
      } else if (all.boundIndices) {
        // Backbone mode: only bound turns have real transcript positions (`index >= 0`); unloaded
        // turns have `turnScrollTop === 0` and must never match `<= top + 1`.
        if (all.boundIndices.length > 0) {
          const firstBound = all.boundIndices[0]!;
          const firstTurn = all.at(firstBound);
          const firstTop = firstTurn && firstTurn.index >= 0 ? turnScrollTop(firstTurn, tops) : undefined;
          if (firstTop !== undefined && firstTop > top + 1) {
            // Scrolled above the first bound turn: Next lands on `firstBound`, Previous steps to `firstBound - 1`.
            reading = firstBound;
            startOverride =
              firstBound === 0 && filtered && firstTop > top + LANDING_OFFSET
                ? by > 0
                  ? 0
                  : -1
                : by > 0
                  ? firstBound
                  : firstBound - 1;
          } else {
            reading = firstBound;
            for (const idx of all.boundIndices) {
              const turn = all.at(idx);
              if (turn && turn.index >= 0 && turnScrollTop(turn, tops) <= top + 1) reading = idx;
            }
          }
        } else if (all.ownerIndex !== undefined) {
          reading = all.ownerIndex;
        } else {
          reading = live.current.onScreen.first;
        }
      } else {
        // A filtered rail's first kept prompt can lie below the view (model.ts filterTurns): with none at or above the top, forward goes to it (-1) and back has nowhere to go. Unfiltered, that is only the chat's top.
        const firstLoaded = all.heldStart;
        const first = all.at(firstLoaded);
        const firstTop = first && first.index >= 0 ? turnScrollTop(first, tops) : undefined;
        if (firstTop !== undefined && firstTop > top + 1) {
          reading = firstLoaded;
          startOverride =
            firstLoaded === 0 && filtered && firstTop > top + LANDING_OFFSET
              ? by > 0
                ? 0
                : -1
              : by > 0
                ? firstLoaded
                : firstLoaded - 1;
        } else {
          reading = Math.max(0, firstLoaded - 1);
          for (let index = firstLoaded; index < all.length; index += 1) {
            const turn = all.at(index);
            if (turn && turn.index >= 0 && turnScrollTop(turn, tops) <= top + 1) reading = index;
          }
        }
      }
      const readingTurn = reading >= 0 ? all.at(reading) : undefined;
      const start =
        startOverride !== undefined
          ? startOverride
          : reading < 0
            ? by > 0
              ? 0
              : -1
            : by > 0 ||
                stepping >= 0 ||
                !readingTurn ||
                readingTurn.index < 0 ||
                turnScrollTop(readingTurn, tops) >= top - 1
              ? reading + by
              : reading;
      for (let index = start; index >= 0 && index < all.length; index += by) if (matches(index)) return index;
      return undefined;
    };
    const go = (index: number | undefined, how: Jump) => {
      if (index === undefined) return;
      const to = jump(index, how);
      if (to === undefined) return;
      const tick = live.current.ticks.at(index);
      pending.tick = tick && { key: tick.key, id: tick.id };
      pending.until = performance.now() + STEP_PENDING_MS;
    };
    const any = () => true;
    const marked = (index: number) => live.current.marks.has(live.current.turns.at(index)!);
    const handlers: Array<[string, () => void]> = [
      ["cmux-acpmux-previousTurn", () => go(target(-1, any), "step")],
      ["cmux-acpmux-nextTurn", () => go(target(1, any), "step")],
      ["cmux-acpmux-previousBookmarkedPrompt", () => go(target(-1, marked), "bookmark")],
      ["cmux-acpmux-nextBookmarkedPrompt", () => go(target(1, marked), "bookmark")],
    ];
    // The reader's own scroll ends a pending step and any jump awaiting its prompt; its landing would pull them away (cmux#33585).
    // Ignore events inside the rail/strip themselves so clicking/wheeling/keying on the rail never aborts an in-flight rail jump.
    const reader = (event: Event) => {
      if (railOwnsWheel(event) || within(rail.current, event.target) || within(strip.current, event.target)) return;
      pending.tick = undefined;
      waiting.current = undefined;
    };
    const node = scroller.current;
    const inputs = ["wheel", "pointerdown", "touchstart", "keydown"] as const;
    for (const name of inputs) node?.addEventListener(name, reader, { passive: true });
    for (const [name, handler] of handlers) window.addEventListener(name, handler);
    return () => {
      for (const [name, handler] of handlers) window.removeEventListener(name, handler);
      for (const name of inputs) node?.removeEventListener(name, reader);
    };
  }, [scroller, jump]);

  // The card's height, to center it on its row and keep it in the viewport.
  const cardTurn: MinimapTurn | undefined = cardRow === undefined ? undefined : turns.at(cardRow);
  // A pending tick (model.ts pendingCount) has no prompt yet: its card shows a blank line, and the words fade in once the index or a page names it (PreviewCard `pending`).
  const showCard = railVisible && cardOpen && cardTurn !== undefined;
  const cardShown = useRef(false);
  cardShown.current = showCard;
  // A card open on a pending tick asks for the prompt index, naming every pending tick in one read; the rail's one ask per chat (askPromptIndex) bounds it, and nothing runs per token.
  // An ask that did not name them is asked again with capped backoff while the card stays open (RFD 0199 §5, indexRetry.ts).
  const cardPending = showCard && cardTurn?.pending === true;
  // A card on an indexed turn (no row held) with no reply head reads one bounded page for it, kept per
  // chat in the client's LRU (RFD 0199 4b); the card draws its words once they come.
  const rawFallbackSeq =
    showCard && cardTurn && !cardTurn.pending && cardTurn.index < 0 && cardTurn.reply.length === 0
      ? turnSeqOf(cardTurn.id)
      : undefined;
  const fallbackSeq = rawFallbackSeq !== undefined && rawFallbackSeq > 0 ? rawFallbackSeq : undefined;
  const [fallback, setFallback] = useState<{ key: string; reply: ReplyBlock[] } | undefined>(undefined);
  const loadTurnPreviewNow = useRef(loadTurnPreview);
  loadTurnPreviewNow.current = loadTurnPreview;
  const fallbackKey = fallbackSeq === undefined ? undefined : cardTurn!.key;
  useEffect(() => {
    const read = loadTurnPreviewNow.current;
    if (fallbackSeq === undefined || fallbackKey === undefined || !read) return;
    let live = true;
    void read(fallbackSeq).then(
      (text) => {
        if (live && text) setFallback({ key: fallbackKey, reply: replyPreview(text) });
      },
      () => undefined,
    );
    return () => {
      live = false;
    };
  }, [fallbackSeq, fallbackKey]);
  const cardReply =
    cardTurn && cardTurn.reply.length === 0 && fallback?.key === cardTurn.key ? fallback.reply : cardTurn?.reply;
  useEffect(() => {
    if (!cardPending) return;
    return retryIndexWhileOpen(askPromptIndex);
  }, [cardPending, sessionId, askPromptIndex]);
  /// Focus is inside the card (its bookmark button): Escape there closes it, as on a row.
  // A card closed with focus in it (Escape, a click elsewhere) takes no blur: it starts unfocused.
  if (!showCard && cardFocus) setCardFocus(false);
  useEscapeCloses(showCard && cardFocus, dismiss);

  // Older turns paged in above the reader add rows above the band and would shift it on screen in one frame (150 px for 30 turns), so the band holds instead. A scrolling rail absorbs the rows; a growing one glides back to center over SHIFT_MS (a second page starts from where the first got to). Hovered, focused, scrubbed and card rows stay on their prompts. The band's first row comes from rail geometry, so no commit reads layout. With the prompt count known, pages name pending ticks in place and add no row (model.ts pendingCount), so this is only the fallback for no count or a corrected one.
  const glide = useRef<Animation | undefined>(undefined);
  const holding = useRef(false);
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- runs after every commit on purpose (the band tracks every frame); setState calls are guarded by `added`.
  useLayoutEffect(() => {
    const was = anchor.current;
    anchor.current = undefined;
    holding.current = false;
    if (!shown || !turns.length) return;
    let scrolled = listTop;
    if (added !== undefined && was) {
      holding.current = true;
      const index = was.index + added;
      const node = list.current;
      const shell = rail.current;
      // Hovered, focused and card rows follow their prompts by key (row keys below); a scrub's row follows here.
      if (added > 0 && scrub.current?.at !== undefined) scrub.current.at += added;
      if (node && shell) {
        let moved = railTop + index * rowPitch - scrolled - was.y;
        const room = Math.max(0, turns.length * rowPitch - height);
        const next = Math.max(0, Math.min(room, scrolled + moved));
        if (next !== scrolled) {
          // scroll-writer-ok: the prompt rail's own list, not the transcript.
          node.scrollTop = next;
          dropListOrigin(node);
          listOffset.current = next;
          moved -= next - scrolled;
          scrolled = next;
          setListTop(next);
        }
        // Where a glide still under way has the rail now.
        let from = 0;
        const running = glide.current;
        if (running && running.playState === "running") {
          from = new DOMMatrixReadOnly(getComputedStyle(shell).transform).f;
          running.cancel();
        }
        glide.current = undefined;
        const start = from - moved;
        if (Math.abs(start) >= 0.5 && typeof shell.animate === "function" && !reducedMotion())
          glide.current = shell.animate([{ transform: `translateY(${start}px)` }, { transform: "translateY(0)" }], {
            duration: SHIFT_MS,
            easing: `cubic-bezier(${STEP_CURVE.join(", ")})`,
          });
      }
    }
    const first = turns.at(onScreen.first);
    if (first)
      anchor.current = {
        tick: { key: ticks.at(onScreen.first)!.key, id: ticks.at(onScreen.first)!.id },
        first: { key: ticks.at(0)!.key, id: ticks.at(0)!.id },
        index: onScreen.first,
        layoutTop: tops(first.index) ?? 0,
        y: railTop + onScreen.first * rowPitch - scrolled,
      };
  });

  // A rail longer than its room keeps the whole band (the prompts on screen) in view and clear of
  // its fades while the reader scrolls, and reaches its end with the chat's: at the bottom of the
  // chat the last ticks show lit (railScrollTop). It used to keep only the band's first row in view,
  // so the rows below it, the bottom of the chat among them, could stay under the bottom fade or
  // past the rail's end. It follows with a tick hovered or focused too (#24058 review round 4: it
  // used to stop, so scrolling the chat under a hovered rail took the band out of it): railScrollTop
  // keeps the list where it is while the whole band shows clear of the fades, so the tick under the
  // pointer moves only once the band would leave the rail. Only a scrub, whose pointer is on the
  // row it shows, holds the list.
  /// After the list moved under a pointer that did not (the reader wheels the chat with the pointer
  /// on the rail, or a key focuses a tick past the list's end and the browser scrolls the list to it),
  /// no pointerenter comes, so the magnified row would stay the old one while another sits under the
  /// pointer (#24058 review rounds 5 and 6). The hovered row becomes the one under it now. A scrub
  /// sets its own row from its pointer.
  const tickIndexFromTarget = (target: EventTarget | null, clientY?: number): number | undefined => {
    if (!(target instanceof Element)) return undefined;
    const node = list.current;
    if (!node || !node.contains(target)) return undefined;
    const row = target.closest<HTMLElement>("[data-tick]");
    if (row && node.contains(row)) {
      const index = Number(row.dataset.tick);
      return Number.isInteger(index) && index >= 0 && index < live.current.turns.length ? index : undefined;
    }
    // Any pointer inside the rail list (list padding, `<li>` wrapper, subpixel row gaps, or a
    // virtualized gap spacer during a fast fling) resolves its row from `listOrigin` so hover,
    // popover, and clicks never silently drop between rows.
    const count = live.current.turns.length;
    if (clientY !== undefined && count > 0) {
      const relY = clientY - listOrigin(node);
      if (relY >= 0 && relY < count * rowPitch) {
        return Math.max(0, Math.min(count - 1, Math.floor(relY / rowPitch)));
      }
    }
    return undefined;
  };
  const followPointer = useCallback(
    (node: HTMLElement) => {
      const over = live.current.hovered;
      const y = pointerY.current;
      const count = live.current.turns.length;
      if (over === undefined || y === undefined || count === 0 || scrub.current?.moved) return;
      const under = Math.floor((y - listOrigin(node)) / rowPitch);
      const index = Math.max(0, Math.min(count - 1, under));
      if (index === over) return;
      listScrolledHover.current = true;
      setHovered(index);
      setCardRow(index);
    },
    [rowPitch],
  );
  /// The band's last move and how many fast moves ran into it (FLING_SPEED): a fling.
  const bandMotion = useRef<
    { first: number; last: number; top: number; at: number; fast: number; sessionId?: string } | undefined
  >(undefined);
  /// The one timer placing the list once a fling rests (FLING_REST_MS), and the render it asks for. Each fling frame pushes it later; unmount clears it. One timer per fling (ui/trailingTimer.ts) avoids a clearTimeout/setTimeout pair per frame.
  const [rested, setRested] = useState(0);
  const [restTimer] = useState(() => trailingTimer(() => setRested((count) => count + 1)));
  useEffect(() => () => restTimer.stop(), [restTimer]);
  /// When the wheel last drove the transcript. Wheel motion is a fling (FLING_MOVES), as is any fast run of offset writes not ours (scrollbar drag, a script's fling: the frame-pacing bench's debug fling paid list placement every frame). The rail is inside the scroller, and a wheel over its list browses the rail, not the chat.
  const wheelAt = useRef(Number.NEGATIVE_INFINITY);
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    const wheeled = (event: WheelEvent) => {
      if (list.current?.contains(event.target as Node | null)) return;
      wheelAt.current = performance.now();
    };
    node.addEventListener("wheel", wheeled, { capture: true, passive: true });
    return () => node.removeEventListener("wheel", wheeled, { capture: true });
  }, [scroller]);
  // The reader wheeling the transcript puts the card away: with the pointer parked on the rail, the
  // card used to follow the row the ticks moved under it and sat over the lines being read (Leo: "bro
  // the text getting overly hidden bug is here again"). It comes back when the pointer moves on the
  // rail (readerWheel.ts). The wheel over the strip browses the rail; keyboard focus keeps its card.
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    return hideOnReaderWheel(
      node,
      (at) => {
        if (scrub.current?.moved || (!cardShown.current && pointerY.current === undefined)) return;
        const active = node.ownerDocument.activeElement;
        const keyHeld =
          active instanceof HTMLElement &&
          (rail.current?.contains(active) || card.current?.contains(active)) &&
          (keyboardFocused(active) ||
            (!active.ownerDocument.documentElement.hasAttribute(FOCUS_MODALITY_ATTRIBUTE) &&
              live.current.focused !== undefined));
        if (keyHeld) return;
        readerQuiet.hold(at);
        setHovered(undefined);
        setCardRow(undefined);
        dismiss();
      },
      (target) =>
        target instanceof Node &&
        strip.current?.contains(target) === true &&
        strip.current.hasAttribute(RAIL_SCROLLS_ATTRIBUTE),
    );
  }, [scroller, readerQuiet, dismiss]);
  useLayoutEffect(() => {
    const node = list.current;
    // A hidden rail unmounts its list and the next mounts at its top, so the cached offset goes too and the new list is placed from 0.
    if (!node) {
      railBrowsing.current = undefined;
      if (listOffset.current === 0) return;
      listOffset.current = 0;
      setListTop(0);
      return;
    }
    // A list that no longer overflows (another chat, fewer prompts) starts at its top again.
    if (!overflow) {
      railBrowsing.current = undefined;
      if (listOffset.current === 0) return;
      // scroll-writer-ok: the prompt rail's own list, not the transcript.
      node.scrollTop = 0;
      dropListOrigin(node);
      listOffset.current = 0;
      setListTop(0);
      return;
    }
    // The commit that added older turns placed the list itself, around the band.
    if (
      scrubbing ||
      pressHeld ||
      holding.current ||
      (railBrowsing.current && railBrowsing.current.sessionId === sessionId)
    )
      return;
    railBrowsing.current = undefined;
    // While the chat flings, leave the list alone: its offset write was the frame's first forced layout after the transcript mounted new rows, paying their style and layout every fling frame (bench/transcript-scroll-up.bench.ts: 95 s of a 222 s profile). Nothing here writes or reads list geometry then (followPointer reads a rect); the band still lights its ticks, and the list catches up once at rest, where railScrollTop puts it.
    const was = bandMotion.current;
    const kept = { first: keptFirst, last: keptLast };
    // A wheel in the chat shown before is not this chat's fling.
    if (was && was.sessionId !== sessionId) wheelAt.current = Number.NEGATIVE_INFINITY;
    if (!was || was.sessionId !== sessionId || was.first !== kept.first || was.last !== kept.last) {
      const now = performance.now();
      const reader = live.current.top;
      const since = was && was.sessionId === sessionId ? now - was.at : Infinity;
      const fast =
        was &&
        since < FLING_REST_MS &&
        (now - wheelAt.current < FLING_REST_MS || (scroller.current !== null && !scrollRunning(scroller.current))) &&
        Math.abs(reader - was.top) >= FLING_SPEED * Math.max(1, since)
          ? was.fast + 1
          : 0;
      bandMotion.current = { ...kept, top: reader, at: now, fast, sessionId };
      if (fast >= FLING_MOVES) {
        restTimer.push(FLING_REST_MS);
        return;
      }
    }
    restTimer.cancel();
    const place = () => {
      // A wheel over the rail between this commit and the frame is the person browsing it: their offset wins.
      if (railBrowsing.current && railBrowsing.current.sessionId === sessionId) return;
      const current = listOffset.current;
      const next = railScrollTop(kept, turns.length, height, current, rowPitch);
      if (Math.abs(next - current) < 0.5) return;
      // scroll-writer-ok: the prompt rail's own list, not the transcript.
      node.scrollTop = next;
      dropListOrigin(node);
      // railScrollTop keeps it inside the list's room, so the list takes it as is.
      listOffset.current = next;
      setListTop(next);
      followPointer(node);
    };
    // Place in the next frame's callback, before paint, never in the commit. A chat switch or rail click mounts new rows in the commit, so an offset write there was the first forced style/layout of the whole new chat, repeated by the transcript's anchor pass (bench/settled-page.bench.ts chat_switch: 45 ms of a 190 ms switch; rail clicks paid it on every commit while pages arrive, bench/chat-fast-scroll.bench.ts rail_click_paint). By the frame the page is laid out once and the write only moves the list; a commit moving the band again replaces the pending place. With no frames (DOM test env) the commit places it. Under a relaunch's chat copy (chatSnapshot/live.ts) it also places in the commit: the swap waits for the live rail to match the copy's, and waiting a frame held every relaunch (bench/first-load-after-restart.bench.ts).
    // When transitioning from hidden -> shown (e.g. `promptIndexPending` settling into `fadeIn`),
    // place synchronously before paint so frame 0 is already scrolled to the active band instead of
    // flashing at `scrollTop = 0`.
    const justShown = !wasShown.current && shown;
    if (typeof requestAnimationFrame !== "function" || showsChatSnapshot() || justShown) {
      place();
      return;
    }
    const frame = requestAnimationFrame(place);
    return () => cancelAnimationFrame(frame);
  }, [
    shown,
    keptFirst,
    keptLast,
    turns.length,
    overflow,
    height,
    scrubbing,
    pressHeld,
    followPointer,
    sessionId,
    rowPitch,
    rested,
    restTimer,
  ]);

  // A key moved focus to an undrawn row; it is drawn now, so it takes focus (and the browser scrolls the list to it, moving the drawn rows along).
  useLayoutEffect(() => {
    if (reveal === undefined) return;
    setReveal(undefined);
    focusRoute(
      list.current?.querySelector<HTMLButtonElement>(`[data-tick="${reveal}"]`),
      "system",
      "the minimap revealed a tick",
    );
  }, [reveal]);

  // The previewed prompt stays lit while the pointer is on its card, as ChatGPT's rail does.
  const active = hovered ?? focused ?? (showCard ? cardRow : undefined);
  /// The band glides only when scroll moves it (threadMinimap.css): a commit changing the active row, hover or scrub (pointer leaving, a key focusing a tick) marks the rail `data-snap` so those rows switch at once. The next render changing none of these (the scroll's next band move) drops the mark and rows glide.
  const pose = `${active ?? ""}|${hovered !== undefined}|${scrubbing}`;
  const committedPose = useRef(pose);
  const snap = pose !== committedPose.current;
  useLayoutEffect(() => {
    committedPose.current = pose;
  });

  /// The rows' actions: stable for the memoized rows, reading the latest state through `live`.
  const actions = useMemo<TickActions>(
    () => ({
      enter(index) {
        // Ticks a wheel of the transcript moved under a still pointer: the card stays away.
        if (scrub.current?.moved || readerQuiet.quiet) return;
        listScrolledHover.current = false;
        setReduce(reducedMotion());
        setHovered(index);
        setCardRow(index);
        intend("rail");
      },
      focus(index, target) {
        // Only keyboard navigation (:focus-visible) earns focused-tick magnification. Mouse clicks
        // and window-reactivation focus restoration must never leave a single tick stuck wide.
        const modalityTracked = target.ownerDocument.documentElement.hasAttribute(FOCUS_MODALITY_ATTRIBUTE);
        if (pressing.current || (modalityTracked && !keyboardFocused(target))) return;
        setReduce(reducedMotion());
        setFocused(index);
        setCardRow(index);
        intend("rail", 0);
      },
      blur(index) {
        setFocused((current) => (current === index ? undefined : current));
      },
      escape() {
        dismiss();
      },
      reveal(index) {
        setReveal(index);
      },
      click(index, target, detail) {
        // The press that ends in this click made the jump already (the list's pointerdown).
        const jumped =
          detail > 0 && pressed.current !== undefined && pressed.current === live.current.ticks.at(index)?.key;
        pressed.current = undefined;
        if (swallowClick.current) {
          swallowClick.current = false;
          return;
        }
        const turn = live.current.turns.at(index);
        if (!turn) return;
        // A clicked row takes focus, as a clicked button does in Chromium (WebKit focuses none), so Tab continues from the rail. Like a pointer's focus, it neither grows the row nor holds the card open.
        const row = target instanceof Element ? target.closest<HTMLElement>("[data-tick]") : null;
        if (row && row.ownerDocument.activeElement !== row) {
          pressing.current = true;
          focusRoute(row, "system", "the minimap's row", { preventScroll: true });
          pressing.current = false;
        }
        // The bookmark dot's spot past the tick (the row's right end) toggles the mark.
        if (target instanceof Element && target.closest("[data-dot-hit]") && live.current.marks.can(turn)) {
          live.current.marks.toggle(turn);
          return;
        }
        if (jumped) return;
        railBrowsing.current = undefined;
        setCardRow(index);
        jump(index, "click");
      },
    }),
    [intend, dismiss, jump, readerQuiet],
  );

  /// Each tick's row by its prompt's key, built once per change of the ticks (new prompt, older turns, a cut), never per token.
  const rowOf = (key: string) => ticks.keyIndex(key);
  /// The focused, hovered and card rows by prompt key. Older or removed turns renumber every row in the render that changes the ticks, before any effect: a row the state names by its last-commit index is found by key (a lookup, no search), and the effect below sets the state to it. A row the state changed to since is itself.
  const resolve = (index: number | undefined, last: KeyedRow | undefined) =>
    index === undefined || !last || last.index !== index ? index : rowOf(last.key);
  const held = {
    focused: resolve(focused, keyed.current.focused),
    hovered: resolve(hovered, keyed.current.hovered),
    card: resolve(cardRow, keyed.current.card),
  };
  /// The tick holding the page's focus (a pointer click focuses one too, without the keyboard's grow or card), by prompt key: it stays drawn wherever the list scrolls.
  /// A focused button that goes (chat replaced, prompt cut, rail hidden) may send no blur: a key no longer a tick of this chat's shown rail holds nothing, and the effect below drops it, as it does once page focus leaves the list.
  const domFocusLive =
    shown && domFocus !== undefined && domFocus.sessionId === sessionId && rowOf(domFocus.key) !== undefined;
  const domFocused = domFocusLive ? rowOf(domFocus.key) : undefined;
  /// The rows the list draws (tickWindow.ts), the same array while unchanged, so a render moving none (a streamed token) renders no row.
  const drawn = tickRanges(
    ticks.length,
    listTop,
    height,
    [held.focused, held.hovered, reveal, showCard ? held.card : undefined, domFocused],
    rowPitch,
  );
  /// A chat's ticks draw after its first paint, not in the open's commit: that commit drew ~180 ticks and the next ~200 more (bench/chat-open.bench.ts PROFILE=1), so the open waited on the rail. Until the frame after the first commit the list is one spacer as tall as every row, so nothing moves when they come. Under a relaunch's chat copy (chatSnapshot/live.ts) the swap waits for the live ticks to match the copy's (swapDiff.ts `tick-first`); waiting a paint held it ~100 ms (bench/first-load-after-restart.bench.ts), so they draw in that commit.
  const [ticksFor, setTicksFor] = useState<{ sessionId?: string } | undefined>(() =>
    showsChatSnapshot() ? { sessionId } : undefined,
  );
  /// When the rail goes (short chat, no room), its keyboard tick, hover and card go too. Only on the change, so a rail that mounts hidden cools nothing.
  const wasShown = useRef(shown);
  /// The chat last drawn without the rail (waiting for 100% prompt collection, short chat, or off arm):
  /// once all user messages are collected and `shown` becomes true, the rail fades in cleanly via
  /// `data-arrive` (`threadMinimap.css`), never popping in partial before collection finishes.
  const drawnWithout = useRef<{ sessionId?: string } | undefined>(undefined);
  const arrival = useRef<{ sessionId?: string; fade: boolean } | undefined>(undefined);
  if (!shown) arrival.current = undefined;
  else if (!arrival.current || arrival.current.sessionId !== sessionId)
    arrival.current = { sessionId, fade: drawnWithout.current?.sessionId === sessionId };
  const fadeIn = arrival.current?.fade === true;
  // When arriving from `promptIndexPending`, paint real ticks synchronously in the arriving commit so
  // the opacity fade-in animates complete ticks from frame 0 instead of fading an empty spacer.
  const ticksDrawn = fadeIn || (ticksFor !== undefined && ticksFor.sessionId === sessionId);
  useEffect(() => {
    if (ticksDrawn || !shown) return;
    if (showsChatSnapshot()) {
      setTicksFor({ sessionId });
      return;
    }
    return drawTicksAfterPaint(() => setTicksFor({ sessionId }));
  }, [ticksDrawn, shown, sessionId]);
  const drawnKey = ticksDrawn ? `drawn ${drawn.join(" ")}` : "none";
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- keyed on the ranges' contents, not the array.
  const ranges = useMemo(() => (ticksDrawn ? drawn : NO_RANGES), [drawnKey]);
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- runs after every commit on purpose: keeps the rows' keys as of this commit; setState runs only when ticks moved a row.
  useLayoutEffect(() => {
    // Reading the page's focus lays nothing out.
    const focusIn = !!list.current && list.current.contains(list.current.ownerDocument.activeElement);
    if (domFocus !== undefined && (!domFocusLive || !focusIn)) setDomFocus(undefined);
    if (held.focused !== focused) setFocused(held.focused);
    if (held.hovered !== hovered) setHovered(held.hovered);
    if (held.card !== cardRow) setCardRow(held.card);
    const at = (index: number | undefined) =>
      index === undefined || !ticks.at(index) ? undefined : { index, key: ticks.at(index)!.key };
    keyed.current = { focused: at(held.focused), hovered: at(held.hovered), card: at(held.card) };
  });
  useLayoutEffect(() => {
    // Read from prompts, collection gate, and arm — not view height: a restart's first frame can
    // draw before the view is measured, whereas waiting on `promptIndexPending` always fades in.
    drawnWithout.current =
      !shown && (arm !== "compact" || promptIndexPending || known < MIN_PROMPTS) ? { sessionId } : undefined;
  });
  // Hand control back to the transcript's scroll band once the scroller lands on our rail target
  // (or the session switches), keeping the rail locked with zero lagging second white indicator.
  useLayoutEffect(() => {
    if (!railTarget) return;
    if (railTarget.sessionId !== sessionId) {
      clearRailTarget();
      return;
    }
    if (!scrubbing && !pressHeld && railTarget.row >= onScreen.lit && railTarget.row <= onScreen.end) {
      clearRailTarget();
    }
  }, [railTarget, sessionId, scrubbing, pressHeld, onScreen.lit, onScreen.end, clearRailTarget]);

  // Single source of truth: `wave` is purely a visual projection of React's `hovered` state.
  // Driving it from one layout effect instead of imperative event handlers makes it impossible for
  // the widened tick to drift from `hovered` or stay stuck after leave/blur/hide/scrub. During
  // active scrubbing, leave the trailing wave off so ticks snap instantly under the pointer.
  useLayoutEffect(() => {
    const fromListScroll = listScrolledHover.current;
    listScrolledHover.current = false;
    if (!wave) return;
    if (reduce || !shown || scrubbing) {
      wave.leave();
      return;
    }
    if (held.hovered !== undefined) {
      if (fromListScroll) wave.followRow(held.hovered);
      else wave.aimRow(held.hovered);
    } else wave.release();
  }, [wave, held.hovered, reduce, shown, scrubbing]);
  useLayoutEffect(() => {
    const went = wasShown.current && !shown;
    wasShown.current = shown;
    if (!went) return;
    setFocused(undefined);
    setHovered(undefined);
    setCardRow(undefined);
    setReveal(undefined);
    dismiss();
  }, [shown, dismiss]);

  if (full)
    return (
      <ScrollMap
        rows={rows}
        turns={loadedTurns}
        layout={layout}
        scroller={scroller}
        viewportHeight={viewportHeight}
        scrolls={scrolls}
        placement={placement}
        marks={marks}
        mover={mover}
        change={change}
        // The map numbers loaded turns from 0, one per prompt; the rail's `turns` include earlier and pending ones and fold runs of other chats' messages, so find the turn by row.
        jump={(turn, how) => {
          const id = loadedTurns[turn]?.id;
          const at =
            id === undefined ? -1 : turns.findHeld((each) => each.id === id || each.members?.includes(id) === true);
          return at < 0 ? undefined : jump(at, how);
        }}
      />
    );
  if (!shown) return null;
  /// Ends press `state` on `node` (watchPress: pointerup, or a release the page never heard).
  const endScrub = (state: NonNullable<typeof scrub.current>, node: HTMLElement, how: PressEnd) => {
    stopPress.current = undefined;
    if (scrub.current !== state) return;
    pressing.current = false;
    scrub.current = undefined;
    setPressHeld(false);
    if (scrubJumpFrame.current !== undefined) {
      cancelAnimationFrame(scrubJumpFrame.current);
      scrubJumpFrame.current = undefined;
    }
    if (scrubJumpTimer.current !== undefined) {
      clearTimeout(scrubJumpTimer.current);
      scrubJumpTimer.current = undefined;
    }
    const pendingIndex = scrubJumpIndex.current;
    scrubJumpIndex.current = undefined;
    if (pendingIndex !== undefined) {
      pinRailTarget(pendingIndex, true);
      jump(pendingIndex, "scrub");
    } else if (state.at !== undefined) {
      pinRailTarget(state.at, true);
    }
    if (!state.moved) return;
    // A drag's click never jumps. The next press clears it, not a timer: a slow frame can run a timer between pointerup and click.
    if (how === "up" || how === "cancel") swallowClick.current = true;
    setScrubbing(false);
    if (node.hasPointerCapture?.(state.pointer)) node.releasePointerCapture(state.pointer);
  };
  const browsing = railBrowsing.current && railBrowsing.current.sessionId === sessionId;
  const fades = railFades(
    browsing ? undefined : { first: keptFirst, last: keptLast },
    turns.length,
    height,
    listTop,
    rowPitch,
  );
  const fadeReach = railFadeReach(turns.length, height, listTop, rowPitch);
  // If the pane can't fit the compact rail beside the transcript, keep the edge strip live and reveal the rail over the text only while strip, rail, card or focus holds it open.
  const magnified = hovered;
  const cardMarked = cardTurn ? marks.has(cardTurn) : false;
  /// The card centers on its row and stays inside the view (PreviewCard `place`).
  const cardCenter = cardRow === undefined ? 0 : railTop + cardRow * rowPitch + rowPitch / 2 - listTop;
  return (
    <div
      className="acpmux-minimap"
      // The scroller's mask reads the side from its own child (conversation.css): a deeper `:has()` would be rechecked for every node a streamed chunk inserts.
      data-side={side}
      style={
        {
          "--acpmux-rail-left": `${placement.left}px`,
        } as React.CSSProperties
      }
    >
      {/* Right-clicking the rail (or its narrow-pane strip) moves it to the other edge. */}
      <ContextMenu items={menu}>
        <span
          ref={strip}
          className="acpmux-minimap__strip"
          aria-hidden="true"
          data-side={side}
          data-text-press={textPress || undefined}
          // Wheel over the strip scrolls a self-scrolling list (railWheel.ts), as over the list.
          {...(overflow ? { [RAIL_SCROLLS_ATTRIBUTE]: "" } : {})}
          style={{
            ...railEdge(side, placement.reserve),
            top: boxTop,
            width: railVisible ? placement.left : stripWidth,
            height,
          }}
          onPointerEnter={(event) => {
            overStrip.current = true;
            // Arriving measures the list once; the moves after it read the cached origin.
            dropListOrigin(list.current);
            // Beside the text the rail is already drawn; over it, the pointer must rest with no button down before the rail covers the text (railIntent.ts).
            if (placement.overlapsText && revealArm !== "immediate") revealIntent.current?.enter(event.buttons);
            else revealAndWarm();
          }}
          onPointerMove={(event) => {
            if (placement.overlapsText && revealArm !== "immediate") revealIntent.current?.move(event.buttons);
          }}
          onPointerLeave={(event) => {
            overStrip.current = false;
            revealIntent.current?.leave();
            if (!within(rail.current, event.relatedTarget) && !within(card.current, event.relatedTarget))
              hideRailAfterGrace();
          }}
        />
        <nav
          ref={rail}
          className="acpmux-minimap__rail"
          id={RAIL_ACCESSIBILITY_ID}
          aria-label={t("minimap.label")}
          data-side={side}
          style={
            {
              ...railEdge(side, edge),
              top: boxTop,
              width: railWidth,
              height,
              "--acpmux-minimap-lit": lit,
              "--acpmux-minimap-mark": mark.bar,
              "--acpmux-minimap-mark-dot": mark.dot,
              ...(incomingLook.dim === false ? {} : { "--acpmux-minimap-incoming": incomingLook.dim }),
            } as React.CSSProperties
          }
          data-hovering={hovered !== undefined || undefined}
          data-text-press={textPress || undefined}
          data-occluded={!railVisible || undefined}
          // The `dimmed` gutter arm (gutter.experiment.ts) draws the occluded rail faint, not hidden.
          data-dim={(placement.gutterArm === "dimmed" && !railVisible) || undefined}
          // Whether a short gutter shortens resting ticks (restTick.experiment.ts, threadMinimap.css).
          data-rest-tick={placement.restTickArm === "squeeze" ? "squeeze" : undefined}
          // A dimming arm draws other chats' ticks a step under the person's at rest (incoming.experiment.ts).
          data-incoming-dim={incomingLook.dim !== false || undefined}
          // How agent replies draw once the rail shows them (replies.experiment.ts, threadMinimap.css).
          data-replies-look={repliesLook}
          data-show={show === "prompts" ? undefined : show}
          data-scrubbing={scrubbing || undefined}
          data-reduce={reduce || undefined}
          data-snap={snap || undefined}
          data-arrive={fadeIn || undefined}
          onPointerLeave={(event) => {
            if (scrub.current?.moved) return;
            pointerX.current = undefined;
            pointerY.current = undefined;
            readerQuiet.clear();
            setHovered(undefined);
            // Into the card keeps it; elsewhere it goes this frame.
            if (!within(card.current, event.relatedTarget)) {
              if (placement.overlapsText) hideRailAfterGrace();
              else {
                setRailRevealed(false);
                intend(null);
              }
            }
          }}
          onPointerEnter={() => {
            dropListOrigin(list.current);
            revealAndWarm();
          }}
          onBlur={(event) => {
            const next = event.relatedTarget as Node | null;
            if (event.currentTarget.contains(next) || card.current?.contains(next)) return;
            if (hovered === undefined) {
              if (placement.overlapsText) hideRailAfterGrace();
              else {
                setRailRevealed(false);
                intend(null);
              }
            }
          }}
        >
          {controlOn && repliesLook !== "ruler" && !full && (
            <RailShowControl
              show={show}
              offered={offered}
              labels={RAIL_SHOW_LABEL}
              onOpen={() => {
                setHovered(undefined);
                dismiss();
              }}
            />
          )}
          <ol
            ref={list}
            className="acpmux-minimap__list"
            {...{ [HIDDEN_SCROLLER_ATTRIBUTE]: "" }}
            // Its offset follows the transcript's band (railScrollTop above), so a reload that keeps the
            // transcript's place puts it back: a hidden grown chat's rebuild (hiddenRebuild.ts) is not held
            // by it (pages/shared/webSwap.ts unkeptScrollHold read "scroll" for every rail that overflowed).
            // Behind `cmux.acpmux.railKeptScroll` = "1" (off by default) until it is tried on a real phone.
            {...(RAIL_KEPT_SCROLL ? { [WEB_SWAP_KEPT_SCROLL]: "kept" } : {})}
            // Edge fades: 2.5rem, a quarter of a short rail, clear of the band when following the transcript.
            data-fade-top={fades.top || undefined}
            data-fade-bottom={(overflow && fades.bottom) || undefined}
            // A list longer than its room scrolls itself; the wheel over it is the rail's (railWheel.ts).
            {...(overflow ? { [RAIL_SCROLLS_ATTRIBUTE]: "" } : {})}
            style={
              {
                "--acpmux-minimap-fade": `${railFade(height)}px`,
                // Each edge's depth as the list leaves that end (model.ts railFadeReach); not inherited.
                "--acpmux-minimap-fade-top-reach": fadeReach.top,
                "--acpmux-minimap-fade-bottom-reach": fadeReach.bottom,
                "--acpmux-minimap-pitch": `${rowPitch}px`,
                // Ticks' entrance staggers down the rows in the rail's room (threadMinimap.css). Each tick keeps its place from mount (Tick); a per-scroll value here restyled every drawn row each scrolled frame.
                "--acpmux-minimap-rows": Math.max(1, Math.ceil(height / rowPitch)),
              } as React.CSSProperties
            }
            onFocus={(event) => {
              revealRail();
              const tick = (event.target as Element).closest?.<HTMLElement>("[data-tick]");
              const key = tick ? ticks.at(Number(tick.dataset.tick))?.key : undefined;
              if (key !== undefined) setDomFocus({ sessionId, key });
            }}
            onBlur={(event) => {
              if (!within(event.currentTarget, event.relatedTarget)) setDomFocus(undefined);
            }}
            onScroll={(event) => {
              const node = event.currentTarget;
              const offset = node.scrollTop;
              // The rail's own write (chat switch placing the list, rows added above), already drawn at this offset with no pointer to follow: nothing to commit. A flushSync here rendered every pending pane update before paint (7-10 ms in each chat switch's first frame; settled-page bench, chat_switch).
              if (offset === listOffset.current && offset === listTop && pointerY.current === undefined) return;
              dropListOrigin(node);
              listOffset.current = offset;
              // Committed in the scroll event, before paint: React renders a scroll's update in a task after the frame, so the frame showed the new offset with old rows (blank at the edge on a fast wheel, Leo 2026-10-31: "it can flicker and disapper at the edges"). The row under a still pointer (and the preview card's row and center) MUST move in the exact same flushSync commit so the card never renders at a stale row's offset or leaves ticks unhighlighted during a fast fling.
              flushSync(() => {
                setListTop(listOffset.current);
                followPointer(node);
              });
            }}
            onPointerOver={(event) => {
              pointerX.current = event.clientX;
              pointerY.current = event.clientY;
              const hit = tickIndexFromTarget(event.target, event.clientY);
              if (hit !== undefined && !scrub.current?.moved && !readerQuiet.quiet) actions.enter(hit);
            }}
            onPointerDown={(event) => {
              pressed.current = undefined;
              setFocused(undefined);
              if (event.button !== 0 || event.pointerType === "touch") return;
              const hit = tickIndexFromTarget(event.target, event.clientY);
              if (hit === undefined) return;
              pressing.current = true;
              swallowClick.current = false;
              const state: NonNullable<typeof scrub.current> = {
                pointer: event.pointerId,
                y: event.clientY,
                startRow: hit,
                startScrollTop: event.currentTarget.scrollTop,
                moved: false,
              };
              scrub.current = state;
              // The jump comes with the press, not with its release: the row under the pointer, as its click names it. A drag from here scrubs on from that row. The bookmark dot's spot keeps its click (it toggles the mark), and a touch its tap.
              const index = hit;
              const turn = turns.at(index);
              const dot = event.target instanceof Element && event.target.closest("[data-dot-hit]") !== null;
              // A press with Control held opens the rail's menu on macOS and sends no click: it never jumped.
              if (turn && !event.ctrlKey && !(dot && marks.can(turn))) {
                pressed.current = ticks.at(index)?.key;
                state.at = index;
                setPressHeld(true);
                railBrowsing.current = undefined;
                setCardRow(index);
                pinRailTarget(index, true);
                jump(index, "click");
              }
              // The press ends wherever released: on the rail, off it (before capture), or where the page never hears it (another window, lost focus), so a later hover can't scrub.
              const node = event.currentTarget;
              stopPress.current?.();
              stopPress.current = watchPress(node.ownerDocument, {
                pointerId: event.pointerId,
                end: (how) => endScrub(state, node, how),
              });
            }}
            onPointerMove={(event) => {
              pointerX.current = event.clientX;
              pointerY.current = event.clientY;
              const state = scrub.current;
              const hit = state?.moved ? undefined : tickIndexFromTarget(event.target, event.clientY);
              // After a wheel of the transcript put the card away, only a real move brings it back.
              if (readerQuiet.quiet && !state) {
                if (!readerQuiet.moved(event.clientX, event.clientY)) return;
                if (hit !== undefined) actions.enter(hit);
              }
              if (!state?.moved) {
                if (!state && hit === undefined) {
                  setHovered(undefined);
                  setCardRow(undefined);
                  intend(null);
                  return;
                }
                if (!state && hit !== undefined && hit !== hovered) actions.enter(hit);
              }
              if (!state) return;
              if (!state.moved) {
                if (Math.abs(event.clientY - state.y) < SCRUB_SLOP) return;
                state.moved = true;
                setScrubbing(true);
                // Captured only once it's a drag, so a plain click lands on its row. A synthetic pointer (gallery, test) has no capture.
                try {
                  event.currentTarget.setPointerCapture?.(state.pointer);
                } catch {}
              }
              const deltaPx = event.clientY - state.y + (event.currentTarget.scrollTop - state.startScrollTop);
              const index = Math.max(0, Math.min(turns.length - 1, state.startRow + Math.round(deltaPx / rowPitch)));
              if (index === state.at) return;
              state.at = index;
              setHovered(index);
              setCardRow(index);
              pinRailTarget(index, false);
              // Decouple right-hand transcript scrolling from pointermove frequency: loaded ticks
              // jump at 1 per frame, while unloaded ticks coalesce on a short dwell timer (and fire
              // immediately on pointerup in `endScrub`) instead of flooding RPCs every 16 ms.
              scrubJumpIndex.current = index;
              const targetSession = live.current.sessionId;
              const targetTurn = live.current.turns.at(index);
              if (targetTurn && targetTurn.index < 0) {
                if (scrubJumpFrame.current !== undefined) {
                  cancelAnimationFrame(scrubJumpFrame.current);
                  scrubJumpFrame.current = undefined;
                }
                if (scrubJumpTimer.current !== undefined) clearTimeout(scrubJumpTimer.current);
                scrubJumpTimer.current = setTimeout(() => {
                  scrubJumpTimer.current = undefined;
                  const latest = scrubJumpIndex.current;
                  scrubJumpIndex.current = undefined;
                  if (latest !== undefined && live.current.sessionId === targetSession) jump(latest, "scrub");
                }, 120);
              } else {
                if (scrubJumpTimer.current !== undefined) {
                  clearTimeout(scrubJumpTimer.current);
                  scrubJumpTimer.current = undefined;
                }
                if (typeof requestAnimationFrame !== "function") {
                  scrubJumpIndex.current = undefined;
                  jump(index, "scrub");
                } else if (scrubJumpFrame.current === undefined) {
                  scrubJumpFrame.current = requestAnimationFrame(() => {
                    scrubJumpFrame.current = undefined;
                    const latest = scrubJumpIndex.current;
                    scrubJumpIndex.current = undefined;
                    if (latest !== undefined && live.current.sessionId === targetSession) jump(latest, "scrub");
                  });
                }
              }
            }}
          >
            <TickList
              ticks={ticks}
              rowPitch={rowPitch}
              sessionId={sessionId}
              hovered={magnified}
              focused={focused}
              active={active}
              first={
                scrubbing
                  ? (hovered ?? onScreen.lit)
                  : railTarget && railTarget.sessionId === sessionId
                    ? railTarget.row
                    : onScreen.lit
              }
              last={
                scrubbing
                  ? (hovered ?? onScreen.end)
                  : railTarget && railTarget.sessionId === sessionId
                    ? railTarget.row
                    : onScreen.end
              }
              listFirst={listFirst}
              described={showCard ? cardRow : undefined}
              cardId={cardId}
              actions={actions}
              ranges={ranges}
            />
          </ol>
        </nav>
      </ContextMenu>
      {showCard && (
        <PreviewCard
          ref={card}
          id={cardId}
          side={side}
          // From the rail's pane edge to its far side: card.left == rail.right on the left, card.right == rail.left on the right.
          x={edge + railWidth}
          railLeft={placement.left}
          center={cardCenter}
          // The view's foot as the rail reads it: the stack's top, from the rail's origin. It was `viewportHeight` counted from the scroller's top, which a one-tab pane's tab row moves above the rail's origin, so the last ticks' card sat far above them (Leo, 2026-11-03: "the hover previews are offset strangely").
          viewportHeight={liveFoot}
          // Out of the scroller: its edge mask would keep the card's blur from the rows (PreviewCard.tsx).
          scroller={scroller.current}
          prompt={cardTurn.members ? foldedTitle(t, cardTurn.members.length) : cardTurn.prompt}
          pending={cardTurn.pending === true}
          row={cardRow}
          from={cardTurn.from}
          reply={cardReply ?? cardTurn.reply}
          more={() => replyMore(cardTurn)}
          metadata={cardTurn.metadata}
          bookmark={marks.can(cardTurn) ? { marked: cardMarked, toggle: () => marks.toggle(cardTurn) } : undefined}
          onPointerLeave={(event) => {
            // Back onto the rail keeps it (its row takes over); elsewhere it goes.
            if (!within(rail.current, event.relatedTarget)) {
              if (placement.overlapsText) hideRailAfterGrace();
              else {
                setRailRevealed(false);
                intend(null);
              }
            }
          }}
          onPointerEnter={() => {
            dropListOrigin(list.current);
            revealAndWarm();
          }}
          onFocus={() => {
            revealRail();
            setCardFocus(true);
          }}
          onBlur={(event) => {
            // Focus leaving the card for anywhere but the rail closes it, as leaving the rail does.
            const next = event.relatedTarget;
            if (within(event.currentTarget, next)) return;
            setCardFocus(false);
            if (within(rail.current, next)) return;
            if (hovered === undefined) {
              if (placement.overlapsText) hideRailAfterGrace();
              else {
                setRailRevealed(false);
                intend(null);
              }
            }
          }}
        />
      )}
    </div>
  );
}

/// The rail's rows, one per prompt. Memoized on what they show: a rail render changing none of these (streaming token, scroll keeping the band) renders no row, so per-token work doesn't grow with the chat.
const TickList = memo(function TickList({
  rowPitch,
  ticks,
  sessionId,
  hovered,
  focused,
  active,
  first,
  last,
  listFirst,
  described,
  cardId,
  actions,
  ranges,
}: {
  ticks: RailRows<MinimapTickRow>;
  rowPitch: number;
  sessionId: string | undefined;
  /// The row the magnify centers on (hovered, or a narrow rail's held card).
  hovered: number | undefined;
  focused: number | undefined;
  active: number | undefined;
  /// The lit band: the prompts whose message is on screen (model.ts `visibleTurns`, `lit` to `end`). None when `first` is past `last`.
  first: number;
  last: number;
  /// The first row in the list's view; a tick's entrance place counts from it (Tick `place`). Moves with scroll like `ranges`, so renders no more often.
  listFirst: React.RefObject<number>;
  /// The row the open card describes.
  described: number | undefined;
  cardId: string;
  actions: TickActions;
  /// Rows to draw (tickWindow.ts); spacers stand in for the rest.
  ranges: ReadonlyArray<readonly [number, number]>;
}) {
  useCountedRender("ThreadMinimap.TickList");
  const t = useT();
  const marks = usePromptMarks(sessionId);
  /// Each drawn row's spoken label, by prompt, as last built. Every row the pointer crosses renders the list, and each drawn row (~115 on a tall rail) rebuilt its label through `t` (Leo, 2026-11-04: "hovering across the session rail gets
  /// a bit laggy ... it needs to get faster"). Unchanged place, count and mark keep it; a language change starts over.
  const labels = useMemo(
    () => (void t, new WeakMap<MinimapTickRow, { index: number; count: number; marked: boolean; label: string }>()),
    [t],
  );
  // An entrance belongs to a logical prompt, not each virtualized DOM mount. Only later-appended prompts enter; initial history paints final, as on later virtualized mounts; prepended history doesn't animate.
  // ticks is identical during streaming; only a changed prompt list scans for its old tail.
  const committed = useRef<
    | {
        sessionId?: string;
        ticks: RailRows<MinimapTickRow>;
        pending: Set<string>;
      }
    | undefined
  >(undefined);
  let entrance = committed.current;
  if (!entrance || entrance.sessionId !== sessionId || entrance.ticks !== ticks) {
    const initial = !entrance || entrance.sessionId !== sessionId;
    const tail = initial ? undefined : entrance!.ticks.at(-1)?.key;
    const after = tail === undefined ? -1 : (ticks.keyIndex(tail) ?? -1);
    const pending = new Set(initial ? [] : entrance!.pending);
    if (!initial && (after >= 0 || entrance!.ticks.length === 0)) {
      // Only the newest prompts can still enter; past PENDING_ENTRANCES newer ones, a prompt draws in place.
      const start = Math.max(ticks.pendingCount, after + 1, ticks.length - PENDING_ENTRANCES);
      for (let index = start; index < ticks.length; index++) pending.add(ticks.at(index)!.key);
    }
    // A never-drawn prompt (hidden chat, rail scrolled up while the chat grows) left its key here for good: the set grew with every prompt and was copied whole on each new one (Leo, 2026-11-14: "memory and cpu staying flat on infinite chats"). Oldest go first, capping it at PENDING_ENTRANCES.
    for (const key of pending) {
      if (pending.size <= PENDING_ENTRANCES) break;
      pending.delete(key);
    }
    entrance = { sessionId, ticks, pending };
  }
  const entering = entrance;
  useLayoutEffect(() => {
    committed.current = entering;
    for (const [from, to] of ranges)
      for (let index = from; index < to; index++) entering.pending.delete(ticks.at(index)!.key);
  });
  const drawn: React.ReactNode[] = [];
  let next = 0;
  for (const [from, to] of ranges) {
    if (from > next) drawn.push(<Spacer key={`gap-${next}`} rows={from - next} pitch={rowPitch} />);
    for (let index = from; index < to; index += 1) drawn.push(tickAt(index));
    next = to;
  }
  if (ticks.length > next) drawn.push(<Spacer key={`gap-${next}`} rows={ticks.length - next} pitch={rowPitch} />);
  return drawn;

  function labelOf(tick: MinimapTickRow, index: number, marked: boolean): string {
    const kept = labels.get(tick);
    if (kept && kept.index === index && kept.count === ticks.length && kept.marked === marked) return kept.label;
    const label =
      tick.side === "reply"
        ? t("minimap.tickReply", { index: index + 1, count: ticks.length, prompt: tick.prompt })
        : tick.from !== undefined
          ? t("minimap.tickFrom", {
              index: index + 1,
              count: ticks.length,
              name: tick.from,
              prompt: tick.members ? foldedTitle(t, tick.members.length) : tick.prompt,
            })
          : t(marked ? "minimap.tickBookmarked" : "minimap.tick", {
              index: index + 1,
              count: ticks.length,
              prompt: tick.prompt,
            });
    labels.set(tick, { index, count: ticks.length, marked, label });
    return label;
  }

  function tickAt(index: number) {
    const tick = ticks.at(index)!;
    const marked = marks.has(tick);
    // A list item naming its place among every prompt, drawn or not; draws no box.
    return (
      <li key={tick.key} className="acpmux-minimap__entry" aria-posinset={index + 1} aria-setsize={ticks.length}>
        <Tick
          entering={entering.pending.has(tick.key)}
          index={index}
          place={index - listFirst.current}
          last={ticks.length - 1}
          progress={hovered !== undefined ? tickProgress(index - hovered) : index === focused ? 1 : 0}
          active={index === active}
          current={index >= first && index <= last}
          marked={marked}
          incoming={tick.from !== undefined}
          reply={tick.side === "reply"}
          describedBy={described === index ? cardId : undefined}
          label={labelOf(tick, index, marked)}
          actions={actions}
        />
      </li>
    );
  }
});

/// No rows drawn: a chat's list before first paint (ThreadMinimapView `ticksDrawn`).
/// The rail's list marked kept for the hidden rebuild (see the list below): off unless `cmux.acpmux.railKeptScroll`
/// is "1". Read once per document, which is all a rebuild needs (it reloads the page).
const RAIL_KEPT_SCROLL = (() => {
  try {
    return globalThis.localStorage?.getItem("cmux.acpmux.railKeptScroll") === "1";
  } catch {
    return false;
  }
})();

const NO_RANGES: ReadonlyArray<readonly [number, number]> = [];

/// The rows not drawn, as one block as tall as they are.
function Spacer({ rows, pitch }: { rows: number; pitch: number }) {
  return <li className="acpmux-minimap__gap" aria-hidden style={{ height: rows * pitch }} />;
}

type TickActions = {
  enter(index: number): void;
  focus(index: number, target: HTMLElement): void;
  blur(index: number): void;
  escape(): void;
  /// Moves focus to a row that is not drawn.
  reveal(index: number): void;
  /// `detail` is the click's count: 0 for one with no pointer (Return, Space, a script).
  click(index: number, target: EventTarget, detail: number): void;
};

/// One prompt's row: a 10 px by 36 px button with its tick and, when marked, the bookmark dot.
const Tick = memo(function Tick({
  entering,
  index,
  place,
  last,
  progress,
  active,
  current,
  marked,
  incoming,
  reply,
  describedBy,
  label,
  actions,
}: {
  entering: boolean;
  index: number;
  /// Its row's place in the list's view at mount, for the entrance stagger (threadMinimap.css). Read only at mount, so scroll re-renders no tick (tickPropsEqual).
  place: number;
  last: number;
  progress: number;
  active: boolean;
  current: boolean;
  marked: boolean;
  /// Another session's message, not the person's prompt (model.ts `promptSender`).
  incoming: boolean;
  /// The agent's reply to a prompt (model.ts `railEntries`), drawn by replies.experiment.ts's arm.
  reply: boolean;
  describedBy?: string;
  label: string;
  actions: TickActions;
}) {
  useCountedRender("ThreadMinimap.Tick");
  // Capture eligibility at mount: consuming it after commit must not cancel this entrance.
  const [enter] = useState(entering);
  const [entrance] = useState(place);
  const length = tickLength(progress);
  return (
    <MinimapTick
      type="button"
      index={index}
      last={last}
      // Every row is a tab stop, as the Codex rail's buttons are.
      active
      data-tick={index}
      data-entering={enter || undefined}
      className="acpmux-minimap__tick"
      data-focus-ring="tick"
      data-tone={active ? "active" : current ? "current" : "rest"}
      data-bookmarked={marked || undefined}
      data-incoming={incoming || undefined}
      data-reply={reply || undefined}
      style={{ "--acpmux-minimap-place": entrance } as React.CSSProperties}
      aria-label={label}
      aria-current={current ? "true" : undefined}
      aria-describedby={describedBy}
      onPointerEnter={() => actions.enter(index)}
      onFocus={(event) => actions.focus(index, event.currentTarget)}
      onBlur={() => actions.blur(index)}
      onClick={(event) => actions.click(index, event.target, event.detail)}
      keyboard={(event) => {
        if (event.key === "Escape") actions.escape();
        const list = event.currentTarget.closest(".acpmux-minimap__list");
        const tickAt = (row: number) => list?.querySelector<HTMLButtonElement>(`[data-tick="${row}"]`);
        // Tab walks every row; an undrawn row is drawn, then focused.
        if (event.key === "Tab" && !event.altKey && !event.metaKey && !event.ctrlKey) {
          const row = index + (event.shiftKey ? -1 : 1);
          if (row >= 0 && row <= last && !tickAt(row)) {
            event.preventDefault();
            actions.reveal(row);
          }
          return;
        }
        const to =
          event.key === "ArrowUp"
            ? index - 1
            : event.key === "ArrowDown"
              ? index + 1
              : event.key === "Home"
                ? 0
                : event.key === "End"
                  ? last
                  : undefined;
        if (to === undefined) return;
        const row = Math.max(0, Math.min(last, to));
        const node = tickAt(row);
        if (node) node.focus();
        else actions.reveal(row);
      }}
    >
      <span className="acpmux-minimap__bar" style={{ transform: `scaleX(${length / TICK_BOX})` }} />
      {marked && <span className="acpmux-minimap__dot" style={{ transform: `translateX(${length}px)` }} />}
      <span className="acpmux-minimap__dot-hit" data-dot-hit="" />
    </MinimapTick>
  );
}, tickPropsEqual);

const MOUNT_ONLY = new Set(["place", "entering"]);

/// Most prompts waiting to enter on the rail at once (TickList `pending`): the newest.
const PENDING_ENTRANCES = 64;

/// A tick's props as `memo` compares them, except `place` and `entering`, which only mount reads.
function tickPropsEqual(was: Readonly<Record<string, unknown>>, next: Readonly<Record<string, unknown>>): boolean {
  for (const key in next) if (!MOUNT_ONLY.has(key) && !Object.is(was[key], next[key])) return false;
  for (const key in was) if (!(key in next)) return false;
  return true;
}

/// A folded tick's title, as the transcript's row reads ("Received 3
/// messages", conversation/messageRuns.ts `messageRunSummary`, cmux#32720).
function foldedTitle(t: ReturnType<typeof useT>, count: number): string {
  const text = count === 1 ? t("messageRun.received.one") : t("messageRun.received.other", { n: count });
  return text.charAt(0).toUpperCase() + text.slice(1);
}
