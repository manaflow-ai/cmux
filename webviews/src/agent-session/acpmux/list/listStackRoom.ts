// What the room under the anchored list's last row keeps apart from the bottom stack's reach
// (https://github.com/manaflow-ai/cmux/issues/66758: "the transcript keeps shifting up and down" while
// an agent works). The stack's reach over the view's foot is room under the last row, so every change
// of the stack would move every row of a view that follows. Four of its parts move none:
// - the running tray: what the reader opens in it lies over the rows' foot, and a line that leaves on
//   its own while a turn runs keeps its room under the rows, so the next line comes back into it;
// - a notice (noticeSlotModel.ts `DOCK_NOTICE`): one that comes lies over the rows' foot, within the
//   rest gap if it is a line, and one the room took keeps its room when it goes;
// - the saved copy's stack (chatSnapshot/live.ts `chatSnapshotDock`): room it took that the live stack
//   lacks until acpmux's state comes stays under the rows, so the swap moves no row;
// - a queued prompt's card that leaves as the prompt is sent: its room stays under the rows for the
//   prompt's row, which comes as the latest row a moment later (the shipped list's `floor`). Dropped,
//   the rows came down by the card and went back up with the prompt.
// The rule is the shipped list's (conversation/roomUnder.ts `stackHolds`). What is kept as blank room
// goes when rows grow into it, at Jump to latest, and once the view is still (the engine's timer, as
// the room a running turn's rows gave back: listTailRoom.ts). What lies over the rows' foot goes into
// the room when rows grow, at Jump to latest, and at the reader's wheel past the end.
//
// Pure: no DOM, no clock. `listEngine.ts` keeps the result and takes it out of the room under the rows.

import { ROWS_MOVED_PX, heldBlank, stackHolds } from "../conversation/roomUnder";

/// The stack as measured (useListView.ts `useListDock`): how far it reaches over the view's foot, of
/// that the running tray's height and the notices' height, and the room the saved copy's stack took.
/// `queued`: the prompts that wait in its queue, drawn or folded away.
export type StackParts = { space: number; tray: number; notice: number; copy: number; queued?: readonly string[] };

/// What the room has taken of the stack: the tray's and the notices' height. `toggled`: the reader
/// opened or folded something in the tray, and the room has not taken it yet. `space` and `queued`:
/// the stack's reach and its queue as of the last pass. `sent`: the room kept for the rows of prompts
/// whose cards left the queue.
export type StackBase = {
  tray: number;
  notice: number;
  toggled: boolean;
  space: number;
  queued: readonly string[];
  sent: number;
};

/// A frame's part of the stack. `over`: how much less room than the stack's reach the rows keep under
/// them: over 0 that much of the stack lies over their foot, under 0 that much blank room stays under
/// them. `opened`: of it, what the reader opened in the tray. `blank`: the blank room held for a tray
/// line or a notice that left, and for a sent prompt's row.
export type StackRoom = StackBase & { over: number; opened: number; blank: number };

const NO_IDS: readonly string[] = [];
const NONE: StackRoom = {
  tray: 0,
  notice: 0,
  toggled: false,
  space: 0,
  queued: NO_IDS,
  sent: 0,
  over: 0,
  opened: 0,
  blank: 0,
};

/// What a pass knows besides the stack's parts (`stackRoomFor`).
export type StackPass = {
  follows: boolean;
  running: boolean;
  lineLast: boolean;
  rowsGrew: number;
  restExtra: number;
  /// Whether prompt `id`'s row is among the rows (transcript/arrivals.ts `promptLanded`), and whether
  /// the prompt was withdrawn from the queue: no row comes for that one. Not given: neither.
  landed?: (id: string) => boolean;
  withdrawn?: (id: string) => boolean;
};

/// The room kept for the rows of prompts whose cards left the queue since `base`: what the stack's
/// reach dropped by with them, while the view follows. Kept for a prompt on its way (not withdrawn, its
/// row not there yet), and for any card while a turn runs, whose reply fills it. Rows that grow fill
/// it, and a stack that grows again comes into it first: the content's end stays where it was.
function sentRoomFor(base: StackBase | undefined, parts: StackParts, queued: readonly string[], pass: StackPass) {
  if (!base) return 0;
  const dropped = base.space - parts.space;
  const left = base.queued === queued ? NO_IDS : base.queued.filter((id) => !queued.includes(id) && !pass.landed?.(id));
  const kept = left.length > 0 && (pass.running || left.some((id) => !pass.withdrawn?.(id)));
  const gave = pass.follows && kept && dropped > ROWS_MOVED_PX ? dropped : 0;
  const filled = Math.max(0, -dropped) + (pass.rowsGrew > ROWS_MOVED_PX ? pass.rowsGrew : 0);
  return Math.max(0, base.sent + gave - filled);
}

/// `ids`, or `base`'s list when it holds the same ids in the same order.
function sameIds(base: readonly string[] | undefined, ids: readonly string[]): readonly string[] {
  return base && base.length === ids.length && ids.every((id, at) => base[at] === id) ? base : ids;
}

/**
 * The stack's part of the room for `parts`. `base`: what the room took as of the last pass, undefined
 * for a chat's first frame (a notice drawn then lies over the rows' foot, as in the chat's saved copy).
 *
 * `follows`: the view follows the latest row. Scrolled up no row moves with the room, so the tray is
 * room as far as it reaches (what the reader opened is a scroll away) and a part that left keeps its
 * room: the content's end never comes up under a reader. A notice waits for the view to follow again.
 * `running`: a turn runs (the tray's own shrink keeps its room only then). `lineLast`: the last row is
 * the running turn's live line, which the tray covers by half its rest gap at most. `rowsGrew`: the
 * rows' growth since `base`, in px: rows that move anyway take what is held with them.
 */
export function stackRoomFor(base: StackBase | undefined, parts: StackParts, pass: StackPass): StackRoom {
  const queued = sameIds(base?.queued, parts.queued ?? NO_IDS);
  // A stack in the page's flow, or none: nothing reaches over the view.
  if (!(parts.space > 0)) return queued.length === 0 ? NONE : same(base, { ...NONE, queued });
  const from = base ?? NONE;
  const sent = sentRoomFor(base, parts, queued, pass);
  if (!pass.follows) {
    const tray = Math.max(from.tray, parts.tray);
    const trayHold = parts.tray - tray;
    const noticeHold = Math.min(parts.notice - from.notice, parts.space);
    return same(base, {
      tray,
      notice: from.notice,
      toggled: false,
      space: parts.space,
      queued,
      sent,
      over: trayHold + noticeHold - sent,
      opened: 0,
      blank: heldBlank({ tailHold: 0, trayHold, noticeHold }) + sent,
    });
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
  const taken = Math.abs(holds.trayHold) <= 0.5 && pass.rowsGrew > ROWS_MOVED_PX;
  return same(base, {
    tray: holds.trayBase,
    notice: parts.notice - holds.noticeHold,
    toggled: from.toggled && parts.tray > 0 && !taken,
    space: parts.space,
    queued,
    sent,
    over: holds.trayHold + holds.noticeHold - holds.copyHold - sent,
    opened: Math.max(0, holds.trayHold),
    blank: heldBlank({ tailHold: 0, ...holds }) + sent,
  });
}

/// `next`, or `base` when it says the same: a frame that changed nothing keeps its object.
function same(base: StackBase | undefined, next: StackRoom): StackRoom {
  const was = base as Partial<StackRoom> | undefined;
  return was &&
    was.tray === next.tray &&
    was.notice === next.notice &&
    was.toggled === next.toggled &&
    was.space === next.space &&
    was.queued === next.queued &&
    was.sent === next.sent &&
    was.over === next.over &&
    was.opened === next.opened &&
    was.blank === next.blank
    ? (was as StackRoom)
    : next;
}

/// `base` with another tray height, notice height, toggle or kept room: nothing of a frame's own.
const based = (base: StackBase, next: Partial<StackBase>): StackBase => ({
  tray: base.tray,
  notice: base.notice,
  toggled: base.toggled,
  space: base.space,
  queued: base.queued,
  sent: base.sent,
  ...next,
});

/// `base` with the reader's toggle in the tray set or spent.
export const stackToggled = (base: StackBase, toggled: boolean): StackBase =>
  base.toggled === toggled ? base : based(base, { toggled });

/// What the room has taken once it takes all of `parts` (Jump to latest): nothing lies over the rows'
/// foot and no blank room is held. `base` itself when that is so already.
export function stackTaken(base: StackBase, parts: StackParts): StackBase {
  const taken = !base.toggled && Math.abs(base.tray - parts.tray) <= 0.5 && Math.abs(base.notice - parts.notice) <= 0.5;
  if (taken && base.sent <= 0) return base;
  return based(base, { tray: parts.tray, notice: parts.notice, toggled: false, sent: 0 });
}

/// What the room has taken once the blank room held goes (the still view's timer): the part of the tray
/// and of the notices that left, and the room kept for a sent prompt's row. What lies over the rows'
/// foot stays. `base` itself with none held.
export function stackBlankGiven(base: StackBase, parts: StackParts): StackBase {
  if (base.tray <= parts.tray && base.notice <= parts.notice && base.sent <= 0) return base;
  return based(base, { tray: Math.min(base.tray, parts.tray), notice: Math.min(base.notice, parts.notice), sent: 0 });
}
