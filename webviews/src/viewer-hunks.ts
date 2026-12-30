import type { CommentFileDiff } from "./comments/anchor";

type HunkNavItem = {
  id: string;
  collapsed?: boolean;
  fileDiff?: CommentFileDiff | null;
};

export type HunkAnchor = {
  itemId: string;
  lineNumber: number;
  side: "additions" | "deletions";
};

/**
 * Flattens the streamed diff items into an ordered list of hunk anchors for
 * keyboard navigation (next/previous hunk). Each anchor points at the first
 * line of a hunk on whichever side has content, preferring additions so the
 * viewer lands on the new code.
 */
export function buildHunkAnchors(items: readonly HunkNavItem[]): HunkAnchor[] {
  const anchors: HunkAnchor[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.collapsed) continue;
    const hunks = item.fileDiff?.hunks;
    if (!hunks || hunks.length === 0) continue;
    for (let j = 0; j < hunks.length; j += 1) {
      const hunk = hunks[j]!;
      if (hunk.additionCount > 0) {
        anchors.push({ itemId: item.id, lineNumber: hunk.additionStart, side: "additions" });
      } else if (hunk.deletionCount > 0) {
        anchors.push({ itemId: item.id, lineNumber: hunk.deletionStart, side: "deletions" });
      }
    }
  }
  return anchors;
}

/**
 * Resolves the anchor index a next/previous-hunk keypress should land on.
 * `currentIndex` is the last navigated anchor (-1 when hunk navigation has
 * not started). When the active file changed since then (`activeItemId` no
 * longer matches), navigation re-seeds from the active file's first hunk so
 * n/p stay coherent with file-level jumps; a file without hunks re-seeds from
 * the diff edges.
 */
export function nextHunkIndex(
  anchors: readonly HunkAnchor[],
  currentIndex: number,
  activeItemId: string,
  direction: 1 | -1,
  itemOrder?: readonly string[],
): number {
  if (anchors.length === 0) {
    return -1;
  }
  const current = currentIndex >= 0 && currentIndex < anchors.length ? anchors[currentIndex] : null;
  if (current == null || (activeItemId !== "" && current.itemId !== activeItemId)) {
    let seeded = -1;
    for (let i = 0; i < anchors.length; i += 1) {
      if (anchors[i]!.itemId === activeItemId) {
        seeded = i;
        break;
      }
    }
    if (seeded >= 0) {
      return direction === 1 ? seeded : Math.max(0, seeded - 1);
    }
    if (activeItemId !== "" && itemOrder && itemOrder.length > 0) {
      const activePos = itemOrder.indexOf(activeItemId);
      if (activePos >= 0) {
        const posById = new Map<string, number>();
        for (let i = 0; i < itemOrder.length; i += 1) posById.set(itemOrder[i]!, i);
        if (direction === 1) {
          for (let i = 0; i < anchors.length; i += 1) {
            const pos = posById.get(anchors[i]!.itemId);
            if (pos !== undefined && pos > activePos) return i;
          }
          return anchors.length - 1;
        }
        for (let i = anchors.length - 1; i >= 0; i -= 1) {
          const pos = posById.get(anchors[i]!.itemId);
          if (pos !== undefined && pos < activePos) return i;
        }
        return 0;
      }
    }
    return direction === 1 ? 0 : anchors.length - 1;
  }
  return Math.min(anchors.length - 1, Math.max(0, currentIndex + direction));
}

/**
 * Whether `pinnedItemId` (set by `jumpAdjacentHunk` with `align: "center"`) is still visible in
 * the viewport `[scrollTop, scrollTop + viewportHeight]` so scroll-spy does not revert
 * `activeItemId` back to an earlier file sitting above it at `scrollTop` (which would cause
 * repeated Next Hunk presses to ping-pong across the file boundary).
 */
export function keepsPinnedHunkItem(
  pinnedItemId: string,
  scrollSpyItemId: string,
  scrollTop: number,
  viewportHeight: number,
  getTopForItem: (itemId: string) => number | undefined,
): boolean {
  if (!pinnedItemId) {
    return false;
  }
  if (scrollSpyItemId === pinnedItemId) {
    return true;
  }
  if (viewportHeight <= 0) {
    return false;
  }
  const top = getTopForItem(pinnedItemId);
  return top != null && top >= scrollTop && top < scrollTop + viewportHeight;
}
