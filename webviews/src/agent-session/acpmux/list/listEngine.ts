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

import { type CubicBezier, bezierAt } from "../../../ui/cubicBezier";
import { writeScrollTop } from "../conversation/scrollController";
import { USER_SCROLL_INTENT_MS, attachUserScrollIntent, userScrollIntent } from "../conversation/userScroll";
import { editableTarget, wheelScrollsDown } from "../conversation/wheelChain";
import { type NewerReserve, newerReserve } from "../conversation/newerReserve";
import { rowOpenState } from "../conversation/rowOpenState";
import { type LayoutGeometry } from "../conversationGeometry";
import { type AcpmuxRow, type ConversationLayout, type PlacedLayout, placedWithOrigin, isLiveLine } from "../model";
import { promptLanded } from "../transcript/arrivals";
import { drawnHeightOf, type QueueDrawn } from "../transcript/drawnHeight";
import { holdMomentum, installMomentumHold } from "../threadMinimap/momentumHold";
import { paintSoftEdges } from "../transcript/softEdges";
import { FOLLOW_BOTTOM_DEADBAND_PX } from "../virtualTranscriptModel";
import { ListFollowTrace } from "./listFollowTrace";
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
import { DragTrack } from "./listDrag";
import { ListFrameGuard } from "./listFrameGuard";
import { withHeldRow } from "./listHeldRow";
import { OLDER_RECHECK_MS, OLDER_VIEWPORTS, OlderAsk } from "./listOlderAsk";
import { type OlderRoom, OlderRoomTrack, mayGiveRoom, olderRoom } from "./listOlderRoom";
import { PressHold } from "./listPress";
import {
  type StackBase,
  type StackParts,
  type StackRoom,
  stackBlankGiven,
  stackRoomFor,
  stackTaken,
  stackToggled,
  grewInView,
  promptCame,
  stackTrayGiven,
} from "./listStackRoom";
import { type TailRoom, TAIL_ROOM_QUIET_MS, tailRoomFor } from "./listTailRoom";

/// How far under the view the end lies before Jump to latest shows, in px.
const BEHIND_DISTANCE = 80;
/// How long a row the reader opened or closed something in holds its place, in ms: the fold's motion.
const HOLD_MS = 450;
/// The longest a hold waits for what the reader toggled to be drawn (`HoldWait.drawn`), in ms: the
/// bound of a change that never comes (conversation/foldAnchor.ts `FOLD_DRAW_WAIT_MS`).
const HOLD_WAIT_MS = 5_000;
/// A scroll event this near the offset the engine wrote is that write's own, in px. At the px itself
/// it is the reader's step while their input holds (`readOffset`).
const OWN_WRITE = 1;
/// Where a scroller stops holding each px, in px. A browser keeps the offset in a float of 24 bits:
/// from 2^23 px (Chromium) or 2^24 px (WebKit) it holds every second px, and the write of a px
/// between reads back a px off. That px is the write's own there, whatever input holds.
const EACH_PX_MAX = 2 ** 23;
/// How far over a followed view's written offset the scroller must stand for a pass that hears of no
/// scroll to take it as the reader's move: the end's dead band, as a scroll event reads it.
const UNSEEN_MOVE = FOLLOW_BOTTOM_DEADBAND_PX;
/// How long after the last pass that rendered nothing React's props are brought level, in ms.
const LEVEL_MS = 180; // motion-allow: a render debounce, no motion step
/// Renders one frame's commits may ask for before the next waits a frame.
const BURST_MAX = 6;
/// How long after the reader's last move the view counts as resting there, in ms.
const REST_MS = 400;
/// Animation frames a wheel tick or key up waits for its scroll before the view follows again.
const HEARD_FRAMES = 2;
/// Upward wheel travel at the end that still counts as resting there, and the pause that ends one
/// gesture's sum: a resting finger drifts a pixel or two (the shipped list's NUDGE_AT_END_PX and
/// NUDGE_GESTURE_MS, VirtualTranscript.tsx).
const NUDGE_AT_END_PX = 2;
const NUDGE_GESTURE_MS = 200;
/// Rows the mounted window grows by per frame and side, at least: a moving view takes as many as it passes.
const STEP_ROWS = 2;
/// The most the window grows by per frame and side, in viewports of rows at the mean row height: a
/// far move (a thumb drag) mounts the rows in view at once and the rest over the next frames.
const STEP_VIEWPORTS = 0.5;
/// How long after a cut to another place the mounted window stays the rows around the view, in ms:
/// the frames that paint the landing do not also build the history over it (the shipped list builds
/// its warm rows in a deferred render).
const LAND_QUIET_MS = 100; // motion-allow: a pause before rows nobody sees are built, no motion step
/// How long after the reader's last move the frame guard reads on for a view at the room held for
/// older history, in ms (`atRoom`).
const ROOM_GUARD_MS = 2000; // motion-allow: how long a read loop runs, no motion step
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
  /// Of the stack's reach: the running tray's height and the notices' height, and the room the saved
  /// copy's stack took (listStackRoom.ts `StackParts`). Not given: none.
  dockTray?: number;
  dockNotice?: number;
  copyDock?: number;
  /// Of the stack's reach, the composer card's height, and the sends the pane has counted: the lines
  /// a send's cleared card gives back stay under the rows (listStackRoom.ts `cleared`). Not given: none.
  dockCard?: number;
  sends?: number;
  /// The prompts that wait in the stack's queue, and the ones withdrawn from it: a card that leaves
  /// for a prompt on its way keeps its room for that prompt's row (listStackRoom.ts `sent`).
  queued?: readonly string[];
  queueWithdrawn?: readonly string[];
  /// Older history can still load above the first row.
  loadsOlder: boolean;
  /// Prompts older than the rows, and the chat's prompt count while it is not whole: what the room
  /// above the rows is estimated from (listOlderRoom.ts). Neither given: no room is held.
  earlier?: number;
  promptCount?: number;
  /// Whether a chat shorter than the view rests at the view's foot. Not given: as `loadsOlder`. The
  /// owner says no for history that holds no older turn (records that draw nothing): that chat is
  /// whole, and starts at the top.
  restsAtFoot?: boolean;
  /// The chat goes on past the last row: a reader far up holds a window of it (the client let the
  /// newest records go). The rows that left stay as room under the last row, and the end is not the latest.
  loadsNewer?: boolean;
  /// The oldest and the newest record the chat holds (the client's `historyFrom`, `historyThrough`).
  /// A read of history that drew no row still moves one: the next page is asked for at once then,
  /// not after the wait for a read that brought nothing.
  heldFrom?: number;
  heldThrough?: number;
  /// A turn runs in the chat: what its rows give back by drawing shorter stays as room under the last
  /// row while the view follows (listTailRoom.ts).
  running?: boolean;
  /// The engine's revision the render read (`getRevision`): a new one plans again.
  revision: number;
  /// Where a chat shown for the first time opens, if that row is loaded: else at its end.
  openAt?: ListPlace;
  /// What the rows are drawn in besides their width: the chat's density, text size, fonts and zoom,
  /// as one value compared by identity. A new one measures every row anew: no height drawn in the
  /// last one places a row.
  look?: unknown;
  /// The page is hidden and its rows are let go (transcript/useHiddenRelease.ts): the frame mounts no
  /// row. The layout, the drawn heights and the reader's place stay. The engine reads and writes
  /// nothing on the page, and tells and asks its owner nothing, until a frame comes without it.
  released?: boolean;
};

/// Where a view rests, as the host keeps it (transcript/scrollAnchors.ts `ScrollAnchor`): a row and
/// how far the view's offset lies under that row's top.
export type ListPlace = { rowId: string; offset: number };

/// How a jump glides (`scrollToRow`, `pin`): at most `viewports` of the view's height are glided (a longer
/// way is skipped at once, so the rows in between are never drawn), over `ms(distance)` on `curve`.
export type ListGlide = { viewports: number; ms: (distance: number) => number; curve: CubicBezier };

/// What one render draws: an immutable answer to a `ListInput`.
export type ListFrame = {
  input: ListInput;
  placement: Placement;
  room: ListRoom;
  /// The room under the rows for newer history not held (`ListInput.loadsNewer`), part of `room.below`.
  newer: NewerReserve;
  /// The room under the rows that a running turn's rows gave back (listTailRoom.ts), part of `room.below`.
  tail: TailRoom | undefined;
  /// The room above the rows for older history not loaded yet (listOlderRoom.ts).
  older: OlderRoom;
  /// Where the first row starts: the larger of the older room and the seat of a chat shorter than
  /// the view at the view's foot (`foot`).
  /// What the room under the rows keeps apart from the stack's reach (listStackRoom.ts): what of the
  /// stack lies over the rows' foot is out of `room.below`, blank room held for a part that left is in it.
  stack: StackRoom;
  origin: number;
  foot: number;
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

/// A row held in place (`ListEngine.hold`). `line`: a node in the row that stays where it is drawn
/// instead of the row's top, and how far under that top it was last read: what lies over it in the
/// row may change height (a body closing over its control).
type Hold = {
  anchor: ListAnchor;
  until: number;
  below?: { id: string; index: number; span: number };
  line?: { node: HTMLElement; within: number };
  /// The hold waits for this to say the reader's change is drawn, then lasts `span` ms more.
  drawn?: () => boolean;
  span: number;
  /// Finds the held line again when React drew another node in its place.
  find?: () => HTMLElement | null | undefined;
};

/// How a hold ends (`ListEngine.holdRow`). `ms`: how long it lasts. `drawn`: whether what the reader
/// toggled is drawn yet, asked on each pass: the hold waits for it (a slow render, a page under load)
/// and lasts `ms` from the pass that has it placed. `find`: the held line as it is drawn now, for a
/// line React drew anew.
export type HoldWait = { ms?: number; drawn?: () => boolean; find?: () => HTMLElement | null | undefined };

/// A row kept mounted outside the window (`ListEngine.keep`), and where it was last found.
type Kept = { id: string; index: number };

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
  /// The view came near the last held row while the chat goes on past it (`ListInput.loadsNewer`).
  /// A promise it returns settles when the read is over, with a page or without one.
  nearEnd?: () => PromiseLike<unknown> | void;
  /// A pass set the scroll offset for this frame (the minimap's `placed` hook).
  placed?: (scrollTop: number) => void;
  /// The view rests at another place: the reader's scroll settled, or a jump put it there. Null: the end.
  rested?: (place: ListPlace | null) => void;
};

const px = (value: number) => `${value}px`;
/// A place as the engine compares it with the one last told (`rested`).
const placeKey = (place: ListPlace) => `${place.rowId}\n${place.offset}`;
/// The window of a frame that mounts no row.
const NO_ROWS: RowWindow = { first: 0, last: 0 };
const sameRange = (a: RowWindow, b: RowWindow) => a.first === b.first && a.last === b.last;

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

/// Whether `event` is the reader's input that scrolls `scroller` down: a wheel down that no scroller
/// inside a row takes (conversation/wheelChain.ts), or a key down on the list or the page, not in a field.
function scrollsDown(event: Event, scroller: HTMLElement): boolean {
  if (event.type === "wheel") {
    const wheel = event as WheelEvent;
    if (wheel.deltaY <= 0 || Math.abs(wheel.deltaY) < Math.abs(wheel.deltaX ?? 0)) return false;
    return typeof wheel.composedPath !== "function" || wheelScrollsDown(wheel, scroller);
  }
  if (event.type !== "keydown") return false;
  const key = event as KeyboardEvent;
  if (key.shiftKey || !["ArrowDown", "PageDown", "End", " ", "Spacebar"].includes(key.key)) return false;
  // Not a key a control keeps (the thread rail's arrows): only keys on the list or the page.
  return (key.target === scroller || key.target === scroller.ownerDocument.body) && !editableTarget(key.target);
}

/// What an ask for older history is good for: the first row and the oldest record held. A page that
/// moved either is a page that landed.
const olderKey = (input: ListInput) => `${input.rows[0]?.id ?? ""}\u0000${input.heldFrom ?? ""}`;
/// The same for newer history: the last row and the newest record held.
const newerKey = (input: ListInput) => `${input.rows.at(-1)?.id ?? ""}\u0000${input.heldThrough ?? ""}`;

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
  private follows = true;
  /// What turns following on in the call under way, as the follow trace names it. Undefined: "other".
  private why: string | undefined;
  /// The follow trace's side of this list (listFollowTrace.ts): it hears each turn of `pinned`.
  private readonly trace = new ListFollowTrace(() => ({
    node: this.scroller,
    totalHeight: this.current?.layout.totalHeight ?? 0,
    following: this.follows,
  }));
  private anchor: ListAnchor | undefined;
  /// How far into the room above the loaded rows the view may rest, in px. A jump's landing takes
  /// what it needs of that room (`anchorFor`): a row at the loaded rows' top lands at its place at
  /// once, the room showing over it, instead of short of it. The least offset is that much lower
  /// (`floorIn`). It is never more than the view is in the room now, or than the landing still
  /// needs (`trimLead`): a page that lands above, or the reader's move down, gives the room back,
  /// and nothing moves the view to do so.
  private lead = 0;
  /// The landing's anchor `lead` is for, while it is the view's place.
  private leadAnchor: ListAnchor | undefined;
  /// A row the reader opened or closed something in: it stays where it is while that plays.
  /// `below`: the next drawn row when the view followed, and how far under the held row it started.
  /// While that distance is the same, what the reader opened changed nothing and the view goes on following.
  private hold: Hold | undefined;
  private holdTimer: unknown;
  /// A glide in flight (`land`): the view lies `gap * left` px from where the mode puts it, the row's
  /// place or the end. `left` runs from 1 to 0 on the curve, so a landing that moves is followed.
  private glide: { gap: number; left: number; start: number; ms: number; curve: CubicBezier } | undefined;
  /// Where a glide in flight is, when the last write drew it at the whole px over that place.
  private glideAt: number | undefined;
  /// The mounted window is catching up with a view the reader moved far (`after`).
  private far = false;
  /// When the view last cut to another place (`land` with no glide), on the engine's clock.
  private landed: number | undefined;
  /// A glide stopped in flight: its own place `at`, and the whole px `drawn` the view was left at.
  private stopped: { at: number; drawn: number } | undefined;
  private glideFrame: number | undefined;
  /// A row the view goes to once a commit hands over a frame that holds it (`aimRow`).
  private aim: { id: string; under: number; within: number; wanted: () => boolean } | undefined;
  /// The frame that ends a stop heard before its scroll (`heard`), if that scroll never comes.
  private heardFrame: number | undefined;
  /// The wait `heardFrame` runs (`heard`): none once it is called off (`unheard`).
  private heardWait: (() => void) | undefined;
  /// How many jumps code asked for (`pin`, `scrollToRow`, `aimRow`).
  private asked = 0;
  /// The owner let go of records it held at an end of the rows (`letGoAt`): the jump count then. That
  /// end is not read ahead again until the reader moves toward it or a jump comes (`readsAhead`).
  private shed: { older?: number; newer?: number } = {};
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
  /// When the reader last moved the view, or made an input that scrolls it (`movedWithin`).
  private movedAt: number | undefined;
  private behind = false;
  private passes = 0;
  /// Upward wheel travel at the end in the gesture under way, and when its last step came (`leavesEnd`).
  private nudge = { up: 0, at: Number.NEGATIVE_INFINITY };
  /// A followed view rests `by` px over the end, where the reader's nudge left it (`keepNudge`), while
  /// the end is at `max`.
  private slack: { by: number; max: number } | undefined;
  private slackTimer: unknown;
  /// The reader's place whose row went with every row near it (a reconnect draws the newest tail, a
  /// rebuild draws no row for a commit): kept until the pages read again bring the row back (`findLost`).
  private lost: ListAnchor | undefined;
  /// The way the reader's pressed drag takes the view (listDrag.ts).
  private readonly drag = new DragTrack();
  /// A press's hold on a followed view (listPress.ts).
  private readonly press = new PressHold();
  /// The room above the rows for older history, as the reader's input moves it (listOlderRoom.ts).
  private readonly olderTrack = new OlderRoomTrack();
  /// The room is to be worked out again in the next pass, whatever the rows.
  private roomStale = false;
  /// The read of the offset before each frame paints while the reader scrolls (listFrameGuard.ts).
  private readonly frames: ListFrameGuard;
  /// The ask for older history (listOlderAsk.ts).
  private readonly older: OlderAsk;
  /// The same for newer history, by the last row it was made at.
  private newerAsk: { asked?: string; busy: boolean; again?: unknown } = { busy: false };
  /// The room under the rows for newer history not held, as the last pass left it.
  private newer: NewerReserve | undefined;
  /// The room a running turn's rows gave back, as the last pass left it (listTailRoom.ts). `tailStale`:
  /// it was taken back since (Jump to latest, the still view's timer), so the next pass makes its frame anew.
  private tail: TailRoom | undefined;
  private tailStale = false;
  /// What the room has taken of the bottom stack, as the last pass left it (listStackRoom.ts). Taken
  /// back or toggled since (`stackChanged`), the next pass makes its frame anew, as for `tailStale`.
  private stack: StackBase | undefined;
  private tailTimer: unknown;
  /// The wait for the room kept for a sent prompt's row to end (`stackSoon`).
  private stackTimer: unknown;
  private readonly roomWatchers = new Set<(dropped: number) => void>();
  /// The chat has drawn rows: its opening place (`ListInput.openAt`) is taken, or was not loaded.
  /// A first frame with no rows (the chat still reads) opens nothing.
  private opened = false;
  /// The chat's rows were drawn at the view's foot: they stay there while it is shown, also once
  /// nothing older is left to load, so the last page's answer moves no row.
  private footed = false;
  private sweepAt = SWEEP_MIN;
  /// The mounted window took its step for this frame: it grows again in the next one (`growFrame`).
  private stepped = false;
  private growFrame: number | undefined;
  private growing = false;
  /// The last frame taken let the rows go (`ListInput.released`).
  private released = false;
  /// The rows that were mounted when the rows were let go, kept by their first row's id. Shown again,
  /// the window grows back to them and keeps them, as if they never left, until the view moves or
  /// other rows come.
  private back: { id: string; window: RowWindow } | undefined;
  /// The rows are back and their first frame has not painted: until it has, the window does not grow.
  private returning: object | undefined;

  private revision = 0;
  private readonly listeners = new Set<() => void>();
  /// A commit's pass is running: a render it asks for joins that commit, before the frame paints.
  private inCommit = false;
  /// Renders asked for from commits since the last frame: a bound on a window that will not settle.
  private burst = 0;
  private burstFrame: number | undefined;
  private publishFrame: number | undefined;
  /// Whether the pass under way read the scroller's offset (`readPage`).
  private sawOffset = false;
  private levelTimer: unknown;
  private flushQueued = false;
  private restTimer: unknown;
  private readonly watchers = new Set<(byHand: boolean) => void>();
  private readonly readers = new Set<() => void>();
  /// Rows that stay mounted wherever the view is (`keep`).
  private kept: Kept[] = [];
  /// The reader scrolled the view by hand since the watchers were last told (`watch`).
  private byHand = false;
  /// The place last told to the owner (`rest`): the end before any report.
  private rested = "";
  private parts: { of?: HTMLElement; spacer?: HTMLElement; thread?: HTMLElement } = {};

  constructor(clock: Partial<Clock> = {}) {
    this.clock = { ...pageClock, ...clock };
    this.older = new OlderAsk(this.clock, () => this.askOlder(this.offset, false));
    const observer =
      typeof ResizeObserver === "undefined" ? undefined : new ResizeObserver((entries) => this.observed(entries));
    this.observer = observer;
    // The guard's read is a report of this one observer (listFrameGuard.ts): it watches the shell's spacer.
    this.frames = new ListFrameGuard(
      this.clock,
      () => this.scroller,
      (node) => void this.moved(node),
      observer && { observer, target: () => (this.scroller ? this.part(this.scroller, "spacer") : null) },
      () => this.atRoom(),
    );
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
    const asked = this.events.nearTop !== undefined;
    this.events = events;
    // An owner to ask for older history went or is back (a chat that lost its client and has it again):
    // the ask made before is void, and the one that is back is asked at once.
    if (asked !== (events.nearTop !== undefined) && this.current) this.askOlder(this.offset, false);
  }

  /// Calls `listener` after each pass that placed the view, for a feature beside the owner (Jump up).
  /// `byHand`: the reader scrolled the view since the last call, with an input that scrolls (a wheel,
  /// a drag, a key), not a press that only held it while a row settled. Returns its release.
  readonly watch = (listener: (byHand: boolean) => void) => {
    this.watchers.add(listener);
    return () => {
      this.watchers.delete(listener);
    };
  };

  /// Calls `listener` at each scroll the reader made by hand, and at each input of theirs that scrolls
  /// (a wheel, a scroll key, a drag) even when it moved nothing: a wheel at the top of the loaded rows
  /// while older history pages in. Never for the engine's own writes, so not for a view that follows
  /// a stream. Returns its release.
  readonly watchReader = (listener: () => void) => {
    this.readers.add(listener);
    return () => {
      this.readers.delete(listener);
    };
  };

  /// Calls `listener` when the room a running turn's rows gave back goes from under a still view
  /// (listTailRoom.ts): the rows are placed `dropped` px lower in the view than they were drawn, so a
  /// motion can play them there (useListTailRoom.ts). Returns its release.
  readonly watchRoom = (listener: (dropped: number) => void) => {
    this.roomWatchers.add(listener);
    return () => {
      this.roomWatchers.delete(listener);
    };
  };

  /// Keeps rows `ids` mounted wherever the view is, besides the window: the two ends of a text
  /// selection, which loses an end whose row unmounts (conversation/gutterSelect.ts). None: `[]`.
  keep(ids: readonly string[]) {
    if (ids.length === this.kept.length && ids.every((id, at) => this.kept[at]!.id === id)) return;
    const first = this.window.first;
    this.kept = ids.map((id) => ({ id, index: first }));
    if (this.drawn) this.publish();
  }

  /// The count of jumps code asked for. A feature that keeps a row in view over many frames reads it
  /// after its own jump: a higher count later is another feature's jump, which takes the view from it
  /// (Find's hold on its match ends at a link's reveal, a rail jump, Jump to latest).
  get jumps(): number {
    return this.asked;
  }

  /// A check that holds until the reader's next input on the scroller (a wheel, a press, a scroll
  /// key): a move a feature asked for before that input is still wanted (Find's hold on its match).
  untilInput(): () => boolean {
    const node = this.scroller;
    return node ? userScrollIntent(node).request() : () => false;
  }

  /// Whether the view follows the end of the rows. Each turn is the follow trace's to hear.
  private get pinned(): boolean {
    return this.follows;
  }

  private set pinned(next: boolean) {
    if (next === this.follows) return;
    this.follows = next;
    if (next) this.trace.armed(this.why ?? "other", this.expected);
    else this.trace.watch();
  }

  /// Takes the scroller. Returns its release.
  attach(scroller: HTMLElement): () => void {
    this.detach?.();
    this.scroller = scroller;
    this.trace.watch();
    // A fling's momentum under way as a jump starts is held (`holdMomentum` in `pin` and
    // `scrollToRow`): its wheel events reach no listener, and a scroll it makes is put back here.
    const dropMomentum = installMomentumHold(
      scroller,
      () => false,
      () => this.restore(),
    );
    const release = attachUserScrollIntent(scroller);
    const stop = userScrollIntent(scroller).subscribe((event) => this.heard(event));
    // A press's hold on a followed view is over once the reader's input is quiet: the view goes to the end.
    const stopQuiet = userScrollIntent(scroller).subscribeQuiet(() => {
      // A thumb's drag that ended with no event (the window lost focus) ends here, and room owed is paid.
      this.thumb(false);
      if (this.olderTrack.quiet()) this.roomStale = true;
      const held = this.press.quiet() && this.pinned;
      if ((held || this.roomStale) && this.current) this.pass(undefined, false);
    });
    // The scroller's own box: a hidden one (no height) is left alone until it shows again. One that
    // mounts hidden gets no size report, so its box is read here.
    this.hidden = scroller.clientHeight <= 0;
    this.observer?.observe(scroller);
    this.detach = () => {
      stop();
      stopQuiet();
      release();
      dropMomentum();
      this.frames.stop();
      this.trace.stop();
      this.observer?.unobserve(scroller);
      if (this.scroller === scroller) this.scroller = null;
      this.detach = undefined;
    };
    return this.detach;
  }

  destroy() {
    this.detach?.();
    this.frames.stop();
    this.trace.stop();
    this.older.reset();
    this.observer?.disconnect();
    if (this.publishFrame !== undefined) this.clock.cancelFrame(this.publishFrame);
    if (this.burstFrame !== undefined) this.clock.cancelFrame(this.burstFrame);
    if (this.heardFrame !== undefined) this.clock.cancelFrame(this.heardFrame);
    if (this.growFrame !== undefined) this.clock.cancelFrame(this.growFrame);
    this.dropGlide();
    this.clock.cancelTimer(this.levelTimer);
    this.clock.cancelTimer(this.restTimer);
    this.restTimer = undefined;
    this.clock.cancelTimer(this.holdTimer);
    this.clock.cancelTimer(this.slackTimer);
    this.clock.cancelTimer(this.tailTimer);
    this.tailTimer = undefined;
    this.clock.cancelTimer(this.stackTimer);
    this.stackTimer = undefined;
    this.clock.cancelTimer(this.newerAsk.again);
    this.newerAsk = { busy: false };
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
      // Another look places every row again: nothing of the last placement is kept.
      known && current.input.look === input.look ? current.placement : undefined,
    );
    return this.frameFor(input, placement, known);
  }

  /// The commit drew `frame`: reads its new rows, places, and puts the view at the reader's place.
  adopt(frame: ListFrame) {
    if (this.current && this.current.input.sessionId !== frame.input.sessionId) this.startChat();
    if (!this.opened) {
      // A chat shown for the first time opens where it was left, if that row is loaded.
      const opening = this.opening(frame.input, frame.room);
      this.followBy("open", !opening);
      this.followThrough();
      this.anchor = opening;
      this.opened = frame.input.rows.length > 0;
      // The owner gave that place, so it is the one told last: a reader back at the end is told as there.
      if (opening && frame.input.openAt) this.rested = placeKey(frame.input.openAt);
    }
    const released = frame.input.released === true;
    if (released && !this.released) this.letGo();
    else if (!released && this.released) this.takeBack(frame);
    // A jump on its way to a row not held yet (`aimRow`) moves the view: what the owner lets go of on
    // that way went from a place the view leaves.
    if (this.current && !this.aim?.wanted()) this.letGoAt(this.current.input, frame.input);
    const aimed = this.takeAim(frame);
    this.inCommit = true;
    try {
      this.pass(frame, false);
    } finally {
      this.inCommit = false;
    }
    if (aimed) this.rest();
  }

  /// The row asked for before its rows came (`aimRow`) is in `frame`: the mode is set to it, so this
  /// commit's pass puts the view there. Returns whether it was. An aim the reader's input came after
  /// is dropped.
  private takeAim(frame: ListFrame): boolean {
    const aim = this.aim;
    if (!aim) return false;
    if (!aim.wanted()) {
      this.aim = undefined;
      return false;
    }
    const index = indexOfId(frame.input.rows, aim.id, 0);
    if (index < 0 || frame.input.viewHeight <= 0) return false;
    this.aim = undefined;
    this.hold = undefined;
    this.unheard();
    this.dropGlide();
    this.pinned = false;
    this.delta = 0;
    this.lead = 0;
    this.anchor = this.anchorFor(frame, aim.id, index, aim.under, aim.within, true);
    // A cut, as `land`'s: its frames draw the rows around the view, and the history over it comes after.
    this.landed = this.clock.now();
    return true;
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

  /// The view rests at the latest row: it follows the end of rows that end the chat, no glide is still
  /// on its way there, and no held row keeps it elsewhere (a prompt sent now lands in view).
  get atLatest() {
    const current = this.current;
    if (!current || !this.pinned || this.glide || current.input.rows.length === 0) return false;
    if (current.input.loadsNewer) return false;
    return !this.hold || this.holdFollows(current.layout, current.input.rows);
  }

  /// A row the reader opened or closed something in is held in place now (`holdRow`).
  get holding() {
    return this.hold !== undefined && this.clock.now() < this.hold.until;
  }

  /// Whether the reader moved the view within the last `ms`, or made an input that scrolls it (a wheel
  /// at the top of the loaded rows moves nothing): a row that arrives under a scroll is part of it.
  movedWithin(ms: number): boolean {
    return this.movedAt !== undefined && this.clock.now() - this.movedAt <= ms;
  }

  /// Whether the view's top lies within `viewports` views of the first loaded row. False with no view
  /// to read: nothing placed yet, a hidden scroller, no height, rows let go.
  nearFirstRow(viewports = 1): boolean {
    const current = this.current;
    if (!current || this.hidden || this.released || current.input.viewHeight <= 0) return false;
    return this.offset - (current.layout.origin ?? 0) < current.input.viewHeight * viewports;
  }

  /// The rows as they are placed now, which a pass may have moved since React last drew them: for a
  /// motion that plays rows from where they were to where they are (conversation/turnFold.ts).
  placed(): { rows: readonly AcpmuxRow[]; geometry: LayoutGeometry } | undefined {
    const current = this.current;
    return current && { rows: current.input.rows, geometry: current.layout.geometry };
  }

  // ---- The reader's side --------------------------------------------------------------------

  /// A scroll event of the scroller.
  readonly scrolled = () => {
    const node = this.scroller;
    if (!node || !this.current) return;
    // The next step of this scroll is read in the frame that paints it, before its own event comes.
    this.guardFrames();
    // With the scrollbar's thumb in the reader's hand each scroll event is their move, also one
    // that reads as no move: older history is asked for from where the view is.
    if (!this.moved(node) && this.olderTrack.dragged !== undefined) this.askOlder(this.offset, true);
  };

  /// The scroller's offset is read, and a move of the reader's is placed: by its scroll event, or
  /// before that by the frame guard, in the frame that paints the move. Returns whether they moved it.
  private moved(node: HTMLElement): boolean {
    const current = this.current;
    if (!current || !this.readOffset(node)) return false;
    // The reader's move down out of the room a landing took gives that room back.
    if (this.olderTrack.dragged === undefined) this.trimLead(current, true);
    // A step into the room above the loaded rows is given back at once, whatever rows are mounted:
    // the view there shows no row (the shipped list's `inRoom`).
    const inRoom = this.offset < this.floorOf(current) - 0.5;
    // At either end the thread's shift is taken back, so the first row and the last rest exactly.
    if (this.pinned || (this.expected <= 0 && this.shift > 0) || this.roomStale || inRoom)
      this.pass(undefined, true, true);
    else this.after(this.offset, true, false);
    return true;
  }

  /// The reader scrolls, or made an input that may scroll: the offset is read again before each frame
  /// paints until it stands still (listFrameGuard.ts). A scroller not shown paints no frame.
  private guardFrames() {
    if (this.scroller && this.current && !this.hidden && !this.released) this.frames.arm();
  }

  /// Jump to latest: back to the end, following. With `glide` the view glides there. False with no
  /// view to place.
  /// `path`: what asked, for the follow trace ("jump", "send", "end-key").
  pin(glide?: ListGlide, path = "jump"): boolean {
    if (!this.current || this.current.input.viewHeight <= 0) return false;
    const from = this.offset;
    this.asked += 1;
    this.aim = undefined;
    this.hold = undefined;
    this.unheard();
    this.followBy(path, true);
    this.followThrough();
    this.slack = undefined;
    this.anchor = undefined;
    // A glide to the end starts where the view is, also in the room a landing took.
    if (!glide) this.lead = 0;
    this.leadAnchor = undefined;
    this.lost = undefined;
    this.delta = 0;
    // The end the reader asks for is the rows' own: room a running turn's rows gave back goes at once.
    this.dropTailRoom();
    this.takeStackRoom();
    this.holdFling();
    this.land(from, glide);
    return true;
  }

  /// The reader's move of `delta` px that the page makes for them: a wheel over what floats on the
  /// list (wheelPassThrough.ts), a drag past the view's edge (gutterSelect.ts), a wheel notch's eased
  /// distance (wheelGlide.ts). The view goes there as by the reader's own scroll: it follows the
  /// latest row only if it lands at the end. With `glide` it eases there. Returns how far it goes, in px.
  moveBy(delta: number, glide?: ListGlide): number {
    const node = this.scroller;
    if (!node || !this.current || this.hidden || this.released || this.current.input.viewHeight <= 0) return 0;
    // A scroll of the reader's own whose event is still to come is theirs first.
    this.readOffset(node);
    const { input, layout, room } = this.current;
    // A glide this input stopped in flight: the way goes on from the glide's own place (`stopGlide`).
    const stopped = this.stopped;
    this.stopped = undefined;
    const from = stopped && stopped.drawn === this.expected ? stopped.at : this.offset;
    const max = Math.max(0, layout.totalHeight - input.viewHeight);
    const to = Math.max(Math.min(max, this.floorOf(this.current)), Math.min(max, from + delta));
    this.movedAt = this.clock.now();
    if (Math.abs(to - from) < 0.5) return 0;
    const atEnd = to >= max - FOLLOW_BOTTOM_DEADBAND_PX;
    // A drift of a pixel or two up from the end is no move.
    if (delta < 0 && this.pinned && atEnd && !this.leavesEnd(-delta)) return 0;
    this.hold = undefined;
    this.unheard();
    this.dropGlide();
    this.byHand = true;
    this.toward(delta);
    // On the way up the reader leaves the end, also inside its dead band.
    this.followBy("reader-scroll", atEnd && delta >= 0);
    if (this.pinned) this.followThrough();
    this.slack = undefined;
    this.lost = undefined;
    this.anchor = this.pinned ? undefined : anchorAt(layout.geometry, input.rows, to - room.above);
    if (glide) {
      this.delta = 0;
      this.land(from, glide);
    } else {
      this.delta = to - from;
      this.older.scrolled(this.delta);
      this.pass(undefined, false, true);
      this.restSoon();
    }
    return to - from;
  }

  /// A jump from code starts: the momentum of a fling under way is held where the jump puts the view
  /// (threadMinimap/momentumHold.ts), so it neither ends the jump nor carries the view on from it.
  private holdFling() {
    if (this.scroller) holdMomentum(this.scroller, () => this.expected, true);
  }

  /// The scroller moved with no input of the reader's (a held fling's momentum): the offset is
  /// written again where the mode puts it.
  private restore() {
    if (!this.current) return;
    this.unsure = true;
    this.pass(undefined, false);
  }

  /// Where the view rests: null at the latest row, undefined before anything is placed.
  place(): ListPlace | null | undefined {
    if (!this.current) return undefined;
    if (this.pinned && !this.hold) return null;
    // A place lost to a reconnect is still the reader's: a reload opens the chat there (`opening`).
    if (this.lost) return { rowId: this.lost.id, offset: this.lost.offset + this.current.room.above };
    return this.placeUnder(0) ?? null;
  }

  /// The row `under` px under the view's offset and how far into it, whatever the mode: where the
  /// reader's eye rests (Jump up's idle mark, a third down the view). Undefined with no rows placed.
  placeUnder(under: number): ListPlace | undefined {
    const current = this.current;
    if (!current) return undefined;
    // The row and offset the shipped list keeps for the same view: the last row that starts at or over the offset.
    const { geometry } = current.layout;
    const index = Math.min(current.input.rows.length, geometry.count) - 1;
    const top = this.offset + under;
    const at = Math.max(0, Math.min(index, geometry.upperBoundTop(top) - 1));
    const row = current.input.rows[at];
    return row ? { rowId: row.id, offset: top - geometry.topAt(at) } : undefined;
  }

  /// The rows on screen, with none of the mounted margin, as indices into `rows`. Undefined with no view.
  /// With the rows let go (`ListInput.released`): the rows the view shows when they are back.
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

  /// Whether the point `within` px under row `id`'s top is in sight: under a floating tab row and over
  /// the bottom stack. Undefined when the row is not placed. `hint`: the row's index, if known.
  showsPoint(id: string, within = 0, hint = this.window.first): boolean | undefined {
    const current = this.current;
    if (!current || current.input.viewHeight <= 0) return undefined;
    const { input, layout, room } = current;
    const index = indexOfId(input.rows, id, hint);
    if (index < 0 || index >= layout.geometry.count) return undefined;
    const at = layout.geometry.topAt(index) + room.above + within;
    return at >= this.offset + input.topInset && at <= this.offset + input.viewHeight - input.dockSpace;
  }

  /// Brings `part`, drawn inside a mounted row, into view: its top goes `down` px under the scroller's
  /// top edge, unless it lies whole in view already, under a floating tab row and over the bottom
  /// stack. A part with no height yet (its fold is still closed) moves nothing. Returns where the
  /// part's top lies in the scroll content now, so a caller can wait for it to stop moving, or
  /// undefined when no mounted row holds it.
  showPart(
    part: Pick<Element, "getBoundingClientRect"> & { parentNode?: unknown; startContainer?: unknown },
    down: number,
  ) {
    const node = this.scroller;
    const current = this.current;
    if (!node || !current || this.hidden || current.input.viewHeight <= 0) return undefined;
    const held = this.rowOf(part.startContainer ?? part);
    if (!held) return undefined;
    const box = part.getBoundingClientRect();
    const within = box.top - held.node.getBoundingClientRect().top;
    const view = node.getBoundingClientRect();
    const { topInset, dockSpace } = current.input;
    if (box.height > 0 && (box.top < view.top + topInset || box.bottom > view.bottom - dockSpace))
      this.scrollToRow(held.id, down - current.room.above, within);
    const { input, layout, room } = this.current ?? current;
    const index = indexOfId(input.rows, held.id, this.window.first);
    return index < 0 || index >= layout.geometry.count ? undefined : layout.geometry.topAt(index) + room.above + within;
  }

  /// The mounted row that holds `from`, a node drawn inside it.
  private rowOf(from: unknown): { id: string; node: HTMLElement } | undefined {
    for (
      let at = from as (Partial<HTMLElement> & { parentNode?: unknown }) | null;
      at;
      at = at.parentNode as typeof at
    ) {
      const id = at.dataset?.rowId;
      if (id !== undefined && this.mounted.get(id)?.node === at) return { id, node: at as HTMLElement };
    }
    return undefined;
  }

  /// Stops following where the view is: the reader's place is here now (a Find match already in view).
  stay() {
    const current = this.current;
    if (!current) return;
    this.stopGlide();
    this.aim = undefined;
    this.hold = undefined;
    this.unheard();
    if (this.pinned) {
      this.pinned = false;
      this.lost = undefined;
      this.anchor = anchorAt(current.layout.geometry, current.input.rows, this.offset - current.room.above);
      this.pass(undefined, false);
    }
    this.rest();
  }

  /// The reader is about to open or close something in row `id`: that row stays where it is.
  /// `line`: a node in the row that stays where it is drawn instead, whatever changes height over it
  /// in the row (a control under the body it closes). `at`: where the line goes, in px from the
  /// viewport's top, when that is not where it is drawn now (a line an update moved in its row, or
  /// since the reader pressed it). `wait`: how the hold ends, else after the fold's fixed time.
  holdRow(id: string, line?: HTMLElement, at?: number, wait?: HoldWait) {
    const current = this.current;
    if (!current) return;
    const { rows } = current.input;
    const { geometry } = current.layout;
    const count = Math.min(rows.length, geometry.count);
    const index = indexOfId(rows, id, this.window.first);
    if (index < 0 || index >= count) return;
    this.stopGlide();
    this.aim = undefined;
    const top = this.offset - current.room.above;
    let next = index + 1;
    while (next < count && geometry.heightAt(next) <= 0) next += 1;
    const node = this.mounted.get(id)?.node;
    const held = node && line && line !== node && node.contains(line) ? line : undefined;
    const span = wait?.ms ?? HOLD_MS;
    // How far under its place the line is drawn now.
    const under = at === undefined ? 0 : ((held ?? node)?.getBoundingClientRect().top ?? at) - at;
    this.hold = {
      anchor: { id, index, offset: top - geometry.topAt(index) + under },
      ...(held && {
        line: { node: held, within: held.getBoundingClientRect().top - node!.getBoundingClientRect().top },
      }),
      // A hold that waits for its change runs its time from the pass that has it placed (`holdDrawn`).
      until: this.clock.now() + (wait?.drawn ? Math.max(HOLD_WAIT_MS, span) : span),
      span,
      ...(wait?.drawn && { drawn: wait.drawn }),
      ...(wait?.find && { find: wait.find }),
      // Only a view that is at the end: one a held row already keeps above it follows nothing.
      below:
        this.pinned &&
        current.layout.totalHeight - current.input.viewHeight - this.offset <= FOLLOW_BOTTOM_DEADBAND_PX &&
        next < count
          ? { id: rows[next]!.id, index: next, span: geometry.topAt(next) - geometry.topAt(index) }
          : undefined,
    };
    // A line that goes elsewhere than it is drawn is put there before the frame paints.
    if (Math.abs(under) >= 0.5) {
      this.unread.add(id);
      this.flushSoon();
    }
    this.endHoldIn(this.hold.until - this.clock.now());
  }

  /// The hold ends in `ms` also when nothing else runs a pass: the mode and Jump to latest settle then.
  private endHoldIn(ms: number) {
    this.clock.cancelTimer(this.holdTimer);
    this.holdTimer = this.clock.timer(() => {
      this.holdTimer = undefined;
      if (!this.hold) return;
      this.hold.until = 0;
      this.pass(undefined, false);
    }, ms);
  }

  /// A hold that waits for the reader's change (`HoldWait.drawn`): once it is drawn, and its row read
  /// and placed by this pass, the hold lasts its own time from now.
  private holdDrawn(hold: Hold) {
    if (!hold.drawn?.()) return;
    hold.drawn = undefined;
    const now = this.clock.now();
    hold.until = Math.min(hold.until, now + hold.span);
    this.endHoldIn(hold.until - now);
  }

  /// Puts the point `within` px under row `id`'s top at `under` px under the view's top, and stops
  /// following. The row holds that place as rows above it are measured. With `glide` the view glides
  /// there, and the landing moves with the row. `stays`: a row the content's top keeps short of that
  /// place stays where it lands when rows come above it later (a page of older history), instead of
  /// going on to the place: a jump that moves nothing after it lands.
  scrollToRow(id: string, under = 0, within = 0, glide?: ListGlide, stays = false) {
    const current = this.current;
    if (!current || current.input.viewHeight <= 0) return false;
    const index = indexOfId(current.input.rows, id, this.window.first);
    if (index < 0) return false;
    const from = this.offset;
    this.asked += 1;
    this.aim = undefined;
    this.hold = undefined;
    this.unheard();
    this.pinned = false;
    this.delta = 0;
    this.lost = undefined;
    // A cut leaves the room a landing took; a glide starts where the view is.
    if (!glide) this.lead = 0;
    this.anchor = this.anchorFor(current, id, index, under, within, stays);
    this.holdFling();
    this.land(from, glide);
    return true;
  }

  /// The anchor that puts the point `within` px under row `index`'s top at `under` px under the
  /// view's top in `frame`. `stays`: at most as far as the content's top lets the view go.
  private anchorFor(frame: ListFrame, id: string, index: number, under: number, within: number, stays: boolean) {
    const above = frame.room.above;
    const { geometry } = frame.layout;
    const offset = within - under - above;
    const landing = stays && index < geometry.count;
    // The landing goes into the room held above the loaded rows as far as it needs, at most `under` px:
    // the row is at or under the rows' top. Past the room's own top it is short of its place.
    const room = this.olderTrack.dragged === undefined ? frame.older.room : 0;
    const need = landing ? Math.max(0, Math.min(room, room - (geometry.topAt(index) + above + offset))) : 0;
    // A lead the view is in now is kept: a glide from there starts where the view is.
    this.lead = Math.max(this.lead, need);
    // The least offset is the content's top, or the loaded rows' top (less the lead) while room is held above them.
    const top = landing ? this.floorOf(frame) - (geometry.topAt(index) + above) : -Infinity;
    const anchor = { id, index, offset: Math.max(offset, top) };
    this.leadAnchor = need > 0 ? anchor : undefined;
    return anchor;
  }

  /// `scrollToRow` for a row the rows do not hold yet, asked for while the commit that draws it is
  /// under way or its page is on the way (a jump to history just read): the commit that hands over
  /// a frame with the row puts the view there, before that frame paints, and the row stays where it
  /// lands (`scrollToRow`'s `stays`). Until then the view stays as it is. Another jump or the
  /// reader's next input drops it. False with no view to place.
  aimRow(id: string, under = 0, within = 0): boolean {
    const current = this.current;
    if (!current || current.input.viewHeight <= 0) return false;
    this.asked += 1;
    this.aim = { id, under, within, wanted: this.untilInput() };
    return true;
  }

  // ---- Glides -------------------------------------------------------------------------------

  /// The mode was just set to a new place: the view goes there from `from`, at once or on `motion`.
  /// A glide's first pass puts the view at most the glide's reach from the place, with the rows there
  /// rendered before the frame paints, and each later frame eases the rest.
  private land(from: number, glide: ListGlide | undefined) {
    this.dropGlide();
    this.stopped = undefined;
    // The view goes elsewhere: the rows it had mounted before they were let go are not grown back to.
    if (!this.released) this.back = undefined;
    const current = this.current;
    if (!current) return;
    const { input, layout, room } = current;
    // With the rows let go no frame paints: the view cuts there.
    const motion = this.released ? undefined : glide;
    const reach = motion ? Math.max(0, motion.viewports * input.viewHeight) : 0;
    const gap = Math.max(-reach, Math.min(reach, from - this.targetTop(layout, input, room, this.floorOf(current))));
    const ms = motion && Math.abs(gap) >= 1 ? motion.ms(Math.abs(gap)) : 0;
    if (motion && ms > 0) {
      this.glide = { gap, left: 1, start: this.clock.now(), ms, curve: motion.curve };
      this.glideFrame = this.clock.frame(this.glideStep);
      // A rest still waiting from the reader's last scroll would report a place on the way.
      this.clock.cancelTimer(this.restTimer);
      this.restTimer = undefined;
    }
    this.landed = this.glide ? undefined : this.clock.now();
    this.pass(undefined, false, this.glide !== undefined);
    // The rows at the new place render now, in the task that asked (a click, a key, a commit), not
    // in the next frame's callbacks: there the mount came on top of that frame's own work, and a
    // jump's first frame ran past its 16.7 ms (bench/thread-rail-jump.bench.ts, loaded click).
    if (this.publishFrame !== undefined) this.publish();
    if (!this.glide) this.rest();
  }

  /// One frame of a glide: the share of the way that is left, then a pass that writes the offset.
  private readonly glideStep = () => {
    this.glideFrame = undefined;
    const glide = this.glide;
    if (!glide || !this.current) return;
    const progress = Math.min(1, Math.max(0, (this.clock.now() - glide.start) / glide.ms));
    glide.left = 1 - bezierAt(glide.curve, progress);
    const landed = progress >= 1;
    if (landed) this.glide = undefined;
    else this.glideFrame = this.clock.frame(this.glideStep);
    // The window's growth due in this frame joins the step (`growSoon`): the frame renders once, with
    // the rows of the place the step puts the view. Apart, the growth rendered the place before it,
    // and a step past those rows rendered the frame again.
    const grows = this.growFrame !== undefined;
    if (this.growFrame !== undefined) {
      this.clock.cancelFrame(this.growFrame);
      this.growFrame = undefined;
      this.stepped = false;
      this.guardFrames();
    }
    this.growing = grows;
    try {
      this.pass(undefined, false);
    } finally {
      this.growing = false;
    }
    if (landed) this.rest();
  };

  /// Forgets a glide: the mode it was going to stands.
  private dropGlide() {
    if (this.glideFrame !== undefined) this.clock.cancelFrame(this.glideFrame);
    this.glideFrame = undefined;
    this.glide = undefined;
    this.glideAt = undefined;
  }

  /// Ends a glide where the view is now (the reader's input, a row they open): that place is theirs.
  private stopGlide() {
    const current = this.current;
    if (!this.glide || !current) return;
    // The view stays at the whole px the glide was drawn at (`write`). The glide's own place is
    // kept for the input that stopped it: a wheel's next notch adds to the way from there (`moveBy`).
    this.stopped = this.glideAt === undefined ? undefined : { at: this.glideAt, drawn: this.expected };
    this.dropGlide();
    const total = current.layout.totalHeight + this.shift;
    this.settleMode(this.expected, Math.max(0, total - current.input.viewHeight));
  }

  // ---- The pass -----------------------------------------------------------------------------

  private startChat() {
    this.heights.clear();
    this.olderTrack.reset();
    this.lead = 0;
    this.leadAnchor = undefined;
    this.roomStale = false;
    this.current = undefined;
    this.followBy("session", true);
    this.slack = undefined;
    this.clock.cancelTimer(this.slackTimer);
    this.anchor = undefined;
    this.lost = undefined;
    this.hold = undefined;
    this.aim = undefined;
    this.dropGlide();
    this.byHand = false;
    this.delta = 0;
    this.movedAt = undefined;
    this.shift = 0;
    this.behind = false;
    this.unsure = true;
    // Rows that stay mounted across the change (a new chat taking its session) are read again.
    for (const id of this.mounted.keys()) this.unread.add(id);
    this.unheard();
    this.older.reset();
    this.clock.cancelTimer(this.newerAsk.again);
    this.newerAsk = { busy: false };
    this.newer = undefined;
    this.shed = {};
    this.tail = undefined;
    this.tailStale = false;
    this.stack = undefined;
    this.clock.cancelTimer(this.tailTimer);
    this.tailTimer = undefined;
    this.clock.cancelTimer(this.stackTimer);
    this.stackTimer = undefined;
    this.footed = false;
    this.opened = false;
    this.sweepAt = SWEEP_MIN;
    this.rested = "";
    this.clock.cancelTimer(this.restTimer);
    this.restTimer = undefined;
    this.clock.cancelTimer(this.holdTimer);
    this.window = { first: 0, last: 0 };
    // Row ids are a chat's own: a row kept for the last chat's selection is none of this one's.
    this.kept = [];
    this.back = undefined;
  }

  /// The rows are let go (`ListInput.released`): none is mounted from this commit on. The view rests
  /// where the mode puts it, with no glide and no lead: no frame paints.
  private letGo() {
    this.released = true;
    this.returning = undefined;
    const first = this.current?.input.rows[this.window.first];
    this.back = first && this.window.last > this.window.first ? { id: first.id, window: this.window } : undefined;
    this.dropGlide();
    this.delta = 0;
  }

  /// The rows are back: `frame` mounts the ones its view needs, this commit's pass places them and
  /// writes the offset whatever the scroller holds (`unsure`, from the passes that wrote nothing), and
  /// the window grows once that frame has painted.
  private takeBack(frame: ListFrame) {
    this.released = false;
    // The rows mounted before, where they are now: grown back to only around this view. A view that
    // went elsewhere meanwhile (a reply that streamed in under a view that follows) starts anew.
    const back = this.back;
    const at = back ? indexOfId(frame.input.rows, back.id, back.window.first) : -1;
    const last = back ? at + back.window.last - back.window.first : -1;
    this.back =
      back && at >= 0 && at < frame.window.last && last > frame.window.first
        ? { id: back.id, window: { first: at, last } }
        : undefined;
    this.window = frame.window;
    const returning = (this.returning = {});
    this.clock.frame(() => {
      this.clock.timer(() => {
        // Let go again since, or another return: that one's own wait.
        if (this.returning !== returning) return;
        this.returning = undefined;
        this.growSoon();
      }, 0);
    });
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
    const key = place === null ? "" : placeKey(place);
    if (key === this.rested) return;
    this.rested = key;
    this.events.rested?.(place);
  }

  private restSoon() {
    this.clock.cancelTimer(this.restTimer);
    this.restTimer = this.clock.timer(() => {
      this.restTimer = undefined;
      this.rest();
    }, REST_MS);
  }

  /// The place the view rests at is still to be told (`rested`): a reload now would open the chat
  /// at the place told before.
  get placeDue(): boolean {
    return this.restTimer !== undefined;
  }

  private heightAt(input: ListInput, known: boolean) {
    if (!known) return () => undefined;
    const { rows, width, sessionId, look } = input;
    return (index: number) => {
      const id = rows[index]!.id;
      const measure = this.heights.get(id);
      if (!measure) return undefined;
      if (this.mounted.has(id)) return measure.height;
      return measureHolds(measure, rows, index, width, sessionId, look) ? measure.height : undefined;
    };
  }

  private frameFor(input: ListInput, placement: Placement, known: boolean): ListFrame {
    const bare = roomAround(placement.layout, input);
    const atFoot = (input.restsAtFoot ?? input.loadsOlder) || (known && this.footed);
    // What a running turn's rows gave back stays as room under them: a short chat keeps its seat too.
    const tail = known && this.opened ? this.tailFor(input, placement) : undefined;
    // What of the stack lies over the rows' foot is no room, and a part of it that left keeps its room.
    const stack = this.stackFor(input, placement, known);
    const held = (tail?.hold ?? 0) - stack.over;
    const seat = held !== 0 ? { above: bare.above, below: bare.below + held } : bare;
    const foot = footOrigin(placement.layout.totalHeight, seat, input.viewHeight, atFoot);
    const older = this.olderFor(input, placement, known, seat);
    const origin = Math.max(older.room, foot);
    const placed = placedWithOrigin(placement.layout, origin);
    // Rows the client let go of under the view leave their height as room: the content keeps its
    // height, so the scrollbar's thumb does not jump at each shed and each page read forward.
    const newer = newerReserve(known ? this.newer : undefined, {
      sessionId: input.sessionId,
      height: placed.totalHeight,
      canLoadNewer: input.loadsNewer === true,
    });
    const around = roomAround(placed, input);
    const more = newer.room + held;
    const room = more !== 0 ? { ...around, below: around.below + more } : around;
    // The scrollbar's thumb in the reader's hand keeps its range: the content is as high as it was
    // when the drag began (listOlderRoom.ts).
    const dragged = known ? this.olderTrack.dragged : undefined;
    const total = dragged ?? contentHeight(placed.totalHeight, room);
    const layout = { ...placed, totalHeight: total };
    const max = Math.max(0, total - input.viewHeight);
    // A chat that has drawn no row yet is planned as it opens: at its kept place, else at its end.
    const seated = known && this.opened;
    const opening = seated ? undefined : this.opening(input, room);
    const opened = opening && topFor(layout.geometry, input.rows, opening);
    const top = seated
      ? this.targetTop(layout, input, room, dragged === undefined ? this.floorIn(older) : 0)
      : opened === undefined
        ? max
        : Math.min(max, Math.max(0, opened + room.above));
    // The rows mounted now and the ones this view needs at once: the window's growth is the passes' (`after`).
    // Rows let go mount none, and the frame that brings them back starts at the view, as a chat's open does.
    const window = input.released
      ? NO_ROWS
      : windowFor(
          placed.geometry,
          top - room.above,
          input.viewHeight,
          known && !this.released ? this.window : undefined,
          this.delta,
          0,
        );
    const pinned = seated ? this.pinned : !opening;
    const before = known ? this.drawn : undefined;
    return {
      input,
      placement,
      room,
      newer,
      tail,
      older,
      stack,
      origin,
      foot,
      layout,
      window,
      // Another chat's frame, planned before the commit that starts it: it keeps none of this one's rows.
      // Rows let go keep none mounted, also not a row kept outside the window (`keep`).
      ranges: this.rangesFor(
        window,
        input.rows,
        placed.geometry.count,
        before,
        // The row that holds the view is mounted until it is read once (listHeldRow.ts).
        input.released
          ? []
          : withHeldRow(
              known ? this.kept : [],
              seated ? (this.hold?.anchor ?? (this.pinned ? undefined : this.anchor)) : opening,
              (id) => known && this.heights.has(id),
            ),
      ),
      scrollTop: top,
      pinned,
      behind: this.behindAt(pinned, total - input.viewHeight - top, known ? this.behind : false),
      basis: this.passes,
    };
  }

  /// The room above `input`'s rows for older history not loaded yet (listOlderRoom.ts). Reads only.
  private olderFor(input: ListInput, placement: Placement, known: boolean, seat: ListRoom): OlderRoom {
    const before = known ? this.current : undefined;
    const { geometry, totalHeight } = placement.layout;
    const content = contentHeight(totalHeight, seat);
    // Where the view's top lies under the content's top with no room above it: at the reader's row, else at the end.
    const anchor = known && this.opened && !this.pinned ? this.anchor : undefined;
    const at = anchor && topFor(geometry, input.rows, { ...anchor });
    return olderRoom(known ? this.olderTrack.held : undefined, {
      sessionId: input.sessionId,
      rows: input.rows,
      geometry,
      rowsHeight: totalHeight,
      loadsOlder: input.loadsOlder,
      loadsNewer: input.loadsNewer === true,
      earlier: input.earlier,
      promptCount: input.promptCount,
      before: before && { rows: before.input.rows, geometry: before.placement.layout.geometry },
      rose: this.olderTrack.rose,
      dragging: known && this.olderTrack.dragged !== undefined,
      viewHeight: input.viewHeight,
      content,
      under: at === undefined ? content - input.viewHeight : at + seat.above,
    });
  }

  /// The reader's scroll stopped at the loaded rows' top, against the room held for older history:
  /// any next step up enters the room, and a step with no input before it (a thumb moved on after a
  /// pause, a scroll a frame callback wrote) was painted there with no row until its scroll event.
  /// The guard reads on for `ROOM_GUARD_MS` after their last move
  /// (test/transcript-scroll-no-blank.test.ts "drag"). Only at the rows' top itself: a view that
  /// rests lower holds rows over it, and a guard kept there ran through every jump near the top.
  private atRoom(): boolean {
    const current = this.current;
    if (!current || this.hidden || this.released || !this.movedWithin(ROOM_GUARD_MS)) return false;
    const room = current.older.room;
    return room > 0 && this.offset - room < 0.5;
  }

  /// The least offset the view takes in `frame`: the loaded rows' top while room is held above them
  /// (the reader stops there until a page lands), and 0 while the scrollbar's thumb is in their hand.
  private floorOf(frame: ListFrame): number {
    return this.olderTrack.dragged === undefined ? this.floorIn(frame.older) : 0;
  }

  /// The loaded rows' top in a frame with room `older` above them, less what a jump's landing took of
  /// that room (`lead`).
  private floorIn(older: OlderRoom): number {
    return Math.max(0, older.room - this.lead);
  }

  /// Takes back what of `lead` is not in use in `frame`: more than the view is in the room now, and
  /// more than the landing still needs with the rows as they are. `byReader`: the reader moved the
  /// view, so it is no landing's any more. Not during a glide: it passes through the room's edge.
  private trimLead(frame: ListFrame, byReader = false) {
    if (byReader) this.leadAnchor = undefined;
    const anchor = this.leadAnchor !== undefined && this.leadAnchor === this.anchor ? this.anchor : undefined;
    if (!anchor) this.leadAnchor = undefined;
    if (this.lead <= 0 && !anchor) return;
    const room = frame.older.room;
    const top = anchor && topFor(frame.layout.geometry, frame.input.rows, anchor);
    const need = top === undefined ? 0 : Math.max(0, Math.min(room, room - (top + frame.room.above)));
    this.lead = Math.max(need, Math.min(this.lead, Math.max(0, room - this.offset)));
  }

  /// The scrollbar's thumb is in the reader's hand, or not (listOlderRoom.ts). In their hand the view
  /// is theirs, also at the end: it stops following, as on the shipped list.
  private thumb(dragging: boolean) {
    const current = this.current;
    if (!this.olderTrack.drag(dragging, current?.layout.totalHeight)) return;
    this.roomStale = true;
    // The thumb owns the view, also in the room: where it lets go is no landing's place.
    this.lead = 0;
    this.leadAnchor = undefined;
    if (!current) return;
    if (!dragging) return this.pass(undefined, false);
    if (!this.pinned) return;
    this.pinned = false;
    this.slack = undefined;
    this.anchor = anchorAt(current.layout.geometry, current.input.rows, this.offset - current.room.above);
  }

  /// The room a running turn's rows gave back, for rows placed as `placement` (listTailRoom.ts): the
  /// last pass's room, and what the rows gave or filled since the frame it left. Reads only.
  private tailFor(input: ListInput, placement: Placement): TailRoom | undefined {
    const before = this.current;
    // The gap the layout keeps under the last row counts with the rows: it changes with what ends them.
    // Both ends are read for the stack as it is now: a stack that comes over the view (measured after a
    // chat's first frame) or goes into the page's flow changes which gap is kept, and no row gave that back.
    const gap = (layout: PlacedLayout) => (input.dockSpace > 0 ? layout.restBand : layout.tailGap) ?? 0;
    return tailRoomFor(
      this.tail,
      before && {
        rows: before.input.rows,
        geometry: before.placement.layout.geometry,
        end: before.placement.layout.totalHeight + gap(before.placement.layout),
        viewTop: this.offset - before.room.above - before.origin,
      },
      {
        rows: input.rows,
        geometry: placement.layout.geometry,
        end: placement.layout.totalHeight + gap(placement.layout),
        follows: this.pinned,
        // Rows let go draw nothing: what changes in them is seen by no reader.
        running: input.running === true && input.released !== true,
      },
    );
  }

  /// Takes back the room a running turn's rows gave: the next pass places the end without it.
  private dropTailRoom() {
    this.clock.cancelTimer(this.tailTimer);
    this.tailTimer = undefined;
    if (!this.tail || this.tail.hold <= 0) return;
    this.tail = { prompt: this.tail.prompt, hold: 0 };
    this.tailStale = true;
  }

  /// The room held goes once the view is still for `TAIL_ROOM_QUIET_MS`: each pass that moved the rows
  /// or the room starts the wait anew. `before`: the frame the pass started from.
  private tailSoon(before: ListFrame | undefined, current: ListFrame) {
    const held = (current.tail?.hold ?? 0) + current.stack.blank;
    if (held <= 0.5 || !this.pinned) {
      this.clock.cancelTimer(this.tailTimer);
      this.tailTimer = undefined;
      return;
    }
    const still =
      before !== undefined &&
      before.placement === current.placement &&
      before.room.below === current.room.below &&
      before.input.dockSpace === current.input.dockSpace &&
      before.input.viewHeight === current.input.viewHeight;
    if (still && this.tailTimer !== undefined) return;
    this.clock.cancelTimer(this.tailTimer);
    this.tailTimer = this.clock.timer(() => {
      this.tailTimer = undefined;
      this.giveTailRoomBack();
    }, TAIL_ROOM_QUIET_MS);
  }

  /// The still view's timer: the room held goes, the rows come down to rest over the room that is
  /// theirs, and the watchers hear how far (the motion that plays them there is not the engine's).
  private giveTailRoomBack() {
    const node = this.scroller;
    const current = this.current;
    if (!node || !current || !this.pinned || this.released || this.hidden) return;
    // The reader's hand is on the view, or a glide is on its way: the wait starts anew.
    if (this.glide || userScrollIntent(node).isHeld()) return this.tailSoon(undefined, current);
    const before = current.origin - this.offset;
    this.dropTailRoom();
    this.giveStackBlank();
    if (!this.tailStale) return;
    this.pass(undefined, false);
    const dropped = (this.current?.origin ?? current.origin) - this.offset - before;
    if (Math.abs(dropped) >= 0.5) for (const watcher of this.roomWatchers) watcher(dropped);
  }

  // ---- The bottom stack's part of the room (listStackRoom.ts) ----------------------------------

  /// The stack's parts as `input` gives them.
  private stackParts(input: ListInput): StackParts {
    return {
      space: input.dockSpace,
      tray: input.dockTray ?? 0,
      notice: input.dockNotice ?? 0,
      copy: input.copyDock ?? 0,
      card: input.dockCard ?? 0,
      queued: input.queued,
    };
  }

  /// What the room keeps apart from the stack's reach, for rows placed as `placement`: what the room
  /// took as of the last pass, and what the stack and the rows did since the frame it left. Reads only.
  private stackFor(input: ListInput, placement: Placement, known: boolean): StackRoom {
    const before = known ? this.current : undefined;
    // A chat that has drawn no row yet follows the end unless it opens at a kept place.
    const follows =
      known && this.opened ? this.pinned : !(input.openAt && indexOfId(input.rows, input.openAt.rowId, 0) >= 0);
    const last = input.rows.at(-1);
    // Only the rows the reader sees count as grown: a page of older rows over the view moves none.
    const rowsGrew =
      before && before.placement !== placement
        ? grewInView(
            {
              rows: before.input.rows,
              geometry: before.placement.layout.geometry,
              end: before.placement.layout.totalHeight,
              viewTop: this.offset - before.room.above - before.origin,
            },
            { rows: input.rows, geometry: placement.layout.geometry, end: placement.layout.totalHeight },
          )
        : 0;
    return stackRoomFor(known ? this.stack : undefined, this.stackParts(input), {
      follows,
      running: input.running === true,
      lineLast: last !== undefined && isLiveLine(last),
      rowsGrew,
      restExtra: input.restExtra,
      now: this.clock.now(),
      sends: input.sends ?? 0,
      promptCame: before !== undefined && before.input.rows !== input.rows && promptCame(before.input.rows, input.rows),
      landed: (id) => promptLanded(input.rows, id),
      withdrawn: (id) => input.queueWithdrawn?.includes(id) === true,
    });
  }

  /// The room kept for a sent prompt's row goes when its wait ends (`StackRoom.until`): a pass then,
  /// with no other change to make one. The rows come down to rest over the room that is theirs, and
  /// the watchers hear how far, as for the room a still view gives back (`giveTailRoomBack`).
  private stackSoon(current: ListFrame) {
    if (this.stackTimer !== undefined) this.clock.cancelTimer(this.stackTimer);
    this.stackTimer = undefined;
    const until = current.stack.until;
    if (until === undefined) return;
    this.stackTimer = this.clock.timer(
      () => {
        this.stackTimer = undefined;
        const now = this.current;
        // A view out of sight keeps its frame: the pass that shows it reads the time itself.
        if (!this.scroller || !now || this.released || this.hidden) return;
        const before = now.origin - this.offset;
        this.tailStale = true;
        this.passes += 1;
        this.pass(undefined, false);
        const dropped = (this.current?.origin ?? now.origin) - this.offset - before;
        if (this.pinned && Math.abs(dropped) >= 0.5) for (const watcher of this.roomWatchers) watcher(dropped);
      },
      Math.max(0, until - this.clock.now()),
    );
  }

  /// What the room has taken of the stack is `next` from now: the next pass makes its frame anew, and
  /// a frame planned before this one is planned again.
  private stackChanged(next: StackBase) {
    if (next === this.stack) return;
    this.stack = next;
    this.tailStale = true;
    this.passes += 1;
  }

  /// Jump to latest: the room takes all of the stack. Nothing lies over the rows' foot at the end the
  /// reader asks for, and no blank room is held under it.
  private takeStackRoom() {
    if (this.current && this.stack) this.stackChanged(stackTaken(this.stack, this.stackParts(this.current.input)));
  }

  /// The still view's timer: the blank room held for a tray line or a notice that left goes.
  private giveStackBlank() {
    if (this.current && this.stack) this.stackChanged(stackBlankGiven(this.stack, this.stackParts(this.current.input)));
  }

  /// The reader's wheel down at the end, over a tray list they opened on the rows' foot: the room
  /// takes the list now, under the view, and the wheel scrolls into it. The view stops following where
  /// it is, and follows again at the end. So the rows under the list are a scroll away.
  private giveTrayRoom(wheel: WheelEvent) {
    const current = this.current;
    if (!(wheel.deltaY > 0) || !this.pinned || !current || current.stack.opened <= 0.5 || this.released) return;
    this.pinned = false;
    this.anchor = anchorAt(current.layout.geometry, current.input.rows, this.offset - current.room.above);
    // A view that does not follow keeps its room as it was: the tray is taken into it here.
    if (this.stack) this.stackChanged(stackTrayGiven(this.stack, this.stackParts(current.input)));
    this.tailStale = true;
    this.passes += 1;
    this.pass(undefined, false, true);
    // The scroll may never come (a scroller inside a row took the tick): a view that did not move by
    // then follows again, at the end the room now has (as `heard` does for a tick up).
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

  /// The reader opened or folded something in the running tray (`on`), or that click changed nothing
  /// after all (off): what it opens lies over the rows' foot until the rows move anyway.
  trayToggled(on: boolean) {
    const stack = this.stack;
    const current = this.current;
    if (!stack || !current || stack.toggled === on) return;
    // A toggle the room still holds something of stays: its fold is under way.
    if (!on && Math.abs(this.stackParts(current.input).tray - stack.tray) >= 0.5) return;
    this.stackChanged(stackToggled(stack, on));
  }

  /// The rows to mount: the window, and each kept row outside it as a range of its own, in row order.
  /// The same array as `before`'s while nothing changed, so the row frames are not drawn again.
  private rangesFor(
    window: RowWindow,
    rows: readonly AcpmuxRow[],
    count: number,
    before: ListFrame | undefined,
    keeps: readonly Kept[],
  ): readonly RowWindow[] {
    const ranges = [window];
    for (const kept of keeps) {
      const index = indexOfId(rows, kept.id, kept.index);
      if (index < 0 || index >= count) continue;
      kept.index = index;
      if (index >= window.first && index < window.last) continue;
      if (!ranges.some((range) => range.first === index)) ranges.push({ first: index, last: index + 1 });
    }
    ranges.sort((a, b) => a.first - b.first);
    const old = before?.ranges;
    if (old && old.length === ranges.length && ranges.every((range, at) => sameRange(range, old[at]!))) return old;
    return ranges;
  }

  private behindAt(pinned: boolean, below: number, before: boolean) {
    if (pinned || below <= FOLLOW_BOTTOM_DEADBAND_PX) return false;
    return below > BEHIND_DISTANCE ? true : before;
  }

  /// Where the view's top goes: the held row, the end while pinned, else the anchor row. A glide in
  /// flight is still on its way there.
  private targetTop(layout: PlacedLayout, input: ListInput, room: ListRoom, floor = 0): number {
    const max = Math.max(0, layout.totalHeight - input.viewHeight);
    // A followed view rests where the reader's nudge left it, while the end is where it was then.
    const slack = this.slack && Math.abs(this.slack.max - max) < 0.01 ? this.slack.by : 0;
    const here = Math.min(max, Math.max(floor, this.offset));
    // A press holds a followed view where it is (listPress.ts): the reply streams on under it.
    const stay = !this.pinned || this.pressHolds() ? here : Math.max(0, max - slack);
    if (this.holdFollows(layout, input.rows)) return max;
    const anchor = this.hold?.anchor ?? (this.pinned ? undefined : this.anchor);
    const top = anchor && topFor(layout.geometry, input.rows, anchor);
    const glide = this.glide;
    if (glide && (this.pinned || top !== undefined))
      return Math.min(max, Math.max(floor, (top === undefined ? max : top + room.above) + glide.gap * glide.left));
    return top === undefined ? stay : Math.min(max, Math.max(floor, top + room.above));
  }

  /// Whether a press holds the followed view still now (listPress.ts). Reads only.
  private pressHolds(): boolean {
    return this.scroller !== null && this.press.holds(this.scroller);
  }

  /// Sets whether the view follows; `path` names what turns it on, for the follow trace.
  private followBy(path: string, follows: boolean) {
    this.why = path;
    this.pinned = follows;
    this.why = undefined;
  }

  /// An explicit move to the latest row: the view follows through a press's hold, until the next input.
  private followThrough() {
    if (this.scroller) this.press.follow(this.scroller);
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
  private keepAnchors(before: ListFrame, input: ListInput) {
    const { rows } = input;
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
    if (this.pinned) return;
    if (this.lost) return this.findLost(input);
    if (!anchor) return;
    const index = indexOfId(rows, anchor.id, anchor.index);
    if (index >= 0) anchor.index = index;
    // The row a glide was going to left: the view stays where the glide is.
    else if (this.glide) this.stopGlide();
    else {
      this.anchor = neighbourAnchor(before, rows, anchor);
      // The rows went from the top and none near the reader's is left: their place is kept. Not for a
      // page the reader jumped to (`loadsNewer`): they asked to leave.
      const old = before.input.rows;
      if (!this.anchor && !input.loadsNewer && old.length > 0 && rows[0]?.id !== old[0]!.id) {
        this.lost = { ...anchor };
        this.findLost(input);
      }
    }
  }

  /// Puts the view back at the place the reader lost (`lost`) when its row is among the rows again.
  /// Until then the view rests at the oldest row, never at the end: older history is asked for from
  /// there, page after page, until the row is back. History that is whole cannot bring it back.
  private findLost(input: ListInput) {
    const { rows } = input;
    const lost = this.lost;
    if (!lost) return;
    const index = indexOfId(rows, lost.id, lost.index);
    if (index >= 0) {
      this.anchor = { ...lost, index };
      this.lost = undefined;
      return;
    }
    if (!input.loadsOlder) this.lost = undefined;
    this.anchor = rows.length > 0 ? { id: rows[0]!.id, index: 0, offset: 0 } : undefined;
  }

  /// A size report of mounted rows, or of the scroller itself.
  private observed(entries: readonly { target: Element; contentRect?: { height: number } }[]) {
    if (!this.drawn) return;
    let guarded = false;
    let others = 0;
    for (const entry of entries) {
      if (this.frames.watches(entry.target)) {
        guarded = true;
        continue;
      }
      others += 1;
      if (entry.target === this.scroller) {
        this.hidden = (entry.contentRect?.height ?? 0) <= 0;
        this.unsure = true;
        continue;
      }
      const id = (entry.target as HTMLElement).dataset?.rowId;
      if (id !== undefined && this.mounted.get(id)?.node === entry.target) this.unread.add(id);
    }
    // The frame guard's report (listFrameGuard.ts): the offset is read first, as a scroll event reads
    // it, so a step the reader made in this frame is rendered in it. The rows' pass after it joins
    // that render: left to the next frame, it rendered once more for nothing.
    const before = this.revision;
    if (guarded) this.frames.reported();
    if (others === 0) return;
    // Layout is done when an observer reports: the offset reads for nothing.
    this.pass(undefined, true, this.revision !== before);
  }

  /// The scroller's offset, read. A value the engine did not write is the reader's move, except the
  /// browser's own clamp after the content got shorter. Returns whether the reader moved the view.
  private readOffset(node: HTMLElement): boolean {
    if (this.hidden || this.unsure) return false;
    const top = node.scrollTop;
    // An offset that is no number is no reader's move.
    if (!Number.isFinite(top)) return false;
    const off = Math.abs(top - this.expected);
    // A whole px from the engine's write: the reader's step of one px while their input holds (a slow
    // trackpad, the last px of a wheel's eased scroll). Read as the write's own, the reader's place
    // stayed a px from the row drawn there, and the next write (a page above, the place found again
    // after a reconnect) moved that row by the px. Nearer, or with no input, it is the write's own.
    // So is the px in a chat too tall for the scroller to hold each one (`EACH_PX_MAX`): read as a
    // step, a glide to the end stopped at its first odd offset and the view no longer followed.
    const step =
      off > OWN_WRITE - 0.01 && off <= OWN_WRITE && this.expected < EACH_PX_MAX && userScrollIntent(node).isHeld();
    if (off <= OWN_WRITE && !step) return false;
    const view = node.clientHeight;
    // A scroller with no box reads 0 before its size report says so: no reader moved it.
    if (view <= 0) {
      this.hidden = true;
      this.unsure = true;
      return false;
    }
    // A DOM without layout reports no content height: the engine's own is the content then.
    const content = node.scrollHeight || (this.current ? this.current.layout.totalHeight + this.shift : 0);
    const max = Math.max(0, content - view);
    // A px short of the write at the scroller's end is the browser's clamp of that write, not a step.
    if (step && top < this.expected && top >= max - 0.01) return false;
    if (this.expected > max + OWN_WRITE && Math.abs(top - max) <= OWN_WRITE) {
      this.expected = top;
      return false;
    }
    this.delta = top - this.expected;
    this.older.scrolled(this.delta);
    if (this.delta < 0 && !this.pinned) this.olderTrack.scrolledUp(-this.delta);
    // Short rows near their top give the room above them up (listOlderRoom.ts): the next pass looks.
    if (this.current && mayGiveRoom(this.current.older, this.current.layout.totalHeight, view)) this.roomStale = true;
    this.movedAt = this.clock.now();
    this.expected = top;
    this.hold = undefined;
    this.aim = undefined;
    this.dropGlide();
    this.unheard();
    if (userScrollIntent(node).scrolledByHand()) this.byHand = true;
    const followed = this.pinned;
    // A press holds a followed view over the end the reply reached since: a move down from there (a
    // selection drawn past the view's foot) is no leave. Following is the reader's intent, not how
    // near the end the view is.
    const kept = followed && this.delta >= 0 && this.pressHolds();
    this.why = "reader-scroll";
    // Only the reader's own scroll down brings following back at the end. A press, a sideways wheel,
    // a wheel a scroller inside a row takes or a key up holds their input too, and an offset that
    // lands at the end inside that hold (a layout change) is not theirs: they stay where they are
    // (the shipped list's `readerDown`, test/support/transcriptScrolledUpStays.ts).
    this.settleMode(top, max, kept, this.trace.wentDown(this.clock.now(), USER_SCROLL_INTENT_MS));
    this.why = undefined;
    this.trace.scrolled(followed, this.pinned, {
      top,
      previous: top - this.delta,
      latest: max,
      scrollHeight: content,
      clientHeight: view,
    });
    // The reader's own scroll that reaches the end follows through a press's hold.
    if (!followed && this.pinned) this.followThrough();
    if (followed && this.pinned && this.delta < 0) this.keepNudge(max - top);
    this.restSoon();
    return true;
  }

  /// The mode and the anchor for a view the reader left at `top`, of a scroller that ends at `max`.
  /// `kept`: the view follows whatever its place (a press's hold, `readOffset`). `down`: a move down
  /// that reaches the end follows again.
  private settleMode(top: number, max: number, kept = false, down = true) {
    const current = this.current;
    if (!current) return;
    // A reader on the way up who left the end (`heard`) stays where they are, also inside the end's
    // dead band: slow steps of a few px each are not pulled back to the end. A view that still
    // follows, and a move down, follow there.
    this.pinned = kept || (top >= max - FOLLOW_BOTTOM_DEADBAND_PX && (this.pinned || (this.delta >= 0 && down)));
    this.slack = undefined;
    this.lost = undefined;
    // A step into the room above the loaded rows is given back and stays so: the view's place is the
    // loaded top. A pointer held on the scroller keeps its place for the page to bring into reach.
    const pressed = this.scroller !== null && userScrollIntent(this.scroller).isPressed();
    const at = pressed ? top - this.shift : Math.max(top - this.shift, this.floorOf(current));
    this.anchor = this.pinned
      ? undefined
      : anchorAt(current.layout.geometry, current.input.rows, at - current.room.above);
  }

  /// A followed view the reader nudged `by` px up inside the end's dead band rests where they put it.
  /// Written back to the end at once, each slow step up was undone before the next one came, and a
  /// reader on the way up never left the end. It goes back to the end when the end moves (a row
  /// arrives or grows), or when the reader's hand has been still for as long as an input holds.
  private keepNudge(by: number) {
    const current = this.current;
    if (!current || by <= 0) return;
    this.slack = { by, max: Math.max(0, current.layout.totalHeight - current.input.viewHeight) };
    this.clock.cancelTimer(this.slackTimer);
    this.slackTimer = this.clock.timer(() => {
      this.slackTimer = undefined;
      if (!this.slack) return;
      this.slack = undefined;
      this.nudge.up = 0;
      this.pass(undefined, false);
    }, USER_SCROLL_INTENT_MS);
  }

  /// One read, place, write pass. `next`: the frame a commit just drew. `laidOut`: the page is laid
  /// out. `byReader`: the reader's scroll started it, so a render it needs joins this frame.
  private pass(next: ListFrame | undefined, laidOut: boolean, byReader = false) {
    const drawn = next ?? this.drawn;
    if (!drawn) return;
    const input = drawn.input;
    // Another look draws every mounted row anew: each is read again, whatever its observer reports.
    const sameLook = !this.current || this.current.input.look === input.look;
    if (next && !sameLook) for (const id of this.mounted.keys()) this.unread.add(id);
    // READ. Rows let go leave nothing to read: the page is not laid out for them.
    const read = this.released ? undefined : this.readPage(input, laidOut);
    // A held row that was let go is held no more: no motion plays in it.
    if (this.hold && this.current && (this.released || this.clock.now() >= this.hold.until)) {
      const follows = this.holdFollows(this.current.layout, this.current.input.rows);
      this.hold = undefined;
      // What the reader opened took the end out of view: the view stays with it. Else it goes on as it was.
      if (!follows) {
        const total = this.current.layout.totalHeight + this.shift;
        this.why = "fold-close";
        this.settleMode(this.expected, Math.max(0, total - input.viewHeight));
        this.why = undefined;
      }
    }
    // The reads may have set an anchor on the rows before this commit: it moves to the new rows here.
    if (next && this.current && this.current.input.rows !== input.rows) {
      this.keepAnchors(this.current, input);
      // Rows came or went since the rows are back: the window is this view's, not the one before they were let go.
      const back = this.released ? undefined : this.back;
      if (
        back &&
        (input.rows.length !== this.current.input.rows.length || input.rows[back.window.first]?.id !== back.id)
      )
        this.back = undefined;
    }
    // PLACE. Only rows from the first changed one.
    const base = next && next.basis === this.passes ? next : this.current;
    let current = base ?? drawn;
    const changed = read ? this.indicesOf(read.ids, drawn) : [];
    if (read && read.same.length > 0 && base) this.unplaced(read.same, drawn, base, changed);
    if (base !== next || changed.length > 0 || this.tailStale || this.roomStale) {
      const placement = placeList(
        input.rows,
        input.estimate,
        input.width,
        0,
        this.heightAt(input, true),
        // A placement in another look keeps no row's place.
        base && base.input.look === input.look ? base.placement : undefined,
        changed,
      );
      if (placement !== base?.placement || base.input !== input || this.tailStale || this.roomStale) {
        if (placement !== base?.placement) this.passes += 1;
        current = this.frameFor(input, placement, true);
      }
    }
    const before = this.current;
    this.drawn = drawn;
    this.current = current;
    this.newer = current.newer;
    this.tail = current.tail;
    this.stack = current.stack;
    this.tailStale = false;
    this.olderTrack.held = current.older;
    this.roomStale = false;
    this.tailSoon(before, current);
    this.stackSoon(current);
    if (current.foot > 0 && input.rows.length > 0) this.footed = true;
    if (next && this.heights.size > this.sweepAt) this.sweep(input.rows);
    this.write(drawn, current, read?.gaps === true, byReader);
  }

  /// READ: the drawn heights that wait, then the scroller's offset. Heights first: they force the one
  /// layout, and the offset then reads for nothing.
  private readPage(input: ListInput, laidOut: boolean) {
    const node = this.scroller;
    // A hold that waits for its change reads its row in every pass: the change is placed by the pass
    // that sees it drawn, whenever the row's observer reports.
    if (this.hold?.drawn) this.unread.add(this.hold.anchor.id);
    const read = this.readHeights(input);
    if (read && this.hold?.line && read.ids.includes(this.hold.anchor.id)) this.keepLine(this.hold);
    if (this.hold?.drawn) this.holdDrawn(this.hold);
    // A box that read as gone (`readOffset`) and is back at the size it had gets no size report.
    if (node && this.hidden && node.clientHeight > 0) {
      this.hidden = false;
      this.unsure = true;
    }
    this.sawOffset =
      node !== null && this.current !== undefined && (read !== undefined || laidOut || userScrollIntent(node).isHeld());
    if (node && this.sawOffset) this.readOffset(node);
    return read;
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
  /// whose height changed, `gaps` whether one of them came from or went to nothing (its gaps go too),
  /// `same` the rows read at the height already kept for them.
  private readHeights(input: ListInput): { ids: string[]; same: string[]; gaps: boolean } | undefined {
    if (this.unread.size === 0) return undefined;
    const ids: string[] = [];
    const same: string[] = [];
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
          look: input.look,
        });
      } else {
        const kept = Math.abs(known.height - height) < 0.01 && known.width === input.width;
        known.width = input.width;
        known.look = input.look;
        if (row) known.open = rowOpenState(input.sessionId, row);
        if (kept) {
          same.push(id);
          continue;
        }
        if ((known.height === 0) !== (height === 0)) gaps = true;
        known.height = height;
      }
      if (!known && height === 0) gaps = true;
      ids.push(id);
    }
    this.unread.clear();
    return { ids, same, gaps };
  }

  /// Adds to `changed` the rows of `same` (read at the height kept for them) that `base` places at
  /// another height. A row drawn while it was not mounted, whose kept height held no more then (its
  /// version, its neighbours or its open state changed meanwhile), was placed by its estimate: mounted
  /// again at the height it had, its read changes nothing, and it would stay at the estimate.
  private unplaced(same: readonly string[], drawn: ListFrame, base: ListFrame, changed: number[]) {
    const placedRows = base.placement.rows === drawn.input.rows;
    const { geometry } = base.placement.layout;
    for (const index of this.indicesOf(same, drawn)) {
      const height = this.heights.get(drawn.input.rows[index]!.id)?.height;
      if (height === undefined || changed.includes(index)) continue;
      // Other rows than the ones `base` placed: its indices are not these rows', so the row is placed again.
      if (placedRows && index < geometry.count && Math.abs(geometry.heightAt(index) - height) < 0.01) continue;
      changed.push(index);
    }
  }

  /// The held line moved in its row (what lies over it there changed height): the row is held as far
  /// the other way, so the line stays where it is drawn. Read after the heights, so it lays out nothing.
  private keepLine(hold: Hold) {
    const row = this.mounted.get(hold.anchor.id)?.node;
    const line = hold.line;
    if (!row || !line) return;
    if (!line.node.isConnected) {
      // React drew the line anew (a call regrouped, a row made again): the one in its place is held.
      const again = hold.find?.();
      if (!again || again === row || !row.contains(again)) return;
      line.node = again;
    }
    const within = line.node.getBoundingClientRect().top - row.getBoundingClientRect().top;
    hold.anchor.offset += within - line.within;
    line.within = within;
  }

  private indicesOf(ids: readonly string[], frame: ListFrame): number[] {
    if (ids.length === 0) return [];
    const { rows } = frame.input;
    const wanted = new Set(ids);
    const out: number[] = [];
    for (const range of frame.ranges)
      for (let index = range.first; index < range.last && out.length < wanted.size; index += 1)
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
  private write(drawn: ListFrame, current: ListFrame, render: boolean, byReader: boolean, again = false) {
    const node = this.scroller;
    const { input, layout } = current;
    if (!node || input.viewHeight <= 0 || this.hidden) {
      // Nothing can be written now: the next write sets the offset whatever the scroller says it is.
      this.unsure = true;
      return;
    }
    // The reader's nudge at the end holds only while the view follows an end that is where it was.
    if (
      this.slack &&
      (!this.pinned || Math.abs(this.slack.max - Math.max(0, layout.totalHeight - input.viewHeight)) >= 0.01)
    )
      this.slack = undefined;
    // The exact offset, as a whole-px scroll offset and the thread's shift under it.
    // The scrollbar's thumb in the reader's hand owns the offset (listOlderRoom.ts): the view is where
    // the thumb has it, and the reader's place is the row drawn there now.
    const dragging = this.olderTrack.dragged !== undefined;
    if (!this.glide && !dragging) this.trimLead(current);
    let exact = dragging ? this.offset : this.targetTop(layout, input, current.room, this.floorIn(current.older));
    // A glide in flight goes by whole px, the offsets it wrote before: a part of a px on its way shows
    // nothing, and it moved the thread's shift (and with it the spacer's end) in every frame, so each
    // frame of a wheel's glide laid the mounted rows out again. Where it lands is exact.
    this.glideAt = undefined;
    if (this.glide && !dragging) {
      const snapped = Math.ceil(exact - 0.001);
      if (snapped <= Math.max(0, layout.totalHeight - input.viewHeight)) {
        this.glideAt = exact;
        exact = snapped;
      }
    }
    const { geometry } = layout;
    if (dragging && !this.pinned) this.anchor = anchorAt(geometry, input.rows, exact - current.room.above);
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
    if (this.released) {
      // Rows let go: nothing is written. The view is kept where the mode puts it (the end of a reply
      // that streams in, the reader's row), which is what the owner reads of it (`onScreen`), and the
      // offset is written whatever the scroller holds once the rows are back.
      this.shift = shift;
      this.expected = whole;
      this.unsure = true;
      return;
    }
    const spacer = this.part(node, "spacer");
    // With a shift the content ends on a whole px, so the end is an offset the scroller can hold.
    const height = px(shift > 0 ? Math.ceil(layout.totalHeight + shift - 0.001) : layout.totalHeight);
    // A commit can draw the spacer shorter than the engine left it (React's own, older height): the
    // browser then clamps the offset to that end, and the offset is written again after the spacer.
    const restyled = spacer !== null && spacer.style.height !== height;
    const clamped = restyled && this.expected > (parseFloat(spacer.style.height) || 0) - input.viewHeight + 0.01;
    // A followed view is about to be written to its end by a pass that read no offset (a commit that
    // changed no row's drawn height). The reader's scroll can reach the scroller before its event
    // reaches the page (a wheel the browser scrolls off the main thread): the write then put them
    // back at the end they just left. The engine never moves a followed view up, so an offset that
    // rose past the end's dead band is the reader's, read here before this pass writes any style.
    if (!again && !this.sawOffset && this.pinned && !dragging && !this.unsure) {
      if (clamped || Math.abs(whole - this.expected) > 0.01) {
        this.sawOffset = true;
        if (this.expected - node.scrollTop > UNSEEN_MOVE && (this.readOffset(node) || this.hidden))
          return this.write(drawn, current, render, true, true);
      }
    }
    if (restyled) spacer.style.height = height;
    const thread = this.part(node, "thread");
    const threadTop = px(input.topInset + shift);
    if (thread && thread.style.top !== threadTop) thread.style.top = threadTop;
    for (const range of drawn.ranges)
      for (let index = range.first; index < range.last; index += 1) {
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
    if (!dragging && (this.unsure || clamped || Math.abs(whole - this.expected) > 0.01)) {
      // A glide's step leads the mounted window as the reader's own scroll step does. Not its first
      // pass: that one may skip most of the way, and nothing past the landing is wanted.
      if (this.glide && this.glide.left < 1) this.delta = whole - this.expected;
      writeScrollTop(node, whole, this.glide ? "glide" : this.pinned ? "follow" : "anchor");
      this.trace.wrote(whole);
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
    // Rows let go: nothing to paint, tell, mount or ask for.
    if (!node || !current || !drawn || this.released) return;
    const { input, layout, room } = current;
    const below = layout.totalHeight - input.viewHeight - top;
    paintSoftEdges(node, top - (layout.origin ?? 0), below, this.pinned);
    this.events.placed?.(top);
    const byHand = this.byHand;
    this.byHand = false;
    for (const watcher of this.watchers) watcher(byHand);
    if (byHand) for (const reader of this.readers) reader();
    // The window grows a few rows a frame toward the view's margin, so no frame draws a viewport of text.
    const mean = Math.max(24, layout.totalHeight / Math.max(1, layout.geometry.count));
    const most = Math.max(STEP_ROWS, Math.ceil((STEP_VIEWPORTS * input.viewHeight) / mean));
    // Rows that are back grow from the frame after the one that shows them (`takeBack`).
    // A cut's own frames paint first: the window grows once they have (`LAND_QUIET_MS`).
    if (this.landed !== undefined && this.clock.now() - this.landed >= LAND_QUIET_MS) this.landed = undefined;
    const held = this.stepped || this.returning !== undefined || this.landed !== undefined;
    const mounted = this.window;
    // The view moves (the reader's scroll, a glide): the rows mounted before a let-go are its past.
    if (this.delta !== 0) this.back = undefined;
    const back = this.back?.window;
    const view = top - room.above;
    // The reader moved the view far and reads on slowly: the history over the new place is more than
    // a frame's most rows away. It comes by that most a frame until it is all there, so the frames of
    // the slow read render once, not two rows in each of them (test/transcript-scroll-frame-commits.test.tsx).
    const wanted = windowFor(layout.geometry, view, input.viewHeight, mounted, this.delta, Infinity, back);
    const lacks = Math.max(mounted.first - wanted.first, wanted.last - mounted.last);
    if (lacks <= 0) this.far = false;
    else if (lacks > most && this.movedWithin(USER_SCROLL_INTENT_MS)) this.far = true;
    const far = this.far;
    const slow = Math.max(STEP_ROWS, Math.ceil(Math.abs(this.delta) / mean) + 1);
    const step = held ? 0 : far ? most : Math.min(most, slow);
    this.window = windowFor(layout.geometry, view, input.viewHeight, mounted, this.delta, step, back);
    const whole = windowFor(layout.geometry, view, input.viewHeight, this.window, this.delta, Infinity, back);
    // The frame that takes the next step also ends this one's, so a view at rest steps on its first move.
    if (step > 0 && this.window !== mounted) this.stepped = true;
    if (!this.returning && (this.stepped || whole !== this.window)) this.growSoon();
    this.behind = this.behindAt(this.pinned, below, this.behind);
    const stale =
      render ||
      this.window.first !== drawn.window.first ||
      this.window.last !== drawn.window.last ||
      this.behind !== drawn.behind ||
      this.pinned !== drawn.pinned;
    // The reader's scroll and a commit render before this frame paints. A size report and a glide's
    // step wait for the next frame (rows mounted inside an observer's callback are reported a frame
    // late anyway), unless the view is past the rows drawn: a wheel spun fast sums its notches into
    // one long glide, and a size report can be the first to read a scroll's offset. Left to the next
    // frame, this one painted a view with no row.
    const seen = rowsAcross(layout.geometry, view, view + input.viewHeight);
    const bare = seen.first < drawn.window.first || seen.last > drawn.window.last;
    if (stale && (byReader || this.inCommit || this.growing || bare)) this.publish();
    else if (stale) this.publishSoon();
    else if (current !== drawn) this.levelSoon();
    if (byReader) this.toward(this.delta);
    this.askOlder(top, byReader);
    this.askNewer(top);
  }

  /// The owner holds a window of a long chat's records, and a page that lands at one end can make it
  /// let go of records at the other (direct.ts `shedWindowTop`, `shedNewerHeld`). It counts records
  /// and the asks here count viewports: where many records draw few rows (a turn folded to its
  /// summary), what it keeps past the view is less than an ask reads ahead. Asked for again, the page
  /// came back, the other end went, and the two ends took turns with no end, each turn a commit that
  /// mounted the rows anew. A reader on the way up had the newest page read back behind them the same
  /// way, once for each older page. `before` to `next`: which end it let go of, the ranges still meeting.
  private letGoAt(before: ListInput, next: ListInput) {
    if (before.sessionId !== next.sessionId) return;
    const from = before.heldFrom;
    const to = next.heldFrom;
    const end = before.loadsNewer ? (before.heldThrough ?? Infinity) : Infinity;
    const through = next.loadsNewer ? (next.heldThrough ?? Infinity) : Infinity;
    if (from === undefined || to === undefined) return;
    if (to > from && to <= end) this.shed.older = this.asked;
    if (through < end && through >= from) this.shed.newer = this.asked;
  }

  /// Whether `end` of the rows is read ahead: not after the owner let go of it (`letGoAt`), until the
  /// reader moves toward it (`toward`) or a jump comes. A view that follows the chat's end reads as it
  /// did: the owner declines what it shed there itself. One at the foot of a window is not at that end.
  private readsAhead(end: "older" | "newer"): boolean {
    return this.shed[end] !== this.asked || (this.pinned && this.current?.input.loadsNewer !== true);
  }

  /// The reader moved by `delta` px: the end they go to is read ahead again (`readsAhead`).
  private toward(delta: number) {
    if (delta < 0) this.shed.older = undefined;
    else if (delta > 0) this.shed.newer = undefined;
  }

  /// Asks for older history while the view at `top` is near the first loaded row (listOlderAsk.ts): once
  /// per first row, again on the next visit, and again shortly after a read that brought no page.
  /// `up`: the reader's move that started it went up.
  private askOlder(top: number, byReader: boolean, up = byReader && this.delta < 0) {
    const current = this.current;
    // Rows let go ask for none: the pass that brings them back asks again.
    if (!current || this.released) return;
    const { input, layout, room } = current;
    const origin = layout.origin ?? 0;
    const under = top - room.above - origin;
    // The rows are shorter than the view, wherever they are seated (a chat that rests at the top too).
    const fill = input.viewHeight - room.above - room.below - (layout.totalHeight - origin) > 0.5;
    // Rows the owner let go of are not read back behind the reader or over a resting view: only a band
    // in sight is. Nothing to ask, as far as the ask knows: the move that reads them again asks at once.
    const reads = this.readsAhead("older") || under <= 0.5 || fill;
    this.older.check(
      {
        ask: input.loadsOlder && reads ? this.events.nearTop : undefined,
        under,
        viewHeight: input.viewHeight,
        fill,
        key: olderKey(input),
      },
      byReader,
      up,
    );
  }

  /// A wheel up, heard before any scroll it makes: the reader's speed up from its first frame, and
  /// at the top of the loaded rows, where it scrolls nothing, the ask for the page above.
  private wheeledUp(wheel: WheelEvent) {
    const current = this.current;
    if (!current || this.released || current.input.viewHeight <= 0) return;
    const under = this.offset - current.room.above - (current.layout.origin ?? 0);
    this.older.wheeledUp(wheel.deltaMode ? 0 : -wheel.deltaY, under <= 0.5);
    this.askOlder(this.offset, true, true);
  }

  /// Asks for newer history while the view at `top` is near the last held row and the chat goes on
  /// past it: once per last row, and again shortly after a read that brought no page.
  private askNewer(top: number) {
    const current = this.current;
    if (!current || this.released) return;
    const { input, layout } = current;
    const ask = this.newerAsk;
    // The rows' end, over the room newer history left.
    const rowsEnd = layout.totalHeight - current.room.below;
    const past = rowsEnd - (top + input.viewHeight);
    if (!input.loadsNewer || past >= OLDER_VIEWPORTS * input.viewHeight) {
      if (!ask.busy) ask.asked = undefined;
      return;
    }
    // As `askOlder`: rows the owner let go of are read back only once in sight. What was asked stays
    // asked: the reader's move toward them asks for a page once, not for the same one again.
    if (!this.readsAhead("newer") && past > 0.5) return;
    const last = newerKey(input);
    if (ask.busy || ask.asked === last) return;
    ask.asked = last;
    this.clock.cancelTimer(ask.again);
    ask.again = undefined;
    const read = this.events.nearEnd?.();
    if (!read || typeof read.then !== "function") return;
    ask.busy = true;
    const settled = () => {
      // Another chat since: its own ask is in `this.newerAsk`.
      if (this.newerAsk !== ask) return;
      ask.busy = false;
      // A page landed: the next one is asked for if the view is still near the end.
      if (!this.current || newerKey(this.current.input) !== last) return this.askNewer(this.offset);
      ask.again = this.clock.timer(() => {
        ask.again = undefined;
        if (this.newerAsk !== ask || ask.asked !== last) return;
        ask.asked = undefined;
        this.askNewer(this.offset);
      }, OLDER_RECHECK_MS);
    };
    read.then(settled, settled);
  }

  /// A wheel tick or a key that scrolls up, heard before its scroll: the view stops following now, so
  /// a row that arrives in the same frame does not pull the reader back to the end.
  private heard(event: Event | undefined) {
    if (event) this.movedAt = this.clock.now();
    // The scroll this input makes is read in the frame that paints it.
    if (event) this.guardFrames();
    // The reader's own input: where they are now is their place, not the one a reconnect lost.
    if (event) this.lost = undefined;
    // An input that scrolls is the reader's scroll, also when nothing moves (the top of the loaded rows).
    if (event && this.scroller && userScrollIntent(this.scroller).scrolledByHand())
      for (const reader of this.readers) reader();
    // Any input of the reader's ends a glide where it is: from there the view is theirs.
    if (event) this.stopGlide();
    // A wheel is the reader's move, also one that scrolls nothing or that the page eases.
    if (event?.type === "wheel") this.toward((event as WheelEvent).deltaY);
    if (event?.type === "wheel" && (event as WheelEvent).deltaY < 0) this.wheeledUp(event as WheelEvent);
    // A wheel down ends the travel up that `leavesEnd` sums: a trackpad's settle goes both ways.
    if (event?.type === "wheel" && (event as WheelEvent).deltaY > 0) this.nudge.up = 0;
    // A drag's way is read against its press, so each press and move is kept whatever the view does.
    const drag = event ? this.drag.heard(event) : undefined;
    if (event) this.trace.heard(event, drag, this.clock.now(), this.scroller);
    this.press.heard(event);
    if (event && this.scroller) this.thumb(userScrollIntent(this.scroller).isScrollbarDragging());
    if (event?.type === "wheel") this.giveTrayRoom(event as WheelEvent);
    const current = this.current;
    if (!event || !current) return;
    if (!this.pinned) return this.followAtEnd(event);
    // A wheel or a key down in a followed view is a move to the latest row: it follows through a press's hold.
    if (this.scroller && scrollsDown(event, this.scroller)) {
      const held = this.pressHolds();
      this.followThrough();
      if (held) this.pass(undefined, false, true);
      return;
    }
    const wheel = event as WheelEvent;
    const up =
      // A sideways swipe (a wide table, a code block) scrolls nothing here.
      (event.type === "wheel" && wheel.deltaY < 0 && Math.abs(wheel.deltaY) >= Math.abs(wheel.deltaX ?? 0)) ||
      (event.type === "keydown" && ["ArrowUp", "PageUp", "Home"].includes((event as KeyboardEvent).key)) ||
      // A drag up (the scrollbar's thumb, a finger drawn down) leaves the end at its first move,
      // before its scroll event: a chunk that commits in between does not take the view back.
      drag === "up";
    if (!up || current.layout.totalHeight - current.input.viewHeight <= 0) return;
    // A wheel's drift of a pixel or two at the end is no leave: the view keeps following.
    if (event.type === "wheel" && !this.leavesEnd(-wheel.deltaY)) return;
    this.pinned = false;
    this.trace.leaving();
    this.slack = undefined;
    this.anchor = anchorAt(current.layout.geometry, current.input.rows, this.offset - current.room.above);
    this.unheard();
    // A pressed drag up leaves for good, whether a scroll comes or not (a selection of text scrolls
    // nothing): the reader goes back to the latest row by their own move, as on the shipped list.
    if (drag === "up") return;
    // A wheel's or a key's scroll may never come (a scroller inside a row took the tick, the key was
    // typed in a field): a view that did not move by then follows again.
    let frames = HEARD_FRAMES;
    const wait = () => {
      // A wait called off in the frame that runs it (the page's move for the reader, `moveBy`) is over:
      // a host can still run a frame callback cancelled in its own batch.
      if (this.heardWait !== wait) return;
      this.heardFrame = undefined;
      frames -= 1;
      if (frames > 0) return void (this.heardFrame = this.clock.frame(wait));
      const node = this.scroller;
      if (this.pinned || !node || !this.current) return;
      if (this.moved(node)) return;
      this.pinned = true;
      this.slack = undefined;
      this.anchor = undefined;
      this.pass(undefined, true);
    };
    this.heardWait = wait;
    this.heardFrame = this.clock.frame(wait);
  }

  /// A wheel or a key down with the view at the scroller's end and not following (a Find match found
  /// there, a row held there, a step up inside the end's dead band): it scrolls nothing and no scroll
  /// event comes, so this input alone follows the latest row again (the shipped list's `reader-end`).
  private followAtEnd(event: Event) {
    const node = this.scroller;
    const current = this.current;
    if (!node || !current || this.hidden || this.released || this.unsure || current.input.viewHeight <= 0) return;
    // The offset as the engine knows it: read here, each wheel of a scrolled-up reader would lay the page out.
    const max = Math.max(0, current.layout.totalHeight + this.shift - current.input.viewHeight);
    if (this.expected < max - FOLLOW_BOTTOM_DEADBAND_PX || !scrollsDown(event, node)) return;
    this.hold = undefined;
    this.followBy("reader-end", true);
    this.followThrough();
    this.slack = undefined;
    this.anchor = undefined;
    this.delta = 0;
    this.pass(undefined, false, true);
    this.restSoon();
  }

  /// Whether `up` px more of upward travel at the end leave it: one gesture's travel is summed, and
  /// a pause starts the sum anew for a view that is back at the end. A view still resting over the end
  /// from the steps before (`slack`) goes on from them: slow steps add up and leave.
  private leavesEnd(up: number): boolean {
    const now = this.clock.now();
    const over = this.slack?.by ?? 0;
    if (now - this.nudge.at > NUDGE_GESTURE_MS && over <= 0.5) this.nudge.up = 0;
    this.nudge.at = now;
    this.nudge.up += Math.max(0, up);
    return this.nudge.up > NUDGE_AT_END_PX || over > NUDGE_AT_END_PX;
  }

  /// The next frame's step of the mounted window, toward the rows the view still wants.
  private growSoon() {
    if (this.growFrame !== undefined) return;
    const frame = this.clock.frame(() => {
      // A growth a glide's step took with it in this frame is over (`glideStep`): a host can still
      // run a frame callback cancelled in its own batch, and the step may have asked for the next one.
      if (this.growFrame !== frame) return;
      this.growFrame = undefined;
      // A glide's step is due: it takes this growth with it.
      if (this.glideFrame !== undefined) return this.growSoon();
      this.stepped = false;
      if (!this.current || !this.drawn) return;
      // Until the window holds the history of a view at rest, a step with no input before it (a
      // scrollbar's thumb moved on after a pause) lands past the mounted rows: the offset is read
      // before each of these frames paints too, so that step is drawn with its own rows
      // (test/transcript-scroll-no-blank.test.ts "drag", the first frame of a later round).
      this.guardFrames();
      this.growing = true;
      try {
        this.after(this.offset, false, false);
      } finally {
        this.growing = false;
      }
    });
    this.growFrame = frame;
  }

  /// A stop heard before its scroll is settled: by that scroll, or by a jump.
  private unheard() {
    if (this.heardFrame !== undefined) this.clock.cancelFrame(this.heardFrame);
    this.heardFrame = undefined;
    this.heardWait = undefined;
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
