// What a click on an annotation does: go to its text, open its editor, light its text a moment.
import { openAnnotationEditor, type ResponseAnnotation } from "./annotationModel";
import { sourceRange } from "./textAnchor";

/** Scrolls an annotation's text to the middle of the transcript; false while its row is not drawn. */
export function revealAnnotation(annotation: ResponseAnnotation, doc: Document = document): boolean {
  const range = sourceRange(doc, annotation.source);
  const element = range?.startContainer.parentElement;
  if (!range || !element) return false;
  element.scrollIntoView({ block: "center", behavior: "instant" as ScrollBehavior });
  return true;
}

/** Opens an annotation's editor at its text. */
export function editAnnotation(sessionId: string, annotation: ResponseAnnotation) {
  revealAnnotation(annotation);
  openAnnotationEditor(sessionId, { id: annotation.id, mode: "edit" });
}

/** Marks a sent annotation's text for a moment after a click goes to it. */
export function flashAnnotation(annotation: ResponseAnnotation) {
  const registry = (globalThis.CSS as unknown as { highlights?: Map<string, unknown> } | undefined)?.highlights;
  const Highlight = (globalThis as unknown as { Highlight?: new (...ranges: Range[]) => unknown }).Highlight;
  const range = sourceRange(document, annotation.source);
  if (!registry || !Highlight || !range) return;
  registry.set("cmux-response-annotation-flash", new Highlight(range));
  setTimeout(() => registry.delete("cmux-response-annotation-flash"), 1200);
}
