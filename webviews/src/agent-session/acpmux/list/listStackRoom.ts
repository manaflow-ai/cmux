// What the room under the anchored list's last row keeps apart from the bottom stack's reach
// (https://github.com/manaflow-ai/cmux/issues/66758: "the transcript keeps shifting up and down" while
// an agent works). The stack's reach over the view's foot is room under the last row, so every change
// of the stack would move every row of a view that follows. These parts of it move none:
// - the running tray: what the reader opens in it lies over the rows' foot, and a line that leaves on
//   its own while a turn runs keeps its room under the rows, so the next line comes back into it;
// - a notice (noticeSlotModel.ts `DOCK_NOTICE`): one that comes lies over the rows' foot, within the
//   rest gap if it is a line, and one the room took keeps its room when it goes;
// - the saved copy's stack (chatSnapshot/live.ts `chatSnapshotDock`): room it took that the live stack
//   lacks until acpmux's state comes stays under the rows, so the swap moves no row;
// - a queued prompt's card that leaves as the prompt is sent: its room stays under the rows for the
//   prompt's row, which comes as the latest row a moment later (the shipped list's `floor`). Dropped,
//   the rows came down by the card and went back up with the prompt;
// - the composer's card that a send clears: the lines it gives back stay under the rows until the
//   prompt's row comes or rows grow, so a send never draws the rows down before they rise (the shipped
//   list's `sendHoldPx`);
// - any part, while the reader is scrolled up: the room stays as it was when they left the end, so a
//   composer that grows or shrinks a line moves no row and no scrollbar, and the content's end never
//   comes up under them. Back at the end, room the stack no longer reaches stays until rows grow into
//   it (the shipped list's `heldRoom`).
// The rule is the shipped list's (conversation/roomUnder.ts `stackHolds`). What is kept as blank room
// for a tray line or a notice goes when rows grow into it, at Jump to latest, and once the view is
// still (the engine's timer, as the room a running turn's rows gave back: listTailRoom.ts). What lies
// over the rows' foot goes into the room when rows grow, at Jump to latest, and at the reader's wheel
// past the end.
//
// Pure: no DOM, and the clock is the caller's (`StackPass.now`). `listEngine.ts` keeps the result and
// takes it out of the room under the rows.

import { ROWS_MOVED_PX, stackHolds } from "../conversation/roomUnder";
import { type LayoutGeometry } from "../conversationGeometry";
import { type AcpmuxRow } from "../model";
import { indexOfId } from "./listPlacement";

/// How long a view that follows keeps the room a queued prompt's card left, for the prompt's row to
/// come (VirtualTranscript `FLOOR_HOLD_MS`).
export const SENT_ROOM_MS = 1000;
/// How long the room a withdrawn prompt's card left is kept after the last pass of a running turn: a
/// reply that streams fills it, a tool call or a thinking turn has nothing to (VirtualTranscript
/// `WITHDRAWN_HOLD_MS`).
export const WITHDRAWN_ROOM_MS = 250;
/// How long after a send the composer's card may still give its lines back to the room kept for the
/// send (VirtualTranscript `SEND_RISE_MS`).
export const SEND_WINDOW_MS = 1000;

/// The stack as measured (useListView.ts `useListDock`): how far it reaches over the view's foot, of
/// that the running tray's height, the notices' height and the composer card's height, and the room
/// the saved copy's stack took. `queued`: the prompts that wait in its queue, drawn or folded away.
export type StackParts = {
  space: number;
  tray: number;
  notice: number;
  copy: number;
  card?: number;
  queued?: readonly string[];
};

/// What the room has taken of the stack, as of the last pass.
export type StackBase = {
  /// The tray's and the notices' height the room has taken.
  tray: number;
  notice: number;
  /// The reader opened or folded something in the tray, and the room has not taken it yet.
  toggled: boolean;
  /// The stack's reach, its queue and its composer card.
  space: number;
  queued: readonly string[];
  card: number;
  /// The room kept for the rows of prompts whose cards left the queue (`sentIds`), until `sentUntil`.
  /// `sentFor`: one of them is on its way (not withdrawn, as of this pass: the queue's update can come
  /// before acpmux's `queue_removed`): the room waits once, `SENT_ROOM_MS`. Kept only for withdrawn
  /// ones, each pass in which the running turn's rows change renews the wait (`WITHDRAWN_ROOM_MS`).
  sent: number;
  sentIds: readonly string[];
  sentFor: boolean;
  sentUntil: number;
  /// The sends the pane has counted, and until when the last one's window is open.
  sends: number;
  sendUntil: number;
  /// The room kept for the lines a send's cleared composer card gave back.
  cleared: number;
  /// The room the stack has under the rows (its reach, less what lies over the rows' foot, plus what
  /// is kept under them). Undefined: none taken yet, the next pass takes the stack as it is.
  reach: number | undefined;
  /// The last pass did not follow the latest row: its room stayed as it was (`reach`).
  left: boolean;
  /// Of `reach`, the room the reader came back down to that the stack no longer reaches.
  kept: number;
};

/// A frame's part of the stack. `over`: how much less room than the stack's reach the rows keep under
/// them: over 0 that much of the stack lies over their foot, under 0 that much blank room stays under
/// them. `opened`: of it, what the reader opened in the tray. `blank`: the blank room held for a tray
/// line or a notice that left, which goes once the view is still. `until`: when the room changes with
/// no other pass (the wait for a sent prompt's row ends), undefined for never.
export type StackRoom = StackBase & { over: number; opened: number; blank: number; until: number | undefined };

const NO_IDS: readonly string[] = [];
const NONE: StackRoom = {
  tray: 0,
  notice: 0,
  toggled: false,
  space: 0,
  queued: NO_IDS,
  card: 0,
  sent: 0,
  sentIds: NO_IDS,
  sentFor: false,
  sentUntil: 0,
  sends: 0,
  sendUntil: 0,
  cleared: 0,
  reach: undefined,
  left: false,
  kept: 0,
  over: 0,
  opened: 0,
  blank: 0,
  until: undefined,
};
type MutableSendRooms = {
  sent: number;
  sentIds: readonly string[];
  sentFor: boolean;
  sentUntil: number;
  cleared: number;
  sendUntil: number;
  sends: number;
};
const SEND_ROOMS_SCRATCH: MutableSendRooms = {
  sent: 0,
  sentIds: NO_IDS,
  sentFor: false,
  sentUntil: 0,
  cleared: 0,
  sendUntil: 0,
  sends: 0,
};

/// What a pass knows besides the stack's parts (`stackRoomFor`).
export type StackPass = {
  follows: boolean;
  running: boolean;
  lineLast: boolean;
  rowsGrew: number;
  restExtra: number;
  /// The pass's time (ms, the engine's clock) and the sends the pane has counted. Not given: 0.
  now?: number;
  sends?: number;
  /// A prompt's row came at the rows' end since the last pass (`promptCame`).
  promptCame?: boolean;
  /// Whether prompt `id`'s row is among the rows (transcript/arrivals.ts `promptLanded`), and whether
  /// the prompt was withdrawn from the queue: no row comes for that one. Not given: neither.
  landed?: (id: string) => boolean;
  withdrawn?: (id: string) => boolean;
};

/// Whether a prompt's row came at the end of `rows` since `before` (the rows of the last pass): a row
/// of the reader's at a place where `before` has another row or none. Read from the end to the last
/// rows of `before`, O(rows that came), as the shipped list does (VirtualTranscript `sendHoldPx`).
export function promptCame(
  before: readonly { readonly kind: string; readonly id: string }[],
  rows: readonly { readonly kind: string; readonly id: string }[],
): boolean {
  for (let index = rows.length - 1; index >= Math.max(0, before.length - 2); index -= 1) {
    const row = rows[index]!;
    if (row.kind === "user" && row.id !== before[index]?.id) return true;
  }
  return false;
}

/// Rows placed with nothing over the first one, and where they end.
export type PlacedRows = { rows: readonly AcpmuxRow[]; geometry: LayoutGeometry; end: number };

/// Rows after the first one in view in which one that stayed is looked for.
const REACH = 8;

/**
 * How far the rows the reader sees grew from `before` to `now`, in px (under 0: they gave back): the
 * change of the height from the first row in view (`viewTop`, in `before`'s offsets) to the rows' end.
 * A page of older rows that lands over the view, or a row measured there, moves no row in view: it is
 * no growth, and takes nothing the room holds. With no row of the view left in `now`, the change of
 * the whole height.
 */
export function grewInView(before: PlacedRows & { viewTop: number }, now: PlacedRows): number {
  const { geometry, rows, viewTop } = before;
  const count = Math.min(rows.length, geometry.count);
  if (count > 0) {
    let index = Math.max(0, Math.min(count - 1, geometry.upperBoundTop(viewTop) - 1));
    while (index < count - 1 && geometry.topAt(index) + geometry.heightAt(index) <= viewTop) index += 1;
    for (const last = Math.min(count, index + REACH); index < last; index += 1) {
      const at = indexOfId(now.rows, rows[index]!.id, index);
      if (at >= 0 && at < now.geometry.count)
        return now.end - now.geometry.topAt(at) - (before.end - geometry.topAt(index));
    }
  }
  return now.end - before.end;
}

/// `ids`, or `base`'s list when it holds the same ids in the same order.
function sameIds(base: readonly string[] | undefined, ids: readonly string[]): readonly string[] {
  if (base === ids) return base;
  if (!base || base.length !== ids.length) return ids;
  for (let index = 0; index < ids.length; index += 1) {
    if (base[index] !== ids[index]) return ids;
  }
  return base;
}

function hasComing(ids: readonly string[], withdrawn: ((id: string) => boolean) | undefined): boolean {
  const len = ids.length;
  if (len === 0) return false;
  if (!withdrawn) return true;
  for (let index = 0; index < len; index += 1) {
    if (!withdrawn(ids[index]!)) return true;
  }
  return false;
}

function mergeUniqueIds(first: readonly string[], second: readonly string[]): readonly string[] {
  const fl = first.length;
  const sl = second.length;
  if (fl === 0) return second;
  if (sl === 0) return first;
  if (fl + sl <= 8) {
    const out: string[] = [];
    for (let index = 0; index < fl; index += 1) {
      const id = first[index]!;
      if (!out.includes(id)) out.push(id);
    }
    for (let index = 0; index < sl; index += 1) {
      const id = second[index]!;
      if (!out.includes(id)) out.push(id);
    }
    return out;
  }
  const seen = new Set<string>(first);
  for (let index = 0; index < sl; index += 1) seen.add(second[index]!);
  return Array.from(seen);
}

/// The blank room kept under the rows for what left the stack with a send, after a pass.
type SendRooms = Pick<StackBase, "sent" | "sentIds" | "sentFor" | "sentUntil" | "cleared" | "sendUntil" | "sends">;

/**
 * The room kept for a send's part of the stack that left since `base`, while the view follows:
 * - `cleared`: the lines the composer's card gave back within a send's window. A send clears the card
 *   in a pass of its own, before or after the pass that brings its prompt's row: drawn down by the
 *   lines in one and up by the prompt in the other, the rows bounced. Absorbed smoothly by `rowsGrew`
 *   (so a prompt bubble shorter than the collapsed composer never drops the transcript down);
 * - `sent`: what the stack's reach dropped by with a queued prompt's card. Kept for a prompt on its
 *   way (not withdrawn, its row not there yet) for `SENT_ROOM_MS`, and for any card while a turn runs,
 *   whose reply fills it, for `WITHDRAWN_ROOM_MS` after the turn's rows last changed. Which prompts
 *   are withdrawn is read anew each pass: one whose `queue_removed` comes after its card left brings
 *   no row, and with no turn running its room goes in that pass.
 * Rows that grow fill each once (`cleared` first), and a stack that grows again comes into them
 * first: the content's end stays where it was. Scrolled up nothing is given: the room stays whole
 * there (`reach`).
 */
function sendRoomsFor(
  base: StackBase | undefined,
  parts: StackParts,
  queued: readonly string[],
  pass: StackPass,
): SendRooms {
  const now = pass.now ?? 0;
  const sends = pass.sends ?? 0;
  if (!base) {
    SEND_ROOMS_SCRATCH.sent = 0;
    SEND_ROOMS_SCRATCH.sentIds = NO_IDS;
    SEND_ROOMS_SCRATCH.sentFor = false;
    SEND_ROOMS_SCRATCH.sentUntil = 0;
    SEND_ROOMS_SCRATCH.cleared = 0;
    SEND_ROOMS_SCRATCH.sendUntil = 0;
    SEND_ROOMS_SCRATCH.sends = sends;
    return SEND_ROOMS_SCRATCH;
  }
  // Another count in the same chat is a send: its window opens with the pass that hears of it.
  const sendUntil = base.sends !== sends ? now + SEND_WINDOW_MS : base.sendUntil;
  const dropped = Math.max(0, base.space - parts.space);
  // What rows that grew and a stack that grew again fill, once.
  let fill = Math.max(0, parts.space - base.space) + (pass.rowsGrew > ROWS_MOVED_PX ? pass.rowsGrew : 0);
  const cardDrop = base.card - (parts.card ?? 0);
  const gaveCard = pass.follows && now < sendUntil && cardDrop > ROWS_MOVED_PX ? Math.min(cardDrop, dropped) : 0;
  let cleared = 0;
  if (pass.follows) {
    const clearRoom = base.cleared + gaveCard;
    cleared = Math.max(0, clearRoom - fill);
    fill -= clearRoom - cleared;
  }
  let left: readonly string[] = NO_IDS;
  if (base.queued !== queued && base.queued.length > 0) {
    const bq = base.queued;
    const ql = queued.length;
    const landed = pass.landed;
    let acc: string[] | undefined;
    for (let index = 0; index < bq.length; index += 1) {
      const id = bq[index]!;
      if ((ql === 0 || !queued.includes(id)) && !landed?.(id)) {
        if (!acc) acc = [id];
        else acc.push(id);
      }
    }
    if (acc) left = acc;
  }
  const withdrawn = pass.withdrawn;
  const onItsWay = hasComing(left, withdrawn);
  const gaveQueue =
    pass.follows && left.length > 0 && (pass.running || onItsWay) && dropped - gaveCard > ROWS_MOVED_PX
      ? dropped - gaveCard
      : 0;
  // The wait is over, or only withdrawn prompts' room is kept and no turn runs to fill it.
  const gone = now >= base.sentUntil || (!hasComing(base.sentIds, withdrawn) && !pass.running);
  const held = base.sent > 0 && !gone ? base.sent : 0;
  const sentRoom = held + gaveQueue;
  const sent = Math.max(0, sentRoom - fill);
  if (sent <= 0) {
    SEND_ROOMS_SCRATCH.sent = 0;
    SEND_ROOMS_SCRATCH.sentIds = NO_IDS;
    SEND_ROOMS_SCRATCH.sentFor = false;
    SEND_ROOMS_SCRATCH.sentUntil = 0;
    SEND_ROOMS_SCRATCH.cleared = cleared;
    SEND_ROOMS_SCRATCH.sendUntil = sendUntil;
    SEND_ROOMS_SCRATCH.sends = sends;
    return SEND_ROOMS_SCRATCH;
  }
  const sentIds = sameIds(
    base.sentIds,
    held > 0 ? (gaveQueue > 0 ? mergeUniqueIds(base.sentIds, left) : base.sentIds) : left,
  );
  const sentFor = hasComing(sentIds, withdrawn);
  // One wait for a prompt on its way. For withdrawn ones the wait starts anew while the turn's rows
  // change, and a pass that changes none (a timer of the view's, another render) leaves it.
  const waits = held > 0 && base.sentFor === sentFor && (sentFor || Math.abs(pass.rowsGrew) <= ROWS_MOVED_PX);
  const sentUntil = waits ? base.sentUntil : now + (sentFor ? SENT_ROOM_MS : WITHDRAWN_ROOM_MS);
  SEND_ROOMS_SCRATCH.sent = sent;
  SEND_ROOMS_SCRATCH.sentIds = sentIds;
  SEND_ROOMS_SCRATCH.sentFor = sentFor;
  SEND_ROOMS_SCRATCH.sentUntil = sentUntil;
  SEND_ROOMS_SCRATCH.cleared = cleared;
  SEND_ROOMS_SCRATCH.sendUntil = sendUntil;
  SEND_ROOMS_SCRATCH.sends = sends;
  return SEND_ROOMS_SCRATCH;
}

/// `next`, or `base` when it says the same: a frame that changed nothing keeps its object.
function sameOrNewRoom(
  base: StackBase | undefined,
  rooms: SendRooms,
  tray: number,
  notice: number,
  toggled: boolean,
  space: number,
  queued: readonly string[],
  card: number,
  reach: number | undefined,
  left: boolean,
  kept: number,
  over: number,
  opened: number,
  blank: number,
  until: number | undefined,
): StackRoom {
  if (base !== undefined) {
    const was = base as Partial<StackRoom>;
    if (
      was.tray === tray &&
      was.notice === notice &&
      was.toggled === toggled &&
      was.space === space &&
      was.queued === queued &&
      was.card === card &&
      was.sent === rooms.sent &&
      was.sentIds === rooms.sentIds &&
      was.sentFor === rooms.sentFor &&
      was.sentUntil === rooms.sentUntil &&
      was.sends === rooms.sends &&
      was.sendUntil === rooms.sendUntil &&
      was.cleared === rooms.cleared &&
      was.reach === reach &&
      was.left === left &&
      was.kept === kept &&
      was.over === over &&
      was.opened === opened &&
      was.blank === blank &&
      was.until === until
    ) {
      return was as StackRoom;
    }
  }
  return {
    tray,
    notice,
    toggled,
    space,
    queued,
    card,
    sent: rooms.sent,
    sentIds: rooms.sentIds,
    sentFor: rooms.sentFor,
    sentUntil: rooms.sentUntil,
    sends: rooms.sends,
    sendUntil: rooms.sendUntil,
    cleared: rooms.cleared,
    reach,
    left,
    kept,
    over,
    opened,
    blank,
    until,
  };
}

/**
 * The stack's part of the room for `parts`. `base`: what the room took as of the last pass, undefined
 * for a chat's first frame (a notice drawn then lies over the rows' foot, as in the chat's saved copy).
 *
 * `follows`: the view follows the latest row. Scrolled up the room stays as the last pass left it
 * (`reach`), whatever the stack does: no row and no scrollbar moves with it, and the content's end
 * never comes up under a reader. The tray is taken as it is meanwhile (what the reader opened is a
 * scroll away), and a notice waits for the view to follow again. Back at the end, room the stack no
 * longer reaches stays (`kept`) until rows grow into it.
 * `running`: a turn runs (the tray's own shrink keeps its room only then). `lineLast`: the last row is
 * the running turn's live line, which the tray covers by half its rest gap at most. `rowsGrew`: the
 * growth since `base` of the rows the reader sees, in px: rows that move anyway take what is held with them.
 */
export function stackRoomFor(base: StackBase | undefined, parts: StackParts, pass: StackPass): StackRoom {
  const queued = sameIds(base?.queued, parts.queued ?? NO_IDS);
  const sends = pass.sends ?? 0;
  // A stack in the page's flow, or none: nothing reaches over the view.
  if (!(parts.space > 0)) {
    if (queued.length === 0 && sends === 0) return NONE;
    SEND_ROOMS_SCRATCH.sent = 0;
    SEND_ROOMS_SCRATCH.sentIds = NO_IDS;
    SEND_ROOMS_SCRATCH.sentFor = false;
    SEND_ROOMS_SCRATCH.sentUntil = 0;
    SEND_ROOMS_SCRATCH.cleared = 0;
    SEND_ROOMS_SCRATCH.sendUntil = 0;
    SEND_ROOMS_SCRATCH.sends = sends;
    return sameOrNewRoom(base, SEND_ROOMS_SCRATCH, 0, 0, false, 0, queued, 0, undefined, false, 0, 0, 0, 0, undefined);
  }
  const from = base ?? NONE;
  const now = pass.now ?? 0;
  const rooms = sendRoomsFor(base, parts, queued, pass);
  const card = parts.card ?? 0;
  const clearedQuiet = !pass.running && rooms.cleared > 0 && now >= rooms.sendUntil;
  const clearedWake = !pass.running && rooms.cleared > 0 && now < rooms.sendUntil ? rooms.sendUntil : undefined;
  const sentWake = rooms.sent > 0 ? rooms.sentUntil : undefined;
  const until =
    sentWake !== undefined && clearedWake !== undefined ? Math.min(sentWake, clearedWake) : (sentWake ?? clearedWake);
  if (!pass.follows) {
    const noticeHold = Math.min(parts.notice - from.notice, parts.space);
    const reach = from.reach ?? parts.space - noticeHold + rooms.sent;
    return sameOrNewRoom(
      base,
      rooms,
      parts.tray,
      from.notice,
      false,
      parts.space,
      queued,
      card,
      reach,
      true,
      0,
      parts.space - reach,
      0,
      0,
      until,
    );
  }
  const holds = stackHolds(
    {
      following: true,
      sessionSwitched: false,
      openedAtLatest: true,
      // The composer card's growth is room at once on this list: its rows rise with the card.
      overlayDock: false,
      dockCard: 0,
      dockSpace: parts.space,
      dockTray: parts.tray,
      dockNotice: parts.notice,
      copyDock: parts.copy,
      restExtra: pass.restExtra,
      lineLast: pass.lineLast,
      rowsGrew: pass.rowsGrew,
      running: pass.running,
      bases: { tray: from.tray, trayToggled: from.toggled, card: 0, cardRest: 0, notice: from.notice },
    },
    false,
  );
  // The toggle is spent once the room holds none of it and the rows moved, or the tray went.
  const spent = Math.abs(holds.trayHold) <= 0.5 && pass.rowsGrew > ROWS_MOVED_PX;
  const own = parts.space - (holds.trayHold + holds.noticeHold - holds.copyHold) + rooms.sent + rooms.cleared;
  // The room the reader came back down to ends where it did: rows that grow come into it, and so does
  // a stack that reaches further again.
  const grew = pass.rowsGrew > ROWS_MOVED_PX ? pass.rowsGrew : 0;
  const kept =
    from.reach !== undefined && (from.left || from.kept > ROWS_MOVED_PX) ? Math.max(0, from.reach - grew - own) : 0;
  const reach = own + (kept > ROWS_MOVED_PX ? kept : 0);
  const blank = Math.max(0, -holds.trayHold) + Math.max(0, -holds.noticeHold) + (clearedQuiet ? rooms.cleared : 0);
  return sameOrNewRoom(
    base,
    rooms,
    holds.trayBase,
    parts.notice - holds.noticeHold,
    from.toggled && parts.tray > 0 && !spent,
    parts.space,
    queued,
    card,
    reach,
    false,
    reach - own,
    parts.space - reach,
    Math.max(0, holds.trayHold),
    blank,
    until,
  );
}

/// `base` with other values: nothing of a frame's own.
function makeBase(
  base: StackBase,
  tray: number,
  notice: number,
  toggled: boolean,
  sent: number,
  sentIds: readonly string[],
  sentFor: boolean,
  sentUntil: number,
  cleared: number,
  reach: number | undefined,
  left: boolean,
  kept: number,
): StackBase {
  return {
    tray,
    notice,
    toggled,
    space: base.space,
    queued: base.queued,
    card: base.card,
    sent,
    sentIds,
    sentFor,
    sentUntil,
    sends: base.sends,
    sendUntil: base.sendUntil,
    cleared,
    reach,
    left,
    kept,
  };
}

/// `base` with the reader's toggle in the tray set or spent.
export const stackToggled = (base: StackBase, toggled: boolean): StackBase =>
  base.toggled === toggled
    ? base
    : makeBase(
        base,
        base.tray,
        base.notice,
        toggled,
        base.sent,
        base.sentIds,
        base.sentFor,
        base.sentUntil,
        base.cleared,
        base.reach,
        base.left,
        base.kept,
      );

/// What the room has taken once it takes all of `parts` (Jump to latest, a send): nothing lies over
/// the rows' foot and no blank room is held. `base` itself when that is so already.
export function stackTaken(base: StackBase, parts: StackParts): StackBase {
  const taken = !base.toggled && Math.abs(base.tray - parts.tray) <= 0.5 && Math.abs(base.notice - parts.notice) <= 0.5;
  if (taken && base.sent <= 0 && base.cleared <= 0 && base.kept <= 0 && !base.left) return base;
  return makeBase(base, parts.tray, parts.notice, false, 0, NO_IDS, false, 0, 0, undefined, false, 0);
}

/// What the room has taken once the blank room held goes (the still view's timer): the part of the tray
/// and of the notices that left, plus leftover `cleared` room once idle past `sendUntil` (so a short reply,
/// stopped turn, or failed send never leaves dead bottom padding indefinitely). What lies over the rows'
/// foot stays, and so does what is kept for an active send and for the reader. `base` itself with none held.
export function stackBlankGiven(
  base: StackBase,
  parts: StackParts,
  options?: { now?: number; running?: boolean },
): StackBase {
  const dropCleared =
    base.cleared > 0 && options?.running !== true && (options?.now === undefined || options.now >= base.sendUntil);
  if (base.tray <= parts.tray && base.notice <= parts.notice && !dropCleared) return base;
  return makeBase(
    base,
    Math.min(base.tray, parts.tray),
    Math.min(base.notice, parts.notice),
    base.toggled,
    base.sent,
    base.sentIds,
    base.sentFor,
    base.sentUntil,
    dropCleared ? 0 : base.cleared,
    base.reach,
    base.left,
    base.kept,
  );
}

/// What the room has taken once it takes the tray as it is under a view that stops following (the
/// reader's wheel past the end over a list they opened): the next pass takes the stack's reach anew.
export function stackTrayGiven(base: StackBase, parts: StackParts): StackBase {
  return makeBase(
    base,
    parts.tray,
    base.notice,
    false,
    base.sent,
    base.sentIds,
    base.sentFor,
    base.sentUntil,
    base.cleared,
    undefined,
    base.left,
    0,
  );
}
