import { isPageHidden } from "../../../ui/visibleInterval";
// Stop an agent preview between rendered lines and atomic chips/code, never under a fade.

/// A message cut short (ClampedText.tsx) shows this many lines; model.ts estimates the row from the
/// same count.
export const CLAMPED_LINES = 8;
/// The Show more row under a cut message (`.cv-user__more`: 4px above a 20px line).
export const CLAMP_MORE_HEIGHT = 24;

export type Span = { top: number; bottom: number };

const ATOMIC_SELECTOR =
  "img, svg, video, canvas, code, kbd, button, input, tr, .cv-chip, .cv-codeblock, diffs-container";

function compareSpanBottomDesc(a: Span, b: Span): number {
  return b.bottom - a.bottom;
}

function appendSpanRects(rects: DOMRectList, top: number, invScale: number, limit: number, spans: Span[]): void {
  for (let i = 0; i < rects.length; i += 1) {
    const rect = rects[i]!;
    if (rect.height > 0) {
      const scaledTop = (rect.top - top) * invScale;
      if (scaledTop < limit) {
        spans.push({ top: scaledTop, bottom: (rect.bottom - top) * invScale });
      }
    }
  }
}

export function cutBetween(spans: readonly Span[], limit: number): number {
  const len = spans.length;
  if (len === 0) return limit;
  if (limit <= 0) {
    let cut = limit;
    for (let moved = true; moved;) {
      moved = false;
      for (let i = 0; i < len; i += 1) {
        const span = spans[i]!;
        if (span.top < cut && span.bottom > cut) {
          cut = Math.max(0, span.top);
          moved = cut > 0;
        }
      }
    }
    // An oversized first block leaves only Show more; never fall back to clipping it.
    return cut;
  }
  let cut = limit;
  let moved = false;
  let maxSkippedBottom = Number.NEGATIVE_INFINITY;
  for (let i = 0; i < len; i += 1) {
    const span = spans[i]!;
    if (span.top < cut) {
      if (span.bottom > cut) {
        cut = span.top <= 0 ? 0 : span.top;
        if (cut === 0) return 0;
        moved = true;
      } else if (span.bottom > maxSkippedBottom) {
        maxSkippedBottom = span.bottom;
      }
    }
  }
  if (!moved || maxSkippedBottom <= cut) return cut;
  const relevant: Span[] = [];
  for (let i = 0; i < len; i += 1) {
    const span = spans[i]!;
    if (span.top < cut && span.bottom > 0) relevant.push(span);
  }
  relevant.sort(compareSpanBottomDesc);
  for (let i = 0; i < relevant.length; i += 1) {
    const span = relevant[i]!;
    if (span.bottom <= cut) break;
    if (span.top < cut) {
      cut = span.top <= 0 ? 0 : span.top;
      if (cut === 0) return 0;
    }
  }
  // An oversized first block leaves only Show more; never fall back to clipping it.
  return cut;
}

export function wholeLineCut(box: HTMLElement, limit: number): number {
  if (isPageHidden(box.ownerDocument)) return limit;
  const bounds = box.getBoundingClientRect();
  // DOM rectangles include CSS zoom; max-height and line-height are unzoomed CSS pixels.
  const width = parseFloat(box.ownerDocument.defaultView!.getComputedStyle(box).width);
  const scale = width > 0 ? bounds.width / width : 1;
  const invScale = 1 / scale;
  const top = bounds.top - box.scrollTop * scale;
  const spans: Span[] = [];
  const range = box.ownerDocument.createRange();
  const walker = box.ownerDocument.createTreeWalker(box, 4 /* SHOW_TEXT */);
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (!node.nodeValue?.trim()) continue;
    range.selectNodeContents(node);
    appendSpanRects(range.getClientRects(), top, invScale, limit, spans);
  }
  // Code-card host bounds include both the header and the body inside any shadow root.
  const atomic = box.querySelectorAll(ATOMIC_SELECTOR);
  for (let i = 0; i < atomic.length; i += 1) {
    appendSpanRects(atomic[i]!.getClientRects(), top, invScale, limit, spans);
  }
  return cutBetween(spans, limit);
}
