// The thread minimap, as the Codex desktop app's prompt rail: one 10 px row per user prompt, pinned
// to the pane's left edge with a spacing-token inset. Hovering magnifies the rows near the pointer
// like the Dock and, on the same frame (CARD_DELAY), opens a preview card (the prompt, its bookmark and
// the start of the reply) beside the hovered row. A click scrolls the transcript so the prompt
// lands near the top and flashes its bubble; dragging scrubs; Tab walks the rows. Bookmarks show
// as a dot past the tick, and the row's right spot toggles one. Geometry comes from the
// transcript's layout (`tops`), so nothing here measures a transcript row; the rail reads only its
// own list (during a scrub) and the card's height. Motion is transform only (threadMinimap.css);
// the numbers are in model.ts.
import React, { memo, useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { HIDDEN_SCROLLER_ATTRIBUTE } from "../../../scrollers";
import { WEB_SWAP_KEPT_SCROLL } from "../../../pages/shared/webSwap";
import { layoutGeometry, type AcpmuxRow, type TranscriptLayout } from "../model";
import { writeScrollTop } from "../conversation/scrollController";
import { useCountedRender } from "../perfRender";
import { useT, type StringKey } from "../i18n";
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
import { RAIL_SCROLLS_ATTRIBUTE } from "./railWheel";
import { wheelPixels } from "../wheelPassThrough";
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
import { RailRevealIntent } from "./railIntent";
import { REST_REVEAL_SWITCH, threadMinimapReveal } from "./reveal.experiment";
import { INCOMING_LOOK, threadMinimapIncoming } from "./incoming.experiment";
import { experimentArm } from "../../../experiments/experiment";
import { useExperimentSwitch } from "../../../experiments/switches";
import { tickRanges } from "./tickWindow";
import { drawTicksAfterPaint } from "./ticksFrame";
import { RailRows, tickRows, turnRows } from "./railRows";
import { PromptHeads } from "../promptHeads";
import { useThreadMinimapArm, setRailShow, useRailControl, useRailShow } from "../chatDisplay";
import { RAIL_SHOWS, type RailShow } from "./railShow";
import { threadMinimapReplies } from "./replies.experiment";
import { RailShowControl } from "./RailShowControl";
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
  visibleTurns,
  foldIncoming,
  type MinimapTick as MinimapTickRow,
  type MinimapTurn,
  type MinimapTurns,
  type RowsChange,
  WAVE_SHAPES,
  replyMore,
  keepsIndexed,
  railEntries,
  sameEntries,
  railShowsOffered,
  type RowTops,
} from "./model";
import { type Anchor, type TickRef, tickIndex, prependedBy } from "./threadMinimapModel";
import { railEdge } from "./railSide";
import { focusCameFromKey } from "../../../ui/focusModality";
import { focusRoute } from "../../../ui/focusRoute";

/// The rail menu's show items (railShow.ts `RailShow`).
export const RAIL_SHOW_LABEL = {
  prompts: "minimap.filterAll",
  mine: "minimap.filterMine",
  received: "minimap.filterAgents",
  replies: "minimap.showReplies",
  everything: "minimap.showEverything",
  errors: "minimap.showErrors",
  edits: "minimap.showEdits",
  tools: "minimap.showTools",
  subagents: "minimap.showSubagents",
} as const satisfies Record<RailShow, StringKey>;

/// How long a step's scroll counts as under way for the next step, so repeats keep stepping.
const STEP_PENDING_MS = STEP_MS + 150;
/// A pointer that moves this far after pressing a row scrubs instead of clicking.
const SCRUB_SLOP = 3;
/// A fling, for the rail's list: FLING_MOVES band moves in a row while the wheel drives the chat (a
/// wheel event, a trackpad's momentum ones included, within FLING_REST_MS), each with the transcript
/// going at least FLING_SPEED px a ms (200 px a 60 Hz frame, past reading speed) and each within
/// FLING_REST_MS of the last. A jump, a wheel read line by line or a key's step is none. The fling is
/// at rest once the band has held FLING_REST_MS.
const FLING_SPEED = 12;
const FLING_MOVES = 3;
// motion: allow a gesture rest timer (how long the band holds still), not an animation step.
const FLING_REST_MS = 120;
/// Whether `node` holds focus a navigation key gave it, not a click's; still true once a pointer
/// move has taken its ring away, so the rail keeps the keyboard (focusCameFromKey).
function keyboardFocused(node: HTMLElement): boolean {
  try {
    return focusCameFromKey(node);
  } catch {
    return false;
  }
}

type Jump = "click" | "step" | "scrub" | "bookmark";
/// A jump to a prompt not held yet, run once it is (ThreadMinimap `jump`). `row` is set for a pending
/// tick (model.ts `pendingCount`), which waits by its row; `loading` while a page it asked for is under
/// way, and `asked` the oldest held prompt's seq when it last asked for the page before it.
/// `indexed` once it asked for the prompt index (`loadPromptIndex`), `named` while the index said it
/// named the prompts and the commit that draws them is awaited, `held` once the page asked for is held.
type Waiting = {
  id: string;
  how: Jump;
  sessionId?: string;
  row?: number;
  loading?: boolean;
  asked?: number;
  indexed?: boolean;
  named?: boolean;
  held?: boolean;
};
/// A prompt row's seq (`user-<seq>`, or an inbox delivery's `user-<seq>:inbox:...`), as bookmarks read it.
const promptSeq = (id: string) => {
  const match = /^user-(\d+)/.exec(id);
  return match ? Number(match[1]) : Number.NaN;
};

/// A row the rail's state names: the index the state holds for it, and its prompt's key.
type KeyedRow = { index: number; key: string };

/// The prompt row's element, when the virtualized transcript has it mounted.
function mountedRow(scroller: HTMLElement, id: string): HTMLElement | undefined {
  for (const node of scroller.querySelectorAll<HTMLElement>(".acpmux-row")) if (node.dataset.rowId === id) return node;
  return undefined;
}

/// Whether the pointer went to `to` inside `element` (a leave's `relatedTarget` may be no node: the window, or null).
const within = (element: Element | null, to: EventTarget | null) =>
  !!element && !!to && "nodeType" in to && element.contains(to as Node);

const bubbleOf = (row: HTMLElement | undefined) => row?.querySelector<HTMLElement>(".cv-user__bubble");

/// What the transcript hands the rail on each of its renders: every one of these changes with a
/// streamed token (VirtualTranscript).
export type MinimapSourceValues = {
  rows: readonly AcpmuxRow[];
  layout: TranscriptLayout;
  /// The transcript's offset as it renders (layout coordinates).
  scrollTop: number;
  /// Whether the transcript scrolls at all (its layout, dock space included, is taller than it).
  scrolls: boolean;
  /// Where `rows` first differs from the last snapshot (model.ts minimapTurns).
  change?: RowsChange;
};

/// The rail's turns read from the transcript's rows (model.ts minimapTurns), by its renders and by
/// MinimapSource's probe. `committed` is the turns of the last commit: the next read goes on from
/// them and leaves them as they are, so a render React drops before it commits changes nothing
/// (#24058 review round 6). The last read, and what it was read from, is kept too: the next read
/// goes on from it while its turns are the committed ones (a token that changes no turn), so a token
/// the rail does not render for still reads only the live turn; one whose turns changed and were not
/// committed yet is not built on, since its spare list is the committed turns.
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

/// The rail's stable handle on the transcript's rows, layout and offset (ThreadMinimap `source`). The
/// transcript writes each render's values into it and passes `update`'s version beside it: the version
/// moves only when the rail would draw something else (a prompt, a tick, the band of prompts on screen,
/// the full-height map's proportions), so a token that only grows the live reply renders no rail. The
/// rail reads the latest values from it when it draws, and its handlers when they run.
export class MinimapSource {
  current: MinimapSourceValues | undefined;
  private version = 0;
  /// The mounted rail's check: whether `next` changes what it drew last commit. Absent while no rail is
  /// mounted, when every render is a new version.
  private probe: ((next: MinimapSourceValues) => boolean) | undefined;
  /// The mounted rail's probe, from its commit until `clearProbe`.
  setProbe(probe: (next: MinimapSourceValues) => boolean) {
    this.probe = probe;
  }
  clearProbe(probe: (next: MinimapSourceValues) => boolean) {
    if (this.probe === probe) this.probe = undefined;
  }
  /// Takes this render's values; the version the rail renders at.
  update(next: MinimapSourceValues): number {
    const was = this.current;
    this.current = next;
    if (
      !was ||
      was.rows !== next.rows ||
      was.layout !== next.layout ||
      was.scrollTop !== next.scrollTop ||
      was.scrolls !== next.scrolls ||
      was.change !== next.change
    )
      if (!this.probe || this.probe(next)) this.version += 1;
    return this.version;
  }
}

/// The row tops of `source`'s latest layout, read when asked: a streamed token's new layout is read
/// without rendering the rail. Kept per layout, so its geometry is wrapped once.
function latestTopsOf(source: MinimapSource): RowTops {
  let from: TranscriptLayout | undefined;
  let read: RowTops = () => undefined;
  return (index) => {
    const now = source.current?.layout;
    if (!now) return undefined;
    if (now !== from) {
      from = now;
      read = rowTopsOf(layoutGeometry(now));
    }
    return read(index);
  };
}

/// One MinimapSource for the transcript's life.
export function useMinimapSource(): MinimapSource {
  const [source] = useState(() => new MinimapSource());
  return source;
}

type ThreadMinimapProps = Parameters<typeof ThreadMinimapView>[0];
/// The rail's props compare by value, its box by its numbers (the transcript builds a new one per render).
function sameMinimapProps(prev: ThreadMinimapProps, next: ThreadMinimapProps): boolean {
  for (const key of Object.keys(next) as (keyof ThreadMinimapProps)[])
    if (key !== "railBox" && !Object.is(prev[key], next[key])) return false;
  if (Object.keys(prev).length !== Object.keys(next).length) return false;
  const a = prev.railBox;
  const b = next.railBox;
  return a === b || (!!a && !!b && a.height === b.height && a.foot === b.foot && a.live === b.live);
}

/// The rail renders when its version or another prop changes, never for a streamed token alone.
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
  later = PromptHeads.EMPTY,
  promptCount: summaryCount,
  loadThrough,
  loadPromptIndex,
  sessionId,
  scroller,
  viewportHeight,
  foot,
  railBox,
  width,
  columnWidth = width,
  placed,
  topInset = 0,
}: {
  /// The transcript's rows, layout and offset (MinimapSource): read when the rail draws.
  source: MinimapSource;
  /// MinimapSource.update's version: a new one renders the rail.
  version: number;
  /// The chat's prompts older than `rows` (VirtualTranscript `earlier`): ticks from the first frame.
  earlier?: PromptHeads;
  /// The chat's prompts newer than `rows` (the snapshot's `laterPrompts`, a window the reader scrolled far up
  /// holds): ticks after the loaded ones, each a jump to its page by seq (`loadThrough`).
  later?: PromptHeads;
  /// The chat's prompt count while `rows` and `earlier` do not hold every prompt yet (the snapshot's
  /// `promptCount`): the prompts neither holds draw as pending resting ticks above the held ones
  /// (model.ts pendingCount), so the rail's first frame has its final length and tick rows. It
  /// reserves no empty rows: the box holds only the ticks drawn, centered, so held ticks never sit at
  /// its foot.
  promptCount?: number;
  loadThrough?: (seq: number) => Promise<boolean>;
  /// Asks for the chat's prompt index, which names every pending tick's prompt (the pane client's
  /// `loadPromptIndex`): a hover or a click on a pending tick. True once it named them.
  loadPromptIndex?: () => Promise<boolean>;
  sessionId?: string;
  scroller: React.RefObject<HTMLElement | null>;
  viewportHeight: number;
  /// Where the transcript's mask ends its view (the bottom stack's top), when it is above
  /// `viewportHeight`: the rail keeps its rows above the mask's bottom band (model.ts railRoom).
  foot?: number;
  /// The rail's own vertical box, when the transcript gives one: the scroller's height and the foot of
  /// its resting bottom stack (VirtualTranscript `railBox`). The rail's top reads only this, so a
  /// composer that grows, a tray that opens or a followed view's lift never move it (Leo, 2026-11-01:
  /// "the left side scroll rail needs to not really get affected by most other layout things it
  /// shouldn't really shift much at all"). `live` is the stack's top now: a stack taller than at rest
  /// shortens the rail from its foot (model.ts railClearHeight), and the card stays above it too.
  /// Without one, `viewportHeight` and `foot`.
  railBox?: { height: number; foot: number; live?: number };
  width: number;
  columnWidth?: number;
  /// The transcript calls what the rail puts here once each commit's placement pass has set its
  /// offset (VirtualTranscript), so the band reads where the transcript put the reader. It passes
  /// that offset (layout coordinates) when it knows it, so the rail reads no layout for it.
  placed?: React.MutableRefObject<((top?: number) => void) | undefined>;
  /// CSS pixels of the scroller's top a floating tab row covers (VirtualTranscript `topInset`): a jump lands
  /// its prompt LANDING_OFFSET below the row, not under it.
  topInset?: number;
}) {
  const t = useT();
  const topInsetNow = useRef(topInset);
  topInsetNow.current = topInset;
  /// The full-height map (ScrollMap.tsx), the compact Codex rail below, or none (`off`: the turn
  /// steps below still run), read once per pane. The Chat Minimap setting
  /// (`agentPane.display.minimap`) wins when set, live.
  const [experiment] = useState(() => experimentArm(threadMinimapLayout));
  const [heightArm] = useState(() => experimentArm(threadMinimapHeight));
  const arm = useThreadMinimapArm() ?? experiment;
  /// How bright the prompts on screen draw (lit.experiment.ts), read once per pane.
  const [lit] = useState(() => LIT_OPACITY[experimentArm(threadMinimapLit)]);
  /// How bright a bookmarked prompt draws at rest (mark.experiment.ts), read once per pane.
  const [mark] = useState(() => MARK_OPACITY[experimentArm(threadMinimapMark)]);
  /// How other chats' messages draw (incoming.experiment.ts), read once per pane: folded per run into
  /// one tick (the default), dimmer at rest, both or neither.
  const [incomingLook] = useState(() => INCOMING_LOOK[experimentArm(threadMinimapIncoming)]);
  const full = arm === "full";
  const marks = usePromptMarks(sessionId);
  /// The turns read for the transcript's rows (TurnReader): the last commit's, and the last read.
  const [turnReader] = useState(() => new TurnReader());
  /// The transcript's values this render draws (MinimapSource): the latest it rendered.
  const values = source.current!;
  const { rows, layout, change, scrollTop, scrolls } = values;
  /// The rows the rail lays out while the prompt index is out: the summary's count less what it was
  /// over by when the index last named this chat's prompts (railCountSeed.ts). The summary counts
  /// turns, and a carried or watched turn has no prompt of its own, so a chat whose two differ moved
  /// every tick and its band when the index answered, seconds after a restart.
  const promptCount = seededPromptCount(sessionId, summaryCount);
  /// The summary's count while it stood in for the index, learned against the rail's rows the frame
  /// the index (or the last older page) replaces it.
  const counted = useRef<{ sessionId?: string; count: number } | undefined>(undefined);
  // Every streamed token is a new `rows`: `turns` then changes with the live reply (the card reads
  // it), while `ticks` stays as long as the prompts do, so the tick list below renders nothing.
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
    // Every row the model reads, before the rail folds or filters them: the count stands in for the
    // same rows (model.ts `withEarlier`).
    if (was && was.sessionId === sessionId && !read.pendingCount)
      learnPromptCount(
        sessionId,
        was.count,
        (read.earlier?.length ?? 0) + read.turns.length + (read.later?.length ?? 0),
      );
  }, [turnReader, read, sessionId, summaryCount]);
  const loadedTurns = read.turns;
  /// What the rail shows (railShow.ts `RailShow`), one setting for every rail: picked from its
  /// right-click menu or its head control, so every pane changes at once.
  const show = useRailShow();
  const [repliesLook] = useState(() => experimentArm(threadMinimapReplies));
  const controlOn = useRailControl();
  const lastEntries = useRef<{ turns: readonly MinimapTurn[]; ticks: readonly MinimapTickRow[] } | undefined>(
    undefined,
  );
  // The rail ticks only the person's prompts: another agent's message, a notice, a task's result or
  // harness bookkeeping gets none (model.ts `railEntries`, `others`; Leo, 2026-11-27: "honestly
  // non-user messages shouldnt appear in the scroll rail anymore"), and the indexed prompts
  // (`read.earlier`, before the held ones as rows of the rail's own, railRows.ts) drop the ones acpmux
  // marks `others` (`PromptHeads.persons`). Only the `received` choice ticks them. Every prompt
  // (`prompts`) keeps the pending ticks the count names. Any other choice draws each entry it keeps as
  // its own tick and falls back to the person's prompts when it would keep none, so the rail and its
  // menu stay; the index names no reply, so `keepsIndexed` says which choices keep it. The full-height
  // map keeps a mark per prompt (`loadedTurns`), a run of other chats' messages folded into one
  // (model.ts `foldIncoming`).
  const named = useMemo(() => {
    const indexed = read.earlier ?? PromptHeads.EMPTY;
    const newer = read.later ?? PromptHeads.EMPTY;
    const own = (kept: { turns: readonly MinimapTurn[]; ticks: readonly MinimapTickRow[] }, filtered: boolean) => ({
      turns: sameEntries(lastEntries.current?.turns, kept.turns),
      ticks: sameEntries(lastEntries.current?.ticks, kept.ticks),
      filtered,
    });
    // The full-height map draws every loaded turn and finds its jump in these lists: it never filters.
    if (full) {
      const folded = incomingLook.fold ? foldIncoming(read.turns, read.ticks, 0) : read;
      return { turns: folded.turns, ticks: folded.ticks, earlier: indexed, later: newer, filtered: false, gaps: false };
    }
    const persons = { earlier: PromptHeads.persons(indexed), later: PromptHeads.persons(newer) };
    // Every prompt the person typed: it left out others' (`gaps`) when its lists are not the read's.
    const prompts = () => {
      const kept = railEntries(read.turns, read.ticks, 0, "prompts");
      const gaps = kept.ticks !== read.ticks || persons.earlier !== indexed || persons.later !== newer;
      return { ...own(kept, false), ...persons, gaps };
    };
    if (show === "prompts") return prompts();
    const kept = railEntries(read.turns, read.ticks, 0, show);
    const keptIndexed = keepsIndexed(show) ? persons.earlier : PromptHeads.EMPTY;
    const keptNewer = keepsIndexed(show) ? persons.later : PromptHeads.EMPTY;
    if (kept.ticks.length || keptIndexed.length || keptNewer.length)
      return { ...own(kept, true), earlier: keptIndexed, later: keptNewer, gaps: true };
    return prompts();
  }, [show, full, incomingLook.fold, read]);
  useLayoutEffect(() => {
    lastEntries.current = full ? undefined : named;
  }, [named, full]);
  // Prompts known only by count have no sender yet: a filtered rail draws none of them.
  const pendingCount = named.filtered ? 0 : (read.pendingCount ?? 0);
  const loadedStart = pendingCount + named.earlier.length;
  const turns = useMemo(
    () => turnRows(named.turns, pendingCount, sessionId, named.earlier, named.later),
    [named.turns, pendingCount, sessionId, named.earlier, named.later],
  );
  const ticks = useMemo(
    () => tickRows(named.ticks, pendingCount, sessionId, named.earlier, named.later),
    [named.ticks, pendingCount, sessionId, named.earlier, named.later],
  );
  /// The row under the pointer, or the one a scrub is on.
  const [hovered, setHovered] = useState<number | undefined>(undefined);
  /// When the pane is too narrow for the rail beside the text, the edge strip can reveal it over the
  /// text. The grace lets a pointer cross from the rail to its preview card without closing it.
  const [railRevealed, setRailRevealed] = useState(false);
  const railHideTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  /// The pointer is on the pane-edge strip: a blur elsewhere must not hide the rail under it, since
  /// a still pointer sends no new enter to reveal it again.
  const overStrip = useRef(false);
  const revealRail = () => {
    if (railHideTimer.current !== undefined) {
      clearTimeout(railHideTimer.current);
      railHideTimer.current = undefined;
    }
    setRailRevealed(true);
  };
  // The leave grace is a hover-intent delay off the motion scale (HOVER_INTENT.cardGrace). It fires
  // once, re-entry or focus cancels it, and it is skipped (the rail hides at once) under Reduce
  // Motion or while the page is hidden; the effect below clears it on unmount or a page hide.
  const hideRailAfterGrace = () => {
    if (railHideTimer.current !== undefined) clearTimeout(railHideTimer.current);
    const grace = reducedMotion() || document.hidden ? 0 : HOVER_INTENT.cardGrace;
    railHideTimer.current = setTimeout(() => {
      railHideTimer.current = undefined;
      if (overStrip.current && !document.hidden) return;
      setRailRevealed(false);
      const active = rail.current?.ownerDocument.activeElement;
      const held = rail.current?.contains(active ?? null) || card.current?.contains(active ?? null);
      // Keyboard focus keeps the rail and its card over the text. Focus a click left on a tick does
      // not: the pointer has gone, so the occluded rail hides and its card closes with it.
      if (held && active && !keyboardFocused(active as HTMLElement)) (active as HTMLElement).blur();
      else if (held) return;
      intend(null);
    }, grace);
  };
  /// What may reveal the occluded rail from the strip (railIntent.ts): a rest of the pointer with no
  /// button down, never a selection drag that began in the text, which also hides a rail already out.
  /// The callbacks read the latest closures through `intentCalls`.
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
  /// A press that began in the text is under way (a selection drag): the rail and its strip take no
  /// pointer until it ends (threadMinimap.css `data-text-press`), so a drag along the edge keeps selecting.
  const [textPress, setTextPress] = useState(false);
  /// How the strip treats a resting or dragging pointer (reveal.experiment.ts). Off by default (Leo's UI
  /// merge hold, 2026-11-24): with Settings > Advanced > Experiments > Prompt Rail Waits for a Resting
  /// Pointer (`experiments.threadMinimapRestReveal`) off, the strip keeps the earlier `immediate`
  /// behavior; on, it takes the arm chosen for this pane (read once, `intent` unless overridden).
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
  /// The row the card shows (it stays while the pointer is in the card).
  const [cardRow, setCardRow] = useState<number | undefined>(undefined);
  // The card's hover intent (ui/hoverIntent.ts) with no dwell (CARD_DELAY): the card shows on the
  // frame the pointer reaches a row and follows it from row to row. Keyboard focus shows it at once.
  const preview = useHoverIntent<"rail">({ delay: CARD_DELAY });
  const cardOpen = preview.shown !== null;
  const intend = preview.hover;
  useEffect(() => {
    // A page that hides mid-grace clears the pending timer and settles the rail hidden at once,
    // its card with it, so a later strip hover cannot bring back a stale card.
    const onVisibility = () => {
      if (!document.hidden || railHideTimer.current === undefined) return;
      clearTimeout(railHideTimer.current);
      railHideTimer.current = undefined;
      setRailRevealed(false);
      intend(null);
    };
    document.addEventListener("visibilitychange", onVisibility);
    return () => document.removeEventListener("visibilitychange", onVisibility);
  }, [intend]);
  useEffect(
    () => () => {
      if (railHideTimer.current !== undefined) clearTimeout(railHideTimer.current);
    },
    [],
  );
  const dismiss = preview.dismiss;
  const [scrubbing, setScrubbing] = useState(false);
  const [, setBandMoves] = useState(0);
  // Read at mount too, so the ticks' entrance (threadMinimap.css) does not run under the app's gate.
  const [reduce, setReduce] = useState(reducedMotion);
  const [listTop, setListTop] = useState(0);
  /// The list's offset as the rail last set it or its scroll event reported it, so a commit reads no
  /// layout to place the list (reading `scrollTop` right after a commit lays out the whole transcript).
  const listOffset = useRef(0);
  /// A wheel over the rail means the person is browsing its history. Keep their offset until a tick
  /// click takes them back to the transcript; transcript scrolling must not snap the rail beneath them.
  /// Held for the session it was taken in: the transcript is reused across chats, and another chat's
  /// rail follows its own reader from the start.
  const railBrowsing = useRef<{ sessionId?: string } | undefined>(undefined);
  /// A row a key moves focus to that is not drawn yet (tickWindow.ts): drawn on the next commit,
  /// which focuses it.
  const [reveal, setReveal] = useState<number | undefined>(undefined);
  /// The focused, hovered and card rows as of the last commit, each with its prompt's key.
  const keyed = useRef<{ focused?: KeyedRow; hovered?: KeyedRow; card?: KeyedRow }>({});
  /// The prompt key of the tick the page's focus is on, if one is.
  const [domFocus, setDomFocus] = useState<{ sessionId?: string; key: string } | undefined>(undefined);
  const rail = useRef<HTMLElement>(null);
  const list = useRef<HTMLOListElement>(null);
  /// The pane-edge strip: the rail's padding toward the pane edge, which is part of its hover area.
  const strip = useRef<HTMLSpanElement>(null);
  const card = useRef<HTMLDivElement>(null);
  const cardId = useId();
  /// A press is under way: the focus it brings is not keyboard focus.
  const pressing = useRef(false);
  const scrub = useRef<{ pointer: number; y: number; moved: boolean; at?: number } | undefined>(undefined);
  /// Where the pointer last was over the list (its clientY), while it is on the rail: when the list
  /// scrolls under a still pointer, the hovered row is the one now under it.
  const pointerY = useRef<number | undefined>(undefined);
  const swallowClick = useRef(false);
  /// The scroller's offset as of its last scroll event. The transcript hands `scrollTop` down a
  /// frame or two late (React schedules a scroll's render), so the band of lit rows read it here
  /// instead and follows the reader on the scroll's own frame.
  /// Another session's transcript starts from its own offset.
  const domTop = useRef<{ sessionId?: string; top: number } | undefined>(undefined);
  /// The band's first turn as of the last commit (the older-turns effect below keeps it).
  const anchor = useRef<Anchor | undefined>(undefined);
  /// When a commit adds turns above the anchored one, the rows' offsets move by how far its prompt
  /// did, and the transcript restores the reader's place only after that commit, with a scroll. Until
  /// that scroll arrives, the band reads the offset as it will be.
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
  const onScreen = visibleTurns(turns, tops, layout.totalHeight, top, viewportHeight, loadedStart);
  const boxHeight = railBox?.height ?? viewportHeight;
  const boxFoot = railBox?.foot ?? foot;
  /// The window the rail's 92% cap reads. Without one (no layout), the rail's own box stands in, not
  /// `viewportHeight`: that is the view less the room under the last row (the stack plus the rest
  /// gap, #30297), so a composer that grows would shorten the rail (Leo, 2026-11-01: "the left side
  /// scroll rail needs to not really get affected by most other layout things").
  const windowHeight = globalThis.innerHeight || boxHeight;
  /// Every prompt the chat has, held or not yet: only whether the chat has enough prompts for a rail.
  const known = Math.max(turns.length, promptCount ?? 0);
  /// The box holds the ticks the rail draws, centered in the view (model.ts railTop), never a run of
  /// empty rows for prompts not held yet: those pushed the held ticks to the box's foot, so the rail
  /// sat at the bottom of the pane (Leo, 2026-11-01: "what a stupid f***ing choice to put the f***ing
  /// scroll rail at the bottom???"). The count (`promptCount`, as pending ticks) and then the prompt
  /// index (`earlier`) give every prompt its tick from the first frame, so the box is full height and
  /// centered once, and history paging in neither grows nor re-centres it (Leo, 2026-11-03: "mostly i
  /// just don't like it when the thing shifts and whatnot trying to center itself").
  /// One height for a fixed arm; the others are never shorter than the prompts on screen (railHeight).
  const heightConfig = railHeightConfig(heightArm);
  const rowPitch = heightConfig.pitch ?? ROW_PITCH;
  /// Keep the first visible row in a ref so a scroll within one virtual range does not rerender rows.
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
  /// The bottom stack's top as it is now (VirtualTranscript `railBox.live`): the rail's foot and the
  /// card's both stay above it, so the two never disagree on where the view ends.
  const liveFoot = railBox?.live ?? boxFoot ?? viewportHeight;
  /// A fixed rail neither moves nor changes height when the stack grows (Leo, 2026-11-04: "the height
  /// of the left scroll rail should never be affected by anything"; 2026-11-03: "i just don't like it
  /// when the thing shifts"): a stack tall enough to reach it lays over its foot. The other arms keep
  /// their top and shorten from the foot (railClearHeight). The shipped `fit-480-center` rail is centered on
  /// the view, so a prompt a chat adds grows it half a row at each end and its middle never moves; a
  /// `fit-480` one sits at its slot's top and only grows down (railFitTop).
  const boxTop = railFitTop(boxRail, boxHeight, boxFoot, heightConfig);
  const height = heightConfig.fixed
    ? boxRail
    : railClearHeight(boxRail, boxTop, boxHeight, boxFoot ?? boxHeight, liveFoot);
  /// Where the list's first row draws in the view.
  const railTop = boxTop;
  // The compact rail is pinned to the pane's left edge. It never follows the centered transcript or
  // Session Info's chat shift; only its own pane-width inset changes.
  // Its edge (railSide.ts): on the right it is the same rail mirrored, `placement.left` in from the
  // pane's right edge (past the VS Code minimap's `reserve` when that is on), with its hover strip and
  // card on that side.
  const { side, menu: sideMenu } = useRailSide();
  // Right-click: what it shows, then which edge it sits on. A choice that would keep nothing in this
  // chat is offered disabled (the rail would fall back to every prompt).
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
  // A rail compressed narrower than a magnified tick and its dot (TICK_BOX + 4 px) widens over the text
  // while it is in use (hovered, focused, scrubbed or revealed), so those ticks draw whole; at rest it
  // keeps its gutter.
  const inUse = railRevealed || hovered !== undefined || domFocus !== undefined || cardFocus || scrubbing;
  const widens = (placement.overlapsText && railVisible) || (inUse && placement.width < TICK_BOX + 4);
  const railWidth = widens ? ROW_WIDTH : placement.width;
  // The occluded rail's hover strip reaches the text edge, so clicks, links and selection drags on the
  // text stay the text's, and at least over the resting ticks it draws there: a chat column narrower
  // than its pane (Session Info beside it) leaves the dimmed rail past the text edge, and hovering what
  // is drawn must reveal it (Leo, 2026-11-03: "when the scroll rail resizes i can no longer hover on
  // it :(" then "*when the pane gets real small horizontally").
  const stripWidth = Math.max(
    placement.left + Math.ceil(tickLength(0)),
    Math.min(placement.left + placement.width, placement.gutter),
  );
  // A view with no room for a single row (the transcript is at least 96 px tall) draws no rail. At
  // narrow widths the pane-edge strip stays live even while the visual rail is occluded by text.
  const shown = arm === "compact" && known >= MIN_PROMPTS && turns.length > 0 && height >= rowPitch;
  const overflow = turns.length * rowPitch > height;

  /// What the handlers below read: the turns and layout as of the last commit.
  /// The handlers' tops: the transcript's latest layout (MinimapSource), which a streamed token
  /// changes without rendering the rail (its total height is kept by `placed` below).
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
    onScreen,
    top,
    sessionId,
    shown,
    hovered,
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
      onScreen,
      top,
      sessionId,
      shown,
      hovered,
      loadedStart,
      filtered: named.filtered || named.gaps,
    };
  });

  /// The hover wave (hoverWave.ts, wave.experiment.ts), read once per pane: the zipper (each tick
  /// easing to its own length by row) or a smooth bump of the pointer's y. The `stepped` arm keeps the
  /// row-by-row fisheye below.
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

  // The band follows the scroll on its own frame: a scroll that moves it renders the rail at once
  // (only the rows whose state changed draw again); one that does not renders nothing.
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    const place = () => {
      frame = undefined;
      const { turns: all, tops, total, viewportHeight: height, onScreen: drawn, sessionId: session } = live.current;
      const top = layoutScrollTop(node);
      domTop.current = { sessionId: session, top };
      restoring.current = undefined;
      // The full-height map moves its own bar; no band to draw here.
      if (!live.current.shown) return;
      const next = visibleTurns(all, tops, total, top, height, live.current.loadedStart);
      // Synchronously: a frame callback is outside React's batch, which would draw the band after
      // this frame paints. Only a scroll that moves the band renders.
      if (next.first !== drawn.first || next.last !== drawn.last) flushSync(() => setBandMoves((count) => count + 1));
    };
    // One read a frame, in the frame's callbacks, never one per scroll event: a trackpad sends
    // several a frame, and each read of the offset there laid the transcript out again (Leo,
    // 2026-11-11: "scrolling up is slow and it layout shift and everythng lag"). Asked in the event,
    // this callback comes before the transcript's own (scrollPacer.ts, asked by its later handler),
    // so the band is drawn before the rows that frame mounts. A motion's frame callback has already
    // run its frame's callbacks: it places at once.
    let frame: number | undefined;
    const scrolled = () => {
      if (frame === undefined) frame = requestAnimationFrame(place);
    };
    const moved = () => {
      if (frame !== undefined) cancelAnimationFrame(frame);
      place();
    };
    // Captured, so it runs before the transcript's own scroll handler and that one's render finds the
    // band already drawn. A wheel glide or jump (scrollMotion.ts) writes the offset in a frame
    // callback, whose scroll event comes a frame late: it announces its write in that frame too.
    node.addEventListener("scroll", scrolled, { capture: true, passive: true });
    node.addEventListener(MOTION_SCROLL_EVENT, moved);
    return () => {
      if (frame !== undefined) cancelAnimationFrame(frame);
      node.removeEventListener("scroll", scrolled, { capture: true });
      node.removeEventListener(MOTION_SCROLL_EVENT, moved);
    };
  }, [scroller]);

  // The wheel over a list that scrolls itself is the rail's (railWheel.ts). This capture listener on
  // the list stops it before the transcript's bubbling wheel listeners (its glide, fold release, older
  // pages, the step reader below); the transcript's capture listeners on its ancestor scroller run
  // first and skip it themselves (railOwnsWheel). The browser still scrolls the list natively.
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

  // The padding between the pane edge and the rail is the rail's too (Leo, 2026-10-28: "I said me
  // scroll on it, cover area, it scroll, plus the padding"): the strip there reveals the rail on
  // hover, so the wheel over it scrolls the rail's list as the wheel over the list does, and never the
  // transcript. The strip is no scroll container, so this listener moves the list itself; it is not
  // passive because the browser would otherwise scroll the transcript under it. A pinch or a mostly
  // sideways wheel is left alone.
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
    };
    node.addEventListener("wheel", wheel, { capture: true, passive: false });
    return () => node.removeEventListener("wheel", wheel, { capture: true });
  }, [overflow, shown]);

  // The transcript's placement pass (its layout effect, after this rail's) has set the offset for
  // this commit: restored the reader's place over older turns, or left it. The band reads that
  // offset before the frame paints, whether or not a scroll event follows.
  // The offset is the one the transcript passes (it read it in that pass), else read once here.
  useLayoutEffect(() => {
    if (!placed) return;
    placed.current = (settled) => {
      const node = scroller.current;
      if (!node) return;
      const top = settled ?? layoutScrollTop(node);
      // The chat's height as this commit laid it out, which a token the rail did not render for changed.
      const layoutNow = sourceNow.current.current?.layout;
      if (layoutNow) live.current.total = layoutNow.totalHeight;
      const { turns: all, tops, total, viewportHeight: height, onScreen: drawn, sessionId: session } = live.current;
      domTop.current = { sessionId: session, top };
      restoring.current = undefined;
      // The band's first prompt as this layout places it, which a token the rail did not render for
      // may have moved (rows above it measured): older turns arriving later shift the band by it.
      const held = anchor.current;
      const first = held && all.at(held.index);
      if (held && first) held.layoutTop = tops(first.index) ?? 0;
      if (!live.current.shown) return;
      const next = visibleTurns(all, tops, total, top, height, live.current.loadedStart);
      if (next.first !== drawn.first || next.last !== drawn.last) setBandMoves((count) => count + 1);
    };
    return () => {
      placed.current = undefined;
    };
  }, [placed, scroller]);

  // What the rail drew at its last commit, for the transcript's next values to be checked against
  // (MinimapSource.probe): the turns read, the arm, and the props the read took.
  const committedDraw = useRef<
    | {
        read: MinimapTurns;
        full: boolean;
        sessionId?: string;
        earlier: PromptHeads;
        promptCount?: number;
      }
    | undefined
  >(undefined);
  useLayoutEffect(() => {
    committedDraw.current = { read, full, sessionId, earlier, promptCount };
  });
  // Whether the transcript's next values change what the rail draws: its turns or ticks, or the band
  // of prompts on screen, read as a render would (`top` above). The full-height map draws the chat's
  // proportions, so any new layout or offset renders it, as before. A token growing the live reply
  // under a still band changes neither, and the rail does not render for it.
  useLayoutEffect(() => {
    const probe = (next: MinimapSourceValues) => {
      const was = committedDraw.current;
      if (!was || was.full) return true;
      const now = turnReader.read(next.rows, next.change, was.sessionId, was.earlier, was.promptCount);
      const then = was.read;
      if (
        now.turns !== then.turns ||
        now.ticks !== then.ticks ||
        now.loadedTurns !== then.loadedTurns ||
        now.loadedTicks !== then.loadedTicks ||
        now.loadedStart !== then.loadedStart ||
        now.pendingCount !== then.pendingCount ||
        now.earlier !== then.earlier
      )
        return true;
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
      const at = visibleTurns(all, tops, next.layout.totalHeight, (seen ?? next.scrollTop) + shift, height, start);
      return at.first !== band.first || at.last !== band.last;
    };
    source.setProbe(probe);
    return () => source.clearProbe(probe);
  }, [source, turnReader]);

  // A jump still under way belongs to the chat it started in: another chat in the reused scroller,
  // or the rail going away, ends it. In the commit itself, before the jump's next frame can run.
  useLayoutEffect(() => {
    const node = scroller.current;
    return () => {
      if (node) stopScroll(node);
    };
  }, [scroller, sessionId]);

  /// Scrolls the transcript to turn `index`. A click or a scrub lands at once, in the frame of the
  /// input (Leo, 2026-10-29: "faster scrttoll"; a jump the reader asked for by pointing needs no
  /// travel to read, and the 200-400 ms glide was the slowest step of a rail click). A Previous or
  /// Next Turn step and a bookmark jump glide on the measured curve when the row is mounted. Any jump
  /// lands at once when its row is not drawn, or under Reduce Motion. It lands the top of the
  /// prompt's row (its sent images, else its bubble) LANDING_OFFSET down. A click or a bookmark jump
  /// flashes the prompt's bubble where it lands. Returns where the scroll goes.
  /// A click on a prompt not loaded yet: the jump that runs once its row is held, in that chat.
  /// One on a pending tick (model.ts `pendingCount`) waits by its row instead: the rail's rows stay
  /// put as history arrives, so the row is the prompt's once anything names it.
  const waiting = useRef<Waiting | undefined>(undefined);
  const loadThroughNow = useRef(loadThrough);
  loadThroughNow.current = loadThrough;
  const loadPromptIndexNow = useRef(loadPromptIndex);
  loadPromptIndexNow.current = loadPromptIndex;
  /// The rail's one ask for the prompt index per chat: a hover sweep across a hundred pending ticks
  /// and a click share it. One that named the prompts is kept for the chat; one that did not may be
  /// asked again by a later hover or click (the client backs off a failed read).
  const indexAsk = useRef<{ sessionId?: string; read: Promise<boolean>; named?: boolean } | undefined>(undefined);
  const askPromptIndex = useRef((): Promise<boolean> | undefined => {
    const read = loadPromptIndexNow.current;
    if (!read) return undefined;
    const session = live.current.sessionId;
    const asked = indexAsk.current;
    if (asked && asked.sessionId === session && asked.named !== false) return asked.read;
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
  /// The pointer reaching the rail asks for the prompt index while pending ticks are drawn, so a click
  /// on a far-back tick that follows waits on one read (its page), not two in a row (the index, then
  /// its page). It is the rail's one ask per chat (askPromptIndex), so a pointer that comes and goes
  /// costs nothing more (Leo, 2026-11-21: "the problem is that it lags ... make sure that that can
  /// load fast").
  const revealAndWarm = () => {
    revealRail();
    if (live.current.turns.pendingCount > 0) void askPromptIndex();
  };
  const [{ jump, advance }] = useState(() => {
    /// Moves a jump to a pending tick on: the jump itself once its row is a named prompt (the index
    /// answered, or a page held it), else one more page before the oldest held prompt (Leo, 2026-11-03:
    /// "with the scroll thing and whatever to be able to go way up?"). One step runs at a time; a commit
    /// or a read that ends asks again. A read that stops short (no history left, a failed page),
    /// another chat or a page that holds no older prompt drops the jump.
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
        // On the next frame: the commit that held the prompt prepended rows above the reader, and the
        // transcript restores the reader's place after it with a scroll that would undo a jump made
        // now. One frame, once; a newer jump, another chat or an unmount since then drops it.
        const row = pending.row;
        requestAnimationFrame(() => {
          if (waiting.current || !rail.current?.isConnected || live.current.sessionId !== pending.sessionId) return;
          jump(row, pending.how);
        });
        return;
      }
      // One read names every pending prompt (the prompt index), however far back this one is: ask for
      // it before paging (Leo, 2026-11-03: "i need to be able to jump to them/the stuff should load
      // after"). Once it says it named them, the commit that draws them runs this again; a commit
      // that still draws the row pending (the count named more prompts than the index) pages on.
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
      // Records numbered 1 or less: the log's history is all held, so there is nothing to page.
      if (!Number.isFinite(seq) || seq <= 1 || !load) {
        waiting.current = undefined;
        return;
      }
      // The page this step asked for is held, but its rows have not committed yet (a snapshot renders
      // in a later task than the read's answer): the commit runs this again. Asking for the same page
      // again answered at once, in a microtask, and looped without ever letting the page render.
      // A commit after the page was held that still has this oldest prompt: the page held no older
      // prompt (a capped read, a turn longer than a page), so the jump drops instead of waiting on a
      // commit that never comes (cmux#33585).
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
        const seq = Number(turn.id.slice(turn.id.indexOf("-") + 1));
        const load = loadThroughNow.current;
        if (!Number.isFinite(seq) || !load) return undefined;
        const pending = { id: turn.id, how, sessionId: live.current.sessionId };
        waiting.current = pending;
        // A read that stopped short of the prompt (no history left, a failed page) drops the jump, so
        // it never fires later on a page the reader asked for nothing.
        const drop = () => {
          if (waiting.current === pending) waiting.current = undefined;
        };
        void load(seq).then((held) => {
          if (!held) drop();
        }, drop);
        return undefined;
      }
      const targetRef: TickRef = { key: turn.key, id: turn.id };
      // History prepended mid-ride moves the turn's index; read its top by key so the landing tracks it.
      const target = () => {
        const currentIndex = tickIndex(live.current.ticks, targetRef);
        const currentTurn = (currentIndex >= 0 ? live.current.turns.at(currentIndex) : undefined) ?? turn;
        return physicalScrollTop(
          node,
          Math.min(turnScrollTop(currentTurn, live.current.tops), Math.max(0, live.current.total - node.clientHeight)),
        );
      };
      let row = mountedRow(node, turn.id);
      // Keep the mounted target through the settle. Virtualization may replace it, so a stale
      // element is looked up again; ordinary frames never scan all mounted transcript rows.
      const targetRow = () => {
        if (!row || !node.contains(row) || row.dataset.rowId !== turn.id) row = mountedRow(node, turn.id);
        return row;
      };
      const to = target();
      // The layout's tops are estimates for rows never drawn, so a long jump can land off its mark
      // once the rows it reaches mount and measure (297 px off for 50 turns up). Where it lands is then
      // corrected from the prompt's row itself, frame by frame, until it holds. The row's top, not the
      // bubble's: a prompt's sent images draw above its bubble, and a settle on the bubble slid the
      // landing down past them (Leo, 2026-10-25: "it jumps all the way up to the attachment area ...
      // Then it just sends me back down to the, like, only the text area"). The row's top does not
      // move when its images load and it grows; that growth goes below it.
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
            // Until the row is drawn, the landing follows the prompt's top in the transcript's layout
            // as it is now. A jump to a prompt an older page just brought in reads the layout of the
            // commit before that page measured, which put the prompt 32,000 px down a 300-turn chat;
            // the row was never drawn there, so nothing corrected it: a click on prompt 60 left the
            // reader on prompt 245 (Leo, 2026-11-10: "The scroll rail isn't working right now. ...
            // I don't know where my last chat just went").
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
    // A message held only once its page loaded may have folded into a run's tick (model.ts
    // `foldIncoming`): that tick is its jump.
    const index = turns.findHeld(
      (turn) => (turn.id === pending.id || turn.members?.includes(pending.id) === true) && turn.index >= 0,
    );
    if (index < 0) return;
    waiting.current = undefined;
    // On the next frame, as a pending row's jump: the commit that held the prompt prepended rows above
    // the reader, and the transcript's restore of the reader's place after it undid a jump made now,
    // so a click on an earlier prompt's tick read its history in and stayed put. A newer jump, another
    // chat or an unmount since drops it. Its row is found again by its prompt then.
    requestAnimationFrame(() => {
      if (waiting.current || !rail.current?.isConnected || live.current.sessionId !== pending.sessionId) return;
      const at = live.current.turns.findHeld(
        (turn) => (turn.id === pending.id || turn.members?.includes(pending.id) === true) && turn.index >= 0,
      );
      if (at >= 0) jump(at, pending.how);
    });
  }, [turns, jump, advance, sessionId]);

  // Previous Turn and Next Turn (the app's Ctrl-Opt-Up and Ctrl-Opt-Down) and Previous and Next
  // Bookmarked Prompt (palette actions) are bridge commands that raise these events. They work
  // while the rail is hidden too (a narrow pane, few prompts).
  useEffect(() => {
    /// An earlier step's turn, by its key (older turns arriving renumber the rows), while its scroll
    /// and landing are under way.
    const pending = { tick: undefined as TickRef | undefined, until: 0 };
    /// From the turn being read (an earlier step's while it is under way, else the last whose
    /// landing is at or above the view's top): forward goes to the next match after it; back to its
    /// own prompt when that is above the view and matches, else to the match before it.
    const target = (by: -1 | 1, matches: (index: number) => boolean) => {
      const node = scroller.current;
      const { turns: all, ticks: keys, tops, total, filtered } = live.current;
      if (!node || !all.length) return undefined;
      const stepping =
        pending.tick !== undefined && performance.now() < pending.until ? tickIndex(keys, pending.tick) : -1;
      const top = Math.min(layoutScrollTop(node), Math.max(0, total - node.clientHeight));
      // A filtered rail's first kept prompt can lie below the view (model.ts filterTurns): with none
      // at or above the view's top, forward goes to it (-1), and back has nowhere to go. Unfiltered,
      // that is only the chat's top, where the first prompt (under its date line) is the one read.
      const first = all.at(all.pendingCount);
      const below = filtered && first !== undefined && turnScrollTop(first, tops) > top + LANDING_OFFSET;
      let reading = below ? -1 : Math.max(0, all.pendingCount - 1);
      if (stepping >= 0) reading = stepping;
      else
        for (let index = all.pendingCount; index < all.length; index += 1)
          if (turnScrollTop(all.at(index)!, tops) <= top + 1) reading = index;
      const start =
        reading < 0
          ? by > 0
            ? 0
            : -1
          : by > 0 || stepping >= 0 || turnScrollTop(all.at(reading)!, tops) >= top - 1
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
    // The reader's own scroll ends a pending step, and a jump still waiting for its prompt to load:
    // its landing would pull the reader away from where they went (cmux#33585).
    const reader = () => {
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

  // The card's own height, for centering it on its row and keeping it inside the viewport.
  const cardTurn: MinimapTurn | undefined = cardRow === undefined ? undefined : turns.at(cardRow);
  // A pending tick (model.ts pendingCount) has no prompt to preview yet.
  // A pending tick's card holds a blank line where its prompt goes, and its words fade in there once
  // the index or a page names it (PreviewCard `pending`).
  const showCard = railVisible && cardOpen && cardTurn !== undefined;
  // A card open on a pending tick asks for the prompt index, which names it (and every other pending
  // tick) in one read; its words then fade in where the blank line was. The rail's one ask per chat
  // (askPromptIndex) bounds a sweep to one read, and nothing here runs per token.
  const cardPending = showCard && cardTurn?.pending === true;
  useEffect(() => {
    if (cardPending) void askPromptIndex();
  }, [cardPending, sessionId, askPromptIndex]);
  /// Focus is inside the card (its bookmark button): Escape there closes it, as on a row.
  // A card closed with focus in it (Escape, a click elsewhere) takes no blur: it starts unfocused.
  if (!showCard && cardFocus) setCardFocus(false);
  useEscapeCloses(showCard && cardFocus, dismiss);

  // Older turns that load above the reader (the transcript pages them in as it nears the top) add
  // rows above the band and would move it on screen in one frame: 150 px for a 30-turn page. The
  // band holds where it was instead. A rail that scrolls takes the new rows into its own scroll; one
  // that grows glides back to center from where the band was, over SHIFT_MS (a second page during
  // the glide starts from where the first one has got to). The hovered, focused and scrubbed rows
  // and the card's stay on their prompts. Where the band's first row sits comes from the rail's
  // geometry, so no commit reads layout for it. With the chat's prompt count known, a page or the
  // index names pending ticks in place and adds no row (model.ts pendingCount), so nothing glides:
  // this is only the fallback for a chat with no count, or a count the index corrects.
  const glide = useRef<Animation | undefined>(undefined);
  const holding = useRef(false);
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- runs after every commit on purpose (the band tracks every frame); its setState calls are guarded by `added`.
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
      // The hovered, focused and card rows follow their prompts by key (the rows' keys below); a
      // scrub's row follows here.
      if (added > 0 && scrub.current?.at !== undefined) scrub.current.at += added;
      if (node && shell) {
        let moved = railTop + index * rowPitch - scrolled - was.y;
        const room = Math.max(0, turns.length * rowPitch - height);
        const next = Math.max(0, Math.min(room, scrolled + moved));
        if (next !== scrolled) {
          // scroll-writer-ok: the prompt rail's own list, not the transcript.
          node.scrollTop = next;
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
  const followPointer = useCallback(
    (node: HTMLElement) => {
      const over = live.current.hovered;
      const y = pointerY.current;
      if (over === undefined || y === undefined || scrub.current?.moved) return;
      const under = Math.floor((y - node.getBoundingClientRect().top + node.scrollTop) / rowPitch);
      const index = Math.max(0, Math.min(live.current.turns.length - 1, under));
      if (index === over) return;
      setHovered(index);
      setCardRow(index);
    },
    [rowPitch],
  );
  /// The band's last move, and how many fast moves ran into it (FLING_SPEED): a fling.
  const bandMotion = useRef<
    { first: number; last: number; top: number; at: number; fast: number; sessionId?: string } | undefined
  >(undefined);
  /// The one timer that places the list once a fling is at rest (FLING_REST_MS), and the render it asks
  /// for. Each fling frame moves it later; the unmount clears it.
  /// One timer per fling, however many frames move it (ui/trailingTimer.ts): a clearTimeout and a
  /// setTimeout each fling frame were a native call pair a frame.
  const [rested, setRested] = useState(0);
  const [restTimer] = useState(() => trailingTimer(() => setRested((count) => count + 1)));
  useEffect(() => () => restTimer.stop(), [restTimer]);
  /// When the wheel last drove the transcript. A wheel's motion is a fling (FLING_MOVES), and so is any
  /// other fast run of offset writes that is not a glide or jump of ours (a scrollbar drag, a script's
  /// fling: the frame-pacing bench's debug fling paid the rail's list placement every frame). The rail is
  /// inside the scroller, and a wheel over its own list browses the rail, not the chat.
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
  useLayoutEffect(() => {
    const node = list.current;
    // A hidden rail (too little room, too few prompts) unmounts its list, and the next one mounts at
    // its top: the cached offset goes with it, so the new list is placed from 0 like any other.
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
      listOffset.current = 0;
      setListTop(0);
      return;
    }
    // The commit that added older turns placed the list itself, around the band.
    if (scrubbing || holding.current || (railBrowsing.current && railBrowsing.current.sessionId === sessionId)) return;
    railBrowsing.current = undefined;
    // While the chat flings, the list stays where it is: its offset write here was the frame's first
    // forced layout after the transcript mounted its new rows, so it paid their style and layout inside
    // this effect, on every fling frame (bench/transcript-scroll-up.bench.ts: 95 s of a 222 s profile).
    // Nothing here writes or reads the list's geometry then (followPointer reads a rect); the band
    // still lights its ticks, and the list catches up once, at rest, where railScrollTop puts it.
    const was = bandMotion.current;
    // A wheel in the chat shown before is not this chat's fling.
    if (was && was.sessionId !== sessionId) wheelAt.current = Number.NEGATIVE_INFINITY;
    if (!was || was.sessionId !== sessionId || was.first !== onScreen.first || was.last !== onScreen.last) {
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
      bandMotion.current = { first: onScreen.first, last: onScreen.last, top: reader, at: now, fast, sessionId };
      if (fast >= FLING_MOVES) {
        restTimer.push(FLING_REST_MS);
        return;
      }
    }
    restTimer.cancel();
    const place = () => {
      // A wheel over the rail between this commit and the frame is the person
      // browsing it: their offset wins, as it did when the commit placed the list itself.
      if (railBrowsing.current && railBrowsing.current.sessionId === sessionId) return;
      const current = listOffset.current;
      const next = railScrollTop(
        { first: onScreen.first, last: onScreen.last },
        turns.length,
        height,
        current,
        rowPitch,
      );
      if (Math.abs(next - current) < 0.5) return;
      // scroll-writer-ok: the prompt rail's own list, not the transcript.
      node.scrollTop = next;
      // railScrollTop keeps it inside the list's room, so the list takes it as it is.
      listOffset.current = next;
      setListTop(next);
      followPointer(node);
    };
    // In the next frame's callback, before that frame paints, never in the commit. A chat switch or a
    // rail click mounts the transcript's rows in this commit and nothing has laid them out yet, so the
    // offset write here was the commit's first forced style and layout of the whole new chat, and the
    // transcript's anchor pass laid it out again after its own writes (bench/settled-page.bench.ts
    // chat_switch: 45 ms of a 190 ms switch). A rail click commits many times a frame while its pages
    // arrive, and each commit paid that layout here (bench/chat-fast-scroll.bench.ts rail_click_paint).
    // In the frame the page is laid out once by then and the write only moves the list; a commit that
    // moves the band again before that frame replaces the pending place, so the list moves once a frame.
    // With no frames to wait for (a DOM test's environment), the commit places it.
    if (typeof requestAnimationFrame !== "function") {
      place();
      return;
    }
    const frame = requestAnimationFrame(place);
    return () => cancelAnimationFrame(frame);
  }, [
    shown,
    onScreen.first,
    onScreen.last,
    turns.length,
    overflow,
    height,
    scrubbing,
    followPointer,
    sessionId,
    rowPitch,
    rested,
    restTimer,
  ]);

  // A key moved focus to a row that was not drawn: it is now, so it takes focus (and the browser
  // scrolls the list to it, whose scroll moves the drawn rows along).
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
  /// The band glides only when the scroll moves it (threadMinimap.css): a commit that changes the
  /// active row, the hover or the scrub (the pointer leaving the rail, a key focusing a tick) marks
  /// the rail `data-snap`, so the rows it changes switch at once. The rail's next render that changes
  /// none of these (the scroll's next band move) drops the mark, and its rows glide.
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
        if (scrub.current?.moved) return;
        setReduce(reducedMotion());
        setHovered(index);
        setCardRow(index);
        intend("rail");
      },
      focus(index) {
        if (pressing.current) return;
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
      click(index, target) {
        if (swallowClick.current) {
          swallowClick.current = false;
          return;
        }
        const turn = live.current.turns.at(index);
        if (!turn) return;
        // A clicked row takes focus, as a clicked button does in Chromium (WebKit focuses none), so
        // Tab goes on from the rail. Like a pointer's focus there, it neither grows the row nor
        // holds the card open.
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
        railBrowsing.current = undefined;
        setCardRow(index);
        jump(index, "click");
      },
    }),
    [intend, dismiss, jump],
  );

  /// Each tick's row by its prompt's key, built once per change of the ticks (a new prompt, older
  /// turns, a cut), never per token.
  const rowOf = (key: string) => ticks.keyIndex(key);
  /// The focused, hovered and card rows by their prompt's key. Older turns arriving or earlier ones
  /// going renumber every row in the render that changes the ticks, before any effect can: a row the
  /// state still names by the index it had at the last commit is the row its prompt is at now (a
  /// lookup, no search), and the effect below sets the state to it. A row the state changed to since
  /// is itself.
  const resolve = (index: number | undefined, last: KeyedRow | undefined) =>
    index === undefined || !last || last.index !== index ? index : rowOf(last.key);
  const held = {
    focused: resolve(focused, keyed.current.focused),
    hovered: resolve(hovered, keyed.current.hovered),
    card: resolve(cardRow, keyed.current.card),
  };
  /// The tick that has the page's focus (a pointer's click focuses one too, without the keyboard's
  /// grow or card), by its prompt's key: it stays drawn wherever the list scrolls.
  /// A focused button that goes (its chat replaced, its prompt cut, the rail hidden) may send no blur:
  /// a key that is no longer a tick of this chat's shown rail holds nothing, and the effect below
  /// drops it, as it does once the page's focus is not in the list at all.
  const domFocusLive =
    shown && domFocus !== undefined && domFocus.sessionId === sessionId && rowOf(domFocus.key) !== undefined;
  const domFocused = domFocusLive ? rowOf(domFocus.key) : undefined;
  /// The rows the list draws (tickWindow.ts), the same array while they stay the same, so a render
  /// that moves none (a streamed token) renders no row.
  const drawn = tickRanges(
    ticks.length,
    listTop,
    height,
    [held.focused, held.hovered, reveal, showCard ? held.card : undefined, domFocused],
    rowPitch,
  );
  /// A chat's ticks draw after its first paint, not in the open's commit: that commit drew about 180
  /// ticks with the transcript's newest message and the next about 200 more (bench/chat-open.bench.ts
  /// PROFILE=1), so the open waited on the rail. Until the frame after a chat's first commit, the list
  /// is one spacer as tall as every row, so the rail keeps its size and nothing moves when they come.
  const [ticksFor, setTicksFor] = useState<{ sessionId?: string } | undefined>(undefined);
  const ticksDrawn = ticksFor !== undefined && ticksFor.sessionId === sessionId;
  useEffect(() => {
    if (ticksDrawn) return;
    return drawTicksAfterPaint(() => setTicksFor({ sessionId }));
  }, [ticksDrawn, sessionId]);
  const drawnKey = ticksDrawn ? `drawn ${drawn.join(" ")}` : "none";
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- keyed on the ranges' contents, not the new array.
  const ranges = useMemo(() => (ticksDrawn ? drawn : NO_RANGES), [drawnKey]);
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- runs after every commit on purpose: it keeps the rows' keys as of this commit, and its setState calls run only when the ticks moved a row.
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
  /// The rail going (a short chat, no room): its keyboard tick, hover and card go with it, so the rail
  /// that comes back draws none of them. Only on the change, so a rail that mounts hidden cools nothing.
  const wasShown = useRef(shown);
  /// The chat this pane last drew without the rail for want of a prompt (none yet) or the arm (off):
  /// only a rail appearing in it fades in (threadMinimap.css), as a new chat's first prompt does. A
  /// chat opened, switched to or drawn again after a restart, its prompts on the first frame, paints
  /// its rail final, as it paints its rows (Leo, 2026-11-25: "and then the scroll rail re-rednered").
  const drawnWithout = useRef<{ sessionId?: string } | undefined>(undefined);
  const arrival = useRef<{ sessionId?: string; fade: boolean } | undefined>(undefined);
  if (!shown) arrival.current = undefined;
  else if (!arrival.current || arrival.current.sessionId !== sessionId)
    arrival.current = { sessionId, fade: drawnWithout.current?.sessionId === sessionId };
  const fadeIn = arrival.current?.fade === true;
  useLayoutEffect(() => {
    // Read from the chat's prompts and the arm, not the view's height: a restart's first frame can
    // draw before the view is measured, and its rail, prompts known all along, must not fade.
    drawnWithout.current = !shown && (arm !== "compact" || known < MIN_PROMPTS) ? { sessionId } : undefined;
  });
  useLayoutEffect(() => {
    const went = wasShown.current && !shown;
    wasShown.current = shown;
    if (!went) return;
    wave?.leave();
    setFocused(undefined);
    setHovered(undefined);
    setCardRow(undefined);
    setReveal(undefined);
    dismiss();
  }, [shown, dismiss, wave]);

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
        change={change}
        // The map numbers the loaded turns from 0, one per prompt; the rail's `turns` start with the
        // earlier and pending ones and fold runs of other chats' messages: find its turn by row.
        jump={(turn, how) => {
          const id = loadedTurns[turn]?.id;
          const at =
            id === undefined ? -1 : turns.findHeld((each) => each.id === id || each.members?.includes(id) === true);
          return at < 0 ? undefined : jump(at, how);
        }}
      />
    );
  if (!shown) return null;
  const indexAt = (clientY: number) => {
    const node = list.current;
    if (!node) return 0;
    const index = Math.floor((clientY - node.getBoundingClientRect().top + node.scrollTop) / rowPitch);
    return Math.max(0, Math.min(turns.length - 1, index));
  };
  const endScrub = (event: React.PointerEvent<HTMLElement>) => {
    pressing.current = false;
    const state = scrub.current;
    scrub.current = undefined;
    if (!state?.moved) return;
    // The click a drag ends with never jumps. The next press clears it, not a timer: a slow frame
    // can run a timer between the pointerup and its click.
    swallowClick.current = true;
    setScrubbing(false);
    if (event.currentTarget.hasPointerCapture?.(state.pointer))
      event.currentTarget.releasePointerCapture(state.pointer);
  };
  const browsing = railBrowsing.current && railBrowsing.current.sessionId === sessionId;
  const fades = railFades(browsing ? undefined : onScreen, turns.length, height, listTop, rowPitch);
  const fadeReach = railFadeReach(turns.length, height, listTop, rowPitch);
  const inTickContent = (event: React.PointerEvent<HTMLElement>, node: HTMLElement) => {
    const y = event.clientY - node.getBoundingClientRect().top + node.scrollTop;
    return y >= 0 && y < turns.length * rowPitch;
  };
  // When the pane cannot fit the compact rail beside the transcript, leave its edge strip live and
  // reveal the rail over the text only while the strip, rail, card or keyboard focus holds it open.
  const magnified = hovered;
  const cardMarked = cardTurn ? marks.has(cardTurn) : false;
  /// The card centers itself on its row and keeps inside the view (PreviewCard `place`).
  const cardCenter = cardRow === undefined ? 0 : railTop + cardRow * rowPitch + rowPitch / 2 - listTop;
  return (
    <div
      className="acpmux-minimap"
      // The scroller's mask reads the side from here, its own child (conversation.css): a `:has()`
      // that looked deeper would be checked again for every node a streamed chunk inserts.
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
          // The wheel over the strip scrolls a list that scrolls itself (railWheel.ts), as over the list.
          {...(overflow ? { [RAIL_SCROLLS_ATTRIBUTE]: "" } : {})}
          style={{
            ...railEdge(side, placement.reserve),
            top: boxTop,
            width: railVisible ? placement.left : stripWidth,
            height,
          }}
          onPointerEnter={(event) => {
            overStrip.current = true;
            // Beside the text the rail is already drawn; over it, the pointer must rest, with no
            // button down, before the rail covers the text (railIntent.ts).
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
          // The `dimmed` gutter arm (gutter.experiment.ts) draws the occluded rail faint instead of hidden.
          data-dim={(placement.gutterArm === "dimmed" && !railVisible) || undefined}
          // Whether a short gutter shortens the resting ticks (restTick.experiment.ts, threadMinimap.css).
          data-rest-tick={placement.restTickArm === "squeeze" ? "squeeze" : undefined}
          // A dimming arm draws other chats' ticks a step under the person's at rest (incoming.experiment.ts).
          data-incoming-dim={incomingLook.dim !== false || undefined}
          // How the agent's replies draw once the rail shows them (replies.experiment.ts, threadMinimap.css).
          data-replies-look={repliesLook}
          data-show={show === "prompts" ? undefined : show}
          data-scrubbing={scrubbing || undefined}
          data-reduce={reduce || undefined}
          data-snap={snap || undefined}
          data-arrive={fadeIn || undefined}
          onPointerLeave={(event) => {
            if (scrub.current?.moved) return;
            pointerY.current = undefined;
            wave?.release();
            setHovered(undefined);
            // Into the card keeps it; anywhere else it goes on this frame.
            if (!within(card.current, event.relatedTarget)) {
              if (placement.overlapsText) hideRailAfterGrace();
              else {
                setRailRevealed(false);
                intend(null);
              }
            }
          }}
          onPointerEnter={revealAndWarm}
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
            // The edge fades: 2.5rem, a quarter of a short rail, and clear of the band when following the transcript.
            data-fade-top={fades.top || undefined}
            data-fade-bottom={(overflow && fades.bottom) || undefined}
            // A list longer than its room scrolls itself, and the wheel over it is the rail's (railWheel.ts).
            {...(overflow ? { [RAIL_SCROLLS_ATTRIBUTE]: "" } : {})}
            style={
              {
                "--acpmux-minimap-fade": `${railFade(height)}px`,
                // Each edge's depth as the list leaves that end (model.ts railFadeReach); not inherited.
                "--acpmux-minimap-fade-top-reach": fadeReach.top,
                "--acpmux-minimap-fade-bottom-reach": fadeReach.bottom,
                "--acpmux-minimap-pitch": `${rowPitch}px`,
                // The ticks' entrance staggers down the rows in the rail's room (threadMinimap.css). Each
                // tick keeps its own place from its mount (Tick), so a scroll changes nothing the list's
                // rows inherit: a per-scroll value here restyled every drawn row on every scrolled frame.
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
              const offset = event.currentTarget.scrollTop;
              // The rail's own write (a chat switch placing the list, its rows added above), already
              // drawn at this offset, with no pointer over the rail to follow: nothing to commit. A
              // flushSync here rendered every pending update of the pane before the frame painted
              // (7-10 ms inside each chat switch's first frame; settled-page bench, chat_switch).
              if (offset === listOffset.current && offset === listTop && pointerY.current === undefined) return;
              listOffset.current = offset;
              // Committed in the scroll event, before the frame paints: a scroll is a continuous
              // event, whose update React renders in a task after the frame, so the frame showed the
              // list at its new offset with the rows of the old one (blank at the edge it scrolled
              // toward on a fast wheel, Leo 2026-10-31: "it can flicker and disapper at the edges").
              // The row under a still pointer (and so the card's row) moves in the same commit, so the
              // card never shows its old row at the list's new offset.
              const node = event.currentTarget;
              flushSync(() => {
                setListTop(listOffset.current);
                followPointer(node);
              });
              // The ticks moved under a still pointer: the wave follows them to the row now under it.
              if (pointerY.current !== undefined) wave?.follow(pointerY.current);
            }}
            onPointerOver={(event) => {
              pointerY.current = event.clientY;
              if (!reduce && inTickContent(event, event.currentTarget)) wave?.aim(event.clientY);
            }}
            onPointerDown={(event) => {
              if (event.button !== 0 || event.pointerType === "touch") return;
              if (!inTickContent(event, event.currentTarget)) return;
              pressing.current = true;
              swallowClick.current = false;
              const state = { pointer: event.pointerId, y: event.clientY, moved: false };
              scrub.current = state;
              // A press released off the rail (before it moved far enough to capture the pointer) sends
              // its pointerup elsewhere: the window sees it bubble (after the list's own, which ends a drag)
              // and ends the press, so a later hover cannot scrub.
              const page = event.currentTarget.ownerDocument.defaultView ?? window;
              const released = () => {
                page.removeEventListener("pointerup", released);
                page.removeEventListener("pointercancel", released);
                if (scrub.current !== state) return;
                scrub.current = undefined;
                pressing.current = false;
                if (state.moved) setScrubbing(false);
              };
              page.addEventListener("pointerup", released);
              page.addEventListener("pointercancel", released);
            }}
            onPointerMove={(event) => {
              pointerY.current = event.clientY;
              const state = scrub.current;
              if (!inTickContent(event, event.currentTarget)) {
                if (!state?.moved) {
                  wave?.release();
                  setHovered(undefined);
                  setCardRow(undefined);
                  if (!within(card.current, event.relatedTarget)) intend(null);
                }
                return;
              }
              // The wave follows the pointer's y on every move, a scrub's too; Reduce Motion keeps the
              // stepped fisheye, which switches at once.
              if (reduce) wave?.leave();
              else wave?.aim(event.clientY);
              if (!state) return;
              if (!state.moved) {
                if (Math.abs(event.clientY - state.y) < SCRUB_SLOP) return;
                state.moved = true;
                setScrubbing(true);
                // Captured only once it is a drag, so a plain click still lands on its row.
                // A synthetic pointer (the gallery's, a test's) has no capture to take.
                try {
                  event.currentTarget.setPointerCapture?.(state.pointer);
                } catch {}
              }
              const index = indexAt(event.clientY);
              if (index === state.at) return;
              state.at = index;
              setHovered(index);
              setCardRow(index);
              jump(index, "scrub");
            }}
            onPointerUp={endScrub}
            onPointerCancel={endScrub}
          >
            <TickList
              ticks={ticks}
              rowPitch={rowPitch}
              sessionId={sessionId}
              hovered={magnified}
              focused={focused}
              active={active}
              first={onScreen.first}
              last={onScreen.last}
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
          // From the rail's edge of the pane to its far side: card.left == rail.right on the left,
          // card.right == rail.left on the right.
          x={edge + railWidth}
          railLeft={placement.left}
          center={cardCenter}
          // The view's foot as the rail reads it: the stack's top now, from the rail's origin. It was
          // `viewportHeight`, the view less the room under the last row (the stack plus the 56 px rest
          // gap) and counted from the scroller's top, which a one-tab pane's tab row moves above the
          // rail's origin: the last ticks' card sat far above them (Leo, 2026-11-03: "the hover
          // previews are offset strangely").
          viewportHeight={liveFoot}
          // Out of the scroller: its edge mask would keep the card's blur from the rows (PreviewCard.tsx).
          scroller={scroller.current}
          prompt={cardTurn.members ? foldedTitle(t, cardTurn.members.length) : cardTurn.prompt}
          pending={cardTurn.pending === true}
          row={cardRow}
          from={cardTurn.from}
          reply={cardTurn.reply}
          more={() => replyMore(cardTurn)}
          metadata={cardTurn.metadata}
          bookmark={marks.can(cardTurn) ? { marked: cardMarked, toggle: () => marks.toggle(cardTurn) } : undefined}
          onPointerLeave={(event) => {
            // Back onto the rail keeps it (its row takes over); anywhere else it goes.
            if (!within(rail.current, event.relatedTarget)) {
              if (placement.overlapsText) hideRailAfterGrace();
              else {
                setRailRevealed(false);
                intend(null);
              }
            }
          }}
          onPointerEnter={revealAndWarm}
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

/// The rail's rows, one per prompt. Memoized on what they show: a render of the rail that changes
/// none of these (a token streaming into the live reply, a scroll that keeps the band) renders no
/// row, so the rail's work per token does not grow with the chat.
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
  /// The row the magnify centers on (the hovered one, or a narrow rail's held card's).
  hovered: number | undefined;
  focused: number | undefined;
  active: number | undefined;
  /// The band: the prompts on screen.
  first: number;
  last: number;
  /// The first row in the list's view: a tick's entrance place counts from it (Tick `place`). It
  /// moves with the list's scroll, as `ranges` does, so it renders the list no more often.
  listFirst: React.RefObject<number>;
  /// The row the open card describes.
  described: number | undefined;
  cardId: string;
  actions: TickActions;
  /// The rows to draw (tickWindow.ts); spacers stand in for the rest.
  ranges: ReadonlyArray<readonly [number, number]>;
}) {
  useCountedRender("ThreadMinimap.TickList");
  const t = useT();
  const marks = usePromptMarks(sessionId);
  /// Each drawn row's spoken label, by its prompt, as last built. Every row the pointer crosses
  /// renders the list, and each drawn row (about 115 on a tall rail) built its label again through
  /// `t`, for the few rows the hover changes (Leo, 2026-11-04: "hovering across the session rail gets
  /// a bit laggy ... it needs to get faster"). A row whose place, count and mark are unchanged keeps
  /// it; a change of language starts over.
  const labels = useMemo(
    () => (void t, new WeakMap<MinimapTickRow, { index: number; count: number; marked: boolean; label: string }>()),
    [t],
  );
  // An entrance belongs to a logical prompt, not each virtualized DOM mount. Only
  // prompts appended later enter. Initial history paints at its final geometry, as it does on
  // subsequent virtualized mounts. Prepending history introduces no animation.
  // ticks stays identical during streaming; only a changed prompt list scans for its old tail.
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
      // Only the newest prompts can still enter: past PENDING_ENTRANCES newer ones, a prompt no
      // longer just arrived, so it draws in place.
      const start = Math.max(ticks.pendingCount, after + 1, ticks.length - PENDING_ENTRANCES);
      for (let index = start; index < ticks.length; index++) pending.add(ticks.at(index)!.key);
    }
    // A prompt that was never drawn (a hidden chat, a rail scrolled up while the chat grows) left
    // its key here for good: the set grew with every prompt the chat gained, and was copied whole
    // on each new one (Leo, 2026-11-14: "memory and cpu staying flat on infinite chats"). The
    // oldest go first, so the set and its copy stay PENDING_ENTRANCES at most.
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
    // A list item that names its place among every prompt, drawn or not; it draws no box.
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

/// No rows drawn: a chat's list before its first paint (ThreadMinimapView `ticksDrawn`).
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
  focus(index: number): void;
  blur(index: number): void;
  escape(): void;
  /// Moves focus to a row that is not drawn.
  reveal(index: number): void;
  click(index: number, target: EventTarget): void;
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
  /// Its row's place in the list's view when it mounted, for its entrance stagger
  /// (threadMinimap.css). Read only at mount, so a scroll re-renders no tick (tickPropsEqual).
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
      onFocus={() => actions.focus(index)}
      onBlur={() => actions.blur(index)}
      onClick={(event) => actions.click(index, event.target)}
      keyboard={(event) => {
        if (event.key === "Escape") actions.escape();
        const list = event.currentTarget.closest(".acpmux-minimap__list");
        const tickAt = (row: number) => list?.querySelector<HTMLButtonElement>(`[data-tick="${row}"]`);
        // Tab walks every row; a row past the drawn ones is drawn, then focused.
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

/// The most prompts that wait to enter on the rail at once (TickList `pending`): the newest ones.
const PENDING_ENTRANCES = 64;

/// A tick's props as `memo` compares them, but for `place` and `entering`, which only its mount reads.
function tickPropsEqual(was: Readonly<Record<string, unknown>>, next: Readonly<Record<string, unknown>>): boolean {
  for (const key in next) if (!MOUNT_ONLY.has(key) && !Object.is(was[key], next[key])) return false;
  for (const key in was) if (!(key in next)) return false;
  return true;
}

/// A folded tick's title, as the transcript's row for the same messages reads ("Received 3
/// messages", conversation/messageRuns.ts `messageRunSummary`, cmux#32720).
function foldedTitle(t: ReturnType<typeof useT>, count: number): string {
  const text = count === 1 ? t("messageRun.received.one") : t("messageRun.received.other", { n: count });
  return text.charAt(0).toUpperCase() + text.slice(1);
}
