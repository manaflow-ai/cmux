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
