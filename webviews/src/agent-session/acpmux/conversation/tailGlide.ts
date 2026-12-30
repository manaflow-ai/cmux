// The rows under a change glide to their new place while the view follows the latest row (Leo,
// 2026-11-07: "the streaming text, and then, like, when you stream text, and then you get this
// burst, and then all of a sudden, then you start thinking. It's like, okay, the jumps are jarring.
// We want to minimize the jumps").
//
// While the view follows a running turn, the follow chase (followChase.ts) keeps the row at the
// view's top (its anchor) moving smoothly: it draws the whole thread back by whatever moved that row
// and brings it home on its spring. What lands below the anchor moves the rows under it at once,
// though, relative to the rows the reader is reading: the running turn's live line ("Thinking",
// "Read relay.ts") jumped 28 px when a call took its row, 56 px when a thought ended and the reply
// began, and 115 px when a steer came in under a running call; the steer itself jumped 32 px when
// the stretch before it took its footer (test/turn-transition-jumps.test.ts). Here each placement
// pass the chase follows reads every mounted row's top in the thread's layout (offsetTop, never a
// drawn box, so neither the chase's translate nor this glide's own count) and, for each row that
// moved against the anchor, plays the move as a FLIP on the row's `translate`, from where it was
// drawn to its place, on the arrival step (followChase.ts `arrivalStepMs`: the quick step, 80 ms,
// longer only as a long move's frames need; ARRIVAL_EASE): the step the follow chase brings the rows
// above home on and the row that came fades in on (`--agent-motion-arrive`), so everything that moves
// starts in the frame the row lands in and rests together (Leo, 2026-11-09: "the tool call shifting
// the chat animation and stuff is just too slow ... thinking, tool calls, etc... cannot lag nor can
// they take long"). On the entry step (120 ms) and the spring chase, a finished call's move rested
// 228 ms after its event (row-arrival-settle.test.ts). A move that comes while one plays goes on from
// where each row is drawn: every row from the anchor down that moves or still glides starts again
// from its drawn place on the pass's one clock, so the whole tail moves as one.
// A row that arrived is not moved: it fades in at its place (`cv-enter-fade`) as the rows under it
// open its room.
//
// No row is ever drawn over the next (Leo, 2026-11-11: "esp when it's lagging, there's a breif moment
// where ther'es overlapping text between the sent out text (from you) and the subequent tool
// calls/thinking"). What pushed the rows down (a reply's new line, a tool call that arrived) is laid
// out at its new size at once, while the rows under it start where they were drawn: for the glide's
// frames they lay over its new part (the live line over the reply's newest line, 22 px; a thought
// row over the reply's end, 40 px; overlap.test agent-pane-stream-row-overlap). So the row above a
// row that glides down is clipped at that row's drawn top on the same clock (`clip-path` inset from
// the bottom, the same easing and length): its new part shows as the room under it opens, one motion,
// the way a row grows. The clip only hides what the row below covers; once the glide lands it goes.
//
// Only `translate` and `clip-path` play, which never change layout: the virtualizer's measured
// heights and the scroll offset stay exact. Stop condition: each glide is one finite animation (the
// step's length), with at most one clip on the row above it, and ends on its own; `stop` cancels what plays and forgets the tops (a chat switch, Jump to latest,
// a resize, a fold or the turn's end moving the rows itself, unmount). The reader's input `hold`s what
// plays where it is drawn, as it holds the follow chase, so nothing moves but their own scroll;
// followed again, `resume` plays it on. Reduce Motion, motion off or
// no Web Animations: the rows move at once, as before. Where the rows lie comes from the transcript's
// own placement (PlacedRows: the `top` each row is set to), so a followed pass reads from the page
// only the live line's words and the rows that move or lie across one that does, after the pass's own
// layout, and, only on a pass that moves rows while glides still play, two style reads in all (where
// they are drawn, with and without the glides). A streamed token reads the same however many rows
// are in view (60 in a chat of short turns, against 31; Leo, 2026-11-04: "never ... acceptable ...
// linear time growth degradation").
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { MOTION_MS, MOTION_SETTLE, MOTION_SETTLE_MS } from "../../../motion/scale.generated";
import { cssTimeMs, foldMs } from "./fold";
import { ARRIVAL_EASE, arrivalStepMs } from "./followChase";
import type { PinCarry } from "./pinnedLiveLine";
import { SINCE_DIVIDER } from "../model";
import { LIVE_THINKING } from "./turns";
import { cssEscape } from "../../../cssEscape";

/// How the rows under a change move. `arrive` (shipped): arrival step, chase on the same step.
/// `quick`: entry step (120 ms, ease-out), chase on its spring. `glide`: house settle (180 ms),
/// chase on its spring. `jump`: at once.
export type TailGlideLook = "arrive" | "glide" | "quick" | "jump";
export const TAIL_GLIDE_LOOKS: readonly TailGlideLook[] = ["arrive", "quick", "glide", "jump"];
/// The look's attribute, on the transcript or any element over it (gallery variants set it).
export const TAIL_GLIDE_LOOK_ATTR = "data-tail-glide";

/// House settle and entry step when the page has no token (a test DOM): the scale's own values.
const SETTLE_FALLBACK_MS = MOTION_SETTLE_MS;
const SETTLE_FALLBACK_EASE = MOTION_SETTLE;
const QUICK_FALLBACK_MS = MOTION_MS.micro;
const QUICK_FALLBACK_EASE = "ease-out";
/// A move under this is a re-rounding, not a move.
const MIN_MOVE_PX = 0.5;
/// Extra reach for the walk over rows across a move (a placed height can trail the drawn one).
const SPAN_SLACK_PX = 8;

/// The look set over `node`, or the shipped one.
export function tailGlideLook(node: Element): TailGlideLook {
  const set = node.closest(`[${TAIL_GLIDE_LOOK_ATTR}]`)?.getAttribute(TAIL_GLIDE_LOOK_ATTR);
  return TAIL_GLIDE_LOOKS.includes(set as TailGlideLook) ? (set as TailGlideLook) : "arrive";
}

/// Arrival step when the page has no token (a test DOM): the motion scale's quick step.
const ARRIVE_FALLBACK_MS = MOTION_MS.quick;

function timing(thread: HTMLElement, look: TailGlideLook, moved: number): { ms: number; easing: string } {
  const style = thread.ownerDocument.defaultView?.getComputedStyle(thread);
  const token = (name: string) => style?.getPropertyValue(name).trim() ?? "";
  if (look === "arrive") {
    const floor = cssTimeMs(token("--agent-motion-arrive")) ?? ARRIVE_FALLBACK_MS;
    return { ms: floor > 0 ? arrivalStepMs(moved, 1, floor) : 0, easing: ARRIVAL_EASE };
  }
  if (look === "glide")
    return {
      ms: cssTimeMs(token("--cmux-motion-settle")) ?? SETTLE_FALLBACK_MS,
      easing: token("--cmux-ease-settle") || SETTLE_FALLBACK_EASE,
    };
  return {
    ms: cssTimeMs(token("--agent-motion-in")) ?? QUICK_FALLBACK_MS,
    easing: token("--agent-ease-out") || QUICK_FALLBACK_EASE,
  };
}

/// Where a placement pass laid the rows, by index: the transcript's own placement (each row's `top`
/// and height), read without the page. Kept between passes as is (O(1)), never copied per row.
export type PlacedRows = {
  idAt(index: number): string | undefined;
  /// The index of row `id` while mounted, else -1.
  indexOf(id: string): number;
  topAt(index: number): number;
  heightAt(index: number): number;
  /// The mounted rows: [first, last) index spans, in order.
  mounted: readonly { first: number; last: number }[];
  /// The mounted row at `index` if the placement holds it; else it is looked up in the thread by id.
  rowAt?(index: number): HTMLElement | undefined;
};

const isMounted = (placed: PlacedRows, index: number) =>
  placed.mounted.some(({ first, last }) => index >= first && index < last);

/// Rows mounted in `thread` read from the page: O(mounted rows), a layout read each. For callers
/// with no placement (a test DOM); the transcript passes its own.
function placedFromPage(thread: HTMLElement): PlacedRows {
  const rows = [...thread.querySelectorAll<HTMLElement>(":scope > .acpmux-row[data-row-id]")];
  const ids = rows.map((row) => row.dataset.rowId!);
  const tops = rows.map((row) => row.offsetTop);

  return {
    idAt: (index) => ids[index],
    indexOf: (id) => ids.indexOf(id),
    topAt: (index) => tops[index] ?? 0,
    heightAt: (index) => rows[index]?.offsetHeight ?? 0,
    rowAt: (index) => rows[index],
    mounted: [{ first: 0, last: ids.length }],
  };
}

/// The mounted row `id` of `thread`, looked up only for a row that moves or lies across one.
function rowOf(thread: HTMLElement, placed: PlacedRows, id: string): HTMLElement | null {
  if (placed.rowAt) return placed.rowAt(placed.indexOf(id)) ?? null;
  const name = cssEscape(id);
  return thread.querySelector<HTMLElement>(`:scope > .acpmux-row[data-row-id="${name}"]`);
}

/// One pass's placement, and how far the live line's words sit below its row's top. It counts from
/// its words, since the row's padding changes with the row above. Two layout reads a pass.
type Placement = { placed: PlacedRows; words: number };
function placement(thread: HTMLElement, placed: PlacedRows): Placement {
  const index = placed.indexOf(LIVE_THINKING);
  const row = index >= 0 && isMounted(placed, index) ? rowOf(thread, placed, LIVE_THINKING) : null;
  const words = row?.querySelector<HTMLElement>(".cv-worked--live");
  return { placed, words: words && words.offsetParent === row ? words.offsetTop : 0 };
}
const topIn = ({ placed, words }: Placement, index: number) =>
  placed.topAt(index) + (placed.idAt(index) === LIVE_THINKING ? words : 0);

export type TailGlide = {
  /// A placement pass is done: note where rows lie, and when `glide` (a pass the chase takes), play
  /// each move against `anchor` (the row the chase measured from) since the last pass.
  /// `track`: followed with the chase on, so a later pass may glide. Otherwise only an existing
  /// glide's clearance is refreshed; an idle pass reads nothing and forgets tops.
  /// `pinned`: a row drawn against the chase (pinnedLiveLine.ts) never glides. `carry`: the line let
  /// go this pass, drawn `y` back from the thread's offset; its glide starts there.
  /// `view`: the scroller's box. A glide wholly outside it is drawn at its place at once, and a row
  /// outside it is never clipped (cmuxterm-hq docs/design/transcript-animation-rules.md: "An
  /// animation plays only for a change the reader caused or is looking at, and only where the reader
  /// can see it"). Read once, only on a pass that moves a row.
  place(
    thread: HTMLElement | null,
    glide: boolean,
    anchor: string | undefined,
    track?: boolean,
    pinned?: string,
    carry?: PinCarry,
    placed?: PlacedRows,
    view?: () => DOMRect | undefined,
  ): void;
  /// Refresh the existing glide's clearance after DOM content changes without new placement.
  /// Reads only that glide's span; never starts motion on an idle transcript.
  refresh(thread: HTMLElement | null, view?: () => DOMRect | undefined): void;
  /// Ends what plays, draws rows at their places, and forgets where they were.
  stop(): void;
  /// The reader took the view: what plays holds where drawn (as the chase does).
  hold(): void;
  /// Followed again: what the reader's input held plays on.
  resume(): void;
  /// Ends each held glide whose row lies wholly outside `view` (the scroller's box), so it never
  /// plays on under a view the reader returns to. O(held glides). `view` is read only when a glide
  /// is held: a forced layout in every scroll handler cost a frame budget's share (Leo, 2026-11-11:
  /// "scrolling up is slow and it layout shift and everythng lag").
  dropUnseen(view: () => DOMRect): void;
  /// Whether a row is drawn away from its place now (a glide playing or held).
  moving(): boolean;
  /// `rested` runs each time the last glide ends (finished, cancelled, or `stop`); the transcript then
  /// places its mounted rows (VirtualTranscript.tsx `settleMotion`). It may run inside a commit, so
  /// it must not render.
  onRest(rested: (() => void) | undefined): void;
};

/// How far `row` is drawn below its place by `translate` (negative: above), from computed style.
function drawnY(row: HTMLElement): number {
  if (isPageHidden(row.ownerDocument)) return 0;
  const value = row.ownerDocument.defaultView?.getComputedStyle(row).translate ?? "";
  if (!value || value === "none") return 0;
  const y = Number.parseFloat(value.split(" ")[1] ?? "");
  return Number.isFinite(y) ? y : 0;
}

/// A clip hiding `bottom` px of a row's bottom and nothing past its other edges (hover row, focus
/// ring and shadows draw outside its box).
const clipBottom = (bottom: number) => `inset(-4096px -4096px ${bottom}px -4096px)`;

/// A box this far past the view's edge still counts as in it (rounding, a 1 px border).
const VIEW_EDGE_PX = 1;
/// Whether the drawn span `top` to `bottom` (page coordinates) misses `view`.
const missesView = (top: number, bottom: number, view: { top: number; bottom: number }) =>
  bottom <= view.top + VIEW_EDGE_PX || top >= view.bottom - VIEW_EDGE_PX;

function maxOverDepth(over: readonly { by: number }[]): number {
  let max = Number.NEGATIVE_INFINITY;
  for (let i = 0; i < over.length; i += 1) {
    const by = over[i]!.by;
    if (by > max) max = by;
  }
  return Math.ceil(max);
}

export function createTailGlide(): TailGlide {
  let last: Placement | undefined;
  let lastTracked = false;
  let activePass: { anchor: string; pinned?: string; view?: () => DOMRect | undefined } | undefined;
  let refreshing = false;
  const pendingFrames = new Set<{ view: Window; id: number }>();
  let stopVisibility: (() => void) | undefined;
  const cancelPendingFrames = () => {
    for (const frame of pendingFrames) frame.view.cancelAnimationFrame?.(frame.id);
    pendingFrames.clear();
  };
  const clearVisibility = () => {
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const playing = new Set<Animation>();
  let rested: (() => void) | undefined;
  /// The glide and the clip playing on each row.
  const onRow = new Map<HTMLElement, Animation[]>();
  // The bounded span read for the active glide, including rows initially clear of it: content can
  // settle before the virtualizer publishes new tops, so clearance must refresh too.
  let clearance: { row: HTMLElement; id: string; top: number; bottom: number }[] = [];
  /// Each glide's row (a clip is no glide: it ends with the glides it guards).
  const glides = new WeakMap<Animation, HTMLElement>();
  /// Clips each glide guards against, keyed by the glide, never its row: a glide ending early (scrolled
  /// out of view, a new pass) takes them with it, or the row above stays clipped over nothing. A new
  /// pass cancels each row's glide and starts a new one with a new clip, and the old `cancel` event
  /// arrives a frame later (Web Animations queues it). Keyed by row, that late event cancelled the
  /// new clip, so the row above showed unclipped over the gliding row (agent-pane-stream-row-overlap:
  /// reply over live line, 149 px; thought over "Running ls -la", 24 px).
  const guards = new Map<Animation, Set<Animation>>();
  /// Each clip's row, timing, and how far it hides per row under it: by that row's glide, or none for
  /// a non-gliding row (its own glide's end takes the clip).
  const clips = new Map<
    Animation,
    { row: HTMLElement; timed: KeyframeAnimationOptions; over: { glide?: Animation; by: number }[] }
  >();
  const live = (animation: Animation) => animation.playState !== "idle" && animation.playState !== "finished";
  const keep = (row: HTMLElement, animation: Animation) => {
    playing.add(animation);
    const list = onRow.get(row);
    if (list) list.push(animation);
    else onRow.set(row, [animation]);
    const done = () => {
      const ended = playing.delete(animation) && playing.size === 0;
      if (ended) {
        clearance = [];
        clearVisibility();
      }
      const current = onRow.get(row);
      if (current) {
        if (current.length === 1 && current[0] === animation) {
          onRow.delete(row);
        } else {
          const idx = current.indexOf(animation);
          if (idx >= 0) {
            current.splice(idx, 1);
            if (current.length === 0) onRow.delete(row);
          }
        }
      }
      if (ended) rested?.();
    };
    animation.addEventListener("finish", done, { once: true });
    animation.addEventListener("cancel", done, { once: true });
  };
  /// Ends a glide's clips with it now (its `cancel` event comes a frame later, and a clip left on
  /// hides the row above over nothing). A clip guarding other playing glides stays for them (review
  /// of cmux#41034). If the ended glide set the clip's depth, the clip continues from the same point
  /// of the same clock at the depth the rest need: on one curve, that depth at the first frame covers
  /// every later frame.
  const release = (glide: Animation) => {
    const guarded = guards.get(glide);
    guards.delete(glide);
    for (const clip of guarded ?? []) {
      const of = clips.get(clip);
      // Already ended (its row's own stack cancelled first; the event comes a frame later).
      if (!live(clip)) continue;
      const rest = of?.over.filter((each) => each.glide !== glide && (!each.glide || live(each.glide))) ?? [];
      if (!of || rest.length === 0) {
        clip.cancel();
        continue;
      }
      if (maxOverDepth(rest) === maxOverDepth(of.over)) {
        of.over = rest;
        continue;
      }
      const next = clipOn(of.row, rest, of.timed);
      next.currentTime = clip.currentTime;
      if (clip.playState === "paused") next.pause();
      clip.cancel();
    }
  };
  /// Cancels what plays on `row`, with the clips its glide guards.
  const cancelOn = (row: HTMLElement) => {
    for (const animation of onRow.get(row) ?? []) {
      animation.cancel();
      release(animation);
    }
  };
  const glideOn = (row: HTMLElement, animation: Animation) => {
    keep(row, animation);
    glides.set(animation, row);
    // A glide ended by anything else (page, engine) still takes only its own clips.
    animation.addEventListener("cancel", () => release(animation), { once: true });
    animation.addEventListener("finish", () => guards.delete(animation), { once: true });
  };
  /// Clips `row`'s bottom by the most any row under it needs, opening on `timed`.
  const clipOn = (row: HTMLElement, over: { glide?: Animation; by: number }[], timed: KeyframeAnimationOptions) => {
    const by = maxOverDepth(over);
    const animation = row.animate([{ clipPath: clipBottom(by) }, { clipPath: clipBottom(0) }], timed);
    keep(row, animation);
    clips.set(animation, { row, timed, over });
    for (const { glide } of over) {
      if (!glide) continue;
      const set = guards.get(glide);
      if (set) set.add(animation);
      else guards.set(glide, new Set([animation]));
    }
    const done = () => {
      for (const { glide } of clips.get(animation)?.over ?? over) if (glide) guards.get(glide)?.delete(animation);
      clips.delete(animation);
    };
    animation.addEventListener("finish", done, { once: true });
    animation.addEventListener("cancel", done, { once: true });
    return animation;
  };
  /// At a pass's first frame: ends each glide whose remaining path (drawn now to its place) misses the
  /// view, and each clip on a row out of view.
  const finishUnseen = (
    readView: () => DOMRect | undefined,
    slides: Map<HTMLElement, Animation>,
    passClips: { row: HTMLElement; clip: Animation }[],
  ) => {
    let hasLiveSlide = false;
    for (const slide of slides.values()) {
      if (live(slide)) {
        hasLiveSlide = true;
        break;
      }
    }
    let hasLiveClip = false;
    if (!hasLiveSlide) {
      for (let i = 0; i < passClips.length; i += 1) {
        if (live(passClips[i]!.clip)) {
          hasLiveClip = true;
          break;
        }
      }
    }
    if (!hasLiveSlide && !hasLiveClip) return;
    const shown = readView();
    if (!shown) return;
    if (hasLiveSlide) {
      for (const [row, slide] of slides) {
        if (!live(slide)) continue;
        const box = row.getBoundingClientRect();
        const by = drawnY(row);
        if (missesView(box.top + Math.min(0, -by), box.bottom + Math.max(0, -by), shown)) cancelOn(row);
      }
    }
    for (let i = 0; i < passClips.length; i += 1) {
      const { row, clip } = passClips[i]!;
      if (!live(clip)) continue;
      const box = row.getBoundingClientRect();
      if (missesView(box.top, box.bottom, shown)) clip.cancel();
    }
  };
  const stop = () => {
    cancelPendingFrames();
    clearVisibility();
    const active = [...playing];
    playing.clear();
    const had = active.length > 0;
    for (const animation of active) animation.cancel();
    onRow.clear();
    guards.clear();
    clips.clear();
    clearance = [];
    last = undefined;
    lastTracked = false;
    activePass = undefined;
    if (had) rested?.();
  };
  const api: TailGlide = {
    stop,
    refresh(thread, view) {
      if (!thread) return;
      if (isPageHidden(thread.ownerDocument)) {
        stop();
        return;
      }
      if (!last || !activePass || !clearance.length || refreshing) return;
      let hasLiveGlide = false;
      let held = false;
      for (const animation of playing) {
        if (!glides.has(animation)) continue;
        if (live(animation)) hasLiveGlide = true;
        if (animation.playState === "paused") held = true;
      }
      if (!hasLiveGlide) return;
      refreshing = true;
      try {
        api.place(
          thread,
          true,
          activePass.anchor,
          true,
          activePass.pinned,
          undefined,
          last.placed,
          view ?? activePass.view,
        );
        if (held) api.hold();
      } finally {
        refreshing = false;
      }
    },
    onRest(next) {
      rested = next;
    },
    moving: () => {
      for (const animation of playing) {
        if (live(animation)) return true;
      }
      return false;
    },
    hold() {
      for (const animation of playing) animation.pause();
    },
    resume() {
      for (const animation of playing) if (animation.playState === "paused") animation.play();
    },
    dropUnseen(readView) {
      // By glide: a row out of view ends all it plays, and its guarded clips with it.
      let view: DOMRect | undefined;
      for (const animation of playing) {
        const row = glides.get(animation);
        if (!row || animation.playState !== "paused" || isPageHidden(row.ownerDocument)) continue;
        view ??= readView();
        const box = row.getBoundingClientRect();
        if (box.bottom <= view.top || box.top >= view.bottom) cancelOn(row);
      }
    },
    place(thread, glide, anchor, track = true, pinned, carry, placed, readView) {
      // A row the virtualizer unmounted mid-glide ends its glide and the clips it guarded, so the row
      // above is never left clipped over nothing. O(playing).
      for (const animation of playing) {
        const row = glides.get(animation);
        if (row && !row.isConnected) cancelOn(row);
      }
      // Taking the view holds the current glides; their clips still guard live content. Forgetting
      // placement here left later DOM growth unable to refresh while glides stayed held.
      if (thread && isPageHidden(thread.ownerDocument)) {
        stop();
        return;
      }
      if (!thread || (!track && !clearance.length) || foldMs(thread) <= 0) {
        last = undefined;
        lastTracked = false;
        return;
      }
      const before = last;
      const trackedBefore = lastTracked;
      // Clearance refreshes keep the last real pass's tracking state, so resuming follow takes a
      // fresh baseline instead of animating a delta accumulated while tracking was off.
      if (!refreshing) lastTracked = track;
      const now = placement(thread, placed ?? placedFromPage(thread));
      last = now;
      if (!before) return;
      // A new chase anchor may have no previous placement, so no new delta can be derived,
      // but an older glide still needs clearance against arriving rows.
      const anchorPresent = (where: Placement) => {
        const index = anchor === undefined ? -1 : where.placed.indexOf(anchor);
        return index >= 0 && isMounted(where.placed, index);
      };
      const updateOnly =
        refreshing || !track || !trackedBefore || !glide || !anchorPresent(now) || !anchorPresent(before);
      if (updateOnly) {
        if (!activePass || !clearance.length) return;
        anchor = activePass.anchor;
      }
      if (anchor === undefined) return;
      let heldBeforeRefresh = false;
      if (updateOnly) {
        for (const animation of playing) {
          if (glides.has(animation) && animation.playState === "paused") {
            heldBeforeRefresh = true;
            break;
          }
        }
      }
      // Clearance belongs to live glides even after their chase anchor unmounts.
      // An update-only pass applies no deltas and needs no anchor.
      const toIndex = updateOnly ? (now.placed.mounted[0]?.first ?? -1) : now.placed.indexOf(anchor);
      const fromIndex = updateOnly ? (before.placed.mounted[0]?.first ?? -1) : before.placed.indexOf(anchor);
      if (toIndex < 0 || fromIndex < 0 || !isMounted(now.placed, toIndex) || !isMounted(before.placed, fromIndex))
        return;
      if (typeof thread.animate !== "function") return;
      const look = tailGlideLook(thread);
      if (look === "jump") return;
      const anchorMoved = updateOnly ? 0 : topIn(now, toIndex) - topIn(before, fromIndex);
      // Each row's index in the last placement: one past the previous row's (rows come and go at the
      // tail), else looked up among the rows mounted then, in a map read at most once a pass.
      let offset = fromIndex - toIndex;
      let wereMounted: Map<string, number> | undefined;
      const indexBefore = (id: string, index: number): number => {
        if (before.placed.idAt(index + offset) === id) return index + offset;
        if (!wereMounted) {
          wereMounted = new Map();
          for (const { first, last: end } of before.placed.mounted)
            for (let at = first; at < end; at++) wereMounted.set(before.placed.idAt(at)!, at);
        }
        const at = wereMounted.get(id);
        if (at === undefined) return -1;
        offset = at - index;
        return at;
      };
      // Rows from the anchor on (above the view's top never shows) that moved against the anchor, from
      // placements alone: no row is read from the page unless it moves (a streamed token moves none, or
      // only rows under the one that grew; Leo, 2026-11-04:
      // "never ... acceptable ... linear time growth degradation"). A row the last pass did not mount
      // was drawn nowhere, so it is not moved.
      type Part = {
        row: HTMLElement;
        id: string;
        top: number;
        bottom: number;
        moved: number;
        start: number;
      };
      const moving: { id: string; moved: number; held: number }[] = [];
      let hasGlide = false;
      for (const animation of playing) {
        if (glides.has(animation) && live(animation)) {
          hasGlide = true;
          break;
        }
      }
      const mayCarry = !updateOnly && carry !== undefined && now.placed.indexOf(carry.id) >= toIndex;
      if (!refreshing)
        for (const { first, last: end } of now.placed.mounted)
          // Existing glides can cover an arrival above a later chase anchor. Check placement ids
          // there too, without deriving moves or reading untouched row boxes.
          for (let index = hasGlide ? first : Math.max(first, toIndex); index < end; index++) {
            const id = now.placed.idAt(index)!;
            // The New line never glides: placed again, it shows where it now is, never sliding from where
            // it was (Leo, 2026-11-25: "falls from the top of the screen down").
            if (id === pinned || id === SINCE_DIVIDER) continue;
            const was = !updateOnly && index === toIndex ? -1 : indexBefore(id, index);
            const shift =
              updateOnly || index < toIndex || was < 0 || !isMounted(before.placed, was)
                ? 0
                : topIn(now, index) - topIn(before, was) - anchorMoved;
            const moved = Math.abs(shift) < MIN_MOVE_PX ? 0 : shift;
            // The line let go this pass starts where it was held: back by the thread's offset too.
            const held = mayCarry && carry && !carry.used && carry.id === id ? carry.y : 0;
            // A stationary arrival can sit across an older row's remaining glide, so include it in
            // clearance even when retained rows kept their placement.
            const arrived = (updateOnly || index !== toIndex) && (was < 0 || !isMounted(before.placed, was));
            if (moved !== 0 || held || (hasGlide && arrived)) moving.push({ id, moved, held });
          }
      if (!moving.length) {
        for (const part of clearance) {
          const index = now.placed.indexOf(part.id);
          if (
            index < 0 ||
            !isMounted(now.placed, index) ||
            part.id === pinned ||
            rowOf(thread, now.placed, part.id) !== part.row
          )
            continue;
          const top = part.row.offsetTop;
          if (top !== part.top || top + part.row.offsetHeight !== part.bottom)
            moving.push({ id: part.id, moved: 0, held: 0 });
        }
        if (!moving.length) return;
      }
      // Read from the page now: rows that move, rows still gliding from an earlier pass (restarted
      // from where drawn, on this pass's clock, so the tail moves as one), and rows below that lie
      // across where those start.
      const parts: Part[] = [];
      const read = (row: HTMLElement, id: string, moved: number, start: number): Part => ({
        row,
        id,
        top: row.offsetTop,
        bottom: row.offsetTop + row.offsetHeight,
        moved,
        start,
      });
      const inParts = new Set<HTMLElement>();
      for (let i = 0; i < moving.length; i += 1) {
        const { id, moved, held } = moving[i]!;
        const row = rowOf(thread, now.placed, id);
        if (row) {
          parts.push(read(row, id, moved, -moved - held));
          inParts.add(row);
        }
      }
      for (const row of onRow.keys()) {
        const id = row.dataset.rowId;
        if (inParts.has(row) || id === undefined || id === pinned) continue;
        // A later chase anchor must not abandon an earlier row's visible glide: existing motion needs
        // clearance wherever mounted; only new deltas start at the anchor.
        const index = now.placed.indexOf(id);
        if (index < 0 || !isMounted(now.placed, index) || rowOf(thread, now.placed, id) !== row) continue;
        parts.push(read(row, id, 0, 0));
        inParts.add(row);
      }
      if (!parts.length) return;
      // A gliding row starts from where it is drawn: the glide's part of its translate, read with and
      // without it (a CSS entrance on the row plays on under it), in two style reads for all.
      let gliding: Part[] | undefined;
      let drawn: number[] | undefined;
      for (let i = 0; i < parts.length; i += 1) {
        const part = parts[i]!;
        if (onRow.has(part.row)) {
          gliding ??= [];
          drawn ??= [];
          gliding.push(part);
          drawn.push(drawnY(part.row));
        }
      }
      if (gliding && drawn) {
        for (let i = 0; i < gliding.length; i += 1) cancelOn(gliding[i]!.row);
        for (let i = 0; i < gliding.length; i += 1) {
          const part = gliding[i]!;
          part.start += drawn[i]! - drawnY(part.row);
        }
      }
      // Out of the view, a row is drawn at its place at once: no glide plays where nobody sees it
      // (Leo, 2026-11-22: "some nonsense ABOVE folds...? and plays an animation!?"). Uses the drawn box
      // now and where its glide would start; a row whose span misses the view glides for no one. One
      // view read and one box read per moving row.
      const shown = readView?.();
      const seenRow = (row: HTMLElement, start: number) => {
        if (!shown) return true;
        const box = row.getBoundingClientRect();
        return !missesView(box.top + Math.min(0, start), box.bottom + Math.max(0, start), shown);
      };
      let maxMove = 0;
      for (let i = 0; i < parts.length; i += 1) {
        const part = parts[i]!;
        if (shown && part.start !== 0 && !seenRow(part.row, part.start)) part.start = 0;
        const absStart = Math.abs(part.start);
        if (absStart > maxMove) maxMove = absStart;
      }
      const { ms, easing } = timing(thread, look, maxMove);
      if (!(ms > 0)) return;
      if (mayCarry && carry && parts.some((part) => part.row.dataset.rowId === carry.id)) carry.used = true;
      const timed = { duration: ms, easing };
      /// This pass's glide per row: the clips over a row guard the glide it plays now.
      const slides = new Map<HTMLElement, Animation>();
      /// This pass's clips by row; the first frame ends those on rows out of the view.
      const passClips: { row: HTMLElement; clip: Animation }[] = [];
      for (const part of parts)
        if (Math.abs(part.start) >= MIN_MOVE_PX) {
          const slide = part.row.animate([{ translate: `0 ${part.start}px` }, { translate: "0 0" }], timed);
          glideOn(part.row, slide);
          slides.set(part.row, slide);
        }
      // A row that another row starts drawn over is clipped on the same clock: its drawn bottom never
      // passes the drawn top of any row under it. Order by position, not DOM order (an empty footer can
      // sit between reply and live line), against every row under it. On one curve, a clip of
      // (start above - start below - gap) at the first frame covers every later frame.
      // Stationary rows clip or are clipped only where a moving row starts across them: rows whose
      // placed box meets that span, above the anchor too (the live line let go of its pin starts back
      // by the thread's offset over the reply or a send's prompt: those are clipped, never moved).
      // Found by walking out from the moving rows in placement, then read: O(rows the span reaches).
      // A placed height can trail the drawn one by a frame, so the walk reaches SPAN_SLACK_PX further.
      let reach = Number.POSITIVE_INFINITY;
      let depth = Number.NEGATIVE_INFINITY;
      let low = Number.POSITIVE_INFINITY;
      let high = Number.NEGATIVE_INFINITY;
      for (let i = 0; i < parts.length; i += 1) {
        const part = parts[i]!;
        const partReach = part.top + Math.min(0, part.start);
        if (partReach < reach) reach = partReach;
        const partDepth = part.bottom + Math.max(0, part.start);
        if (partDepth > depth) depth = partDepth;
        const idx = now.placed.indexOf(part.id);
        if (idx >= 0) {
          if (idx < low) low = idx;
          if (idx > high) high = idx;
        }
      }
      const still: Part[] = [];
      const take = (index: number) => {
        const id = now.placed.idAt(index);
        if (id === undefined || id === pinned || !isMounted(now.placed, index)) return;
        const row = rowOf(thread, now.placed, id);
        if (row && !inParts.has(row)) {
          still.push(read(row, id, 0, 0));
          inParts.add(row);
        }
      };
      if (low <= high) {
        for (let index = low - 1; index >= 0; index--) {
          take(index);
          if (now.placed.topAt(index) + now.placed.heightAt(index) <= reach - SPAN_SLACK_PX) break;
        }
        for (let index = low + 1; index < high; index++) take(index);
        for (let index = high + 1; index < now.placed.mounted.at(-1)!.last; index++) {
          if (now.placed.topAt(index) >= depth + SPAN_SLACK_PX) break;
          take(index);
        }
      }
      const laid: Part[] = [];
      for (let i = 0; i < still.length; i += 1) {
        const part = still[i]!;
        if (part.bottom > reach && part.bottom > part.top) laid.push(part);
      }
      for (let i = 0; i < parts.length; i += 1) {
        const part = parts[i]!;
        if (part.bottom > part.top) laid.push(part);
      }
      if (laid.length > 1) laid.sort((a, b) => a.top - b.top);
      // Keep the first clear predecessor too: its next line can reach this glide before placement
      // changes. It joins the clipping sweep only once its box reaches it.
      clearance = slides.size ? [...still, ...parts] : [];
      activePass = slides.size ? { anchor, pinned, view: readView } : undefined;
      for (let index = 0; index < laid.length; index++) {
        const upper = laid[index]!;
        let over: { glide?: Animation; by: number }[] | undefined;
        for (let j = index + 1; j < laid.length; j += 1) {
          const lower = laid[j]!;
          const by = upper.start - lower.start - (lower.top - upper.bottom);
          if (by >= MIN_MOVE_PX) {
            over ??= [];
            over.push({ glide: slides.get(lower.row), by });
          }
        }
        // A row out of the view is never clipped: nothing it draws over shows.
        if (over && seenRow(upper.row, 0)) passClips.push({ row: upper.row, clip: clipOn(upper.row, over, timed) });
      }
      // The scroller can move before the first frame (follow chase, same-frame scroll): then a glide
      // whose remaining path misses the view ends drawn at its place with its clips, and a clip on a
      // row out of the view ends. Once: one view read and a box read per animated row.
      if (playing.size > 0 && !stopVisibility && typeof thread.ownerDocument?.addEventListener === "function") {
        stopVisibility = onPageVisibilityChange((hidden) => {
          if (hidden) stop();
        }, thread.ownerDocument);
      }
      if (readView && (slides.size || passClips.length)) {
        const view = thread.ownerDocument.defaultView;
        if (view?.requestAnimationFrame) {
          const entry = { view, id: 0 };
          entry.id = view.requestAnimationFrame(() => {
            pendingFrames.delete(entry);
            if (isPageHidden(thread.ownerDocument)) {
              stop();
              return;
            }
            // Layout can grow a row after this pass read it but before the glide paints. Refresh only this
            // active clearance span; unchanged boxes start no new pass or frame.
            let anyLive = false;
            for (const slide of slides.values()) {
              if (live(slide)) {
                anyLive = true;
                break;
              }
            }
            if (!anyLive) {
              for (let i = 0; i < passClips.length; i += 1) {
                if (live(passClips[i]!.clip)) {
                  anyLive = true;
                  break;
                }
              }
            }
            if (anyLive) api.refresh(thread, readView);
            finishUnseen(readView, slides, passClips);
          });
          pendingFrames.add(entry);
        }
      }
      if (heldBeforeRefresh) api.hold();
    },
  };
  return api;
}
