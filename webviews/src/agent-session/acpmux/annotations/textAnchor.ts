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

/** A row's id as an annotation keeps it: a "Worked for" fold's copy of the row is the same row. */
export function rowIdOf(row: HTMLElement): string {
  return (row.dataset.rowId ?? "").replace(/:fold$/, "");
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
  const startOffset = annotationOffset(anchorRow, SKIPPED, range.startContainer, range.startOffset);
  const endOffset = annotationOffset(anchorRow, SKIPPED, range.endContainer, range.endOffset);
  if (endOffset <= startOffset) return undefined;
  const rects = visibleRects(range);
  if (!rects.length) return undefined;
  return { text, source: { messageId: rowIdOf(anchorRow), startOffset, endOffset }, rect: unionOf(rects) };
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
