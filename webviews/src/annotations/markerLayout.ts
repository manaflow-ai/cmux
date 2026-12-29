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
  const len = markers.length;
  if (len === 0) return;
  const maxX = width - HALF;
  if (len === 1) {
    const only = markers[0]!;
    if (only.x > maxX) only.x = maxX;
    return;
  }
  const placed = markers.slice().sort((a, b) => a.y - b.y || a.x - b.x);
  for (let index = 0; index < len; index += 1) {
    const marker = placed[index]!;
    for (let j = 0; j < index; j += 1) {
      const before = placed[j]!;
      if (Math.abs(before.y - marker.y) < MARKER && Math.abs(before.x - marker.x) < MARKER_STEP) {
        marker.x = before.x + MARKER_STEP;
      }
    }
    if (marker.x > maxX) marker.x = maxX;
  }
}

/** The comment preview's height, and its gap above its marker. */
const PREVIEW_HEIGHT = 32;
const PREVIEW_GAP = 12;
/** The preview keeps this far from the page's edges. */
const EDGE = 16;

/** Where a marker's comment preview sits (Lucas, 2026-12-04, with a reference: "this is how we should handle
 *  the hover state"): centred on the marker at its own width (`shown`, measured), 12 px above it (below it at
 *  the page's top), and moved in only as far as an edge needs. It never centres on its widest size, which put
 *  a short comment far from its pin. */
export function previewPlacement(marker: { x: number; y: number }, width: number, widest: number, shown: number) {
  const maxWidth = Math.max(0, Math.min(widest, width - EDGE * 2));
  const own = Math.min(shown, maxWidth);
  const above = marker.y - HALF - PREVIEW_GAP - PREVIEW_HEIGHT;
  const top = above >= EDGE ? above : marker.y + HALF + PREVIEW_GAP;
  const left = Math.max(EDGE, Math.min(width - EDGE - own, marker.x - own / 2));
  return { left, top, maxWidth };
}
