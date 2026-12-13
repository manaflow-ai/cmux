import { HALF } from "./markerLayout";

/** A line of text, as a client rect. */
export type TextRect = { top: number; bottom: number; left: number; right: number };

/** The farthest a marker sits from its anchor word's end (px, about one marker wide): a number must stay
 *  next to the words it marks. */
export const MAX_FROM_ANCHOR = 24;

/** Every line of text under `root`, as client rects (text nodes only: an element's own box is not text). */
export function textLines(root: Element): DOMRect[] {
  const doc = root.ownerDocument;
  const walker = doc.createTreeWalker(root, NodeFilter.SHOW_TEXT);
  const probe = doc.createRange();
  const out: DOMRect[] = [];
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (!node.nodeValue?.trim()) continue;
    // The overlay's own numbers and editor are not the words' text.
    if (node.parentElement?.closest('[class*="cv-annotation"]')) continue;
    probe.selectNodeContents(node);
    for (const rect of Array.from(probe.getClientRects())) if (rect.width > 0 && rect.height > 0) out.push(rect);
  }
  return out;
}

/** Whether text lies under `slot` (the editor's one-line slot): layout only, read as the editor opens. */
export function coversText(lines: readonly TextRect[], slot: TextRect): boolean {
  return lines.some(
    (rect) => rect.left < slot.right && rect.right > slot.left && rect.top < slot.bottom && rect.bottom > slot.top,
  );
}

/** Where a marker for `selection` (the words' client rects) goes, `end` being the x its words end at and
 *  `limit` the most x a marker may have. The marker's home rises out of the words' line, above them, into the
 *  line above; where that line has text under it, the marker stays within MAX_FROM_ANCHOR of the anchor:
 *  right after the words when their line ends there, else dropped into the words' own line box just far
 *  enough that its top clears the line above. It never goes to the far side of a line. */
export function markerSpot(
  lines: readonly TextRect[],
  selection: readonly TextRect[],
  end: number,
  limit: number,
): { x: number; y: number } {
  const lineTop = Math.min(...selection.map((rect) => rect.top));
  const own = selection.find((rect) => rect.top === lineTop) ?? selection[0];
  const home = { x: end, y: lineTop - HALF };
  // Text of the line above (a wrapped line or the paragraph before) under the marker's box.
  const above = lines.filter(
    (rect) =>
      rect.top < lineTop - 4 &&
      rect.bottom > lineTop - 2 * HALF + 1 &&
      rect.left < end + HALF &&
      rect.right > end - HALF,
  );
  if (!above.length) return home;
  // Beside the words, on their own line, when that line has no more text after them.
  const sameLine = lines.filter((rect) => Math.abs(rect.top - own.top) < 4 && rect.bottom > own.top);
  const ownRight = Math.max(end, ...sameLine.map((rect) => rect.right));
  const beside = ownRight + 2 + HALF;
  const clear = !lines.some(
    (rect) =>
      Math.abs(rect.top - own.top) < 4 && rect.left < beside + HALF && rect.right > beside - HALF && rect.right > end,
  );
  if (clear && beside - end <= MAX_FROM_ANCHOR && beside <= limit) return { x: beside, y: (own.top + own.bottom) / 2 };
  // Dropped into the words' line box: its top meets the line above's bottom, at most one half-marker down.
  const drop = Math.min(HALF, Math.max(...above.map((rect) => rect.bottom)) - (lineTop - 2 * HALF));
  return { x: end, y: home.y + drop };
}
