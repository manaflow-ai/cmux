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
/// Viewports past each edge of the view that the mounted window grows to.
const WINDOW_MARGIN = 1.5;
/// Viewports of rows over the view that the window grows to: history to scroll up into, as the
/// shipped list holds it (VirtualTranscript.tsx `HISTORY_VIEWPORTS`, and its viewport of margin). A
/// reader's first move up from rest lands on rows that are drawn, also one that no input comes
/// before (a scrollbar's thumb dragged after a pause: its first step is a frame callback's, and its
/// scroll event a frame away). With four, a first step of 2,400 px in a view 592 px high showed 32 px
/// with no row (test/transcript-scroll-no-blank.test.ts "drag").
const WINDOW_ABOVE = 5;
/// Viewports past each edge whose rows mount in the frame that needs them, whatever the step.
const WINDOW_MUST = 0.5;
/// Viewports past the wanted window that stay mounted before they are let go.
const WINDOW_KEEP = 1;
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
  /// The look it was drawn in (`ListInput.look`): the chat's density, text size, fonts and zoom.
  look?: unknown;
};

/// Whether `measure` still places `rows[index]`, which is not mounted: nothing measures such a row
/// again, so its height holds only for the same version, width, look, neighbours and open state. A
/// mounted row needs no check, its observer reports every change. `look`: the look the rows are drawn
/// in now, compared by identity: a row may fill the same width at another density or text size.
export function measureHolds(
  measure: RowMeasure,
  rows: readonly AcpmuxRow[],
  index: number,
  width: number,
  sessionId: string | undefined,
  look?: unknown,
): boolean {
  const row = rows[index]!;
  if (measure.version !== row.version || measure.width !== width || measure.look !== look) return false;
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

/// Directional lead cap for native scrolling (`scrollWarmWindow`): 1.5 viewports on top of the
/// 1-viewport warm band (2.5 viewports ahead total) keeps fast flings blank-free without mounting
/// 7-9 viewports of DOM rows that re-render together when an above-fold row measures in WebKit.
const SCROLL_LEAD_MAX = 1.5;
/// Trailing hysteresis slack past the 1-viewport trail before rows behind a fast fling shed at once.
const SCROLL_TRAILING_KEEP = 0.5;

/// The extra rows to keep mounted around a natively scrolling view. A viewport of trail prevents a
/// direction reversal from exposing the bare background; the lead grows with the last genuine scroll
/// delta so a fling has rows ready before React commits the next visible range.
export function scrollWarmWindow(
  geometry: LayoutGeometry,
  top: number,
  height: number,
  delta = 0,
  mounted?: RowWindow,
): RowWindow {
  if (geometry.count === 0 || height <= 0) {
    return mounted && mounted.first === 0 && mounted.last === 0 ? mounted : { first: 0, last: 0 };
  }
  const lead = Math.min(SCROLL_LEAD_MAX * height, Math.abs(delta) * LEAD_EVENTS);
  const above = height + (delta < 0 ? lead : 0);
  const below = height + (delta > 0 ? lead : 0);
  const want = rowsAcross(geometry, top - above, top + height + below);
  if (!mounted) return want;

  const must = rowsAcross(geometry, top - WINDOW_MUST * height, top + (1 + WINDOW_MUST) * height);
  // Leading edge keeps up to the full directional cap so uneven trackpad wheel steps (e.g. -129 px
  // followed by -40 px) never evict warm rows ahead of the scroll direction only to remount them
  // on the next frame; trailing edge hard-clamps past `SCROLL_TRAILING_KEEP` so sustained fast
  // flings never accumulate hundreds of stale mounted rows behind the viewport.
  const keepAbove = delta < 0 ? height + SCROLL_LEAD_MAX * height : height + SCROLL_TRAILING_KEEP * height;
  const keepBelow = delta > 0 ? height + SCROLL_LEAD_MAX * height : height + SCROLL_TRAILING_KEEP * height;
  const keep = rowsAcross(geometry, top - keepAbove, top + height + keepBelow);
  const had = {
    first: Math.min(mounted.first, geometry.count),
    last: Math.min(mounted.last, geometry.count),
  };
  const apart = had.last <= must.first || had.first >= must.last;
  let first: number;
  let last: number;
  if (apart) {
    // When indices jump (older-page prepend shifting indices past `had`, or a rail jump), keep
    // a viewport of warm trail above and below (clamped to `want`) rather than collapsing to
    // `must` (0.5 viewports), which unmounted and remounted warm rows on every older page.
    const base = rowsAcross(geometry, top - height, top + 2 * height);
    first = Math.max(want.first, base.first);
    last = Math.min(want.last, base.last);
  } else {
    first = Math.min(had.first, must.first);
    last = Math.max(had.last, must.last);
    if (first < keep.first) first = keep.first;
    if (last > keep.last) last = keep.last;
  }
  if (first > want.first) first = Math.max(want.first, first - 3);
  if (last < want.last) last = Math.min(want.last, last + 3);
  // Only shed the trailing edge (or both edges when at rest, `delta === 0`): never shrink the
  // leading edge while scrolling in that direction.
  if (delta >= 0 && first < want.first) first = Math.min(want.first, first + 3);
  if (delta <= 0 && last > want.last) last = Math.max(want.last, last - 3);
  return mounted && mounted.first === first && mounted.last === last ? mounted : { first, last };
}

/**
 * The rows to mount for a view at `top` (the geometry's offsets) of `height`, from the rows `mounted`
 * now. The window grows toward the view and a margin each side (further ahead of a view moving
 * `delta` px per scroll event) by at most `step` rows a side per call, so one frame never draws a
 * whole viewport of text. Rows within half a viewport of the view mount at once. Rows far outside
 * are let go as slowly. The default step is no limit: the whole wanted window.
 * `back`: the rows a list that let its rows go had mounted (`ListInput.released`). The window grows
 * back to them and keeps them, so the list shown again mounts what it did before.
 */
export function windowFor(
  geometry: LayoutGeometry,
  top: number,
  height: number,
  mounted?: RowWindow,
  delta = 0,
  step = Infinity,
  back?: RowWindow,
): RowWindow {
  // No rows or no view: the same window object while nothing is mounted, so a caller sees no change.
  if (geometry.count === 0 || height <= 0)
    return mounted && mounted.first === 0 && mounted.last === 0 ? mounted : { first: 0, last: 0 };
  const must = rowsAcross(geometry, top - WINDOW_MUST * height, top + (1 + WINDOW_MUST) * height);
  const lead = Math.min(LEAD_MAX * height, Math.abs(delta) * LEAD_EVENTS);
  const up = delta < 0 ? lead : 0;
  const down = delta > 0 ? lead : 0;
  // Over the view: the history held there, or the margin and the lead of a view on its way up, if that is more.
  const above = Math.max(WINDOW_ABOVE * height, WINDOW_MARGIN * height + up);
  const want = rowsAcross(geometry, top - above, top + (1 + WINDOW_MARGIN) * height + down);
  // Rows that went from the end (a turn taken back) leave the rest of the window mounted.
  const had = mounted && {
    first: Math.min(mounted.first, geometry.count),
    last: Math.min(mounted.last, geometry.count),
  };
  // Mounted rows away from the view (a jump) are no start: the window begins again at the view.
  const apart = !had || had.last <= must.first || had.first >= must.last;
  let first = apart ? must.first : Math.min(had.first, must.first);
  let last = apart ? must.last : Math.max(had.last, must.last);
  const low = Math.min(want.first, back?.first ?? want.first);
  const high = Math.max(want.last, Math.min(geometry.count, back?.last ?? want.last));
  if (first > low) first = Math.max(low, first - step);
  if (last < high) last = Math.min(high, last + step);
  const far = WINDOW_MARGIN + WINDOW_KEEP;
  const keep = rowsAcross(geometry, top - above - WINDOW_KEEP * height, top + (1 + far) * height + down);
  const from = Math.min(keep.first, low);
  const to = Math.max(keep.last, high);
  if (first < from) first = Math.min(from, first + step);
  if (last > to) last = Math.max(to, last - step);
  return mounted && mounted.first === first && mounted.last === last ? mounted : { first, last };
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
