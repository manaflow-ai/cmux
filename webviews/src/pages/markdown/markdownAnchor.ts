// Where a markdown annotation's words are in the rich editor's document (MarkdownAnnotations.tsx).
import { annotationRange, annotationText } from "../../annotations/annotationAnchor";
import type { FileAnnotation } from "./fileAnnotationStore";

/** Text inside the document that is the viewer's chrome, never counted. */
export const SKIP = '[contenteditable="false"], button, .cmux-comment-marker';

/** The annotation's words now: at its offsets when they still read the same, else the same words
 *  nearest those offsets (an edit above moved them), else nothing. Whitespace does not count: a
 *  selection over two paragraphs reads "git.\n\ncmux", while the document's text nodes join them
 *  as "git.cmux" (Lucas, 2026-12-06: "Add to chat" on such a selection opened nothing). */
export function findRange(root: Element, annotation: Pick<FileAnnotation, "text" | "source">): Range | undefined {
  const { startOffset, endOffset } = annotation.source;
  const wanted = bare(annotation.text);
  if (!wanted) return undefined;
  const at = annotationRange(root, SKIP, startOffset, endOffset);
  if (at && bare(at.toString()) === wanted) return at;
  // The document's text without whitespace, and where each of its characters is in the full text.
  const text = annotationText(root, SKIP);
  const places: number[] = [];
  let flat = "";
  for (let index = 0; index < text.length; index++) {
    if (/\s/.test(text[index]!)) continue;
    places.push(index);
    flat += text[index];
  }
  let best: [number, number] | undefined;
  for (let index = flat.indexOf(wanted); index !== -1; index = flat.indexOf(wanted, index + 1)) {
    const start = places[index]!;
    if (!best || Math.abs(start - startOffset) < Math.abs(best[0] - startOffset))
      best = [start, places[index + wanted.length - 1]! + 1];
  }
  return best ? annotationRange(root, SKIP, best[0], best[1]) : undefined;
}

const bare = (text: string) => text.replace(/\s+/g, "");
