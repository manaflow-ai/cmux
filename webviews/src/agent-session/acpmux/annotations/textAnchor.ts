// Where an annotation's text is in a reply: character offsets over the reply row's text nodes,
// skipping the row's chrome (its footer, time, copy buttons, a code block's header), so the same
// offsets find the same words after the row mounts again or the page reloads.
import { TRANSCRIPT_CHROME } from "../conversation/transcriptSelectionCopy";
import { selectionText } from "../conversation/chipCopy";
import type { AnnotationSource } from "./annotationModel";
import {
  annotationElementOf,
  annotationOffset,
  annotationRange,
  unionOf,
  visibleRects,
} from "../../../annotations/annotationAnchor";

export { unionOf, visibleRects };

/** A reply the person can annotate: an agent message row of the transcript. */
export const ANNOTATABLE_ROW = ".acpmux-row.acpmux-assistant[data-row-id]";
/** Text that is never part of an annotation's offsets. A code block paints its lines in a shadow
 *  root once highlighted, so its light-DOM lines leave the count then: it counts never, and the
 *  words after it keep their offsets. */
const SKIPPED = `${TRANSCRIPT_CHROME}, button, .cv-codeblock, .cv-code-header, [data-code-block-controls], [contenteditable]`;
/** Text the toolbar never offers: the composer and fields, a read-only transcript, the layer itself. */
const EXCLUDED =
  '[contenteditable]:not([contenteditable="false"]), textarea, input, [data-read-only-transcript], .cv-annotation-layer';

const elementOf = annotationElementOf;

/** The reply row a node is in, or null. */
export function annotatableRow(node: Node | null): HTMLElement | null {
  return elementOf(node)?.closest<HTMLElement>(ANNOTATABLE_ROW) ?? null;
}

const FOLD_SUFFIX_RE = /:fold$/;

/** A row's id as an annotation keeps it: a "Worked for" fold's copy of the row is the same row. */
export function rowIdOf(row: HTMLElement): string {
  return (row.dataset.rowId ?? "").replace(FOLD_SUFFIX_RE, "");
}

/** The range of a reply row's text from `start` to `end`, or undefined when its text is shorter. */
export function rangeOf(root: Element, start: number, end: number): Range | undefined {
  return annotationRange(root, SKIPPED, start, end);
}

export type SelectionCandidate = {
  text: string;
  source: AnnotationSource;
  /** The selection's box (viewport px), for the toolbar. */
  rect: DOMRect;
};

function textSliceInRange(node: Text, range: Range): { start: number; end: number } | undefined {
  const len = node.length;
  if (len === 0) return undefined;
  const startCmp = range.comparePoint(node, 0);
  const endCmp = range.comparePoint(node, len);
  if (endCmp < 0 || startCmp > 0) return undefined;
  let start: number;
  if (node === range.startContainer) start = Math.min(range.startOffset, len);
  else if (startCmp < 0) return undefined;
  else start = 0;
  let end: number;
  if (node === range.endContainer) end = Math.min(range.endOffset, len);
  else if (endCmp > 0) return undefined;
  else end = len;
  return end > start ? { start, end } : undefined;
}

/** Resolves a selection whose endpoints slightly overshoot a reply (for instance, triple-clicking its
 *  last paragraph lands on offset 0 of the next row, or a drag begins in the thread margin) to the
 *  single reply row that owns all non-whitespace selected text, clamping the range to it. */
function singleReplySelection(doc: Document, range: Range): { row: HTMLElement; range: Range } | undefined {
  const ancestor = range.commonAncestorContainer;
  let targetRow: HTMLElement | null = null;
  let firstNode: Text | undefined;
  let firstOffset = 0;
  let lastNode: Text | undefined;
  let lastOffset = 0;
  const visit = (node: Text): boolean => {
    const slice = textSliceInRange(node, range);
    if (!slice) return true;
    if (!node.data.slice(slice.start, slice.end).trim()) return true;
    const parent = node.parentElement;
    if (parent?.closest(EXCLUDED)) return false;
    const row = annotatableRow(node);
    if (!row) return Boolean(parent?.closest(SKIPPED));
    const skipped = parent && parent !== row ? parent.closest(SKIPPED) : null;
    if (skipped && row.contains(skipped)) return true;
    if (targetRow && targetRow !== row) return false;
    targetRow = row;
    if (firstNode === undefined) {
      firstNode = node;
      firstOffset = slice.start;
    }
    lastNode = node;
    lastOffset = slice.end;
    return true;
  };
  if (ancestor.nodeType === 3) {
    if (!visit(ancestor as Text)) return undefined;
  } else {
    const walker = doc.createTreeWalker(ancestor, 4 /* NodeFilter.SHOW_TEXT */);
    for (let node = walker.nextNode(); node; node = walker.nextNode()) {
      if (!visit(node as Text)) return undefined;
    }
  }
  if (!targetRow || !firstNode || !lastNode) return undefined;
  const clamped = doc.createRange();
  clamped.setStart(firstNode, firstOffset);
  clamped.setEnd(lastNode, lastOffset);
  return { row: targetRow, range: clamped };
}

/** The current selection as an annotation could take it: inside one reply, not blank. */
export function selectionCandidate(doc: Document): SelectionCandidate | undefined {
  const selection = doc.getSelection();
  if (!selection || selection.isCollapsed || selection.rangeCount === 0) return undefined;
  if (elementOf(selection.anchorNode)?.closest(EXCLUDED) || elementOf(selection.focusNode)?.closest(EXCLUDED))
    return undefined;
  const rawRange = selection.getRangeAt(0);
  const anchorRow = annotatableRow(selection.anchorNode);
  const focusRow = annotatableRow(selection.focusNode);
  let targetRow: HTMLElement;
  let range: Range;
  if (anchorRow && anchorRow === focusRow) {
    targetRow = anchorRow;
    range = rawRange;
  } else {
    const resolved = singleReplySelection(doc, rawRange);
    if (!resolved) return undefined;
    targetRow = resolved.row;
    range = resolved.range;
  }
  const text = selectionText(selection).trim();
  if (!text) return undefined;
  const startOffset = annotationOffset(targetRow, SKIPPED, range.startContainer, range.startOffset);
  const endOffset = annotationOffset(targetRow, SKIPPED, range.endContainer, range.endOffset);
  if (endOffset <= startOffset) return undefined;
  const rects = visibleRects(range);
  if (!rects.length) return undefined;
  return { text, source: { messageId: rowIdOf(targetRow), startOffset, endOffset }, rect: unionOf(rects) };
}

/** WebKit accessibility click-through can deliver a triple click without creating its native
 * paragraph selection. Keep the interaction equivalent to a real triple click for transcript
 * text, so the annotation toolbar still appears on that selected paragraph. */
export function selectTripleClickTarget(doc: Document, target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  const row = target.closest(ANNOTATABLE_ROW);
  if (!row || target.closest(EXCLUDED) || target.closest(SKIPPED)) return false;
  if (!target.textContent?.trim()) return false;
  const selection = doc.getSelection();
  if (!selection || !selection.isCollapsed) return false;
  const range = doc.createRange();
  range.selectNodeContents(target);
  if (!visibleRects(range).length) return false;
  selection.removeAllRanges();
  selection.addRange(range);
  return true;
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
