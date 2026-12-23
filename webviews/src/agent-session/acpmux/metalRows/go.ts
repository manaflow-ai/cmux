// The row the page brings into view (App.tsx `setRevealRow`: a message link, a running command's call, a chat opened with news),
// for the app's transcript, which the page cannot scroll. The app is told once, in the batch that has the row or after it.
import { findRowIndex, rowHolds } from "../conversation/chatFind";
import { SINCE_DIVIDER, type AcpmuxRow } from "../model";
import type { MetalGo, MetalRow } from "./schema";

/** VirtualTranscript.tsx `reveal`: another `key`, another reveal. */
export type Reveal = { rowId: string; key: number; toolId: string; land?: true };

/** What the app goes to for `reveal`; undefined while `rows` have it not, or it draws nothing yet (`laid`: a row's in the
 * app's list). */
export function goNow(
  reveal: Reveal,
  rows: readonly AcpmuxRow[],
  laid: (at: number) => readonly MetalRow[] | undefined,
): MetalGo | undefined {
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
  // The edited-files card has its turn's own name.
  return first && { row: row.ended ? first.id : row.id, ...land };
}
