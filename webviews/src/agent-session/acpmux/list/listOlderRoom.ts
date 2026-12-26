// The anchored list's room above the loaded rows for the history not loaded yet: the shipped list's
// rule (conversation/olderReserve.ts says why, VirtualTranscript.tsx runs it there). The content
// starts as tall as the whole chat is estimated to be, and a page that lands takes its height out
// of the room: the content's height, the offset and the scrollbar's thumb stay as they are.
//
// The engine (listEngine.ts) asks `olderRoom` for the room of each frame it plans, keeps the answer
// of the frame it adopts, and tells `OlderRoomTrack` what the reader does:
//   the thumb      while the reader drags the scrollbar's thumb the content keeps the height it had
//                  when the drag began, and the engine writes no offset: the thumb owns it
//   the loaded top the reader's scroll stops at the first loaded row until a page lands; a view in
//                  the room showed no row
//   a short tail   rows under three views high give the room up once the view is within a view of
//                  their top, until a page lands: a scroll up there went into the room and was put back
//   owed room      room a page showed short is added as the reader scrolls up, once their input is quiet
// Not ported: the exact room of a chat seen whole before (conversation/transcriptHeights.ts
// `knownPromptTop`, which only the shipped list records).

import { heightLeftAbove, rowsReplaced } from "../conversation/newerReserve";
import { type OlderReserve, olderReserve, roomWithLeftAbove } from "../conversation/olderReserve";
import type { AcpmuxRow } from "../model";

/// Rows this many views high keep the room whatever the view (VirtualTranscript.tsx `OLDER_KEEP_ROOM_VIEWPORTS`).
export const OLDER_KEEP_ROOM_VIEWPORTS = 3;
/// A view this many views under the loaded rows' top keeps the room (VirtualTranscript.tsx `OLDER_LATE_VIEWPORTS`).
export const OLDER_LATE_VIEWPORTS = 1;

type Tops = { topAt(index: number): number };

/// The room of one frame, and what the next frame's room is made from.
export type OlderRoom = {
  /// The room above the first loaded row, in px.
  room: number;
  /// olderReserve.ts's state. None once the room was given up.
  reserve: OlderReserve | undefined;
  /// The first row the room was given up at: it stays gone until a page lands above that row.
  gone?: string;
};

export type OlderRoomInput = {
  sessionId: string | undefined;
  rows: readonly AcpmuxRow[];
  /// The rows' tops and their height with no room above them.
  geometry: Tops;
  rowsHeight: number;
  loadsOlder: boolean;
  loadsNewer: boolean;
  /// Prompts older than the rows, and the chat's prompt count while it is not whole.
  earlier: number | undefined;
  promptCount: number | undefined;
  /// The rows of the frame before and their tops: rows that left the top give their height to the room.
  before: { rows: readonly AcpmuxRow[]; geometry: Tops } | undefined;
  /// How far the reader has scrolled up among the rows while room was owed (`OlderRoomTrack.rose`).
  rose: number;
  /// The reader drags the scrollbar's thumb.
  dragging: boolean;
  /// The reader is actively scrolling (defers downward reserve refinement until rest).
  scrolling?: boolean;
  viewHeight: number;
  /// The content's height with no room above the rows, and how far the view's top lies under its top.
  content: number;
  under: number;
};

/// The room above `input`'s rows, after the frame before held `previous`. Reads only.
/// Loaded content shorter than one viewport (with no newer reserve below) makes `olderRoom`
/// unreachable (`domMaxTop = olderRoom + content - viewHeight < olderRoom`), trapping the top of
/// the viewport in a blank spacer. Drop the room so `footRoom` seats the short tail cleanly.
function shortUnreachable(input: OlderRoomInput): boolean {
  return input.loadsOlder && !input.loadsNewer && input.viewHeight > 0 && input.content < input.viewHeight;
}

export function olderRoom(previous: OlderRoom | undefined, input: OlderRoomInput): OlderRoom {
  const { rows, before } = input;
  const first = rows[0]?.id;
  if (previous?.gone !== undefined && input.loadsOlder) {
    if (previous.gone === first) return previous;
    // A page landed above a `gone` first row: never violently re-seed from 0 to a huge reserve
    // mid-scroll or while loaded content still qualifies to give the room up.
    if (first !== undefined && !input.dragging && (input.scrolling || shortUnreachable(input) || givesRoom(input)))
      return { room: 0, reserve: undefined, gone: first };
  }
  if (first !== undefined && !input.dragging && shortUnreachable(input))
    return { room: 0, reserve: undefined, gone: first };
  let state = previous?.reserve;
  if (state && before) {
    // Another window of the chat (a rail jump): no row is the last frame's, the room is estimated anew.
    if (input.loadsNewer && rowsReplaced(before.rows, rows)) state = undefined;
    else {
      const left = heightLeftAbove(before.rows, before.geometry, rows);
      if (left > 0) state = roomWithLeftAbove(state, left, input.rowsHeight);
    }
  }
  const next = olderReserve(state, {
    sessionId: input.sessionId,
    rows,
    rowTop: (index) => input.geometry.topAt(index),
    rowsHeight: input.rowsHeight,
    canLoadOlder: input.loadsOlder,
    earlier: input.earlier,
    promptCount: input.promptCount,
    rose: input.rose,
    dragging: input.dragging,
    scrolling: input.scrolling,
  });
  const room = next.reserve;
  if (first !== undefined && room > 0.5 && !input.dragging && !input.scrolling && givesRoom(input))
    return { room: 0, reserve: undefined, gone: first };
  return { room, reserve: next.state };
}

/// Whether a view this near the top of rows this short gives the room up (the shipped list's `giveRoomNearTop`).
function givesRoom(input: OlderRoomInput): boolean {
  if (!input.loadsOlder || input.loadsNewer || input.viewHeight <= 0) return false;
  if (input.content >= input.viewHeight * OLDER_KEEP_ROOM_VIEWPORTS) return false;
  return input.under < input.viewHeight * OLDER_LATE_VIEWPORTS;
}

/// Whether a reader's move could give the room up, for content `content` px high with the room: the
/// engine plans the frame again then.
export function mayGiveRoom(older: OlderRoom, content: number, viewHeight: number): boolean {
  return older.room > 0.5 && viewHeight > 0 && content - older.room < viewHeight * OLDER_KEEP_ROOM_VIEWPORTS;
}

/// What the reader does to the room between frames.
export class OlderRoomTrack {
  /// The room of the frame last adopted.
  held: OlderRoom | undefined;
  /// The content's height kept while the reader drags the scrollbar's thumb.
  dragged: number | undefined;
  /// The reader's travel up among the rows that room owed has been paid for (olderReserve.ts `rose`).
  rose = 0;
  /// The same, not paid yet: it is paid once the reader's input is quiet, never under a scroll.
  private pending = 0;

  /// Another chat: nothing of the last one's room is this one's.
  reset() {
    this.held = undefined;
    this.dragged = undefined;
    this.rose = 0;
    this.pending = 0;
  }

  /// The thumb's drag as the reader's input tells it: it begins on content `total` px high. Returns
  /// whether it began or ended, so the frame is planned again.
  drag(dragging: boolean, total: number | undefined): boolean {
    if (dragging === (this.dragged !== undefined)) return false;
    if (dragging && total === undefined) return false;
    this.dragged = dragging ? total : undefined;
    return true;
  }

  /// The reader scrolled `up` px up among the rows.
  scrolledUp(up: number) {
    if (this.held?.reserve?.owed) this.pending += up;
  }

  /// The reader's input is quiet. Returns whether room is paid now, so the frame is planned again.
  quiet(): boolean {
    if (!(this.pending > 0)) return false;
    this.rose += this.pending;
    this.pending = 0;
    return true;
  }
}
