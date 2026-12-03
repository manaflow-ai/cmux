// The anchored list's arithmetic: which height places a row, where rows sit, which rows are mounted,
// and which row holds the reader's place. Pure: no DOM, no React. `listEngine.ts` runs it against
// the page (cmuxterm-hq docs/design/agent-transcript-clean-slate.md, invariants 2 to 4 and 8).

import { keptPrefix } from "../conversation/prefixFlatMap";
import { rowOpenState } from "../conversation/rowOpenState";
import { type LayoutGeometry } from "../conversationGeometry";
import {
  type AcpmuxRow,
  type ConversationLayout,
  type PlacedLayout,
  keepsReplyRoom,
  nextDrawnRow,
  placeRowsIndexed,
  prevDrawnRow,
  statusEdge,
} from "../model";

/// How near the end a view counts as at the end, in px.
export const PIN_SLOP = 2;
/// Viewports mounted past each edge of the view when the window is drawn again.
const WINDOW_MARGIN = 1.5;
/// Viewports past each edge that must stay mounted: nearer than this, the window is drawn again.
const WINDOW_NEED = 0.5;
/// Scroll events of lead mounted ahead of a moving view, and its cap in viewports.
const LEAD_EVENTS = 8;
const LEAD_MAX = 4;

/// A row's drawn height, with everything outside its own content that the height depends on.
export type RowMeasure = {
  height: number;
  version: number;
  /// The row width it was drawn at.
  width: number;
  /// Whether it kept its action row's room (model.ts `keepsReplyRoom`).
  actions: boolean;
  /// model.ts `statusEdge` when drawn, "" for none.
  status: string;
  /// What of the row was open (conversation/rowOpenState.ts).
  open: string;
};

/// Whether `measure` still places `rows[index]`, which is not mounted: nothing measures such a row
/// again, so its height holds only for the same version, width, neighbours and open state. A mounted
/// row needs no check, its observer reports every change.
export function measureHolds(
  measure: RowMeasure,
  rows: readonly AcpmuxRow[],
  index: number,
  width: number,
  sessionId: string | undefined,
): boolean {
  const row = rows[index]!;
  if (measure.version !== row.version || measure.width !== width) return false;
  const next = nextDrawnRow(rows, index);
  if (measure.actions !== keepsReplyRoom(row, next)) return false;
  if (measure.status !== (statusEdge(row, next, prevDrawnRow(rows, index)) ?? "")) return false;
  return measure.open === rowOpenState(sessionId, row);
}

/// Rows placed by their drawn heights where known, their estimates elsewhere.
export type Placement = {
  rows: readonly AcpmuxRow[];
  estimate: ConversationLayout;
  /// The rows alone: from `origin` to the last row's end.
  layout: PlacedLayout;
  width: number;
};

/**
 * Places `rows`. A placement of the same rows keeps its index and reads only `changed` (the rows whose
 * height was read since `previous`); one of rows that start with the last placement's keeps that start,
 * up to the first changed row. Each costs O(changed rows x log rows).
 */
export function placeList(
  rows: readonly AcpmuxRow[],
  estimate: ConversationLayout,
  width: number,
  origin: number,
  heightAt: (index: number) => number | undefined,
  previous?: Placement,
  changed?: readonly number[],
): Placement {
  let reuse: Parameters<typeof placeRowsIndexed>[2];
  if (previous && previous.width === width && !previous.estimate.rough && !estimate.rough) {
    if (previous.rows === rows && previous.estimate === estimate) {
      // The same rows with no height read since: the same placement.
      if (!changed || changed.length === 0) return previous;
      reuse = { layout: previous.layout, kept: Math.min(...changed), from: rows.length, changed };
    } else {
      // A row after the kept ones can change the last drawn kept rows' height (a reply's action row,
      // a status edge): two drawn rows back are placed again.
      let kept = keptPrefix(previous.rows, rows);
      // A kept row whose height was read since is placed again too.
      for (const index of changed ?? []) kept = Math.min(kept, index);
      const before = previous.layout.geometry;
      for (let drawn = 0; kept > 0 && drawn < 2;) {
        kept -= 1;
        if (before.heightAt(kept) > 0) drawn += 1;
      }
      reuse = { layout: previous.layout, kept, from: kept };
    }
  }
  return { rows, estimate, width, layout: placeRowsIndexed(estimate, heightAt, reuse, origin) };
}

/// The room the list keeps around its rows: above the first one and under the last one.
export type ListRoom = { above: number; below: number };

/// The one number under the last row (invariant 7): over a floating stack the stack's reach plus the
/// rest gap, else the composer gap. `above` is the thread's own top padding under any floating tab row.
export function roomAround(
  layout: Pick<PlacedLayout, "tailGap" | "restBand">,
  view: { topInset: number; threadTop: number; dockSpace: number; restExtra: number },
): ListRoom {
  return {
    above: view.topInset + view.threadTop,
    below: view.dockSpace > 0 ? (layout.restBand ?? 0) + view.dockSpace + view.restExtra : (layout.tailGap ?? 0),
  };
}

/// The scroll content's height: the rows and their room.
export const contentHeight = (rowsEnd: number, room: ListRoom) => room.above + rowsEnd + room.below;

/// Where a short chat's first row starts so that it rests at the view's foot while older history can
/// still load above it. 0 for a chat that fills the view or has no older history.
export function footOrigin(rowsHeight: number, room: ListRoom, viewHeight: number, loadsOlder: boolean): number {
  return loadsOlder ? Math.max(0, viewHeight - room.above - room.below - rowsHeight) : 0;
}

/// Mounted rows, `last` exclusive.
export type RowWindow = { first: number; last: number };

/// The rows that lie in `[from, to)` of the geometry's offsets.
export const rowsAcross = (geometry: LayoutGeometry, from: number, to: number): RowWindow => ({
  first: Math.max(0, geometry.upperBoundTop(from) - 1),
  last: Math.min(geometry.count, geometry.upperBoundTop(to)),
});

/**
 * The rows to mount for a view at `top` (the geometry's offsets) of `height`. The mounted window
 * holds while it covers the view and half a viewport each side, so most scroll events and most
 * measurements change no mounted row. A moving view (`delta` px per scroll event) mounts further
 * ahead of itself.
 */
export function windowFor(
  geometry: LayoutGeometry,
  top: number,
  height: number,
  mounted?: RowWindow,
  delta = 0,
): RowWindow {
  if (geometry.count === 0 || height <= 0) return { first: 0, last: 0 };
  const need = rowsAcross(geometry, top - WINDOW_NEED * height, top + (1 + WINDOW_NEED) * height);
  if (mounted && mounted.first <= need.first && mounted.last >= need.last && mounted.last <= geometry.count)
    return mounted;
  const lead = Math.min(LEAD_MAX * height, Math.abs(delta) * LEAD_EVENTS);
  return rowsAcross(
    geometry,
    top - WINDOW_MARGIN * height - (delta < 0 ? lead : 0),
    top + (1 + WINDOW_MARGIN) * height + (delta > 0 ? lead : 0),
  );
}

/// The reader's place: a row and how far the view's top lies under that row's top (invariant 2).
export type ListAnchor = { id: string; offset: number; index: number };

/// The anchor for a view at `top` (the geometry's offsets): the first row that ends under it.
export function anchorAt(geometry: LayoutGeometry, rows: readonly AcpmuxRow[], top: number): ListAnchor | undefined {
  const count = Math.min(geometry.count, rows.length);
  if (count === 0) return undefined;
  let index = Math.max(0, Math.min(count - 1, geometry.upperBoundTop(top) - 1));
  while (index < count - 1 && geometry.topAt(index) + geometry.heightAt(index) <= top) index += 1;
  return { id: rows[index]!.id, offset: top - geometry.topAt(index), index };
}

/// The index of row `id`, looked for at `hint` first and then near it: an append keeps every index
/// and a page of older rows moves them all by its length, so the scan is rarely the whole chat.
export function indexOfId(rows: readonly AcpmuxRow[], id: string, hint: number): number {
  if (rows[hint]?.id === id) return hint;
  for (let at = rows.length - 1; at >= 0; at -= 1) if (rows[at]!.id === id) return at;
  return -1;
}

/// Where the view's top goes (the geometry's offsets) to keep `anchor`, or undefined if its row left.
export function topFor(geometry: LayoutGeometry, rows: readonly AcpmuxRow[], anchor: ListAnchor): number | undefined {
  const index = indexOfId(rows, anchor.id, anchor.index);
  if (index < 0 || index >= geometry.count) return undefined;
  anchor.index = index;
  return geometry.topAt(index) + anchor.offset;
}
