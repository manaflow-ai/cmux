// The chat's live computer-use preview card (`computerUsePreview`, CmuxNextAgentPane
// AgentPaneComputerUsePreview). While the agent drives an app, the host pushes the app's name and
// newest frame; at session end, `done` keeps the last frame, shown with its check for
// COMPUTER_USE_PREVIEW_DONE_LINGER_MS before the card goes by itself (it comes back if the session
// runs again). The host owns the card; the page draws
// it and sends clicks as `chat.computerUsePreview {action}` (`open`: Agent Activity on the session,
// `close`: hide). A module store, so a push arriving before the chat mounts is kept.
//
// The card floats over the chat and never moves or narrows it (2026-12-02: the column's reserve for it
// shifted the chat as the card came, moved or went). Its size follows the pane: small is a share of the
// pane's width (`computerUsePreviewWidth`), enlarged a larger share of its width and height. A pane
// too narrow for that shows no card. With Session Info open, the card sits under its card
// (session-info/underSessionInfo.ts).
//
// The person can drag, enlarge, fill the pane and dismiss it (Leo, 2026-11-22, asked where the preview
// of the running situation was, and for "the ability to drag it around and" hide it). Dismissed, it is
// gone for that run with nothing left in its place (no Show Preview chip, 2026-12-01); the session's next run shows it again. Place and visibility belong to the daemon (cmux-tui remote_host/computer_use_preview_place.rs):
// each push carries `place {x, y, size}` and `hidden`; the page sends `chat.computerUsePreview
// {action: "place", x?, y?, size?}` (`close` hides). Until the host agrees the page
// shows the move at once (`moveComputerUsePreview`); a host sending no place keeps the page's.
//
// Moving and full size are on by default (`setComputerUsePreviewControls`); when
// explicitly turned off (tests/gallery), the card stays top right: a click enlarges it, close hides
// it for the session, and a daemon place is ignored.
//
// The agent's cursor and the person's pointer arrive as telepointers: window fractions with a visible
// flag and age, metadata beside the frame, never drawn into it. Ported from Petal's telepointers
// (kiruna-labs/petal @ 7ac436a, web-harness/src/telepointer.ts and telepointerDisplay.ts, Apache-2.0).
import { getMediaQuery } from "../../../ui/mediaQuery";
import { useCallback, useSyncExternalStore } from "react";
import { usePaneView, viewStore } from "../paneViewStore";

/// The small card's width: a share of the pane's width, kept between a floor and a ceiling
/// (computerUsePreview.css --cu-preview-small: clamp(180px, 28vw, 320px)).
export const COMPUTER_USE_PREVIEW_WIDTH = { min: 180, share: 0.28, max: 320 } as const;
/// The narrowest width the person can drag-resize the preview card down to.
export const COMPUTER_USE_PREVIEW_MIN_WIDTH = 140;

/// The small card's width in a pane `paneWidth` px wide.
export function computerUsePreviewWidth(paneWidth: number): number {
  const { min, share, max } = COMPUTER_USE_PREVIEW_WIDTH;
  return Math.round(Math.min(max, Math.max(min, paneWidth * share)));
}

/// The narrowest pane that shows the card; narrower, the card would cover most of the chat.
export const COMPUTER_USE_PREVIEW_MIN_PANE = 600;

export type ComputerUsePreview = {
  /// The Computer Use session the card shows.
  session: string;
  /// The app's name or window title; "" when unknown. Only in the card's label, not drawn.
  app: string;
  /// The session ended: dimmed last frame, app icon and a check.
  done: boolean;
  /// The newest frame, a `data:image/...` URL.
  frame: string;
  /// The app's icon (`data:image/png` URL), sent with done when found.
  icon?: string;
  /// The agent's cursor in the frame (0...1 from top left), newest click id and window width in points: drawn at the window's scale, a click plays when the id changes. Running cards only.
  pointer?: ComputerUsePreviewPointer;
  /// The agent's and person's pointers over the window, when known. Running cards only.
  telepointers?: ComputerUsePreviewTelepointers;
  /// The card's place and size (the daemon's, or the person's not-yet-echoed move); absent if the host keeps none.
  place?: ComputerUsePreviewPlace;
  /// The person dismissed it: the pane draws nothing for this session.
  hidden?: boolean;
};

export type ComputerUsePreviewSize = "small" | "large" | "full";
/// Which edge or corner handle the person drags to manually resize the card.
export type ComputerUsePreviewResizeEdge = "n" | "s" | "e" | "w" | "nw" | "ne" | "sw" | "se";
/// Fractions (0 left/top, 1 right/bottom) of the room around the card, so it stays in the pane at any size; plus its size and optional manual pixel width.
export type ComputerUsePreviewPlace = { x: number; y: number; size: ComputerUsePreviewSize; width?: number };
/// A new session's place: top right, small.
export const DEFAULT_COMPUTER_USE_PREVIEW_PLACE: ComputerUsePreviewPlace = { x: 1, y: 0, size: "small" };
/// The person's change, the page's own until the host's push agrees. `width: null` clears a manual resize width.
export type ComputerUsePreviewMove = Partial<Omit<ComputerUsePreviewPlace, "width">> & {
  width?: number | null;
  hidden?: boolean;
};

export type ComputerUsePreviewPointer = { x: number; y: number; click: number; windowWidth?: number };

/// A pointer over the window: fractions (0...1 from top left), `visible` (inside the window; outside it is clamped to the edge and hidden), and ms since it last moved if known. `idle`: still long enough to dim.
export type ComputerUsePreviewTelepointer = { x: number; y: number; visible: boolean; ageMs?: number; idle: boolean };
export type ComputerUsePreviewTelepointers = {
  agent?: ComputerUsePreviewTelepointer;
  person?: ComputerUsePreviewTelepointer;
};

/// How long the person's pointer stays still before dimming (host ComputerUseLiveCapture.personIdle).
export const PERSON_POINTER_IDLE_MS = 2000;

const isFraction = (value: unknown): value is number =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 && value <= 1;

/// The push's pointer, or undefined if absent or malformed.
function readPointer(value: unknown): ComputerUsePreviewPointer | undefined {
  const raw = value as Partial<ComputerUsePreviewPointer> | null | undefined;
  if (!raw || typeof raw !== "object" || !isFraction(raw.x) || !isFraction(raw.y)) return undefined;
  if (typeof raw.click !== "number" || !Number.isFinite(raw.click)) return undefined;
  const width = raw.windowWidth;
  const out: ComputerUsePreviewPointer = { x: raw.x, y: raw.y, click: raw.click };
  if (typeof width === "number" && Number.isFinite(width) && width > 0) out.windowWidth = width;
  return out;
}

const samePointer = (a?: ComputerUsePreviewPointer, b?: ComputerUsePreviewPointer) =>
  a?.x === b?.x && a?.y === b?.y && a?.click === b?.click && a?.windowWidth === b?.windowWidth;

/// One telepointer of a push, or undefined if absent or malformed.
function readTelepointer(value: unknown): ComputerUsePreviewTelepointer | undefined {
  const raw = value as Partial<ComputerUsePreviewTelepointer> | null | undefined;
  if (!raw || typeof raw !== "object" || !isFraction(raw.x) || !isFraction(raw.y)) return undefined;
  if (typeof raw.visible !== "boolean") return undefined;
  const age = raw.ageMs;
  const ageMs = typeof age === "number" && Number.isFinite(age) && age >= 0 ? age : undefined;
  const idle = raw.idle === true || (ageMs !== undefined && ageMs >= PERSON_POINTER_IDLE_MS);
  const out: ComputerUsePreviewTelepointer = { x: raw.x, y: raw.y, visible: raw.visible, idle };
  if (ageMs !== undefined) out.ageMs = ageMs;
  return out;
}

/// The push's telepointers, or undefined if none read.
function readTelepointers(value: unknown): ComputerUsePreviewTelepointers | undefined {
  const raw = value as { agent?: unknown; person?: unknown } | null | undefined;
  if (!raw || typeof raw !== "object") return undefined;
  const agent = readTelepointer(raw.agent);
  const person = readTelepointer(raw.person);
  if (!agent && !person) return undefined;
  const out: ComputerUsePreviewTelepointers = {};
  if (agent) out.agent = agent;
  if (person) out.person = person;
  return out;
}

const isSize = (value: unknown): value is ComputerUsePreviewSize =>
  value === "small" || value === "large" || value === "full";
const clampFraction = (value: number) => Math.min(1, Math.max(0, value));

/// The push's place, or undefined if absent or malformed.
function readPlace(value: unknown): ComputerUsePreviewPlace | undefined {
  const raw = value as Partial<ComputerUsePreviewPlace> | null | undefined;
  if (!raw || typeof raw !== "object") return undefined;
  const { x, y, size } = raw;
  if (typeof x !== "number" || !Number.isFinite(x) || typeof y !== "number" || !Number.isFinite(y)) return undefined;
  return { x: clampFraction(x), y: clampFraction(y), size: isSize(size) ? size : "small" };
}

const samePlace = (a?: ComputerUsePreviewPlace, b?: ComputerUsePreviewPlace) =>
  a?.x === b?.x && a?.y === b?.y && a?.size === b?.size;

/// Age is ignored: a push that only re-ages changes nothing on screen.
const sameTelepointer = (a?: ComputerUsePreviewTelepointer, b?: ComputerUsePreviewTelepointer) =>
  a?.x === b?.x && a?.y === b?.y && a?.visible === b?.visible && a?.idle === b?.idle;
const sameTelepointers = (a?: ComputerUsePreviewTelepointers, b?: ComputerUsePreviewTelepointers) =>
  sameTelepointer(a?.agent, b?.agent) && sameTelepointer(a?.person, b?.person);

// One card per pane view (paneViewStore.ts); the page is the null view.
const cards = viewStore<ComputerUsePreview | null>(null);
/// Moving and full size; on by default so the person can drag the preview anywhere in the pane.
let controls = true;
/** Most inactive pane views retained in per-view preview metadata maps (LRU); the page (`null`),
 *  views holding a live card, and views with a pending linger timer are never evicted. */
export const MAX_PREVIEW_VIEWS = 32;
const viewOrder = new Set<string | null>();

function dropViewState(view: string): void {
  const pending = lingers.get(view);
  if (pending) {
    pending.cancel();
    lingers.delete(view);
  }
  closedByView.delete(view);
  settledByView.delete(view);
  endedByView.delete(view);
  widthsByView.delete(view);
  movesByView.delete(view);
  viewOrder.delete(view);
  cards.drop(view);
  shownBy.drop(view);
}

function hasLivePreviewCard(view: string): boolean {
  const card = cards.get(view);
  if (card === null) return false;
  // Completed previews that already lingered out or were closed are hidden and safe to evict.
  return !card.done || !goneHere(view, card.session);
}

function touchPreviewView(view: string | null): void {
  viewOrder.delete(view);
  viewOrder.add(view);
  if (viewOrder.size <= MAX_PREVIEW_VIEWS) return;
  for (const candidate of viewOrder) {
    if (viewOrder.size <= MAX_PREVIEW_VIEWS) break;
    if (candidate === null || candidate === view) continue;
    if (hasLivePreviewCard(candidate) || lingers.has(candidate)) continue;
    dropViewState(candidate);
  }
}

/// Drops all retained preview state for a closed pane view.
export function dropComputerUsePreviewView(view: string): void {
  dropViewState(view);
}

/// Current per-view map occupancy, for tests.
export function computerUsePreviewViewStats(): {
  views: number;
  closedViews: number;
  settledViews: number;
  endedViews: number;
  widthViews: number;
  moveViews: number;
} {
  return {
    views: viewOrder.size,
    closedViews: closedByView.size,
    settledViews: settledByView.size,
    endedViews: endedByView.size,
    widthViews: widthsByView.size,
    moveViews: movesByView.size,
  };
}

function addBoundedSet(set: Set<string>, value: string, max: number): void {
  set.delete(value);
  set.add(value);
  while (set.size > max) set.delete(set.values().next().value!);
}

function setBoundedMap<V>(map: Map<string, V>, key: string, value: V, max: number): void {
  map.delete(key);
  map.set(key, value);
  while (map.size > max) map.delete(map.keys().next().value!);
}

/// Sessions closed in each view: hidden permanently at once, before the host's push.
const closedByView = new Map<string | null, Set<string>>();
function closedOf(view: string | null): Set<string> {
  touchPreviewView(view);
  let closed = closedByView.get(view);
  if (!closed) {
    closed = new Set();
    closedByView.set(view, closed);
  }
  return closed;
}
/// How long a done card stays (dimmed, with its check) before it goes by itself.
export const COMPUTER_USE_PREVIEW_DONE_LINGER_MS = 3000;
type LingerTimer = (run: () => void, ms: number) => () => void;
const realTimer: LingerTimer = (run, ms) => {
  const id = setTimeout(run, ms);
  return () => clearTimeout(id);
};
let lingerTimer: LingerTimer = realTimer;
/// Tests run the linger on their own clock; none puts the real one back.
export function setComputerUsePreviewLingerTimer(timer?: LingerTimer): void {
  lingerTimer = timer ?? realTimer;
}
/// Done sessions whose linger ran out, by view: hidden until the session runs again.
const settledByView = new Map<string | null, Set<string>>();
function settledOf(view: string | null): Set<string> {
  touchPreviewView(view);
  let settled = settledByView.get(view);
  if (!settled) {
    settled = new Set();
    settledByView.set(view, settled);
  }
  return settled;
}
/// Each view's pending linger: the done session it waits on.
const lingers = new Map<string | null, { session: string; cancel: () => void }>();
/// Sessions whose run ended (a done push) since the person closed them, by view: the next running push is a new run.
const endedByView = new Map<string | null, Set<string>>();
function endedOf(view: string | null): Set<string> {
  touchPreviewView(view);
  let ended = endedByView.get(view);
  if (!ended) {
    ended = new Set();
    endedByView.set(view, ended);
  }
  return ended;
}
/// Starts `view`'s linger for a done card, or ends it (and shows the session again) when it runs again.
function followDone(next: ComputerUsePreview | null, view: string | null): void {
  const pending = lingers.get(view);
  if (next?.done) {
    if (pending?.session === next.session || settledByView.get(view)?.has(next.session)) return;
    pending?.cancel();
    const session = next.session;
    const linger = {
      session,
      cancel: lingerTimer(() => {
        if (lingers.get(view) !== linger) return;
        lingers.delete(view);
        addBoundedSet(settledOf(view), session, 64);
        notify(view);
      }, COMPUTER_USE_PREVIEW_DONE_LINGER_MS),
    };
    lingers.set(view, linger);
    return;
  }
  if (pending) {
    pending.cancel();
    lingers.delete(view);
  }
  if (next) settledByView.get(view)?.delete(next.session);
}
/// Whether `session`'s card is gone here: closed by the person, or done and lingered out.
const goneHere = (view: string | null, session: string) =>
  Boolean(closedByView.get(view)?.has(session) || settledByView.get(view)?.has(session));
/// Manual drag-resize widths (px) chosen by the person, by view and session: kept across host frame pushes.
const widthsByView = new Map<string | null, Map<string, number>>();
function widthsOf(view: string | null): Map<string, number> {
  touchPreviewView(view);
  let widths = widthsByView.get(view);
  if (!widths) {
    widths = new Map();
    widthsByView.set(view, widths);
  }
  return widths;
}
/// The person's moves the host has not echoed, by view and session: drawn in that view until its push agrees.
const movesByView = new Map<string | null, Map<string, ComputerUsePreviewMove>>();
function movesOf(view: string | null): Map<string, ComputerUsePreviewMove> {
  touchPreviewView(view);
  let moves = movesByView.get(view);
  if (!moves) {
    moves = new Map();
    movesByView.set(view, moves);
  }
  return moves;
}
/// What a view draws: its host card with the person's moves over it.
const shownBy = viewStore<ComputerUsePreview | null>(null);
/// The moves and the Labs controls' readers (every view).
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

/// Redraws `view`'s card, or every view's (moves and Labs controls touch all).
function notify(view?: string | null): void {
  if (view !== undefined) {
    shownBy.set(withMoves(view), view);
  } else {
    const cardViews = cards.views();
    const shownViews = shownBy.views();
    const seen = new Set<string | null>();
    for (let i = 0; i < cardViews.length; i += 1) {
      const each = cardViews[i]!;
      seen.add(each);
      shownBy.set(withMoves(each), each);
    }
    for (let i = 0; i < shownViews.length; i += 1) {
      const each = shownViews[i]!;
      if (!seen.has(each)) shownBy.set(withMoves(each), each);
    }
  }
  notifyListeners();
}

function withMoves(view: string | null): ComputerUsePreview | null {
  const card = cards.get(view);
  if (!card) return null;
  return withMove(
    card,
    movesByView.get(view)?.get(card.session),
    widthsByView.get(view)?.get(card.session),
    goneHere(view, card.session),
    controls,
  );
}

/// `card` with `move` and manual `width` over it; `closedHere`: closed (or done and lingered out) on this page; `movable`: Labs controls on.
function withMove(
  card: ComputerUsePreview,
  move: ComputerUsePreviewMove | undefined,
  width: number | undefined,
  closedHere: boolean,
  movable: boolean,
): ComputerUsePreview | null {
  // Dismissed here or by the host: gone for this run, nothing left in its place.
  if (closedHere || card.hidden === true || move?.hidden === true) return null;
  if (!movable) {
    // Top right card: only size follows the person.
    const size = move?.size ?? card.place?.size;
    return { ...card, place: { ...DEFAULT_COMPUTER_USE_PREVIEW_PLACE, size: size === "large" ? "large" : "small" } };
  }
  if (!move && width === undefined) return card;
  const base = card.place ?? DEFAULT_COMPUTER_USE_PREVIEW_PLACE;
  const nextPlace: ComputerUsePreviewPlace = {
    x: move?.x !== undefined ? move.x : base.x,
    y: move?.y !== undefined ? move.y : base.y,
    size: move?.size !== undefined ? move.size : base.size,
  };
  if (width !== undefined) nextPlace.width = width;
  return { ...card, place: nextPlace };
}

/// Whether the host's card already matches the person's move.
function echoes(card: ComputerUsePreview, move: ComputerUsePreviewMove): boolean {
  const place = card.place;
  if (!place) return false;
  if (move.hidden !== undefined && (card.hidden === true) !== move.hidden) return false;
  if (move.x !== undefined && move.x !== place.x) return false;
  if (move.y !== undefined && move.y !== place.y) return false;
  if (move.size !== undefined && move.size !== place.size) return false;
  return true;
}

/// Only an image `data:` URL draws: the CSP allows `img-src data:`.
const isImage = (value: unknown): value is string => typeof value === "string" && value.startsWith("data:image/");

/// The push's card, or null if absent or malformed.
export function readComputerUsePreview(value: unknown): ComputerUsePreview | null {
  const raw = value as Partial<ComputerUsePreview> | null | undefined;
  if (!raw || typeof raw !== "object" || typeof raw.session !== "string" || !raw.session) return null;
  if (!isImage(raw.frame)) return null;
  const done = raw.done === true;
  const pointer = done ? undefined : readPointer(raw.pointer);
  const telepointers = done ? undefined : readTelepointers(raw.telepointers);
  const place = readPlace(raw.place);
  const out: ComputerUsePreview = {
    session: raw.session,
    app: typeof raw.app === "string" ? raw.app : "",
    done,
    frame: raw.frame,
  };
  if (isImage(raw.icon)) out.icon = raw.icon;
  if (pointer) out.pointer = pointer;
  if (telepointers) out.telepointers = telepointers;
  if (place) out.place = place;
  if (raw.hidden === true) out.hidden = true;
  return out;
}

/// Replaces the card from a host push.
export function setComputerUsePreview(value: unknown, view: string | null = null): void {
  const current = cards.get(view);
  const next = readComputerUsePreview(value);
  if (
    next?.session === current?.session &&
    next?.frame === current?.frame &&
    next?.done === current?.done &&
    next?.app === current?.app &&
    next?.icon === current?.icon &&
    samePointer(next?.pointer, current?.pointer) &&
    sameTelepointers(next?.telepointers, current?.telepointers) &&
    samePlace(next?.place, current?.place) &&
    next?.hidden === current?.hidden
  )
    return;
  // Host had it hidden as asked here, now shows it with nothing pending: another surface restored it, so this page's close is over.
  if (
    next &&
    closedByView.get(view)?.has(next.session) &&
    current?.session === next.session &&
    current.hidden === true &&
    next.hidden !== true &&
    !movesByView.get(view)?.has(next.session)
  )
    closedByView.get(view)?.delete(next.session);
  // A closed session's run ended (done; a gone card alone may be the same run, its window closed).
  if (next?.done && closedByView.get(view)?.has(next.session)) {
    addBoundedSet(endedOf(view), next.session, 64);
  }
  // A new run of a session the person closed (running after its run ended, even with the card gone between): the close was for the run before.
  if (next && !next.done && endedByView.get(view)?.has(next.session)) {
    endedByView.get(view)?.delete(next.session);
    closedByView.get(view)?.delete(next.session);
    const pending = movesByView.get(view)?.get(next.session);
    if (pending?.hidden !== undefined) {
      const rest: ComputerUsePreviewMove = {};
      let hasRest = false;
      if (pending.x !== undefined) {
        rest.x = pending.x;
        hasRest = true;
      }
      if (pending.y !== undefined) {
        rest.y = pending.y;
        hasRest = true;
      }
      if (pending.size !== undefined) {
        rest.size = pending.size;
        hasRest = true;
      }
      if (hasRest) movesOf(view).set(next.session, rest);
      else movesByView.get(view)?.delete(next.session);
    }
  }
  followDone(next, view);
  cards.set(next, view);
  touchPreviewView(view);
  // The host speaks for the place once its push matches the person's ask.
  const moves = movesByView.get(view);
  const move = next ? moves?.get(next.session) : undefined;
  if (next && move && echoes(next, move)) moves?.delete(next.session);
  notify(view);
}

export function currentComputerUsePreview(view: string | null = null): ComputerUsePreview | null {
  return shownBy.get(view);
}

/// Hides `session`'s card here at once (close button); the host's push agrees later.
export function closeComputerUsePreview(session: string, view: string | null = null): void {
  const closed = closedOf(view);
  if (closed.has(session) && movesByView.get(view)?.get(session)?.hidden === true) return;
  addBoundedSet(closed, session, 64);
  // Closing a done card: its run is already over, so the session's next run shows.
  const card = cards.get(view);
  if (card?.session === session && card.done) {
    addBoundedSet(endedOf(view), session, 64);
  }
  moveComputerUsePreview(session, { hidden: true }, view);
}

/// The person moved, resized, hid or showed `session`'s card: drawn at once until the host agrees.
export function moveComputerUsePreview(
  session: string,
  move: ComputerUsePreviewMove,
  view: string | null = null,
): void {
  if (move.width === null) {
    widthsByView.get(view)?.delete(session);
  } else if (typeof move.width === "number" && Number.isFinite(move.width) && move.width > 0) {
    setBoundedMap(widthsOf(view), session, Math.round(move.width), 16);
  }
  if (move.x !== undefined || move.y !== undefined || move.size !== undefined || move.hidden !== undefined) {
    const moves = movesOf(view);
    const prev = moves.get(session);
    const merged: ComputerUsePreviewMove = {};
    if (prev) {
      if (prev.x !== undefined) merged.x = prev.x;
      if (prev.y !== undefined) merged.y = prev.y;
      if (prev.size !== undefined) merged.size = prev.size;
      if (prev.hidden !== undefined) merged.hidden = prev.hidden;
    }
    if (move.x !== undefined) merged.x = move.x;
    if (move.y !== undefined) merged.y = move.y;
    if (move.size !== undefined) merged.size = move.size;
    if (move.hidden !== undefined) merged.hidden = move.hidden;
    setBoundedMap(moves, session, merged, 16);
  }
  notify(view);
}

/// The place the card draws at.
export const computerUsePreviewPlace = (preview: ComputerUsePreview): ComputerUsePreviewPlace =>
  preview.place ?? DEFAULT_COMPUTER_USE_PREVIEW_PLACE;

/// Whether the card sits at its resting place (top right, small, default width, shown), drawn by the CSS's own top right with no `--cu-x`/`--cu-y`. With Labs controls off (`movable` false) it always does.
export function computerUsePreviewDocked(preview: ComputerUsePreview, movable = true): boolean {
  if (preview.hidden) return false;
  if (!movable) return true;
  const place = computerUsePreviewPlace(preview);
  return place.width === undefined && samePlace(place, DEFAULT_COMPUTER_USE_PREVIEW_PLACE);
}

/// Pixels a press may move before it is a drag, not a click.
export const COMPUTER_USE_PREVIEW_DRAG_SLOP = 4;

/// A drag of `delta` px from fraction `from` in a room `room` px long (pane side less card and margins): the new fraction, kept inside.
export function dragFraction(from: number, delta: number, room: number): number {
  if (!(room > 0)) return clampFraction(from);
  return clampFraction(from + delta / room);
}

/// Computes the new clamped `(x, y)` fractions and pixel `width` when dragging a resize edge or
/// corner, preserving the card's aspect ratio and keeping the opposite edge/corner anchored.
export function resizePreviewBox({
  edge,
  dx,
  dy,
  start,
  pane,
  minWidth = COMPUTER_USE_PREVIEW_MIN_WIDTH,
}: {
  edge: ComputerUsePreviewResizeEdge;
  dx: number;
  dy: number;
  start: { left: number; top: number; width: number; height: number };
  pane: { width: number; height: number; top: number; margin: number };
  minWidth?: number;
}): { x: number; y: number; width: number } {
  const aspect = start.width > 0 && start.height > 0 ? start.height / start.width : 0.625;
  const maxByPaneW = Math.max(minWidth, pane.width - 2 * pane.margin);
  const maxByPaneH = Math.max(minWidth, (pane.height - pane.top - pane.margin) / aspect);
  const maxWidth = Math.max(minWidth, Math.min(maxByPaneW, maxByPaneH));
  const hasE = edge.includes("e");
  const hasW = edge.includes("w");
  const hasS = edge.includes("s");
  const hasN = edge.includes("n");
  let dw = 0;
  if ((hasE || hasW) && (hasN || hasS)) {
    const dwX = hasE ? dx : -dx;
    const dwY = (hasS ? dy : -dy) / aspect;
    dw = Math.abs(dwX) >= Math.abs(dwY) ? dwX : dwY;
  } else if (hasE) {
    dw = dx;
  } else if (hasW) {
    dw = -dx;
  } else if (hasS) {
    dw = dy / aspect;
  } else if (hasN) {
    dw = -dy / aspect;
  }
  const width = Math.round(Math.min(maxWidth, Math.max(minWidth, start.width + dw)));
  const height = width * aspect;
  let left = start.left;
  if (hasW) left = start.left + (start.width - width);
  else if (!hasE) left = start.left + (start.width - width) / 2;
  let top = start.top;
  if (hasN) top = start.top + (start.height - height);
  const roomW = pane.width - width - 2 * pane.margin;
  const roomH = pane.height - height - pane.top - pane.margin;
  const x = roomW > 0 ? clampFraction((left - pane.margin) / roomW) : 0;
  const y = roomH > 0 ? clampFraction((top - pane.top) / roomH) : 0;
  return { x, y, width };
}

/// The app's name the card's label says: trimmed, or none.
export const computerUsePreviewTitle = (preview: ComputerUsePreview): string | undefined =>
  preview.app.trim() || undefined;

const roomQuery = `(min-width: ${COMPUTER_USE_PREVIEW_MIN_PANE}px)`;

function getRoomQuery(): MediaQueryList | null {
  if (typeof window === "undefined") return null;
  return getMediaQuery(roomQuery, window) ?? null;
}

const subscribeRoom = (listener: () => void) => {
  const query = getRoomQuery();
  if (!query) return () => undefined;
  query.addEventListener("change", listener);
  return () => query.removeEventListener("change", listener);
};
const hasRoom = () => {
  const query = getRoomQuery();
  return !query || query.matches;
};

/// Whether the pane is wide enough for the card beside the column.
export function useComputerUsePreviewRoom(): boolean {
  return useSyncExternalStore(subscribeRoom, hasRoom, hasRoom);
}

/// Turns moving and full size on or off (Labs > Show Preview Features, paneSnapshot.ts applyPreview).
export function setComputerUsePreviewControls(on: boolean): void {
  if (controls === on) return;
  controls = on;
  notify();
}

export const computerUsePreviewControls = (): boolean => controls;

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

export function useComputerUsePreview(): ComputerUsePreview | null {
  return shownBy.use();
}

/// Whether the card can move and go full size (Labs > Show Preview Features).
export function useComputerUsePreviewControls(): boolean {
  return useSyncExternalStore(subscribe, computerUsePreviewControls, computerUsePreviewControls);
}

/// `card` with the person's moves over it, redrawn on each move, whoever supplied the card.
export function useComputerUsePreviewMoves(card: ComputerUsePreview | null): ComputerUsePreview | null {
  // The session's move, manual width and closed flag are the snapshots (a move stores a new object), so a memoized render (React Compiler) keys on them; an unused store read let the compiler keep the pre-move card.
  const view = usePaneView();
  const session = card?.session;
  const moveOf = useCallback(
    () => (session === undefined ? undefined : movesByView.get(view)?.get(session)),
    [view, session],
  );
  const widthOf = useCallback(
    () => (session === undefined ? undefined : widthsByView.get(view)?.get(session)),
    [view, session],
  );
  const closedOfSession = useCallback(() => session !== undefined && goneHere(view, session), [view, session]);
  const move = useSyncExternalStore(subscribe, moveOf, moveOf);
  const width = useSyncExternalStore(subscribe, widthOf, widthOf);
  const closedHere = useSyncExternalStore(subscribe, closedOfSession, closedOfSession);
  const movable = useComputerUsePreviewControls();
  return card && withMove(card, move, width, closedHere, movable);
}

declare global {
  interface Window {
    /// The old host's script for the `computerUsePreview` event (CmuxNextAgentPane AgentPaneComputerUsePreview).
    cmuxAcpmuxComputerUsePreview?: (value: unknown) => void;
  }
}
if (typeof window !== "undefined") window.cmuxAcpmuxComputerUsePreview = setComputerUsePreview;
