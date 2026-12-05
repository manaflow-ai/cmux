// Where an annotation's text is in a reply: character offsets over the reply row's text nodes,
// skipping the row's chrome (its footer, time, copy buttons, a code block's header), so the same
// offsets find the same words after the row mounts again or the page reloads.
import { TRANSCRIPT_CHROME } from "../conversation/transcriptSelectionCopy";
import { selectionText } from "../conversation/chipCopy";
import type { AnnotationSource } from "./annotationModel";

/** A reply the person can annotate: an agent message row of the transcript. */
export const ANNOTATABLE_ROW = ".acpmux-row.acpmux-assistant[data-row-id]";
/** Text that is never part of an annotation's offsets. A code block paints its lines in a shadow
 *  root once highlighted, so its light-DOM lines leave the count then: it counts never, and the
 *  words after it keep their offsets. */
const SKIPPED = `${TRANSCRIPT_CHROME}, button, .cv-codeblock, .cv-code-header, [data-code-block-controls], [contenteditable]`;
/** Text the toolbar never offers: the composer and fields, a read-only transcript, the layer itself. */
const EXCLUDED =
  '[contenteditable]:not([contenteditable="false"]), textarea, input, [data-read-only-transcript], .cv-annotation-layer';

const elementOf = (node: Node | null): Element | null =>
  node ? (node.nodeType === 1 ? (node as Element) : node.parentElement) : null;

/** The reply row a node is in, or null. */
export function annotatableRow(node: Node | null): HTMLElement | null {
  return elementOf(node)?.closest<HTMLElement>(ANNOTATABLE_ROW) ?? null;
}

/** A row's id as an annotation keeps it: a "Worked for" fold's copy of the row is the same row. */
export function rowIdOf(row: HTMLElement): string {
  return (row.dataset.rowId ?? "").replace(/:fold$/, "");
}

function textNodes(root: Element): Text[] {
  const doc = root.ownerDocument;
  const out: Text[] = [];
  const walker = doc.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
    acceptNode: (node) => {
      const parent = node.parentElement;
      if (!parent || (parent !== root && parent.closest(SKIPPED) && root.contains(parent.closest(SKIPPED))))
        return NodeFilter.FILTER_REJECT;
      return NodeFilter.FILTER_ACCEPT;
    },
  });
  for (let node = walker.nextNode(); node; node = walker.nextNode()) out.push(node as Text);
  return out;
}

/** The character offset of a boundary point in `root`'s text. */
function offsetOf(root: Element, container: Node, offset: number): number {
  const doc = root.ownerDocument;
  const point = doc.createRange();
  point.setStart(container, offset);
  point.collapse(true);
  let total = 0;
  for (const node of textNodes(root)) {
    if (node === container) return total + Math.min(offset, node.length);
    // A text node that starts before the point (and does not hold it) lies wholly before it.
    if (point.comparePoint(node, 0) >= 0) break;
    total += node.length;
  }
  return total;
}

/** The range of `root`'s text from `start` to `end`, or undefined when its text is shorter. */
export function rangeOf(root: Element, start: number, end: number): Range | undefined {
  const doc = root.ownerDocument;
  const range = doc.createRange();
  let total = 0;
  let started = false;
  for (const node of textNodes(root)) {
    const next = total + node.length;
    if (!started && start < next) {
      range.setStart(node, start - total);
      started = true;
    }
    if (started && end <= next) {
      range.setEnd(node, Math.max(0, end - total));
      return range;
    }
    total = next;
  }
  return undefined;
}

export type SelectionCandidate = {
  text: string;
  source: AnnotationSource;
  /** The selection's box (viewport px), for the toolbar. */
  rect: DOMRect;
};

/** The current selection as an annotation could take it: inside one reply, not blank. */
export function selectionCandidate(doc: Document): SelectionCandidate | undefined {
  const selection = doc.getSelection();
  if (!selection || selection.isCollapsed || selection.rangeCount === 0) return undefined;
  const anchorRow = annotatableRow(selection.anchorNode);
  const focusRow = annotatableRow(selection.focusNode);
  if (!anchorRow || anchorRow !== focusRow) return undefined;
  for (const node of [selection.anchorNode, selection.focusNode])
    if (elementOf(node)?.closest(EXCLUDED)) return undefined;
  const text = selectionText(selection).trim();
  if (!text) return undefined;
  const range = selection.getRangeAt(0);
  const startOffset = offsetOf(anchorRow, range.startContainer, range.startOffset);
  const endOffset = offsetOf(anchorRow, range.endContainer, range.endOffset);
  if (endOffset <= startOffset) return undefined;
  const rects = visibleRects(range);
  if (!rects.length) return undefined;
  return { text, source: { messageId: rowIdOf(anchorRow), startOffset, endOffset }, rect: unionOf(rects) };
}

/** The boxes of a range's characters that have a size. */
export function visibleRects(range: Range): DOMRect[] {
  return Array.from(range.getClientRects?.() ?? []).filter((rect) => rect.width > 0 && rect.height > 0);
}

export function unionOf(rects: readonly DOMRect[]): DOMRect {
  const left = Math.min(...rects.map((rect) => rect.left));
  const top = Math.min(...rects.map((rect) => rect.top));
  const right = Math.max(...rects.map((rect) => rect.right));
  const bottom = Math.max(...rects.map((rect) => rect.bottom));
  return new DOMRect(left, top, right - left, bottom - top);
}

/** The mounted row an annotation's text is in, or null while the transcript has not drawn it. */
export function rowOf(doc: Document, messageId: string): HTMLElement | null {
  for (const row of doc.querySelectorAll<HTMLElement>(ANNOTATABLE_ROW)) if (rowIdOf(row) === messageId) return row;
  return null;
}

/** An annotation's text as a range, when its row is drawn. */
export function sourceRange(doc: Document, source: AnnotationSource): Range | undefined {
  const row = rowOf(doc, source.messageId);
  return row ? rangeOf(row, source.startOffset, source.endOffset) : undefined;
}
