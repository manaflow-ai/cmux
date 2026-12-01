// The chat's live computer-use preview card (`computerUsePreview`, CmuxNextAgentPane
// AgentPaneComputerUsePreview). While the agent drives an app, the host pushes the app's name and
// newest frame; at session end, `done` keeps the last frame. The host owns the card; the page draws
// it and sends clicks as `chat.computerUsePreview {action}` (`open`: Agent Activity on the session,
// `close`: hide). A module store, so a push arriving before the chat mounts is kept.
//
// The card never covers the chat: while shown, the column's end moves in by
// `computerUsePreviewReserve` (`--cv-inset-end`). Its size follows the pane: small is a share of the
// pane's width (`computerUsePreviewWidth`), enlarged a larger share of its width and height. A pane too narrow for that shows no card. With
// Session Info open, the card sits under its card (session-info/underSessionInfo.ts). Floating, the
// column keeps its room, so Session Info never reflows the chat; Settings Push always's column keeps
// the chat clear of both.
//
// The person can drag, enlarge, fill the pane and dismiss it (Leo, 2026-11-22, asked where the preview
// of the running situation was, and for "the ability to drag it around and" hide it). Dismissed, it is
// gone for the session with nothing left in its place (no Show Preview chip, 2026-12-01). Place and visibility belong to the daemon (cmux-tui remote_host/computer_use_preview_place.rs):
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
import { useSyncExternalStore } from "react";
import { usePaneView, viewStore } from "../paneViewStore";

/// The small card's width: a share of the pane's width, kept between a floor and a ceiling
/// (computerUsePreview.css --cu-preview-small: clamp(180px, 28vw, 320px)).
export const COMPUTER_USE_PREVIEW_WIDTH = { min: 180, share: 0.28, max: 320 } as const;
/// The room the card keeps beyond its width: 12px from the pane edge and a 12px gap to the column.
const COMPUTER_USE_PREVIEW_MARGINS = 24;

/// The small card's width in a pane `paneWidth` px wide.
export function computerUsePreviewWidth(paneWidth: number): number {
  const { min, share, max } = COMPUTER_USE_PREVIEW_WIDTH;
  return Math.round(Math.min(max, Math.max(min, paneWidth * share)));
}

/// The card's room at the chat's right in a pane `paneWidth` px wide: its width and margins.
export function computerUsePreviewReserve(paneWidth: number): number {
  return Math.round(computerUsePreviewWidth(paneWidth) + COMPUTER_USE_PREVIEW_MARGINS);
}
/// The narrowest pane that shows the card; narrower leaves too narrow a column.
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
/// Fractions (0 left/top, 1 right/bottom) of the room around the card, so it stays in the pane at any size; plus its size.
export type ComputerUsePreviewPlace = { x: number; y: number; size: ComputerUsePreviewSize };
/// A new session's place: top right, small.
export const DEFAULT_COMPUTER_USE_PREVIEW_PLACE: ComputerUsePreviewPlace = { x: 1, y: 0, size: "small" };
/// The person's change, the page's own until the host's push agrees.
export type ComputerUsePreviewMove = Partial<ComputerUsePreviewPlace> & { hidden?: boolean };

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
  const windowWidth = typeof width === "number" && Number.isFinite(width) && width > 0 ? width : undefined;
  return { x: raw.x, y: raw.y, click: raw.click, ...(windowWidth ? { windowWidth } : {}) };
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
  return { x: raw.x, y: raw.y, visible: raw.visible, ...(ageMs === undefined ? {} : { ageMs }), idle };
}

/// The push's telepointers, or undefined if none read.
function readTelepointers(value: unknown): ComputerUsePreviewTelepointers | undefined {
  const raw = value as { agent?: unknown; person?: unknown } | null | undefined;
  if (!raw || typeof raw !== "object") return undefined;
  const agent = readTelepointer(raw.agent);
  const person = readTelepointer(raw.person);
  if (!agent && !person) return undefined;
  return { ...(agent ? { agent } : {}), ...(person ? { person } : {}) };
}

const SIZES: readonly ComputerUsePreviewSize[] = ["small", "large", "full"];
const isSize = (value: unknown): value is ComputerUsePreviewSize => SIZES.includes(value as ComputerUsePreviewSize);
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
/// The session closed in a view: hidden at once, before the host's push.
const closedBy = viewStore<string | undefined>(undefined);
/// The person's moves the host has not echoed, by view and session: drawn in that view until its push agrees.
const movesByView = new Map<string | null, Map<string, ComputerUsePreviewMove>>();
function movesOf(view: string | null): Map<string, ComputerUsePreviewMove> {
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

/// Redraws `view`'s card, or every view's (moves and Labs controls touch all).
function notify(view?: string | null): void {
  const views = view === undefined ? new Set([...cards.views(), ...shownBy.views()]) : [view];
  for (const each of views) shownBy.set(withMoves(each), each);
  for (const listener of listeners) listener();
}

function withMoves(view: string | null): ComputerUsePreview | null {
  const card = cards.get(view);
  return card && withMove(card, movesOf(view).get(card.session), card.session === closedBy.get(view), controls);
}

/// `card` with `move` over it; `closedHere`: closed on this page; `movable`: Labs controls on.
function withMove(
  card: ComputerUsePreview,
  move: ComputerUsePreviewMove | undefined,
  closedHere: boolean,
  movable: boolean,
): ComputerUsePreview | null {
  // Dismissed here or by the host: gone, nothing left in its place.
  if (closedHere || card.hidden === true || move?.hidden === true) return null;
  if (!movable) {
    // Top right card: only size follows the person.
    const size = move?.size ?? card.place?.size;
    return { ...card, place: { ...DEFAULT_COMPUTER_USE_PREVIEW_PLACE, size: size === "large" ? "large" : "small" } };
  }
  if (!move) return card;
  const { hidden: _hidden, ...place } = move;
  return { ...card, place: { ...(card.place ?? DEFAULT_COMPUTER_USE_PREVIEW_PLACE), ...place } };
}

/// Whether the host's card already matches the person's move.
function echoes(card: ComputerUsePreview, move: ComputerUsePreviewMove): boolean {
  if (!card.place) return false;
  const { hidden, ...place } = move;
  if (hidden !== undefined && (card.hidden === true) !== hidden) return false;
  return samePlace(card.place, { ...card.place, ...place });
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
  return {
    session: raw.session,
    app: typeof raw.app === "string" ? raw.app : "",
    done,
    frame: raw.frame,
    ...(isImage(raw.icon) ? { icon: raw.icon } : {}),
    ...(pointer ? { pointer } : {}),
    ...(telepointers ? { telepointers } : {}),
    ...(place ? { place } : {}),
    ...(raw.hidden === true ? { hidden: true } : {}),
  };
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
    closedBy.get(view) === next.session &&
    current?.session === next.session &&
    current.hidden === true &&
    next.hidden !== true &&
    !movesOf(view).has(next.session)
  )
    closedBy.set(undefined, view);
  cards.set(next, view);
  // The host speaks for the place once its push matches the person's ask.
  const moves = movesOf(view);
  const move = next ? moves.get(next.session) : undefined;
  if (next && move && echoes(next, move)) moves.delete(next.session);
  notify(view);
}

export function currentComputerUsePreview(view: string | null = null): ComputerUsePreview | null {
  return shownBy.get(view);
}

/// Hides `session`'s card here at once (close button); the host's push agrees later.
export function closeComputerUsePreview(session: string, view: string | null = null): void {
  if (closedBy.get(view) === session && movesOf(view).get(session)?.hidden === true) return;
  closedBy.set(session, view);
  moveComputerUsePreview(session, { hidden: true }, view);
}

/// The person moved, resized, hid or showed `session`'s card: drawn at once until the host agrees.
export function moveComputerUsePreview(
  session: string,
  move: ComputerUsePreviewMove,
  view: string | null = null,
): void {
  const moves = movesOf(view);
  if (moves.size >= 16 && !moves.has(session)) moves.clear();
  moves.set(session, { ...moves.get(session), ...move });
  notify(view);
}

/// The place the card draws at.
export const computerUsePreviewPlace = (preview: ComputerUsePreview): ComputerUsePreviewPlace =>
  preview.place ?? DEFAULT_COMPUTER_USE_PREVIEW_PLACE;

/// Whether the card sits where the column keeps its room (top right, small, shown); moved, larger or hidden, the column reclaims it. With Labs controls off (`movable` false) the column keeps room at either size.
export function computerUsePreviewDocked(preview: ComputerUsePreview, movable = true): boolean {
  if (preview.hidden) return false;
  if (!movable) return true;
  return samePlace(computerUsePreviewPlace(preview), DEFAULT_COMPUTER_USE_PREVIEW_PLACE);
}

/// Pixels a press may move before it is a drag, not a click.
export const COMPUTER_USE_PREVIEW_DRAG_SLOP = 4;

/// A drag of `delta` px from fraction `from` in a room `room` px long (pane side less card and margins): the new fraction, kept inside.
export function dragFraction(from: number, delta: number, room: number): number {
  if (!(room > 0)) return clampFraction(from);
  return clampFraction(from + delta / room);
}

/// The app's name the card's label says: trimmed, or none.
export const computerUsePreviewTitle = (preview: ComputerUsePreview): string | undefined =>
  preview.app.trim() || undefined;

const roomQuery = `(min-width: ${COMPUTER_USE_PREVIEW_MIN_PANE}px)`;
const subscribeRoom = (listener: () => void) => {
  if (typeof window === "undefined" || !window.matchMedia) return () => undefined;
  const query = window.matchMedia(roomQuery);
  query.addEventListener("change", listener);
  return () => query.removeEventListener("change", listener);
};
const hasRoom = () => typeof window === "undefined" || !window.matchMedia || window.matchMedia(roomQuery).matches;

/// Whether the pane is wide enough for the card beside the column.
export function useComputerUsePreviewRoom(): boolean {
  return useSyncExternalStore(subscribeRoom, hasRoom, hasRoom);
}

const subscribeWidth = (listener: () => void) => {
  if (typeof window === "undefined") return () => undefined;
  window.addEventListener("resize", listener);
  return () => window.removeEventListener("resize", listener);
};
const paneReserve = () => computerUsePreviewReserve(typeof window === "undefined" ? 0 : window.innerWidth);

/// The card's room at the column's end for this pane (one chat a page: the window is the pane, as the CSS's vw).
export function useComputerUsePreviewReserve(): number {
  return useSyncExternalStore(subscribeWidth, paneReserve, paneReserve);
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
  return () => listeners.delete(listener);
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
  // The session's move and closed flag are the snapshots (a move stores a new object), so a memoized render (React Compiler) keys on them; an unused store read let the compiler keep the pre-move card.
  const view = usePaneView();
  const session = card?.session;
  const moveOf = () => (session === undefined ? undefined : movesOf(view).get(session));
  const closedOf = () => session !== undefined && session === closedBy.get(view);
  const move = useSyncExternalStore(subscribe, moveOf, moveOf);
  const closedHere = useSyncExternalStore(subscribe, closedOf, closedOf);
  const movable = useComputerUsePreviewControls();
  return card && withMove(card, move, closedHere, movable);
}

declare global {
  interface Window {
    /// The old host's script for the `computerUsePreview` event (CmuxNextAgentPane AgentPaneComputerUsePreview).
    cmuxAcpmuxComputerUsePreview?: (value: unknown) => void;
  }
}
if (typeof window !== "undefined") window.cmuxAcpmuxComputerUsePreview = setComputerUsePreview;
