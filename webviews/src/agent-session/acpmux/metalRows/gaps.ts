// The gap React leaves over each transcript row and under the last one (model.ts `layoutConversation`), for the app. It
// follows from the two rows over it that take room, so a row that comes, goes or starts to draw changes the gaps of a few
// rows under it, and no others.
import { transcriptGapScale } from "../chatDisplay";
import { DATE } from "../conversation/turns";
import { gridMark, isOverlayFooter, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { MARK_FOOTER, rowMark, tailGap, transcriptGap } from "../transcriptGrid";
import type { MetalRow } from "./schema";

/** What one transcript row draws in the app. */
export type Spaced = {
  row: AcpmuxRow;
  rows: MetalRow[];
  /** Some of its rows are still to be read. */
  waits: boolean;
  /** What it is to the rows around it, and the gap over it; undefined while it takes no room. */
  mark: number | undefined;
  above: number | undefined;
};

type Part<One> = { from: number; to: number; pieces: readonly One[] };
type Room = Pick<Spaced, "row" | "mark">;
/** The last two that take room over a place. */
type Over = readonly [last: Room | undefined, before: Room | undefined];
/** The chat's rows over the pieces, not looked at yet: `rows` up to `end`. */
export type Older = { rows: readonly AcpmuxRow[]; end: number };

/** A date and the unread line stand in the gap of the row under them. */
const standsInGap = ({ kind, since }: AcpmuxRow) => kind === DATE || (kind === SINCE_DIVIDER && !since?.recap);

/** The layout takes a footer with nothing to show at rest for no line, one that draws its Retry all the same too. */
const takesRoom = ({ row, rows, waits }: Spaced): boolean =>
  !standsInGap(row) && !isOverlayFooter(row) && (waits || rows.length > 0);

/** What a row not looked at yet is likely to do: where it does not, the rows under it are sent again. */
const seemsToTakeRoom = (row: AcpmuxRow) =>
  !standsInGap(row) && !isOverlayFooter(row) && row.kind !== "sessionStart" && row.incoming?.kind !== "hidden";

/** The last two of `older` that take room. What one is to the rows around it follows from the two over it. */
function overAll({ rows, end }: Older): Room[] {
  const found: AcpmuxRow[] = [];
  for (let up = end - 1; up >= 0 && found.length < 4; up -= 1) if (seemsToTakeRoom(rows[up]!)) found.push(rows[up]!);
  return found.slice(0, 2).map((row, at) => ({ row, mark: gridMark(row, found[at + 1], found[at + 2]) }));
}

function over(pieces: readonly Spaced[], at: number, older: Older): Over {
  const found: Room[] = [];
  for (let up = at - 1; up >= 0 && found.length < 2; up -= 1) if (takesRoom(pieces[up]!)) found.push(pieces[up]!);
  if (found.length < 2) found.push(...overAll(older));
  return [found[0], found[1]];
}

/** Puts `piece` under `above`: its first row has the gap, but in the chat's first. */
function put(piece: Spaced, above: Over): Over {
  const [last, before] = above;
  const room = takesRoom(piece);
  piece.mark = room ? gridMark(piece.row, last?.row, before?.row) : undefined;
  piece.above = room && last ? transcriptGap(last.mark!, piece.mark!) * transcriptGapScale() : undefined;
  const [first] = piece.rows;
  if (first && first.above !== piece.above) piece.rows = [lifted(first, piece.above), ...piece.rows.slice(1)];
  return room ? [piece, last] : above;
}

export function lifted(row: MetalRow, above: number | undefined): MetalRow {
  const { above: _, ...rest } = row;
  return above === undefined ? rest : { ...rest, above };
}

/** `parts`, which take the place of some of `pieces`, with the gaps of theirs and with the pieces under them whose own changed. */
export function spaced<One extends Spaced>(
  pieces: readonly One[],
  parts: readonly Part<One>[],
  older: Older,
): Part<One>[] {
  let above: Over | undefined;
  return parts.map((part, at) => {
    above ??= over(pieces, part.from, older);
    for (const piece of part.pieces) above = put(piece, above);
    const until = parts[at + 1]?.from ?? pieces.length;
    let end = part.to;
    // Two that take room and are as they were leave the ones under them so.
    let same = 0;
    for (let next = part.to; next < until && same < 2; next += 1) {
      const piece = pieces[next]!;
      const { mark, above: gap } = piece;
      above = put(piece, above);
      if (piece.mark !== mark || piece.above !== gap) {
        same = 0;
        end = next + 1;
      } else if (mark !== undefined) same += 1;
    }
    if (same === 2) above = undefined;
    return end === part.to ? part : { ...part, to: end, pieces: [...part.pieces, ...pieces.slice(part.to, end)] };
  });
}

/** The room under the last of `pieces`. */
export function under(pieces: readonly Spaced[], older: Older): number {
  const [last, before] = over(pieces, pieces.length, older);
  let footer = false;
  for (let at = pieces.length - 1; !footer && at >= 0 && pieces[at] !== last; at -= 1)
    footer = rowMark(pieces[at]!.row) === MARK_FOOTER;
  return tailGap(last?.mark ?? 0, before?.mark ?? 0, footer);
}
