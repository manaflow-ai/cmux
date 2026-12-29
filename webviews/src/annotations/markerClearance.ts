import { HALF } from "./markerLayout";

/** A line of text, as a client rect. */
export type TextRect = { top: number; bottom: number; left: number; right: number };

/** The farthest a marker sits from its anchor word's end (px, about one marker wide): a number must stay
 *  next to the words it marks. */
export const MAX_FROM_ANCHOR = 24;

function collectTextLines(root: Element, out: DOMRect[]): void {
  const doc = root.ownerDocument;
  const walker = doc.createTreeWalker(root, 4 /* NodeFilter.SHOW_TEXT: no global in a bare runtime */);
  const probe = doc.createRange();
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (!node.nodeValue?.trim()) continue;
    // The overlay's own numbers and editor are not the words' text.
    if (node.parentElement?.closest('[class*="cv-annotation"]')) continue;
    probe.selectNodeContents(node);
    const rects = probe.getClientRects();
    for (let i = 0; i < rects.length; i += 1) {
      const rect = rects[i]!;
      if (rect.width > 0 && rect.height > 0) out.push(rect);
    }
  }
}

/** Every line of text under `root`, as client rects (text nodes only: an element's own box is not text). */
export function textLines(root: Element): DOMRect[] {
  const out: DOMRect[] = [];
  collectTextLines(root, out);
  return out;
}

/** The text lines next to `range`: the row it is in and the one before it (`rows`: the surface's row selector),
 *  else the scroller's child it is in and the one before. A marker rises into the line above its words and the
 *  editor into the space above them, so nothing farther matters, and a long transcript is not walked whole. */
export function textNear(range: Range, scroller: Element, rows?: string): DOMRect[] {
  const start = range.startContainer;
  let node: Element | null = start.nodeType === 1 ? (start as Element) : start.parentElement;
  let unit: Element | null = rows ? (node?.closest(rows) ?? null) : null;
  if (!unit) {
    while (node && node.parentElement !== scroller) node = node.parentElement;
    unit = node;
  }
  if (!unit) return [];
  const out: DOMRect[] = [];
  const before = unit.previousElementSibling;
  if (before) collectTextLines(before, out);
  collectTextLines(unit, out);
  return out;
}

/** Whether text lies under `slot` (the editor's one-line slot): layout only, read as the editor opens. */
export function coversText(lines: readonly TextRect[], slot: TextRect): boolean {
  for (let i = 0; i < lines.length; i += 1) {
    const rect = lines[i]!;
    if (rect.left < slot.right && rect.right > slot.left && rect.top < slot.bottom && rect.bottom > slot.top) {
      return true;
    }
  }
  return false;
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
  let lineTop = Infinity;
  let own = selection[0];
  for (let i = 0; i < selection.length; i += 1) {
    const rect = selection[i]!;
    if (rect.top < lineTop) {
      lineTop = rect.top;
      own = rect;
    }
  }
  const home = { x: end, y: lineTop - HALF };
  // Text of the line above (a wrapped line or the paragraph before) under the marker's box.
  let hasAbove = false;
  let maxAboveBottom = -Infinity;
  for (let i = 0; i < lines.length; i += 1) {
    const rect = lines[i]!;
    if (
      rect.top < lineTop - 4 &&
      rect.bottom > lineTop - 2 * HALF + 1 &&
      rect.left < end + HALF &&
      rect.right > end - HALF
    ) {
      hasAbove = true;
      if (rect.bottom > maxAboveBottom) maxAboveBottom = rect.bottom;
    }
  }
  if (!hasAbove) return home;
  // Beside the words, on their own line, when that line has no more text after them.
  let ownRight = end;
  for (let i = 0; i < lines.length; i += 1) {
    const rect = lines[i]!;
    if (Math.abs(rect.top - own.top) < 4 && rect.bottom > own.top && rect.right > ownRight) {
      ownRight = rect.right;
    }
  }
  const beside = ownRight + 2 + HALF;
  let clear = true;
  for (let i = 0; i < lines.length; i += 1) {
    const rect = lines[i]!;
    if (
      Math.abs(rect.top - own.top) < 4 &&
      rect.left < beside + HALF &&
      rect.right > beside - HALF &&
      rect.right > end
    ) {
      clear = false;
      break;
    }
  }
  if (clear && beside - end <= MAX_FROM_ANCHOR && beside <= limit) return { x: beside, y: (own.top + own.bottom) / 2 };
  // Dropped into the words' line box: its top meets the line above's bottom, at most one half-marker down.
  const drop = Math.min(HALF, maxAboveBottom - (lineTop - 2 * HALF));
  return { x: end, y: home.y + drop };
}
