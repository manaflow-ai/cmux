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

export type PreCommitAnchor = {
  readonly sessionId: string | undefined;
  readonly rowId: string;
  readonly preCommitStart: number;
  readonly preCommitScrollTop: number;
};

/// Snapshots the committed document coordinates (`item.start - holdOffset`) of currently mounted
/// virtual rows so subsequent in-place mutations to `measurementsCache` (from ResizeObserver) never
/// corrupt pre-commit anchor positions. O(mounted rows ≈ 20..40), zero DOM reads.
export function captureCommittedRows(
  virtualItems: readonly VirtualItem[],
  rows: readonly { readonly id: string }[],
  holdOffset: number,
): readonly CommittedRow[] {
  const out: CommittedRow[] = [];
  for (let i = 0; i < virtualItems.length; i += 1) {
    const item = virtualItems[i]!;
    const row = rows[item.index];
    if (!row) continue;
    out.push({
      rowId: row.id,
      start: item.start - holdOffset,
      end: item.end - holdOffset,
    });
  }
  return out;
}

/// Captures the live `scrollTop` and the first visible committed row immediately before React
/// mutates the DOM (`BeforeCommit.getSnapshotBeforeUpdate`). Zero forced layout reads.
export function capturePreCommitAnchor(
  sessionId: string | undefined,
  scrollTop: number,
  topInset: number,
  committedRows: readonly CommittedRow[],
): PreCommitAnchor | null {
  if (committedRows.length === 0 || !Number.isFinite(scrollTop)) return null;
  const threshold = scrollTop + topInset + 1;
  let picked = committedRows[0]!;
  for (let i = 0; i < committedRows.length; i += 1) {
    const row = committedRows[i]!;
    if (row.end > threshold) {
      picked = row;
      break;
    }
    picked = row;
  }
  return {
    sessionId,
    rowId: picked.rowId,
    preCommitStart: picked.start,
    preCommitScrollTop: scrollTop,
  };
}

export type RelativeAnchorInput = {
  readonly snapshot: PreCommitAnchor;
  readonly postCommitStart: number;
  readonly liveScrollTop: number;
  readonly olderRoomPx: number;
  readonly ceiling: number;
};

/// Computes the atomic post-commit `scrollTop` that keeps the anchored row visually fixed relative
/// to the reader's live pre-commit `scrollTop`. Returns `undefined` when no write is needed.
export function computeRelativeAnchorTarget(input: RelativeAnchorInput): number | undefined {
  const { snapshot, postCommitStart, liveScrollTop, olderRoomPx, ceiling } = input;
  const layoutShift = postCommitStart - snapshot.preCommitStart;
  const desired = Math.max(olderRoomPx, Math.min(ceiling, snapshot.preCommitScrollTop + layoutShift));
  if (Math.abs(liveScrollTop - desired) <= 0.5) return undefined;
  return desired;
}
