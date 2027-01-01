import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

const deferredFits = new WeakMap<HTMLElement, () => void>();

function cancelDeferredFit(tip: HTMLElement): void {
  const stop = deferredFits.get(tip);
  if (!stop) return;
  deferredFits.delete(tip);
  stop();
}

// A tooltip as narrow as its text (Leo, 2026-11-07: "you just have this, like, one, one and a half
// words on a second line, and it's like, okay, why is this even so wide in the first place?").
// Its lines wrap balanced (`text-wrap: balance`, desktop.css), but a balanced box still keeps its max
// width, so the box narrows to its widest line after layout. Every tooltip (ui/Tooltip.tsx and the
// title tooltip, ui/titleTooltips.ts) runs this once as it shows, before it is placed and painted:
// it appears at its final size, and nothing keeps watching it.

/** The width of `tip`'s widest text line: each text node's line boxes, never a block child's box (a
 * `.ui-tooltip-detail` line is as wide as the tooltip). The shortcut's keycap (`.ui-tooltip-hint`)
 * floats to the end of the box, so where it lands says nothing about the text: it counts as its
 * margin box beside the lines it sits next to, never as the span from the text to the box's far
 * edge (https://github.com/manaflow-ai/cmux/issues/49650: "Opus 5.5 ⌃⌘M" drew at the whole max width, wider than the model chip). */
type KeycapBox = { width: number; top: number; bottom: number };

function overlapsKeycap(top: number, bottom: number, keycap: KeycapBox): boolean {
  return top < keycap.bottom && Math.max(bottom, top + 1) > keycap.top;
}

function px(value: string): number {
  return parseFloat(value) || 0;
}

function linesWidth(tip: HTMLElement): number {
  const doc = tip.ownerDocument;
  const range = doc.createRange?.();
  if (!range || typeof range.getClientRects !== "function") return 0;
  const hint = tip.querySelector<HTMLElement>(".ui-tooltip-hint");
  const walker = doc.createTreeWalker(tip, 4 /* NodeFilter.SHOW_TEXT */);
  if (!hint) {
    let widest = 0;
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!node.textContent?.trim()) continue;
      range.selectNodeContents(node);
      const rects = range.getClientRects();
      for (let i = 0; i < rects.length; i += 1) {
        const rect = rects[i]!;
        if (!(rect.width > 0)) continue;
        const width = rect.right - rect.left;
        if (width > widest) widest = width;
      }
    }
    range.detach?.();
    return widest;
  }
  const lines: { left: number; right: number; top: number; bottom: number }[] = [];
  for (let node = walker.nextNode(); node; node = walker.nextNode()) {
    if (!node.textContent?.trim() || hint.contains(node)) continue;
    range.selectNodeContents(node);
    const rects = range.getClientRects();
    for (let i = 0; i < rects.length; i += 1) {
      const rect = rects[i]!;
      if (!(rect.width > 0)) continue;
      lines.push({ left: rect.left, right: rect.right, top: rect.top, bottom: rect.bottom ?? rect.top });
    }
  }
  range.detach?.();
  let keycap: KeycapBox | undefined;
  const box = hint.getBoundingClientRect();
  const style = doc.defaultView?.getComputedStyle(hint);
  const margins = style ? px(style.marginLeft) + px(style.marginRight) : 0;
  if (box.width > 0) keycap = { width: Math.max(0, box.width + margins), top: box.top, bottom: box.bottom };
  if (!lines.length) return keycap?.width ?? 0;
  // Each line from its own start (right-aligned in a right-to-left page, the keycap then on its left);
  // lines beside the keycap (its first line, and any other it reaches down to) make room for it.
  // With none measured beside it, it floats beside the first line.
  let first = Infinity;
  for (let i = 0; i < lines.length; i += 1) {
    const top = lines[i]!.top;
    if (top < first) first = top;
  }
  let anyBeside = false;
  if (keycap) {
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      if (overlapsKeycap(line.top, line.bottom, keycap)) {
        anyBeside = true;
        break;
      }
    }
  }
  let widest = 0;
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    const extra =
      keycap && (anyBeside ? overlapsKeycap(line.top, line.bottom, keycap) : line.top === first) ? keycap.width : 0;
    const width = line.right - line.left + extra;
    if (width > widest) widest = width;
  }
  return widest;
}

/**
 * Narrows `tip` to the widest of its lines, at most `max` px wide (its max width; the computed
 * `max-width` when not given). A tooltip on one line is as wide as its text; a wrapped one keeps its
 * line count and loses the empty room beside its lines. Measured off any place on the page (an
 * explicit width, not the room left of the tooltip's last place: #22693, never a break inside a
 * word at the window's edge). A width that would wrap one more line is never kept.
 */
export function fitTooltipWidth(tip: HTMLElement, max?: number): void {
  cancelDeferredFit(tip);
  if (isPageHidden(tip.ownerDocument)) {
    const doc = tip.ownerDocument;
    if (doc && typeof doc.addEventListener === "function") {
      const stop = onPageVisibilityChange((hidden) => {
        if (hidden) return;
        cancelDeferredFit(tip);
        if (tip.isConnected && !tip.hidden) fitTooltipWidth(tip, max);
      }, doc);
      deferredFits.set(tip, stop);
    }
    return;
  }
  const win = tip.ownerDocument.defaultView;
  tip.style.removeProperty("width");
  if (!win) return;
  const style = win.getComputedStyle(tip);
  const limit = max ?? parseFloat(style.maxWidth);
  if (!(limit > 0) || !Number.isFinite(limit)) return;
  const chrome =
    style.boxSizing === "border-box"
      ? px(style.paddingLeft) + px(style.paddingRight) + px(style.borderLeftWidth) + px(style.borderRightWidth)
      : 0;
  tip.style.width = `${limit}px`;
  const height = tip.getBoundingClientRect().height;
  const lines = linesWidth(tip);
  // Rounded up a pixel: a line measured at a fraction narrower than it lays out would wrap again.
  const tight = Math.ceil(lines + chrome) + 1;
  if (!(lines > 0) || tight >= limit) return;
  tip.style.width = `${tight}px`;
  if (tip.getBoundingClientRect().height > height + 0.5) tip.style.width = `${limit}px`;
}
