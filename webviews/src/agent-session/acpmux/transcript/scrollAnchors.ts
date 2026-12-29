import { visibleLayoutRange, layoutGeometry } from "../model";

/// Where a chat's transcript rests: the row at the top of the view and how far into it; null is the
/// latest message, which a reopened chat follows anyway. `seq`: the record the row was made by, when
/// known, so a reopen reads the page around it before anything draws (direct.ts `openAround`); a
/// place kept before it was carried has none and opens as before.
export type ScrollAnchor = { rowId: string; offset: number; seq?: number };

const EMPTY_SEQ: Record<string, never> = Object.freeze({});

/// The `seq` a kept place carries, when it is a usable record number (pure).
export const anchorSeq = (seq: unknown): { seq: number } | Record<string, never> =>
  typeof seq === "number" && Number.isSafeInteger(seq) && seq > 0 ? { seq } : EMPTY_SEQ;

/// Where a transcript scrolled to `top` rests: null at its latest message.
export function restingAnchor(
  top: number,
  atLatest: boolean,
  placed: Parameters<typeof visibleLayoutRange>[0],
  shown: readonly { id: string }[],
): ScrollAnchor | null {
  const index = visibleLayoutRange(placed, top, 0, 0).first;
  const row = shown[index];
  return atLatest || !row ? null : { rowId: row.id, offset: top - layoutGeometry(placed).topAt(index) };
}

/// Where the warm rows are built from, as a row and how far into it: one string, so the deferred
/// render that builds them runs only when it moves. A row holds its content as rows page in above
/// it or a followed end moves under it; an offset into the whole stack did not, and a deferred one
/// from the frame before picked rows turns away (`warmTop`). The row's index is a hint for the read.
export function warmAnchor(
  placed: Parameters<typeof visibleLayoutRange>[0],
  shown: readonly { id: string }[],
  at: number,
  step: number,
) {
  const index = visibleLayoutRange(placed, at, 0, 0).first;
  const row = shown[index];
  // In steps too: a row above that settles to its drawn height moves the row, not the anchor.
  return row ? `${Math.round((at - layoutGeometry(placed).topAt(index)) / step) * step}\n${index}\n${row.id}` : "";
}

function parseNonNegInt(text: string, start: number, end: number): number {
  if (start === end) return 0;
  let value = 0;
  for (let i = start; i < end; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 48 || code > 57) return Number(text.slice(start, end));
    value = value * 10 + (code - 48);
  }
  return value;
}

function parseOffsetNumber(text: string, end: number): number {
  if (end === 0) return 0;
  let i = 0;
  let neg = false;
  if (text.charCodeAt(0) === 45) {
    if (end === 1) return Number.NaN;
    neg = true;
    i = 1;
  }
  let value = 0;
  for (; i < end; i += 1) {
    const code = text.charCodeAt(i);
    if (code < 48 || code > 57) return Number(text.slice(0, end));
    value = value * 10 + (code - 48);
  }
  return neg ? -value : value;
}

function findRowIndex(rows: readonly { id: string }[], id: string): number {
  const len = rows.length;
  const idLen = id.length;
  if (idLen === 0) {
    for (let i = 0; i < len; i += 1) {
      if (rows[i]!.id.length === 0) return i;
    }
    return -1;
  }
  const last = idLen - 1;
  const cLast = id.charCodeAt(last);
  const c0 = id.charCodeAt(0);
  for (let i = 0; i < len; i += 1) {
    const rid = rows[i]!.id;
    if (rid.length === idLen && rid.charCodeAt(last) === cLast && rid.charCodeAt(0) === c0 && rid === id) {
      return i;
    }
  }
  return -1;
}

function warmAnchorIndex(shown: readonly { id: string }[], anchor: string, first: number): number {
  const second = anchor.indexOf("\n", first + 1);
  if (second < 0) return -1;
  const third = anchor.indexOf("\n", second + 1);
  const idStart = second + 1;
  const idEnd = third < 0 ? anchor.length : third;
  const at = parseNonNegInt(anchor, first + 1, second);
  const hinted = shown[at];
  if (hinted !== undefined && hinted.id.length === idEnd - idStart && anchor.startsWith(hinted.id, idStart)) {
    return at;
  }
  return findRowIndex(shown, anchor.slice(idStart, idEnd));
}

/// The offset of `anchor` (warmAnchor) in `placed`: its row at the index it was found at, else looked
/// for (older history paged in above it, once, until the deferred anchor catches up). Undefined once
/// it is gone.
export function warmAnchorTop(
  placed: Parameters<typeof visibleLayoutRange>[0],
  shown: readonly { id: string }[],
  anchor: string,
) {
  const first = anchor.indexOf("\n");
  if (first < 0) return undefined;
  const index = warmAnchorIndex(shown, anchor, first);
  return index < 0 ? undefined : layoutGeometry(placed).topAt(index) + parseOffsetNumber(anchor, first);
}

/// A held warm place (warmAnchor) while a fast scroll outruns the warm rows: itself while its row is
/// among `shown`, else "", no place. Its row gone (older history paged in above and the window let
/// the newer pages go), it was looked for across every row each frame, and the warm rows fell back to
/// the live offset: a viewport and more either side of every frame of a fling (VirtualTranscript
/// `warmLost`).
export function heldWarmAnchor(
  _placed: Parameters<typeof visibleLayoutRange>[0],
  shown: readonly { id: string }[],
  held: string,
) {
  if (held === "") return "";
  const first = held.indexOf("\n");
  return first >= 0 && warmAnchorIndex(shown, held, first) >= 0 ? held : "";
}

/// Where a view whose reader's place is held (`heldPlace`) goes in this pass: the place itself once
/// its row is back among the rows (`found`); until then the oldest row held, where older pages come
/// in toward the reader's row, never the end. Undefined: nothing to place (no rows yet).
export function heldReaderPlace(
  place: ScrollAnchor,
  rows: readonly { id: string }[],
  placed: Parameters<typeof layoutGeometry>[0],
): { top: number; found?: true } | undefined {
  if (rows.length === 0) return undefined;
  const at = findRowIndex(rows, place.rowId);
  const geometry = layoutGeometry(placed);
  return at >= 0 ? { top: geometry.topAt(at) + place.offset, found: true } : { top: geometry.topAt(0) };
}
