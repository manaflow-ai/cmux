// Atomic pre-commit -> post-commit relative visual-anchor compensation for TanStackTranscript.
//
// Why this exists:
// Reading `readingAnchorRef.current` (captured at the *previous* scroll event) during an older-page
// prepend commit clobbers every pixel of upward wheel/momentum travel that occurred between that
// scroll event and React's commit — producing a visible backward snap-back on every pagination
// boundary and forcing unnecessary mid-fling scrollTop writes.
//
// Instead, `<BeforeCommit>` snapshots the live `el.scrollTop` and the first visible mounted row's
// committed layout start right before React mutates the DOM. In `useLayoutEffect` (same synchronous
// commit, before paint), we compute the exact document shift `layoutShift = postStart - preStart`:
//   - When `|layoutShift| <= 0.5` and `el.scrollTop` still matches `preCommitScrollTop`: write nothing.
//   - Otherwise: adjust relative to live `preCommitScrollTop` (`preCommitScrollTop + layoutShift`),
//     preserving 100% of upward wheel travel and absorbing both olderRoom changes and above-viewport
//     estimate-to-actual height shifts atomically in one frame.

import type { VirtualItem } from "@tanstack/react-virtual";

export type CommittedRow = {
  readonly rowId: string;
  readonly start: number;
  readonly end: number;
};

export type PreCommitCandidate = {
  readonly rowId: string;
  readonly preCommitStart: number;
  readonly nextRowId?: string;
};

export type PreCommitAnchor = {
  readonly sessionId: string | undefined;
  readonly rowId: string;
  readonly preCommitStart: number;
  readonly preCommitScrollTop: number;
  /** Ordered visible fallback candidates starting at `rowId` for when the top row collapses/folds. */
  readonly candidates?: readonly PreCommitCandidate[];
};

export type PreCommitFallbackLayout = {
  readonly rows: readonly { readonly id: string }[];
  readonly geometry: {
    readonly count: number;
    upperBoundTop(top: number): number;
    topAt(index: number): number;
    heightAt(index: number): number;
  };
  /** Added to `geometry.topAt(i)` to match virtual-item visual starts (`contentStart`). */
  readonly contentStart: number;
};

const MAX_PRECOMMIT_CANDIDATES = 16;

/// Snapshots the committed visual coordinates of currently mounted virtual rows so subsequent
/// in-place mutations to `measurementsCache` (from ResizeObserver) never corrupt pre-commit anchor
/// positions. Note: TanStack Virtual's `getVirtualItems()` ALREADY subtracts `holdOffset` from
/// `item.start` and `item.end` (`measurementsCache[i].start - holdOffset`), so subtracting
/// `holdOffset` here a second time caused a phantom `+holdOffset` snap-back on the next commit.
/// O(mounted rows ≈ 20..40), zero DOM reads.
export function captureCommittedRows(
  virtualItems: readonly VirtualItem[],
  rows: readonly { readonly id: string }[],
  _holdOffset = 0,
): readonly CommittedRow[] {
  const out: CommittedRow[] = [];
  for (let i = 0; i < virtualItems.length; i += 1) {
    const item = virtualItems[i]!;
    const row = rows[item.index];
    if (!row) continue;
    out.push({
      rowId: row.id,
      start: item.start,
      end: item.end,
    });
  }
  return out;
}

/// Captures the live `scrollTop` and the first visible committed row (plus fallback candidates)
/// immediately before React mutates the DOM (`BeforeCommit.getSnapshotBeforeUpdate`). Zero forced
/// layout reads.
///
/// When `viewportHeight > 0`, never picks a `committedRow` that does not intersect the live
/// viewport `[threshold, preCommitScrollTop + viewportHeight]`: after a fast upward fling across a
/// main-thread hitch, `committedRows` still holds rows thousands of pixels below the viewport, and
/// anchoring on them teleports the reader back down whenever rows above them grow. Instead falls
/// back to `fallback` (`placedLayoutRef.current.geometry`, O(log N)) or returns `null`.
export function capturePreCommitAnchor(
  sessionId: string | undefined,
  scrollTop: number,
  topInset: number,
  committedRows: readonly CommittedRow[],
  virtualizerWriteDelta = 0,
  viewportHeight?: number,
  fallback?: PreCommitFallbackLayout,
): PreCommitAnchor | null {
  if (!Number.isFinite(scrollTop)) return null;
  if (committedRows.length === 0 && (!fallback || fallback.rows.length === 0)) return null;
  // Strip any scrollTop delta that @tanstack/virtual-core already wrote between the previous commit
  // and this <BeforeCommit> (e.g. `_flushHoldIfReady` releasing holdOffset or a ResizeObserver
  // above-viewport correction) so the coordinate system matches `committedRows`.
  const preCommitScrollTop = Math.max(0, scrollTop - virtualizerWriteDelta);
  const threshold = preCommitScrollTop + topInset + 1;
  const boundedView = viewportHeight !== undefined && viewportHeight > 0;
  const viewBottom = boundedView ? preCommitScrollTop + viewportHeight : Number.POSITIVE_INFINITY;

  let pickedIdx = -1;
  let allAboveViewport = committedRows.length > 0;
  for (let i = 0; i < committedRows.length; i += 1) {
    const row = committedRows[i]!;
    if (row.end > threshold) {
      allAboveViewport = false;
      if (!boundedView || row.start < viewBottom) pickedIdx = i;
      break;
    }
  }
  if (pickedIdx < 0 && !boundedView && committedRows.length > 0) {
    pickedIdx = committedRows.length - 1;
  }

  if (pickedIdx >= 0) {
    const picked = committedRows[pickedIdx]!;
    const candidates: PreCommitCandidate[] = [];
    const limit = Math.min(committedRows.length, pickedIdx + MAX_PRECOMMIT_CANDIDATES);
    for (let i = pickedIdx; i < limit; i += 1) {
      const row = committedRows[i]!;
      candidates.push({
        rowId: row.rowId,
        preCommitStart: row.start,
        nextRowId: committedRows[i + 1]?.rowId,
      });
    }
    return {
      sessionId,
      rowId: picked.rowId,
      preCommitStart: picked.start,
      preCommitScrollTop,
      candidates,
    };
  }

  // Fast fling moved `el.scrollTop` outside the last commit's mounted `committedRows`: look up the
  // actually visible row in `placedLayout.geometry` (O(log N)) so we anchor on what the reader sees.
  if (boundedView && fallback && fallback.rows.length > 0 && fallback.geometry.count === fallback.rows.length) {
    const { rows, geometry, contentStart } = fallback;
    const target = Math.max(0, threshold - contentStart);
    let idx = Math.max(0, Math.min(rows.length - 1, geometry.upperBoundTop(target) - 1));
    while (idx < rows.length && geometry.topAt(idx) + geometry.heightAt(idx) + contentStart <= threshold) {
      idx += 1;
    }
    if (idx < rows.length) {
      const rowStart = geometry.topAt(idx) + contentStart;
      const rowEnd = rowStart + geometry.heightAt(idx);
      if (rowEnd > threshold && rowStart < viewBottom) {
        const candidates: PreCommitCandidate[] = [];
        const limit = Math.min(rows.length, idx + MAX_PRECOMMIT_CANDIDATES);
        for (let i = idx; i < limit; i += 1) {
          candidates.push({
            rowId: rows[i]!.id,
            preCommitStart: geometry.topAt(i) + contentStart,
            nextRowId: rows[i + 1]?.id,
          });
        }
        return {
          sessionId,
          rowId: candidates[0]!.rowId,
          preCommitStart: candidates[0]!.preCommitStart,
          preCommitScrollTop,
          candidates,
        };
      }
    }
  }

  // Bottom rubber-band / past-end overscroll: every committed row (and fallback row) ended above
  // `threshold`. Anchoring on the last committed row preserves exact relative deltas during prepends
  // without ever picking an offscreen row *below* a flung viewport.
  if (allAboveViewport && committedRows.length > 0) {
    const last = committedRows[committedRows.length - 1]!;
    return {
      sessionId,
      rowId: last.rowId,
      preCommitStart: last.start,
      preCommitScrollTop,
      candidates: [{ rowId: last.rowId, preCommitStart: last.start }],
    };
  }

  return null;
}

/// Resolves the first surviving visible candidate from `snapshot` whose neighbor order still holds,
/// falling back to a moved candidate only when no neighbor-preserving candidate survives.
export function resolvePreCommitCandidate<T extends { readonly id: string }>(
  snapshot: PreCommitAnchor,
  rows: readonly T[],
  rowIndexOf: (rows: readonly T[], rowId: string) => number | undefined,
  postStartAt: (index: number) => number | undefined,
): { readonly rowId: string; readonly preCommitStart: number; readonly postCommitStart: number } | null {
  const candidates: readonly PreCommitCandidate[] =
    snapshot.candidates && snapshot.candidates.length > 0
      ? snapshot.candidates
      : [{ rowId: snapshot.rowId, preCommitStart: snapshot.preCommitStart }];
  let fallback: { readonly rowId: string; readonly preCommitStart: number; readonly postCommitStart: number } | null =
    null;
  for (let i = 0; i < candidates.length; i += 1) {
    const candidate = candidates[i]!;
    const idx = rowIndexOf(rows, candidate.rowId);
    if (idx === undefined) continue;
    const postCommitStart = postStartAt(idx);
    if (postCommitStart === undefined) continue;
    const resolved = { rowId: candidate.rowId, preCommitStart: candidate.preCommitStart, postCommitStart };
    if (candidate.nextRowId !== undefined) {
      const nextIdx = rowIndexOf(rows, candidate.nextRowId);
      if (nextIdx !== undefined && nextIdx < idx) {
        fallback ??= resolved;
        continue;
      }
    }
    return resolved;
  }
  return fallback;
}

export type RelativeAnchorInput = {
  readonly snapshot: PreCommitAnchor;
  readonly postCommitStart: number;
  readonly liveScrollTop: number;
  readonly olderRoomPx: number;
  readonly ceiling: number;
  /** When false, skip writing when the anchor row itself did not move (preserves virtualizer resize writes on a straddling top row). */
  readonly structuralChange?: boolean;
};

/// Computes the atomic post-commit `scrollTop` that keeps the anchored row visually fixed relative
/// to the reader's live pre-commit `scrollTop`. Returns `undefined` when no write is needed.
export function computeRelativeAnchorTarget(input: RelativeAnchorInput): number | undefined {
  const { snapshot, postCommitStart, liveScrollTop, olderRoomPx, ceiling, structuralChange = true } = input;
  const layoutShift = postCommitStart - snapshot.preCommitStart;
  if (!structuralChange && Math.abs(layoutShift) <= 0.5) return undefined;
  const desired = Math.max(olderRoomPx, Math.min(ceiling, snapshot.preCommitScrollTop + layoutShift));
  if (Math.abs(liveScrollTop - desired) <= 0.5) return undefined;
  return desired;
}

/// With unchanged row edges, an origin-only shift moves all rows uniformly. Use the live offset
/// (including wheel travel ahead of its scroll event). If the browser has already clamped to the
/// shortened DOM end, recover the pre-clamp offset so the room delta is applied only once.
export function computeRoomOnlyAnchorTarget({
  liveScrollTop,
  previousScrollTop,
  domMaxTop,
  deltaOrigin,
  olderRoomPx,
  ceiling,
}: {
  readonly liveScrollTop: number;
  readonly previousScrollTop: number;
  readonly domMaxTop: number;
  readonly deltaOrigin: number;
  readonly olderRoomPx: number;
  readonly ceiling: number;
}): number {
  const clamped = liveScrollTop >= domMaxTop - 0.5 && previousScrollTop > liveScrollTop + 0.5;
  return Math.max(olderRoomPx, Math.min(ceiling, (clamped ? previousScrollTop : liveScrollTop) + deltaOrigin));
}
