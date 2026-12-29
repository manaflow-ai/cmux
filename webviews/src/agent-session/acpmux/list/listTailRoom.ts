// The room a running turn's rows give back (https://github.com/manaflow-ai/cmux/issues/66758: "the
// transcript keeps shifting up and down" while an agent works). A view that follows shows the rows'
// end, so a row there that draws shorter (a Thinking block folding, a live line giving way to a
// shorter row, a waiting line that leaves) would bring every row over it down, and the next growth
// would take them back up. While the turn runs, what the rows give back stays as room under the last
// row, and rows that grow fill it before anything moves. It goes when the rows fill it, at the next
// prompt, in another chat, at Jump to latest, and once the view is still (`HELD_ROOM_QUIET_MS`, the
// engine's timer). The shipped list's rule is conversation/roomUnder.ts `tailHoldFor`.
//
// Pure: no DOM, no clock. `listEngine.ts` keeps the result and adds it to the room under the rows.

import { HELD_ROOM_QUIET_MS, ROWS_MOVED_PX } from "../conversation/roomUnder";
import { type LayoutGeometry } from "../conversationGeometry";
import { type AcpmuxRow, SINCE_DIVIDER } from "../model";
import { newestPromptIndex } from "../transcript/arrivals";
import { indexOfId } from "./listPlacement";

/// How long the view is still before the room held goes (the shipped list's wait).
export const TAIL_ROOM_QUIET_MS = HELD_ROOM_QUIET_MS;

/// The room held, and the prompt whose turn it is held in.
export type TailRoom = { prompt: string; hold: number };

/// Rows placed with nothing over the first one, and where they end with the gap the layout keeps under
/// the last one (`end`).
export type TailRows = { rows: readonly AcpmuxRow[]; geometry: LayoutGeometry; end: number };

/// Rows after the first one in view in which one that stayed is looked for.
const REACH = 8;

/// The index of the first row that ends under `top`.
function firstUnder(geometry: LayoutGeometry, count: number, top: number): number {
  let index = Math.max(0, Math.min(count - 1, geometry.upperBoundTop(top) - 1));
  while (index < count - 1 && geometry.topAt(index) + geometry.heightAt(index) <= top) index += 1;
  return index;
}

/// Rows read back from the end for boxes that went (`boxesGave`): a running turn's newest rows. Bounds
/// the pass at any turn length.
const BOX_REACH = 256;

/// A box: a card that goes for good and never grows back in its place. A failed turn's error card
/// (and the account wait card it swaps with) on its footer, a "While you were away" recap, or the recap
/// on "New since you looked". What one of these gives back is no room to hold: held, it drew as a gap
/// under the last row that came down only once the view was still, a second move for one change (Leo,
/// 2026-12-12: "this thing sometimes has a gap for no reason and then it goes back down ... i think our
/// boxes are maybe where the oddieis lie").
export function isBox(row: AcpmuxRow): boolean {
  if (row.kind === "recap" || row.kind === "queuedPrompts" || row.id === SINCE_DIVIDER) return true;
  return row.kind === "turnSummary" && (row.status === "failed" || row.status === "error");
}

const placedScratch = new Map<string, number>();

// The room a row takes: its height and the gap it keeps. For any row after `from`, its share of
// `end - topAt(from)` is `foot(index) - foot(index - 1)` (the gap above it plus its height), which
// handles both interior boxes and boxes at the very end (such as `queuedPrompts`) when they shrink
// or leave.
function rowSpan(rows: TailRows, index: number, from: number, count: number): number {
  if (index > from) {
    const aboveFoot = rows.geometry.topAt(index - 1) + rows.geometry.heightAt(index - 1);
    const foot = rows.geometry.topAt(index) + rows.geometry.heightAt(index);
    return Math.max(0, foot - aboveFoot);
  }
  return index + 1 < count
    ? rows.geometry.topAt(index + 1) - rows.geometry.topAt(index)
    : rows.geometry.heightAt(index);
}

/// The px boxes among the rows from `beforeFrom` (in `before`) to the end gave since `before`: each box
/// that drew shorter, and each one that left, with the gap it kept. Read from the end, at most
/// `BOX_REACH` rows.
function boxesGave(before: TailRows, beforeFrom: number, now: TailRows, nowFrom: number): number {
  const beforeCount = Math.min(before.rows.length, before.geometry.count);
  const start = Math.max(beforeFrom, beforeCount - BOX_REACH);
  let firstBox = -1;
  let secondBox = -1;
  for (let index = start; index < beforeCount; index += 1) {
    if (!isBox(before.rows[index]!)) continue;
    if (firstBox < 0) firstBox = index;
    else {
      secondBox = index;
      break;
    }
  }
  if (firstBox < 0) return 0;
  const nowCount = Math.min(now.rows.length, now.geometry.count);
  const nowStart = Math.max(nowFrom, nowCount - BOX_REACH - REACH);
  if (secondBox < 0) {
    const boxId = before.rows[firstBox]!.id;
    let at = -1;
    for (let index = nowCount - 1; index >= nowStart; index -= 1) {
      if (now.rows[index]!.id === boxId) {
        at = index;
        break;
      }
    }
    const was = rowSpan(before, firstBox, beforeFrom, beforeCount);
    const is = at < 0 ? 0 : rowSpan(now, at, nowFrom, nowCount);
    return is < was ? was - is : 0;
  }
  placedScratch.clear();
  for (let index = nowStart; index < nowCount; index += 1) placedScratch.set(now.rows[index]!.id, index);
  let gave = 0;
  for (let index = firstBox; index < beforeCount; index += 1) {
    const row = before.rows[index]!;
    if (!isBox(row)) continue;
    const was = rowSpan(before, index, beforeFrom, beforeCount);
    const at = placedScratch.get(row.id);
    const is = at === undefined ? 0 : rowSpan(now, at, nowFrom, nowCount);
    if (is < was) gave += was - is;
  }
  placedScratch.clear();
  return gave;
}

/// The index of row `id` within `REACH` rows of `hint`, or -1.
function near(rows: readonly AcpmuxRow[], id: string, hint: number): number {
  const last = Math.min(rows.length - 1, hint + REACH);
  for (let index = Math.max(0, hint - REACH); index <= last; index += 1) if (rows[index]!.id === id) return index;
  return -1;
}

/**
 * The room held after the rows went from `before` to `now`. `base`: the room held before.
 *
 * What changed is read from one row to the rows' end: the newest prompt, or the first row in view when
 * the prompt lies over the view (`viewTop`, in `before`'s offsets). So a row measured over the view
 * holds nothing: it moves no row in view. Rows over the prompt hold nothing either.
 *
 * `follows`: the view follows the latest row. `running`: a turn runs. Only then is room given; rows
 * that grow fill it whenever it is held.
 */
export function tailRoomFor(
  base: TailRoom | undefined,
  before: (TailRows & { viewTop: number }) | undefined,
  now: TailRows & { follows: boolean; running: boolean },
): TailRoom | undefined {
  const at = newestPromptIndex(now.rows);
  if (at < 0 || at >= now.geometry.count) return undefined;
  const prompt = now.rows[at]!.id;
  // Another prompt, or nothing to compare with: its turn starts with no room held.
  if (!base || base.prompt !== prompt || !before) return { prompt, hold: 0 };
  const count = Math.min(before.rows.length, before.geometry.count);
  const was = indexOfId(before.rows, prompt, at);
  if (was < 0 || was >= count) return { prompt, hold: 0 };
  let from = was;
  let to = at;
  // The prompt lies over the view: the first row in view that stayed is read from instead.
  const inView = firstUnder(before.geometry, count, before.viewTop);
  const limit = Math.min(count, inView + REACH);
  for (let index = inView; index > was && index < limit; index += 1) {
    const stayed = near(now.rows, before.rows[index]!.id, index + at - was);
    if (stayed < 0 || stayed >= now.geometry.count) continue;
    from = index;
    to = stayed;
    break;
  }
  const change = now.end - now.geometry.topAt(to) - (before.end - before.geometry.topAt(from));
  // What a box gave goes at once: the rows come down in this pass, so its place closes in one move. The
  // rest is read as before: rows that gave hold room, rows that grew fill it.
  const net = Math.abs(change) > ROWS_MOVED_PX ? change + boxesGave(before, from, now, to) : change;
  const gave = net < -ROWS_MOVED_PX && now.running && now.follows ? -net : 0;
  const grew = net > ROWS_MOVED_PX ? net : 0;
  const hold = Math.max(0, base.hold + gave - grew);
  return hold === base.hold ? base : { prompt, hold };
}
