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

import { HELD_ROOM_QUIET_MS, ROWS_MOVED_PX, TAIL_HOLD_MAX_PX } from "../conversation/roomUnder";
import { type LayoutGeometry } from "../conversationGeometry";
import { type AcpmuxRow } from "../model";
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
  for (let index = inView; index > was && index < Math.min(count, inView + REACH); index += 1) {
    const stayed = near(now.rows, before.rows[index]!.id, index + at - was);
    if (stayed < 0 || stayed >= now.geometry.count) continue;
    from = index;
    to = stayed;
    break;
  }
  const change = now.end - now.geometry.topAt(to) - (before.end - before.geometry.topAt(from));
  const gave = change < -ROWS_MOVED_PX && now.running && now.follows ? -change : 0;
  const grew = change > ROWS_MOVED_PX ? change : 0;
  const hold = Math.min(TAIL_HOLD_MAX_PX, Math.max(0, base.hold + gave - grew));
  return hold === base.hold ? base : { prompt, hold };
}
