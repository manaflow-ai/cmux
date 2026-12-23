// The row the page brings into view (App.tsx `setRevealRow`: a message link, a running command's call, a chat opened with news),
// and in Metal only what moves its own transcript from the page (moveApp.ts), for the app's transcript, which the page cannot
// scroll. The app is told once, in the batch that has the row or after it.
import { findRowIndex, rowHolds } from "../conversation/chatFind";
import { SINCE_DIVIDER, type AcpmuxRow } from "../model";
import type { AppMove } from "./moveApp";
import type { ShownNote } from "./notes";
import type { MetalGo, MetalRow } from "./schema";

/** VirtualTranscript.tsx `reveal`: another `key`, another reveal. */
export type Reveal = { rowId: string; key: number; toolId: string; land?: true };

/** What the next batch says of `move` with `waiting` not said yet: a wheel's turns add up, and the reader's own scroll ends a
 * jump. */
export const withMove = (waiting: Reveal | AppMove | ShownNote | undefined, move: AppMove): AppMove =>
  "by" in move && waiting && "by" in waiting ? { ...move, by: waiting.by + move.by } : move;

/** What the app goes to for `reveal`; undefined while `rows` have it not, or it draws nothing yet (`laid`: a row's in the
 * app's list). */
export function goNow(
  reveal: Reveal | AppMove,
  rows: readonly AcpmuxRow[],
  laid: (at: number) => readonly MetalRow[] | undefined,
): MetalGo | undefined {
  if ("by" in reveal) return reveal;
  if ("under" in reveal) {
    const { rowId, ...how } = reveal;
    const at = rows.findIndex(({ id }) => id === rowId);
    const [first] = laid(at) ?? [];
    return first && { row: nameOf(rows[at]!, first), ...how };
  }
  const at = findRowIndex(rows, reveal.rowId, rowHolds({ toolId: reveal.toolId }));
  const row = rows[at];
  if (!row) return undefined;
  const land = reveal.land && { land: reveal.land };
  if (row.kind === SINCE_DIVIDER) {
    // It is a line of its own, or a part of the header under it (unread.ts).
    const near = [at, at + 1, at + 2].flatMap((one) => laid(one) ?? []);
    const line = near.find(({ look, news }) => look === "new" || news !== undefined);
    return line && { row: line.id, ...land };
  }
  const [first] = laid(at) ?? [];
  return first && { row: nameOf(row, first), ...land };
}

/** All of `row`, whose top is its `first`; an edited-files card has its turn's own name. */
const nameOf = (row: AcpmuxRow, first: MetalRow) => (row.ended ? first.id : row.id);
