// The anchored list's engine: the one placer, measurer and scroll writer of a transcript
// (cmuxterm-hq docs/design/agent-transcript-clean-slate.md, invariants 1 to 8).
//
// React draws the rows of a frame (`plan`, called in render). After each commit (`adopt`) and after
// each size report of a row (its ResizeObserver) the engine runs one pass:
//   read    the drawn heights that changed, and the scroll offset if the reader may have moved it
//   place   the rows again, only from the first changed one
//   write   the spacer's height, each mounted row's top, and the scroll offset that keeps the
//           reader's place: the end while `pinned`, else the anchor row at its offset
// A pass that changes no mounted row renders nothing: a streamed token or a late image costs the
// pass alone. React renders again only when the mounted window or what the shell shows changes.

import { writeScrollTop } from "../conversation/scrollController";
import { attachUserScrollIntent, userScrollIntent } from "../conversation/userScroll";
import { rowOpenState } from "../conversation/rowOpenState";
import { type AcpmuxRow, type ConversationLayout, type PlacedLayout, placedWithOrigin } from "../model";
import { drawnHeightOf, type QueueDrawn } from "../transcript/drawnHeight";
import { paintSoftEdges } from "../transcript/softEdges";
import { FOLLOW_BOTTOM_DEADBAND_PX } from "../virtualTranscriptModel";
import {
  type ListAnchor,
  type ListRoom,
  type Placement,
  type RowMeasure,
  type RowWindow,
  anchorAt,
  contentHeight,
  footOrigin,
  indexOfId,
  measureHolds,
  placeList,
  roomAround,
  rowsAcross,
  topFor,
  windowFor,
} from "./listPlacement";

/// How far under the view the end lies before Jump to latest shows, in px.
const BEHIND_DISTANCE = 80;
/// How long a row the reader opened or closed something in holds its place, in ms: the fold's motion.
const HOLD_MS = 450;
/// A scroll event this near the offset the engine wrote is that write's own, in px.
const OWN_WRITE = 1;
/// How long after the last pass that rendered nothing React's props are brought level, in ms.
const LEVEL_MS = 180; // motion-allow: a render debounce, no motion step
/// Renders one frame's commits may ask for before the next waits a frame.
const BURST_MAX = 6;
/// How long after the reader's last move the view counts as resting there, in ms.
const REST_MS = 400;
/// The view's distance from the first loaded row, in viewports, under which older history is asked
/// for: far enough ahead that the read lands before a fast flick reaches the top.
const OLDER_VIEWPORTS = 6;
/// How long after an ask for older history that brought no page it is asked again, in ms.
const OLDER_RECHECK_MS = 500;
/// Animation frames a wheel tick or key up waits for its scroll before the view follows again.
const HEARD_FRAMES = 2;
/// Rows the mounted window grows by per frame and side, at least: a moving view takes as many as it passes.
const STEP_ROWS = 2;
/// The most the window grows by per frame and side, in viewports of rows at the mean row height: a
/// far move (a thumb drag) mounts the rows in view at once and the rest over the next frames.
const STEP_VIEWPORTS = 0.5;
/// Drawn heights kept before the ones of rows that left are dropped.
const SWEEP_MIN = 512;

/// What a render hands the engine: the rows, their estimate and the view they are drawn in.
export type ListInput = {
  rows: readonly AcpmuxRow[];
  estimate: ConversationLayout;
  sessionId: string | undefined;
  /// The row width the estimate was made at.
  width: number;
  viewHeight: number;
  /// A floating tab row's height over the view's top.
  topInset: number;
  /// The thread's own top padding (transcript/RowFrame.tsx `THREAD_TOP`).
  threadTop: number;
  /// How far the bottom stack reaches over the view's foot, and the rest gap kept over it.
  dockSpace: number;
  restExtra: number;
  /// Older history can still load above the first row.
  loadsOlder: boolean;
  /// The engine's revision the render read (`getRevision`): a new one plans again.
  revision: number;
  /// Where a chat shown for the first time opens, if that row is loaded: else at its end.
  openAt?: ListPlace;
};

/// Where a view rests, as the host keeps it (transcript/scrollAnchors.ts `ScrollAnchor`): a row and
/// how far the view's offset lies under that row's top.
export type ListPlace = { rowId: string; offset: number };

/// What one render draws: an immutable answer to a `ListInput`.
export type ListFrame = {
  input: ListInput;
  placement: Placement;
  room: ListRoom;
  origin: number;
  /// The placed rows as the shell reads them: `totalHeight` is the whole scroll content.
  layout: PlacedLayout;
  /// The mounted rows, as a window and as the one range `drawRowFrames` takes.
  window: RowWindow;
  ranges: readonly RowWindow[];
  /// The scroll offset the frame is drawn at.
  scrollTop: number;
  pinned: boolean;
  /// The end lies far enough under the view for Jump to latest.
  behind: boolean;
  /// The engine's pass count the frame was planned at: a later pass makes the frame stale.
  basis: number;
};

type Mounted = { node: HTMLElement; row: AcpmuxRow | undefined; version: number; actions: boolean; status: string };

type Clock = {
  now: () => number;
  frame: (run: () => void) => number;
  cancelFrame: (id: number) => void;
  timer: (run: () => void, ms: number) => unknown;
  cancelTimer: (id: unknown) => void;
};

const pageClock: Clock = {
  now: () => performance.now(),
  frame: (run) => requestAnimationFrame(run),
  cancelFrame: (id) => cancelAnimationFrame(id),
  timer: (run, ms) => setTimeout(run, ms),
  cancelTimer: (id) => clearTimeout(id as ReturnType<typeof setTimeout>),
};

/// What the engine tells its owner. Each is optional and may change between renders.
export type ListEvents = {
  /// The view came near the first loaded row while older history can load. `rising`: by the reader's
  /// scroll up. `fill`: the loaded rows are shorter than the view.
  /// A promise it returns settles when the read is over, with a page or without one.
  nearTop?: (rising: boolean, fill: boolean) => PromiseLike<unknown> | void;
  /// A pass set the scroll offset for this frame (the minimap's `placed` hook).
  placed?: (scrollTop: number) => void;
  /// The view rests at another place: the reader's scroll settled, or a jump put it there. Null: the end.
  rested?: (place: ListPlace | null) => void;
};

const px = (value: number) => `${value}px`;

/// Rows each side of an anchor row that left in which a row that stayed is looked for.
const NEIGHBOUR_REACH = 8;

/// The anchor that keeps the view of `before` where it is on `rows`, which no longer hold the anchor's
/// row: the nearest row of both, with the offset from it. Undefined when no row near it stayed.
function neighbourAnchor(before: ListFrame, rows: readonly AcpmuxRow[], anchor: ListAnchor): ListAnchor | undefined {
  const old = before.input.rows;
  const { geometry } = before.layout;
  const at = indexOfId(old, anchor.id, anchor.index);
  if (at < 0 || at >= geometry.count) return undefined;
  const top = geometry.topAt(at) + anchor.offset;
  // A row that stayed keeps its index, less the rows that left before it.
  const near = new Map<string, number>();
  const last = Math.min(rows.length, at + NEIGHBOUR_REACH + 1);
  for (let index = Math.max(0, at - 2 * NEIGHBOUR_REACH); index < last; index += 1) near.set(rows[index]!.id, index);
  for (let step = 1; step <= NEIGHBOUR_REACH; step += 1)
    for (const from of [at + step, at - step]) {
      const row = from < geometry.count ? old[from] : undefined;
      const index = row && near.get(row.id);
      if (row && index !== undefined) return { id: row.id, index, offset: top - geometry.topAt(from) };
    }
  return undefined;
}

export class ListEngine {
  /// The rows' one ResizeObserver, handed to every row frame. Undefined where the page has none (tests).
  readonly observer: ResizeObserver | undefined;
  private events: ListEvents = {};

  private readonly clock: Clock;
  private scroller: HTMLElement | null = null;
  private detach: (() => void) | undefined;
  private readonly mounted = new Map<string, Mounted>();
  private readonly heights = new Map<string, RowMeasure>();
  /// Rows a commit drew anew or changed around, and rows whose observer reported: read in the next pass.
  private readonly unread = new Set<string>();

  /// The frame React last committed, and the engine's own newest one: the same rows and view, placed
  /// by every height read since. They are one object until a pass places without a render.
  private drawn: ListFrame | undefined;
  private current: ListFrame | undefined;
  private window: RowWindow = { first: 0, last: 0 };

  /// Following is a mode: only the reader's scroll input changes it (invariant 6).
  private pinned = true;
  private anchor: ListAnchor | undefined;
  /// A row the reader opened or closed something in: it stays where it is while that plays.
  /// `below`: the next drawn row when the view followed, and how far under the held row it started.
  /// While that distance is the same, what the reader opened changed nothing and the view goes on following.
  private hold: { anchor: ListAnchor; until: number; below?: { id: string; index: number; span: number } } | undefined;
  private holdTimer: unknown;
  /// The frame that ends a stop heard before its scroll (`heard`), if that scroll never comes.
  private heardFrame: number | undefined;
  /// The scroller is not shown: it reads 0 and takes no write.
  private hidden = false;
  /// The scroller's offset is not known to be the one last written: the next write sets it whatever it was.
  private unsure = false;
  /// The scroller's offset as the engine last wrote or read it: whole px, the only kind every engine
  /// keeps. The thread sits `shift` px (under 1) lower, so the view's exact offset is their difference
  /// (`offset`): the reader's place and the room under the last row hold to a fraction of a px.
  private expected = 0;
  private shift = 0;
  /// The reader's last scroll step, for the window's lead.
  private delta = 0;
  private behind = false;
  private passes = 0;
  /// The ask for older history: the first row it was made at, and whether its read is still out.
  private older: { asked?: string; busy: boolean; again?: unknown } = { busy: false };
  private sweepAt = SWEEP_MIN;
  /// The mounted window took its step for this frame: it grows again in the next one (`growFrame`).
  private stepped = false;
  private growFrame: number | undefined;
  private growing = false;

  private revision = 0;
  private readonly listeners = new Set<() => void>();
  /// A commit's pass is running: a render it asks for joins that commit, before the frame paints.
  private inCommit = false;
  /// Renders asked for from commits since the last frame: a bound on a window that will not settle.
  private burst = 0;
  private burstFrame: number | undefined;
  private publishFrame: number | undefined;
  private levelTimer: unknown;
  private flushQueued = false;
  private restTimer: unknown;
  /// The place last told to the owner (`rest`): the end before any report.
  private rested = "";
  private parts: { of?: HTMLElement; spacer?: HTMLElement; thread?: HTMLElement } = {};

  constructor(clock: Partial<Clock> = {}) {
    this.clock = { ...pageClock, ...clock };
    this.observer =
      typeof ResizeObserver === "undefined" ? undefined : new ResizeObserver((entries) => this.observed(entries));
  }

  // ---- React's side -------------------------------------------------------------------------

  readonly subscribe = (listener: () => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };

  readonly getRevision = () => this.revision;

  /// The row frames' report (transcript/RowFrame.tsx): the row's node and what its height depends on.
  /// A commit that drew the row anew, or changed anything but its version, has it read in the next pass.
  readonly queueDrawn: QueueDrawn = (node, id, version, actions, status, versionOnly, row) => {
    this.flushSoon();
    const entry = { node, row, version, actions: actions === true, status: status ?? "" };
    this.mounted.set(id, entry);
    // A mounted row's height is the page's own: what it depends on is as the row is now.
    const measure = this.heights.get(id);
    if (measure) {
      measure.version = entry.version;
      measure.actions = entry.actions;
      measure.status = entry.status;
    }
    if (!versionOnly || !measure) this.unread.add(id);
    return () => {
      if (this.mounted.get(id)?.node === node) this.mounted.delete(id);
      this.unread.delete(id);
    };
  };

  /// The list's length as each row's `aria-setsize`. A row reads it as it mounts; a new length is
  /// written to the mounted rows here, so no row is drawn again for it.
  readonly setSize = { current: "0" };

  countRows(setSize: string) {
    this.setSize.current = setSize;
    for (const { node } of this.mounted.values())
      if (node.getAttribute("aria-setsize") !== setSize) node.setAttribute("aria-setsize", setSize);
  }

  /// What the engine tells its owner from now on.
  listen(events: ListEvents) {
    this.events = events;
  }

  /// Takes the scroller. Returns its release.
  attach(scroller: HTMLElement): () => void {
    this.detach?.();
    this.scroller = scroller;
    const release = attachUserScrollIntent(scroller);
    const stop = userScrollIntent(scroller).subscribe((event) => this.heard(event));
    // The scroller's own box: a hidden one (no height) is left alone until it shows again. One that
    // mounts hidden gets no size report, so its box is read here.
    this.hidden = scroller.clientHeight <= 0;
    this.observer?.observe(scroller);
    this.detach = () => {
      stop();
      release();
      this.observer?.unobserve(scroller);
      if (this.scroller === scroller) this.scroller = null;
      this.detach = undefined;
    };
    return this.detach;
  }

  destroy() {
    this.detach?.();
    this.observer?.disconnect();
    if (this.publishFrame !== undefined) this.clock.cancelFrame(this.publishFrame);
    if (this.burstFrame !== undefined) this.clock.cancelFrame(this.burstFrame);
    if (this.heardFrame !== undefined) this.clock.cancelFrame(this.heardFrame);
    if (this.growFrame !== undefined) this.clock.cancelFrame(this.growFrame);
    this.clock.cancelTimer(this.levelTimer);
    this.clock.cancelTimer(this.restTimer);
    this.clock.cancelTimer(this.holdTimer);
    this.clock.cancelTimer(this.older.again);
    this.older = { busy: false };
  }

  /// The frame a render draws for `input`. It reads the engine and changes nothing: a render React
  /// throws away leaves no mark.
  plan(input: ListInput): ListFrame {
    const current = this.current;
    const known = current !== undefined && current.input.sessionId === input.sessionId;
    const placement = placeList(
      input.rows,
      input.estimate,
      input.width,
      0,
      this.heightAt(input, known),
      known ? current.placement : undefined,
    );
    return this.frameFor(input, placement, known);
  }

  /// The commit drew `frame`: reads its new rows, places, and puts the view at the reader's place.
  adopt(frame: ListFrame) {
    if (this.current && this.current.input.sessionId !== frame.input.sessionId) this.startChat();
    if (!this.current) {
      // A chat shown for the first time opens where it was left, if that row is loaded.
      const opening = this.opening(frame.input, frame.room);
      this.pinned = !opening;
      this.anchor = opening;
    }
    this.inCommit = true;
    try {
      this.pass(frame, false);
    } finally {
      this.inCommit = false;
    }
  }

  /// Row `id` of the rows last drawn.
  row(id: string): AcpmuxRow | undefined {
    const rows = (this.drawn ?? this.current)?.input.rows;
    return rows?.[rows ? indexOfId(rows, id, this.window.first) : -1];
  }

  /// The view's exact offset in the scroll content.
  private get offset() {
    return this.expected - this.shift;
  }

  /// The view is at the latest row, following it.
  get following() {
    return this.pinned;
  }

  // ---- The reader's side --------------------------------------------------------------------

  /// A scroll event of the scroller.
  readonly scrolled = () => {
    const node = this.scroller;
    if (!node || !this.current) return;
    if (!this.readOffset(node)) return;
    // At either end the thread's shift is taken back, so the first row and the last rest exactly.
    if (this.pinned || (this.expected <= 0 && this.shift > 0)) this.pass(undefined, true, true);
    else this.after(this.offset, true, false);
  };

  /// Jump to latest: back to the end, following. False with no view to place.
  pin(): boolean {
    if (!this.current || this.current.input.viewHeight <= 0) return false;
    this.hold = undefined;
    this.unheard();
    this.pinned = true;
    this.anchor = undefined;
    this.delta = 0;
    this.pass(undefined, false);
    this.rest();
    return true;
  }

  /// Where the view rests: null at the latest row, undefined before anything is placed.
  place(): ListPlace | null | undefined {
    const current = this.current;
    if (!current) return undefined;
    if (this.pinned && !this.hold) return null;
    // The row and offset the shipped list keeps for the same view: the last row that starts at or over the offset.
    const { geometry } = current.layout;
    const index = Math.min(current.input.rows.length, geometry.count) - 1;
    const at = Math.max(0, Math.min(index, geometry.upperBoundTop(this.offset) - 1));
    const row = current.input.rows[at];
    return row ? { rowId: row.id, offset: this.offset - geometry.topAt(at) } : null;
  }

  /// The rows on screen, with none of the mounted margin, as indices into `rows`. Undefined with no view.
  onScreen(): (RowWindow & { rows: readonly AcpmuxRow[]; sessionId: string | undefined }) | undefined {
    const current = this.current;
    if (!current || current.input.viewHeight <= 0) return undefined;
    const top = this.offset - current.room.above;
    const { rows, sessionId, viewHeight } = current.input;
    return { ...rowsAcross(current.layout.geometry, top, top + viewHeight), rows, sessionId };
  }

  /// The ids of the rows in view, or null while the view follows the end or has no height.
  inView(): string[] | null {
    const shown = this.pinned ? undefined : this.onScreen();
    return shown ? shown.rows.slice(shown.first, shown.last).map((row) => row.id) : null;
  }

  /// The mounted node of row `id`.
  node(id: string): HTMLElement | undefined {
    return this.mounted.get(id)?.node;
  }

  /// Whether row `id` lies whole in the view, under a floating tab row and over the bottom stack.
  shows(id: string): boolean {
    const current = this.current;
    if (!current) return false;
    const { input, layout, room } = current;
    const index = indexOfId(input.rows, id, this.window.first);
    if (index < 0 || index >= layout.geometry.count) return false;
    const top = layout.geometry.topAt(index) + room.above;
    const bottom = top + layout.geometry.heightAt(index);
    return top >= this.offset + input.topInset && bottom <= this.offset + input.viewHeight - input.dockSpace;
  }

  /// Stops following where the view is: the reader's place is here now (a Find match already in view).
  stay() {
    const current = this.current;
    if (!current) return;
    this.hold = undefined;
    this.unheard();
    if (this.pinned) {
      this.pinned = false;
      this.anchor = anchorAt(current.layout.geometry, current.input.rows, this.offset - current.room.above);
      this.pass(undefined, false);
    }
    this.rest();
  }

  /// The reader is about to open or close something in row `id`: that row stays where it is.
  holdRow(id: string) {
    const current = this.current;
    if (!current) return;
    const { rows } = current.input;
    const { geometry } = current.layout;
    const count = Math.min(rows.length, geometry.count);
    const index = indexOfId(rows, id, this.window.first);
    if (index < 0 || index >= count) return;
    const top = this.offset - current.room.above;
    let next = index + 1;
    while (next < count && geometry.heightAt(next) <= 0) next += 1;
    this.hold = {
      anchor: { id, index, offset: top - geometry.topAt(index) },
      until: this.clock.now() + HOLD_MS,
      // Only a view that is at the end: one a held row already keeps above it follows nothing.
      below:
        this.pinned &&
        current.layout.totalHeight - current.input.viewHeight - this.offset <= FOLLOW_BOTTOM_DEADBAND_PX &&
        next < count
          ? { id: rows[next]!.id, index: next, span: geometry.topAt(next) - geometry.topAt(index) }
          : undefined,
    };
    // The hold ends on time also when nothing else runs a pass: the mode and Jump to latest settle then.
    this.clock.cancelTimer(this.holdTimer);
    this.holdTimer = this.clock.timer(() => {
      this.holdTimer = undefined;
      if (!this.hold) return;
      this.hold.until = 0;
      this.pass(undefined, false);
    }, HOLD_MS);
  }

  /// Puts the point `within` px under row `id`'s top at `under` px under the view's top, and stops
  /// following. The row holds that place as rows above it are measured.
  scrollToRow(id: string, under = 0, within = 0) {
    const current = this.current;
    if (!current || current.input.viewHeight <= 0) return false;
    const index = indexOfId(current.input.rows, id, this.window.first);
    if (index < 0) return false;
    this.hold = undefined;
    this.unheard();
    this.pinned = false;
    this.delta = 0;
    this.anchor = { id, index, offset: within - under - current.room.above };
    this.pass(undefined, false);
    this.rest();
    return true;
  }

  // ---- The pass -----------------------------------------------------------------------------

  private startChat() {
    this.heights.clear();
    this.current = undefined;
    this.pinned = true;
    this.anchor = undefined;
    this.hold = undefined;
    this.delta = 0;
    this.shift = 0;
    this.behind = false;
    this.unsure = true;
    this.unheard();
    this.clock.cancelTimer(this.older.again);
    this.older = { busy: false };
    this.sweepAt = SWEEP_MIN;
    this.rested = "";
    this.clock.cancelTimer(this.restTimer);
    this.clock.cancelTimer(this.holdTimer);
    this.window = { first: 0, last: 0 };
  }

  /// The anchor a chat opens at (`ListInput.openAt`), if its row is among the rows.
  private opening(input: ListInput, room: ListRoom): ListAnchor | undefined {
    const place = input.openAt;
    if (!place) return undefined;
    const index = indexOfId(input.rows, place.rowId, 0);
    return index < 0 ? undefined : { id: place.rowId, index, offset: place.offset - room.above };
  }

  /// Tells the owner where the view rests, once per place.
  private rest() {
    this.clock.cancelTimer(this.restTimer);
    this.restTimer = undefined;
    // The view rests: the window is drawn with no lead from now, and lets its lead rows go.
    if (this.delta !== 0) {
      this.delta = 0;
      this.growSoon();
    }
    const place = this.place();
    if (place === undefined) return;
    const key = place === null ? "" : `${place.rowId}\n${place.offset}`;
    if (key === this.rested) return;
    this.rested = key;
    this.events.rested?.(place);
  }

  private restSoon() {
    this.clock.cancelTimer(this.restTimer);
    this.restTimer = this.clock.timer(() => this.rest(), REST_MS);
  }

  private heightAt(input: ListInput, known: boolean) {
    if (!known) return () => undefined;
    const { rows, width, sessionId } = input;
    return (index: number) => {
      const id = rows[index]!.id;
      const measure = this.heights.get(id);
      if (!measure) return undefined;
      if (this.mounted.has(id)) return measure.height;
      return measureHolds(measure, rows, index, width, sessionId) ? measure.height : undefined;
    };
  }

  private frameFor(input: ListInput, placement: Placement, known: boolean): ListFrame {
    const bare = roomAround(placement.layout, input);
    const origin = footOrigin(placement.layout.totalHeight, bare, input.viewHeight, input.loadsOlder);
    const placed = placedWithOrigin(placement.layout, origin);
    const room = roomAround(placed, input);
    const total = contentHeight(placed.totalHeight, room);
    const layout = { ...placed, totalHeight: total };
    const max = Math.max(0, total - input.viewHeight);
    const opening = known ? undefined : this.opening(input, room);
    const opened = opening && topFor(layout.geometry, input.rows, opening);
    const top = known
      ? this.targetTop(layout, input, room)
      : opened === undefined
        ? max
        : Math.min(max, Math.max(0, opened + room.above));
    // The rows mounted now and the ones this view needs at once: the window's growth is the passes' (`after`).
    const window = windowFor(
      placed.geometry,
      top - room.above,
      input.viewHeight,
      known ? this.window : undefined,
      this.delta,
      0,
    );
    const pinned = known ? this.pinned : !opening;
    const before = known ? this.drawn : undefined;
    return {
      input,
      placement,
      room,
      origin,
      layout,
      window,
      ranges: before && before.window === window ? before.ranges : [window],
      scrollTop: top,
      pinned,
      behind: this.behindAt(pinned, total - input.viewHeight - top, known ? this.behind : false),
      basis: this.passes,
    };
  }

  private behindAt(pinned: boolean, below: number, before: boolean) {
    if (pinned || below <= FOLLOW_BOTTOM_DEADBAND_PX) return false;
    return below > BEHIND_DISTANCE ? true : before;
  }

  /// Where the view's top goes: the held row, the end while pinned, else the anchor row.
  private targetTop(layout: PlacedLayout, input: ListInput, room: ListRoom): number {
    const max = Math.max(0, layout.totalHeight - input.viewHeight);
    const stay = this.pinned ? max : Math.min(max, Math.max(0, this.offset));
    if (this.holdFollows(layout, input.rows)) return max;
    const anchor = this.hold?.anchor ?? (this.pinned ? undefined : this.anchor);
    if (!anchor) return stay;
    const top = topFor(layout.geometry, input.rows, anchor);
    return top === undefined ? stay : Math.min(max, Math.max(0, top + room.above));
  }

  /// Whether the held row's view goes on following: it followed when the hold began, and the next
  /// drawn row is still as far under the held one, so what grew since is the reply at the end.
  private holdFollows(layout: PlacedLayout, rows: readonly AcpmuxRow[]): boolean {
    const hold = this.hold;
    const below = hold?.below;
    if (!hold || !below || !this.pinned) return false;
    const held = indexOfId(rows, hold.anchor.id, hold.anchor.index);
    const next = indexOfId(rows, below.id, below.index);
    if (held < 0 || next < 0 || next >= layout.geometry.count) return false;
    return Math.abs(layout.geometry.topAt(next) - layout.geometry.topAt(held) - below.span) < 0.5;
  }

  /// New rows were drawn: an anchor whose row left moves to the nearest row that stayed, so the view
  /// holds, and no later pass looks through every row for an id that is gone.
  private keepAnchors(before: ListFrame, rows: readonly AcpmuxRow[]) {
    const hold = this.hold;
    if (hold) {
      const held = indexOfId(rows, hold.anchor.id, hold.anchor.index);
      if (held < 0) this.hold = undefined;
      else {
        hold.anchor.index = held;
        const next = hold.below ? indexOfId(rows, hold.below.id, hold.below.index) : -1;
        if (hold.below && next < 0) hold.below = undefined;
        else if (hold.below) hold.below.index = next;
      }
    }
    const anchor = this.anchor;
    if (this.pinned || !anchor) return;
    const index = indexOfId(rows, anchor.id, anchor.index);
    if (index >= 0) anchor.index = index;
    else this.anchor = neighbourAnchor(before, rows, anchor);
  }

  /// A size report of mounted rows, or of the scroller itself.
  private observed(entries: readonly { target: Element; contentRect?: { height: number } }[]) {
    if (!this.drawn) return;
    for (const entry of entries) {
      if (entry.target === this.scroller) {
        this.hidden = (entry.contentRect?.height ?? 0) <= 0;
        this.unsure = true;
        continue;
      }
      const id = (entry.target as HTMLElement).dataset?.rowId;
      if (id !== undefined && this.mounted.get(id)?.node === entry.target) this.unread.add(id);
    }
    // Layout is done when an observer reports: the offset reads for nothing.
    this.pass(undefined, true);
  }

  /// The scroller's offset, read. A value the engine did not write is the reader's move, except the
  /// browser's own clamp after the content got shorter. Returns whether the reader moved the view.
  private readOffset(node: HTMLElement): boolean {
    if (this.hidden || this.unsure) return false;
    const top = node.scrollTop;
    if (Math.abs(top - this.expected) <= OWN_WRITE) return false;
    const view = node.clientHeight;
    // A scroller with no box reads 0 before its size report says so: no reader moved it.
    if (view <= 0) {
      this.hidden = true;
      this.unsure = true;
      return false;
    }
    const max = Math.max(0, node.scrollHeight - view);
    if (this.expected > max + OWN_WRITE && Math.abs(top - max) <= OWN_WRITE) {
      this.expected = top;
      return false;
    }
    this.delta = top - this.expected;
    this.expected = top;
    this.hold = undefined;
    this.unheard();
    this.settleMode(top, max);
    this.restSoon();
    return true;
  }

  /// The mode and the anchor for a view the reader left at `top`, of a scroller that ends at `max`.
  private settleMode(top: number, max: number) {
    const current = this.current;
    if (!current) return;
    this.pinned = top >= max - FOLLOW_BOTTOM_DEADBAND_PX;
    this.anchor = this.pinned
      ? undefined
      : anchorAt(current.layout.geometry, current.input.rows, top - this.shift - current.room.above);
  }

  /// One read, place, write pass. `next`: the frame a commit just drew. `laidOut`: the page is laid
  /// out. `byReader`: the reader's scroll started it, so a render it needs joins this frame.
  private pass(next: ListFrame | undefined, laidOut: boolean, byReader = false) {
    const node = this.scroller;
    const drawn = next ?? this.drawn;
    if (!drawn) return;
    const input = drawn.input;
    // READ. Heights first: they force the one layout, and the offset then reads for nothing.
    const read = this.readHeights(input);
    // A box that read as gone (`readOffset`) and is back at the size it had gets no size report.
    if (node && this.hidden && node.clientHeight > 0) {
      this.hidden = false;
      this.unsure = true;
    }
    if (node && this.current && (read || laidOut || userScrollIntent(node).isHeld())) this.readOffset(node);
    if (this.hold && this.current && this.clock.now() >= this.hold.until) {
      const follows = this.holdFollows(this.current.layout, this.current.input.rows);
      this.hold = undefined;
      // What the reader opened took the end out of view: the view stays with it. Else it goes on as it was.
      if (!follows) {
        const total = this.current.layout.totalHeight + this.shift;
        this.settleMode(this.expected, Math.max(0, total - input.viewHeight));
      }
    }
    // The reads may have set an anchor on the rows before this commit: it moves to the new rows here.
    if (next && this.current && this.current.input.rows !== input.rows) this.keepAnchors(this.current, input.rows);
    // PLACE. Only rows from the first changed one.
    const base = next && next.basis === this.passes ? next : this.current;
    let current = base ?? drawn;
    const changed = read ? this.indicesOf(read.ids, drawn) : [];
    if (base !== next || changed.length > 0) {
      const placement = placeList(
        input.rows,
        input.estimate,
        input.width,
        0,
        this.heightAt(input, true),
        base?.placement,
        changed,
      );
      if (placement !== base?.placement || base.input !== input) {
        if (placement !== base?.placement) this.passes += 1;
        current = this.frameFor(input, placement, true);
      }
    }
    this.drawn = drawn;
    this.current = current;
    if (next && this.heights.size > this.sweepAt) this.sweep(input.rows);
    this.write(drawn, current, read?.gaps === true, byReader);
  }

  /// Drops the drawn heights of rows that left the chat. Run when the kept heights doubled, so its
  /// read of every row costs each kept height a constant.
  private sweep(rows: readonly AcpmuxRow[]) {
    const ids = new Set<string>();
    for (const row of rows) ids.add(row.id);
    for (const id of this.heights.keys()) if (!ids.has(id)) this.heights.delete(id);
    this.sweepAt = Math.max(SWEEP_MIN, this.heights.size * 2);
  }

  /// The drawn heights of the rows waiting to be read. Undefined when none was read; `ids` are the rows
  /// whose height changed, `gaps` whether one of them came from or went to nothing (its gaps go too).
  private readHeights(input: ListInput): { ids: string[]; gaps: boolean } | undefined {
    if (this.unread.size === 0) return undefined;
    const ids: string[] = [];
    let gaps = false;
    for (const id of this.unread) {
      const entry = this.mounted.get(id);
      if (!entry) continue;
      const height = drawnHeightOf(entry.node);
      if (height === undefined) continue;
      const known = this.heights.get(id);
      const row = entry.row;
      if (!known) {
        this.heights.set(id, {
          height,
          version: entry.version,
          width: input.width,
          actions: entry.actions,
          status: entry.status,
          open: row ? rowOpenState(input.sessionId, row) : "",
        });
      } else {
        const same = Math.abs(known.height - height) < 0.01 && known.width === input.width;
        known.width = input.width;
        if (row) known.open = rowOpenState(input.sessionId, row);
        if (same) continue;
        if ((known.height === 0) !== (height === 0)) gaps = true;
        known.height = height;
      }
      if (!known && height === 0) gaps = true;
      ids.push(id);
    }
    this.unread.clear();
    return { ids, gaps };
  }

  private indicesOf(ids: readonly string[], frame: ListFrame): number[] {
    if (ids.length === 0) return [];
    const { rows } = frame.input;
    const wanted = new Set(ids);
    const out: number[] = [];
    for (let index = frame.window.first; index < frame.window.last && out.length < wanted.size; index += 1)
      if (wanted.has(rows[index]?.id ?? "")) out.push(index);
    return out;
  }

  /// The shell's spacer or thread under `node` (transcript/transcriptShell.tsx), found once.
  private part(node: HTMLElement, name: "spacer" | "thread"): HTMLElement | null {
    const known = this.parts[name];
    if (known?.isConnected && this.parts.of === node) return known;
    if (this.parts.of !== node) this.parts = { of: node };
    const found = node.querySelector<HTMLElement>(
      name === "spacer" ? ":scope > .acpmux-spacer" : ":scope > .acpmux-spacer > .acpmux-thread",
    );
    this.parts[name] = found ?? undefined;
    return found;
  }

  /// WRITE: `current` is where everything goes now, `drawn` the rows React mounted.
  private write(drawn: ListFrame, current: ListFrame, render: boolean, byReader: boolean) {
    const node = this.scroller;
    const { input, layout } = current;
    if (!node || input.viewHeight <= 0 || this.hidden) {
      // Nothing can be written now: the next write sets the offset whatever the scroller says it is.
      this.unsure = true;
      return;
    }
    // The exact offset, as a whole-px scroll offset and the thread's shift under it.
    const exact = this.targetTop(layout, input, current.room);
    const { geometry } = layout;
    const hold = this.hold;
    if (hold && this.holdFollows(layout, input.rows)) {
      // The view followed the reply under a held row: the row is held from where it is now.
      const held = indexOfId(input.rows, hold.anchor.id, hold.anchor.index);
      hold.anchor.offset = exact - current.room.above - geometry.topAt(held);
    }
    // A view the reader left with no row to hold (its row went, or nothing was placed yet) takes the row at its top.
    if (!this.pinned && (!this.anchor || indexOfId(input.rows, this.anchor.id, this.anchor.index) < 0))
      this.anchor = anchorAt(geometry, input.rows, exact - current.room.above);
    const whole = Math.ceil(exact - 0.001);
    const shift = Math.max(0, whole - exact);
    const spacer = this.part(node, "spacer");
    // With a shift the content ends on a whole px, so the end is an offset the scroller can hold.
    const height = px(shift > 0 ? Math.ceil(layout.totalHeight + shift - 0.001) : layout.totalHeight);
    // A commit can draw the spacer shorter than the engine left it (React's own, older height): the
    // browser then clamps the offset to that end, and the offset is written again after the spacer.
    let clamped = false;
    if (spacer && spacer.style.height !== height) {
      clamped = this.expected > (parseFloat(spacer.style.height) || 0) - input.viewHeight + 0.01;
      spacer.style.height = height;
    }
    const thread = this.part(node, "thread");
    const threadTop = px(input.topInset + shift);
    if (thread && thread.style.top !== threadTop) thread.style.top = threadTop;
    for (let index = drawn.window.first; index < drawn.window.last; index += 1) {
      const row = input.rows[index];
      const entry = row && this.mounted.get(row.id);
      if (!entry) continue;
      const placedTop = layout.geometry.topAt(index) + input.threadTop;
      const floor = Math.floor(placedTop);
      const top = px(floor);
      const rest = px(placedTop - floor);
      const style = entry.node.style;
      if (style.top !== top) style.top = top;
      if (style.marginTop !== rest) style.marginTop = rest;
    }
    this.shift = shift;
    if (this.unsure || clamped || Math.abs(whole - this.expected) > 0.01) {
      writeScrollTop(node, whole, this.pinned ? "follow" : "anchor");
      this.expected = whole;
      this.unsure = false;
    }
    this.after(exact, byReader, render);
  }

  /// After the view's offset is known: the mounted window, the soft edges, Jump to latest, older history.
  /// `render`: something React drew is stale whatever the window (a row's gaps).
  private after(top: number, byReader: boolean, render: boolean) {
    const node = this.scroller;
    const current = this.current;
    const drawn = this.drawn;
    if (!node || !current || !drawn) return;
    const { input, layout, room } = current;
    const below = layout.totalHeight - input.viewHeight - top;
    paintSoftEdges(node, top - (layout.origin ?? 0), below, this.pinned);
    this.events.placed?.(top);
    // The window grows a few rows a frame toward the view's margin, so no frame draws a viewport of text.
    const mean = Math.max(24, layout.totalHeight / Math.max(1, layout.geometry.count));
    const most = Math.max(STEP_ROWS, Math.ceil((STEP_VIEWPORTS * input.viewHeight) / mean));
    const step = this.stepped ? 0 : Math.min(most, Math.max(STEP_ROWS, Math.ceil(Math.abs(this.delta) / mean) + 1));
    const mounted = this.window;
    this.window = windowFor(layout.geometry, top - room.above, input.viewHeight, mounted, this.delta, step);
    const whole = windowFor(layout.geometry, top - room.above, input.viewHeight, this.window, this.delta);
    // The frame that takes the next step also ends this one's, so a view at rest steps on its first move.
    if (step > 0 && this.window !== mounted) this.stepped = true;
    if (this.stepped || whole !== this.window) this.growSoon();
    this.behind = this.behindAt(this.pinned, below, this.behind);
    const stale =
      render ||
      this.window.first !== drawn.window.first ||
      this.window.last !== drawn.window.last ||
      this.behind !== drawn.behind ||
      this.pinned !== drawn.pinned;
    // The reader's scroll and a commit render before this frame paints. A size report waits for the
    // next frame: rows mounted inside an observer's callback are reported a frame late anyway.
    if (stale && (byReader || this.inCommit || this.growing)) this.publish();
    else if (stale) this.publishSoon();
    else if (current !== drawn) this.levelSoon();
    this.askOlder(top, byReader);
  }

  /// Asks for older history while the view at `top` is near the first loaded row: once per first row,
  /// again on the next visit, and again shortly after a read that brought no page.
  private askOlder(top: number, byReader: boolean) {
    const current = this.current;
    if (!current) return;
    const { input, layout, room } = current;
    const older = this.older;
    const origin = layout.origin ?? 0;
    if (!input.loadsOlder || top - room.above - origin >= OLDER_VIEWPORTS * input.viewHeight) {
      if (!older.busy) older.asked = undefined;
      return;
    }
    const first = input.rows[0]?.id ?? "";
    if (older.busy || older.asked === first) return;
    older.asked = first;
    this.clock.cancelTimer(older.again);
    older.again = undefined;
    const read = this.events.nearTop?.(byReader && this.delta < 0, origin > 0);
    if (!read || typeof read.then !== "function") return;
    older.busy = true;
    const settled = () => {
      // Another chat since: its own ask is in `this.older`.
      if (this.older !== older) return;
      older.busy = false;
      // A page landed: the next one is asked for if the view is still near the top. At the very top no scroll comes.
      if ((this.current?.input.rows[0]?.id ?? "") !== first) return this.askOlder(this.offset, false);
      older.again = this.clock.timer(() => {
        older.again = undefined;
        if (this.older !== older || older.asked !== first) return;
        older.asked = undefined;
        this.askOlder(this.offset, false);
      }, OLDER_RECHECK_MS);
    };
    read.then(settled, settled);
  }

  /// A wheel tick or a key that scrolls up, heard before its scroll: the view stops following now, so
  /// a row that arrives in the same frame does not pull the reader back to the end.
  private heard(event: Event | undefined) {
    const current = this.current;
    if (!event || !this.pinned || !current) return;
    const wheel = event as WheelEvent;
    const up =
      // A sideways swipe (a wide table, a code block) scrolls nothing here.
      (event.type === "wheel" && wheel.deltaY < 0 && Math.abs(wheel.deltaY) >= Math.abs(wheel.deltaX ?? 0)) ||
      (event.type === "keydown" && ["ArrowUp", "PageUp", "Home"].includes((event as KeyboardEvent).key));
    if (!up || current.layout.totalHeight - current.input.viewHeight <= 0) return;
    this.pinned = false;
    this.anchor = anchorAt(current.layout.geometry, current.input.rows, this.offset - current.room.above);
    // The scroll may never come (a scroller inside a row took the tick, the key was typed in a field):
    // a view that did not move by then follows again.
    this.unheard();
    let frames = HEARD_FRAMES;
    const wait = () => {
      this.heardFrame = undefined;
      frames -= 1;
      if (frames > 0) return void (this.heardFrame = this.clock.frame(wait));
      const node = this.scroller;
      if (this.pinned || !node || !this.current) return;
      if (this.readOffset(node)) return this.after(this.offset, true, false);
      this.pinned = true;
      this.anchor = undefined;
      this.pass(undefined, true);
    };
    this.heardFrame = this.clock.frame(wait);
  }

  /// The next frame's step of the mounted window, toward the rows the view still wants.
  private growSoon() {
    if (this.growFrame !== undefined) return;
    this.growFrame = this.clock.frame(() => {
      this.growFrame = undefined;
      this.stepped = false;
      if (!this.current || !this.drawn) return;
      this.growing = true;
      try {
        this.after(this.offset, false, false);
      } finally {
        this.growing = false;
      }
    });
  }

  /// A stop heard before its scroll is settled: by that scroll, or by a jump.
  private unheard() {
    if (this.heardFrame !== undefined) this.clock.cancelFrame(this.heardFrame);
    this.heardFrame = undefined;
  }

  /// Rows a commit drew with no new frame (a row's own state, an opened fold) are read once that
  /// commit's effects are done, before the frame paints. A commit with a frame has read them by then.
  private flushSoon() {
    if (this.flushQueued) return;
    this.flushQueued = true;
    queueMicrotask(() => {
      this.flushQueued = false;
      if (this.unread.size > 0 && this.drawn) this.pass(undefined, false);
    });
  }

  // ---- Renders ------------------------------------------------------------------------------

  private publish() {
    if (this.inCommit) {
      // A window that moves again in each commit it causes would never paint: after a few, wait a frame.
      if (this.burst >= BURST_MAX) return this.publishSoon();
      this.burst += 1;
      this.burstFrame ??= this.clock.frame(() => {
        this.burstFrame = undefined;
        this.burst = 0;
      });
    }
    if (this.publishFrame !== undefined) this.clock.cancelFrame(this.publishFrame);
    this.publishFrame = undefined;
    this.clock.cancelTimer(this.levelTimer);
    this.levelTimer = undefined;
    this.revision += 1;
    for (const listener of this.listeners) listener();
  }

  private publishSoon() {
    if (this.publishFrame !== undefined) return;
    this.publishFrame = this.clock.frame(() => {
      this.publishFrame = undefined;
      this.publish();
    });
  }

  /// React's props (each row's `top`, the minimaps' layout) trail the passes that rendered nothing:
  /// once they are quiet, one render brings them level. Nothing moves on the page.
  private levelSoon() {
    this.clock.cancelTimer(this.levelTimer);
    this.levelTimer = this.clock.timer(() => {
      this.levelTimer = undefined;
      this.publish();
    }, LEVEL_MS);
  }
}
