// l10n-allow-file: diagnostics for the bench and the flicker log, not shown in the pane.
// What a chat's first load after a restart painted, frame by frame, as the numbers
// bench/first-load-after-restart.bench.ts and the flicker log's `first-load` (firstLoadWatch.ts) report. A first load is a state transition: its first
// painted frame should already be its last, it never blanks a pane that had content, and nothing in
// it moves (Leo, 2026-11-09, after "restart to update": "the chat loading kinda flickered in and out
// and layout shifted"). Pure, so test/first-load-frames.test.ts checks it without a browser.

/// A transcript row in view in a painted frame: its id (`data-row-id`) and its top edge, in CSS
/// pixels from the viewport's top.
/// `text`: the row's words, when the reader took them. `key`: a digest of what the row shows (its
/// words), when the reader took it: the row's identity on screen, which an id renamed in place (the same
/// row drawn under another id) keeps, and another row under the same id does not (``sameRowIn``).
export type FrameRow = { id: string; top: number; text?: string; key?: string };

/// What one painted frame showed, read from the layer on top: the chat's drawn copy while it shows
/// (chatSnapshot/paint.ts), else the live page.
export type FrameRecord = {
  /// `performance.now()` of the read: ms from navigation start.
  t: number;
  /// A `cmux-chat-snapshot` element was in the document.
  copyShown: boolean;
  /// The transcript rows intersecting the scroller's viewport, top to bottom.
  rows: FrameRow[];
  /// The composer's box (`.acpmux-composer-box`), or null when none showed.
  composer: { top: number; height: number } | null;
  /// The transcript scroller's offset, or null when there was none.
  scrollTop: number | null;
  /// The prompt rail as the frame painted it, or null when none showed (undefined: not read).
  rail?: FrameRail | null;
};

/// The prompt rail in a painted frame (ThreadMinimap.tsx `.acpmux-minimap__rail`): its box, how many
/// prompts it lays out (`aria-setsize`), its list's offset, the drawn ticks lit as on screen, and how
/// many of its CSS animations and transitions ran. Leo, after a restart to update: "and then the scroll
/// rail re-rendered".
export type FrameRail = { top: number; height: number; rows: number; listTop: number; lit: string; animating: number };

/// Why the rail in `next` is not the rail `shown` painted (the last frame that had one), or undefined.
/// A rail that first appears is no change; one that moves, grows, re-counts its prompts, scrolls its
/// list, relights its band, goes, or animates at all after its first frame is: with no input the rail
/// a restored chat draws in its first frame is its last (no entrance, no glide, no re-measure).
export function railChange(
  shown: FrameRail | null | undefined,
  next: FrameRail | null | undefined,
): string | undefined {
  if (!shown) return undefined;
  if (!next) return "rail went";
  if (moved(shown.top, next.top)) return `rail top ${shown.top.toFixed(1)} -> ${next.top.toFixed(1)}`;
  if (moved(shown.height, next.height)) return `rail height ${shown.height.toFixed(1)} -> ${next.height.toFixed(1)}`;
  if (shown.rows !== next.rows) return `rail rows ${shown.rows} -> ${next.rows}`;
  if (moved(shown.listTop, next.listTop))
    return `rail list scrolled ${shown.listTop.toFixed(0)} -> ${next.listTop.toFixed(0)}`;
  if (shown.lit !== next.lit) return `rail band ${shown.lit || "-"} -> ${next.lit || "-"}`;
  if (next.animating > 0) return `rail animating ${next.animating}`;
  return undefined;
}

/// The frames, by index, whose rail changed from the one painted before (``railChange``), and why.
export function railChanges(frames: FrameRecord[]): { index: number; why: string }[] {
  const changes: { index: number; why: string }[] = [];
  let shown: FrameRail | null | undefined;
  for (let at = 0; at < frames.length; at += 1) {
    const rail = frames[at]!.rail;
    // A frame the reader could not see (the live root held clear under no copy) says nothing of the rail.
    if (rail === undefined) continue;
    const why = railChange(shown, rail);
    if (why) changes.push({ index: at, why });
    if (rail) shown = rail;
  }
  return changes;
}

/// A box moved when an edge went further than this, so sub-pixel rounding between the copy and the
/// live page is no shift.
export const MOVE_TOLERANCE_PX = 1;

export type FrameMetrics = {
  frames: number;
  /// When the first frame with a row in view painted (ms from navigation), or null when none did.
  firstContentMs: number | null;
  /// Frames after the first one with content that showed no row in view.
  blankAfterContent: number;
  /// Frames in which the composer or a row in view moved, or the bottom-most row in view was
  /// replaced (``shiftBetween``).
  shiftFrames: number;
  /// When the first frame of the final state painted: from it on, every frame shows the same rows
  /// at the same places (within ``MOVE_TOLERANCE_PX``) and the composer at the same box. Null when
  /// no frame painted.
  finalFirstPaintMs: number | null;
  /// The frames counted above, by index, for a trace: why each one counted.
  blankAt: number[];
  shiftAt: { index: number; why: string }[];
  /// Frames whose prompt rail changed from the one painted before (``railChanges``).
  railFrames: number;
  railAt: { index: number; why: string }[];
};

const moved = (a: number, b: number) => Math.abs(a - b) > MOVE_TOLERANCE_PX;

/// The row lowest in view: the one the eye holds at the transcript's end.
export function bottomRow(rows: FrameRow[]): FrameRow | undefined {
  const len = rows.length;
  if (len === 0) return undefined;
  let bottom = rows[0]!;
  for (let i = 1; i < len; i += 1) {
    const row = rows[i]!;
    if (row.top >= bottom.top) bottom = row;
  }
  return bottom;
}

/// The row in `rows` that shows what `held` showed: by its id; else the row whose `key` is `held`'s (the
/// same row renamed in place, which the eye sees as nothing). Across the takeover from the copy (`swap`),
/// a row under the same id whose `key` differs is another row (the live page drew other words there),
/// while within one layer a row's words grow under its id as a reply streams. Undefined when none shows it.
export function sameRowIn(rows: readonly FrameRow[], held: FrameRow, swap = false): FrameRow | undefined {
  const id = held.id;
  const key = held.key;
  let byKey: FrameRow | undefined;
  let idFailed = false;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (!idFailed && row.id === id) {
      if (!swap || row.key === undefined || key === undefined || row.key === key) return row;
      if (byKey !== undefined) return byKey;
      idFailed = true;
    }
    if (byKey === undefined && key !== undefined && row.key === key) {
      if (idFailed) return row;
      byKey = row;
    }
  }
  return byKey;
}

const INDEX_THRESHOLD = 6;

type RowScratch = {
  byId: Map<string, FrameRow>;
  byKey: Map<string, FrameRow>;
  /// Frame rows whose ids were already verified pairwise unique, enabling O(M) aligned fast checks.
  uniqueRows: readonly FrameRow[] | undefined;
};

function populateByKey(nextRows: readonly FrameRow[], target: Map<string, FrameRow>): Map<string, FrameRow> {
  target.clear();
  for (let i = nextRows.length - 1; i >= 0; i -= 1) {
    const row = nextRows[i]!;
    if (row.key !== undefined) target.set(row.key, row);
  }
  return target;
}

function shiftBetweenWithScratch(
  previous: FrameRecord,
  next: FrameRecord,
  shown: FrameRecord,
  scratch?: RowScratch,
): string | undefined {
  const before = previous.composer;
  const after = next.composer;
  if (before && after) {
    if (moved(before.top, after.top)) return `composer top ${before.top.toFixed(1)} -> ${after.top.toFixed(1)}`;
    if (moved(before.height, after.height))
      return `composer height ${before.height.toFixed(1)} -> ${after.height.toFixed(1)}`;
  } else if (!!before !== !!after && previous.rows.length > 0 && next.rows.length > 0)
    // The composer came or went while the transcript showed: the pane's bottom changed under it.
    return after ? "composer appeared" : "composer went";
  const shownRows = shown.rows;
  const nextRows = next.rows;
  const shownLen = shownRows.length;
  const nextLen = nextRows.length;
  if (shownLen === 0 || nextLen === 0) return undefined;
  const swap = shown.copyShown !== next.copyShown;

  // Fused single-pass aligned fast path: when `shownRows` has verified pairwise-unique ids and
  // `nextRows` holds the exact same id sequence (bijection), find `held`, `lowest`, and the first
  // moved row in one pass with zero Map operations or allocations.
  if (scratch !== undefined && scratch.uniqueRows === shownRows && shownLen === nextLen) {
    let aligned = true;
    let heldIdx = 0;
    let heldTop = shownRows[0]!.top;
    let lowestIdx = 0;
    let lowestTop = nextRows[0]!.top;
    let firstMovedIdx = -1;
    for (let i = 0; i < shownLen; i += 1) {
      const sRow = shownRows[i]!;
      const nRow = nextRows[i]!;
      if (sRow.id !== nRow.id) {
        aligned = false;
        break;
      }
      if (swap && nRow.key !== undefined && sRow.key !== undefined && nRow.key !== sRow.key) {
        aligned = false;
        break;
      }
      const sTop = sRow.top;
      const nTop = nRow.top;
      if (sTop >= heldTop) {
        heldTop = sTop;
        heldIdx = i;
      }
      if (nTop >= lowestTop) {
        lowestTop = nTop;
        lowestIdx = i;
      }
      if (firstMovedIdx < 0 && moved(sTop, nTop)) firstMovedIdx = i;
    }
    if (aligned) {
      scratch.uniqueRows = nextRows;
      const held = shownRows[heldIdx]!;
      const same = nextRows[heldIdx]!;
      if (moved(held.top, same.top))
        return `bottom row ${held.id} top ${held.top.toFixed(1)} -> ${same.top.toFixed(1)}`;
      if (firstMovedIdx >= 0) {
        const sRow = shownRows[firstMovedIdx]!;
        const nRow = nextRows[firstMovedIdx]!;
        return `row ${sRow.id} top ${sRow.top.toFixed(1)} -> ${nRow.top.toFixed(1)}`;
      }
      if (lowestIdx !== heldIdx) return `bottom row ${held.id} replaced by ${nextRows[lowestIdx]!.id}`;
      return undefined;
    }
  }

  let held = shownRows[0]!;
  for (let i = 1; i < shownLen; i += 1) {
    const row = shownRows[i]!;
    if (row.top >= held.top) held = row;
  }

  if (nextLen <= INDEX_THRESHOLD) {
    const same = sameRowIn(nextRows, held, swap);
    if (!same) return `bottom row ${held.id} replaced by ${bottomRow(nextRows)!.id}`;
    if (moved(held.top, same.top)) return `bottom row ${held.id} top ${held.top.toFixed(1)} -> ${same.top.toFixed(1)}`;
    // Any other row in view in both that moved: rows settling above a bottom row that held still are
    // a shift the eye sees too (a code block or table drawn at another height than the copy's).
    for (let i = 0; i < shownLen; i += 1) {
      const row = shownRows[i]!;
      const now = sameRowIn(nextRows, row, swap);
      if (now && moved(row.top, now.top)) return `row ${row.id} top ${row.top.toFixed(1)} -> ${now.top.toFixed(1)}`;
    }
    // A new row under the one held (the transcript grew at its end) replaces it as the bottom.
    const lowest = bottomRow(nextRows)!;
    if (lowest !== same) return `bottom row ${held.id} replaced by ${lowest.id}`;
    return undefined;
  }

  const byId = scratch ? scratch.byId : new Map<string, FrameRow>();
  if (scratch) byId.clear();
  // Backward insertion lets the earliest index win on duplicate ids without a prior `has()` probe,
  // while strict `>` keeps the rightmost maximum `top` (identical to forward `>=`).
  let lowest = nextRows[nextLen - 1]!;
  byId.set(lowest.id, lowest);
  for (let i = nextLen - 2; i >= 0; i -= 1) {
    const row = nextRows[i]!;
    if (row.top > lowest.top) lowest = row;
    byId.set(row.id, row);
  }
  if (scratch !== undefined) {
    scratch.uniqueRows = byId.size === nextLen ? nextRows : undefined;
  }

  let byKey: Map<string, FrameRow> | undefined;
  const heldHit = byId.get(held.id);
  let same: FrameRow | undefined;
  if (heldHit && (!swap || heldHit.key === undefined || held.key === undefined || heldHit.key === held.key)) {
    same = heldHit;
  } else if (held.key !== undefined) {
    byKey = populateByKey(nextRows, scratch ? scratch.byKey : new Map<string, FrameRow>());
    same = byKey.get(held.key);
  }
  if (!same) return `bottom row ${held.id} replaced by ${lowest.id}`;
  if (moved(held.top, same.top)) return `bottom row ${held.id} top ${held.top.toFixed(1)} -> ${same.top.toFixed(1)}`;
  for (let i = 0; i < shownLen; i += 1) {
    const row = shownRows[i]!;
    const hit = byId.get(row.id);
    let now: FrameRow | undefined;
    if (hit && (!swap || hit.key === undefined || row.key === undefined || hit.key === row.key)) {
      now = hit;
    } else if (row.key !== undefined) {
      if (byKey === undefined) byKey = populateByKey(nextRows, scratch ? scratch.byKey : new Map<string, FrameRow>());
      now = byKey.get(row.key);
    }
    if (now && moved(row.top, now.top)) return `row ${row.id} top ${row.top.toFixed(1)} -> ${now.top.toFixed(1)}`;
  }
  if (lowest !== same) return `bottom row ${held.id} replaced by ${lowest.id}`;
  return undefined;
}

/// Why `next` shifted from `previous`, or undefined when nothing moved. A frame that swaps the copy
/// for the live page is no shift when both draw the same boxes. `shown` is the last frame before
/// `next` that had rows in view (`previous` itself when it had): rows that come back after a blank
/// gap are held to where they were before it, so a pane that blanked and refilled elsewhere counts.
export function shiftBetween(
  previous: FrameRecord,
  next: FrameRecord,
  shown: FrameRecord = previous,
): string | undefined {
  return shiftBetweenWithScratch(previous, next, shown);
}

/// Whether two frames show the same state: the same rows in view in the same order, each at the same
/// top, and the composer at the same box (within ``MOVE_TOLERANCE_PX``).
export function sameState(a: FrameRecord, b: FrameRecord): boolean {
  const aRows = a.rows;
  const bRows = b.rows;
  const len = aRows.length;
  if (len !== bRows.length) return false;
  for (let at = 0; at < len; at += 1) {
    const one = aRows[at]!;
    const other = bRows[at]!;
    const same = one.id === other.id || (one.key !== undefined && one.key === other.key);
    if (!same || moved(one.top, other.top)) return false;
  }
  if (!a.composer || !b.composer) return !a.composer && !b.composer;
  return !moved(a.composer.top, b.composer.top) && !moved(a.composer.height, b.composer.height);
}

/// The numbers of one load from its painted frames, oldest first.
export function classifyFrames(frames: FrameRecord[]): FrameMetrics {
  const len = frames.length;
  const blankAt: number[] = [];
  const shiftAt: { index: number; why: string }[] = [];
  const railAt: { index: number; why: string }[] = [];
  let first = -1;
  let shown: FrameRecord | undefined;
  let shownRail: FrameRail | null | undefined;
  let scratch: RowScratch | undefined;

  for (let at = 0; at < len; at += 1) {
    const frame = frames[at]!;
    if (first < 0) {
      if (frame.rows.length > 0) first = at;
    } else if (frame.rows.length === 0) {
      blankAt.push(at);
    }
    if (at > 0) {
      const previous = frames[at - 1]!;
      if (previous.rows.length > 0) shown = previous;
      if (frame.rows.length > INDEX_THRESHOLD && scratch === undefined) {
        scratch = { byId: new Map<string, FrameRow>(), byKey: new Map<string, FrameRow>(), uniqueRows: undefined };
      }
      const why = shiftBetweenWithScratch(previous, frame, shown ?? previous, scratch);
      if (why) shiftAt.push({ index: at, why });
    }
    const rail = frame.rail;
    if (rail !== undefined) {
      const why = railChange(shownRail, rail);
      if (why) railAt.push({ index: at, why });
      if (rail) shownRail = rail;
    }
  }

  let settled = len - 1;
  if (settled > 0) {
    const last = frames[settled]!;
    while (settled > 0 && sameState(frames[settled - 1]!, last)) settled -= 1;
  }
  return {
    frames: len,
    firstContentMs: first >= 0 ? frames[first]!.t : null,
    blankAfterContent: blankAt.length,
    shiftFrames: shiftAt.length,
    finalFirstPaintMs: settled >= 0 ? frames[settled]!.t : null,
    blankAt,
    shiftAt,
    railFrames: railAt.length,
    railAt,
  };
}
