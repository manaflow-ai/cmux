// Where the annotation overlay's numbered markers sit (AnnotationOverlay.tsx).

/** A marker's width and height. */
export const MARKER = 25;
export const HALF = MARKER / 2;
/** One marker to the next when two would overlap: its width and a 2 px gap. */
const MARKER_STEP = MARKER + 2;

/** Markers that would overlap (two annotations ending on one line) sit side by side, each readable: in
 *  reading order, each next one a marker's width and a 2 px gap right of the one it would cover. Moves
 *  `markers` in place; none passes the page's right edge (`width`). */
export function spreadMarkers(markers: { x: number; y: number }[], width: number): void {
  const placed = [...markers].sort((a, b) => a.y - b.y || a.x - b.x);
  placed.forEach((marker, index) => {
    for (const before of placed.slice(0, index)) {
      if (Math.abs(before.y - marker.y) < MARKER && Math.abs(before.x - marker.x) < MARKER_STEP)
        marker.x = before.x + MARKER_STEP;
    }
    marker.x = Math.min(width - HALF, marker.x);
  });
}

/** The comment preview's height, and its gap to its marker. */
const PREVIEW_HEIGHT = 32;
const PREVIEW_GAP = 6;
/** The preview keeps this far from the page's edges. */
const EDGE = 16;

/** Where a marker's comment preview sits: on the marker, never centred on its widest size. Above the marker
 *  (below it at the page's top), its edge on the marker's edge: its left on a marker in the page's left half,
 *  its right on one in the right half, so a short comment stays beside its pin (Lucas, 2026-12-04: "floating
 *  text that is not positioned correctly"). */
export function previewPlacement(marker: { x: number; y: number }, width: number, widest: number) {
  const maxWidth = Math.max(0, Math.min(widest, width - EDGE * 2));
  const above = marker.y - HALF - PREVIEW_GAP - PREVIEW_HEIGHT;
  const top = above >= EDGE ? above : marker.y + HALF + PREVIEW_GAP;
  return marker.x <= width / 2
    ? { left: Math.max(EDGE, marker.x - HALF), top, maxWidth }
    : { right: Math.max(EDGE, width - marker.x - HALF), top, maxWidth };
}
