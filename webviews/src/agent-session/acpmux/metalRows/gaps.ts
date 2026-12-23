// The gap React leaves over each transcript row and under the last one (model.ts `layoutConversation`), for the app. It
// follows from the two rows over it that take room, so a row that comes, goes or starts to draw changes the gaps of a few
// rows under it, and no others.
import { transcriptGapScale } from "../chatDisplay";
import { DATE } from "../conversation/turns";
import { gridMark, isOverlayFooter, SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { MARK_FOOTER, MARK_INDICATOR, rowMark, tailGap, transcriptGap, transcriptLineRow } from "../transcriptGrid";
import type { MetalRow } from "./schema";

/** What one transcript row draws in the app. */
export type Spaced = {
  row: AcpmuxRow;
  rows: MetalRow[];
  /** Some of its rows are still to be read. */
  waits: boolean;
  /** What it is to the rows around it, and the gap over it; undefined while it takes no room. A date in a gap has the room
   * over it there. */
  mark: number | undefined;
  above: number | undefined;
};

type Part<One> = { from: number; to: number; pieces: readonly One[] };
type Room = Pick<Spaced, "row" | "mark"> & Partial<Pick<Spaced, "above">>;
/** The last two that take room over a place. */
type Over = readonly [last: Room | undefined, before: Room | undefined];
/** The chat's rows over the pieces, not looked at yet: `rows` up to `end`. */
export type Older = { rows: readonly AcpmuxRow[]; end: number };

/** A date and the unread line stand in the gap of the row under them. */
const standsInGap = ({ kind, since }: AcpmuxRow) => kind === DATE || (kind === SINCE_DIVIDER && !since?.recap);

/** The line of a turn that the agent started by itself, with no words yet (direct.ts `typing`, rows/NoticeRow.tsx). */
const isBlank = ({ kind }: AcpmuxRow) => kind === "typing";

/** The room of blank lines right over a row, which the app has no row for: it is over that one. */
const blankOver = (last: Room | undefined): number =>
  last && isBlank(last.row) ? (last.above ?? 0) + transcriptLineRow() : 0;

/** The layout takes a footer with nothing to show at rest for no line, one that draws its Retry all the same too. */
const takesRoom = ({ row, rows, waits }: Spaced): boolean =>
  !standsInGap(row) && !isOverlayFooter(row) && (waits || rows.length > 0 || isBlank(row));

/** What a row not looked at yet is likely to do: where it does not, the rows under it are sent again. */
const seemsToTakeRoom = (row: AcpmuxRow) =>
  !standsInGap(row) && !isOverlayFooter(row) && row.kind !== "sessionStart" && row.incoming?.kind !== "hidden";

/** The last two of `older` that take room. What one is to the rows around it follows from the two over it. */
function overAll({ rows, end }: Older): Room[] {
  const found: AcpmuxRow[] = [];
  for (let up = end - 1; up >= 0 && found.length < 4; up -= 1) if (seemsToTakeRoom(rows[up]!)) found.push(rows[up]!);
  return found.slice(0, 2).map((row, at) => ({ row, mark: gridMark(row, found[at + 1], found[at + 2]) }));
}

/** Where in a gap the middle of a date is, and of the unread line; the two share it (conversation.css `.cv-date-line`). */
const IN_GAP: Record<string, readonly [alone: number, shared: number]> = {
  [DATE]: [1 / 2, 1 / 4],
  [SINCE_DIVIDER]: [1 / 2, 3 / 4],
};

/** Where its words stand in the gap over `next`, if one is under it; whether they stood elsewhere. */
function hang(piece: Spaced, gap?: number, next?: AcpmuxRow, shared = false): boolean {
  const place = standsInGap(piece.row) ? IN_GAP[piece.row.kind] : undefined;
  const at = place ? 0 : piece.rows.length - 1;
  const row = piece.rows[at];
  if (row?.k !== "note" || !row.quiet) return false;
  // A line of words is 16 tall. A waiting prompt's buttons are 28, in the middle of a turn's gap, or of a
  // block's over a running turn's line, whatever gap that has (conversation.css `.acpmux-row--before-indicator`).
  const line = place && gap !== undefined ? gap * place[shared ? 1 : 0] - 8 : undefined;
  const above = place ? line : next && rowMark(next) === MARK_INDICATOR ? 4 : 8;
  if (row.above === above) return false;
  if (place) piece.above = above;
  piece.rows = piece.rows.map((one) => (one === row ? lifted(row, above) : one));
  return true;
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
  if (!room && standsInGap(piece.row)) return above;
  piece.mark = room ? gridMark(piece.row, last?.row, before?.row) : undefined;
  piece.above =
    room && last ? blankOver(last) + transcriptGap(last.mark!, piece.mark!) * transcriptGapScale() : undefined;
  const [first, second] = piece.rows;
  // The words over a recap are in the gap over its card, and end 4 over that (unread.css `[data-recap]`).
  const words = second && first?.look === "new";
  const aboves = words ? [piece.above === undefined ? undefined : piece.above - 20, piece.above] : [piece.above];
  if (first && aboves.some((above, at) => piece.rows[at]!.above !== above))
    piece.rows = piece.rows.map((row, at) => (at < aboves.length ? lifted(row, aboves[at]) : row));
  return room ? [piece, last] : above;
}

export function lifted(row: MetalRow, above: number | undefined): MetalRow {
  const { above: _, ...rest } = row;
  return above === undefined ? rest : { ...rest, above };
}

/** `parts`, which take the place of some of `pieces`, with the gaps of theirs, and with the pieces around them whose own changed:
 * under them, and what stands in the gap over them. */
export function spaced<One extends Spaced>(
  pieces: readonly One[],
  parts: readonly Part<One>[],
  older: Older,
): Part<One>[] {
  let above: Over | undefined;
  /** The last that takes room, and those in the gap under it. */
  let hung: Spaced[] = [];
  const place = (piece: Spaced): boolean => {
    above = put(piece, above!);
    if (above[0] !== piece) {
      hung.push(piece);
      return false;
    }
    const lines = hung.filter((one) => standsInGap(one.row) && one.rows.length > 0);
    const shared = lines.length > 1 || (lines[0]?.row.kind === SINCE_DIVIDER && piece.rows[0]?.date !== undefined);
    const moved = hung.filter((one) => hang(one, piece.above, piece.row, shared));
    hung = [piece];
    return moved.length > 0;
  };
  let end = 0;
  return parts.map((part, at) => {
    let first = part.from - 1;
    while (first > end && !takesRoom(pieces[first]!)) first -= 1;
    let up = pieces.slice(Math.max(first, end), part.from);
    const were = up.map(({ rows }) => rows);
    if (!above) {
      above = over(pieces, part.from, older);
      hung = [...up];
    }
    for (const piece of part.pieces) place(piece);
    const until = parts[at + 1]?.from ?? pieces.length;
    end = part.to;
    // Two that take room and are as they were leave the ones under them so.
    let same = 0;
    for (let next = part.to; next < until && same < 2; next += 1) {
      const piece = pieces[next]!;
      const { mark, above: gap } = piece;
      if (place(piece) || piece.mark !== mark || piece.above !== gap) {
        same = 0;
        end = next + 1;
      } else if (mark !== undefined) same += 1;
    }
    if (same === 2) above = undefined;
    // None is under these any more.
    else if (until === pieces.length && hung.filter((one) => hang(one)).length) end = until;
    const moved = up.findIndex(({ rows }, one) => rows !== were[one]);
    up = moved < 0 ? [] : up.slice(moved);
    if (end === part.to && !up.length) return part;
    return { from: part.from - up.length, to: end, pieces: [...up, ...part.pieces, ...pieces.slice(part.to, end)] };
  });
}

/** The room under the last of `pieces`. */
export function under(pieces: readonly Spaced[], older: Older): number {
  const [last, before] = over(pieces, pieces.length, older);
  let footer = false;
  for (let at = pieces.length - 1; !footer && at >= 0 && pieces[at] !== last; at -= 1)
    footer = rowMark(pieces[at]!.row) === MARK_FOOTER;
  return blankOver(last) + tailGap(last?.mark ?? 0, before?.mark ?? 0, footer);
}
