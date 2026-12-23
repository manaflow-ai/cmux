// "3 new messages" where the reader left the chat (conversation/SinceDivider.tsx), for the app: in the gap over what is new,
// or, under it, at the end of that turn's own header.
import { experimentArm } from "../../../experiments/experiment";
import { sinceLook } from "../conversation/sinceLook.experiment";
import { DATE, WORKED, WORKING } from "../conversation/turns";
import { SINCE_DIVIDER, type AcpmuxRow } from "../model";
import type { MetalNews } from "./schema";

/** The unread line that shows now, while there is one. */
export type Unread = {
  /** `AcpmuxSince.key`. */
  mark: string;
  /** Where it is on screen was said once. */
  placed: boolean;
  /** Another object when it says something else. */
  news: MetalNews;
};

const isHead = (row: AcpmuxRow | undefined) => row?.kind === WORKED || (row?.kind === WORKING && !row.below);

/** What row `at` says of `unread`: the line itself does, or, with no recap in it, the header right under it. */
export function newsAt(rows: readonly AcpmuxRow[], at: number, unread: Unread | undefined): MetalNews | undefined {
  if (!unread) return undefined;
  const row = rows[at]!;
  const isIt = ({ kind, since }: AcpmuxRow) =>
    // One over rows that were on screen all along shows only once it is known to be off it.
    kind === SINCE_DIVIDER && since?.key === unread.mark && (unread.placed || !since.inPlace);
  const inHead = experimentArm(sinceLook) === "worked";
  if (isIt(row)) {
    const under = rows[at + 1]?.kind === DATE ? rows[at + 2] : rows[at + 1];
    return inHead && !row.since?.recap && isHead(under) ? undefined : unread.news;
  }
  if (!inHead || !isHead(row)) return undefined;
  const over = rows[at - 1]?.kind === DATE ? rows[at - 2] : rows[at - 1];
  return over && isIt(over) && !over.since?.recap ? unread.news : undefined;
}
