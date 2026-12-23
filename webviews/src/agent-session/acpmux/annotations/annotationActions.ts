// What a click on an annotation does: go to its text, open its editor, light its text a moment.
import { openAnnotationEditor, type ResponseAnnotation } from "./annotationModel";
import { sourceRange } from "./textAnchor";
import { postNative } from "../native";

/** Brings an annotation's words into view where another view draws them, and marks them for a moment (`flash`); false while it
 *  has not their row. */
type Shows = (annotation: ResponseAnnotation, flash: boolean) => boolean;
let elsewhere: Shows | undefined;
/** The page's own transcript is not the one the person reads: `shows` is asked instead of it, until the returned call. */
export function showAnnotationsWith(shows: Shows): () => void {
  elsewhere = shows;
  return () => {
    if (elsewhere === shows) elsewhere = undefined;
  };
}

/** Scrolls an annotation's text to the middle of the transcript; false while its row is not drawn.
 *  One made in a file opens the file at its line instead (its viewer shows its marker); false. */
export function revealAnnotation(annotation: ResponseAnnotation, doc: Document = document): boolean {
  // A browser pick's pin is on its page, which stays where it is.
  if (annotation.where?.kind === "browser") return false;
  if (annotation.where) {
    const { path, startLine } = annotation.where;
    // A diff's old lines are not in the file now: it opens at its top.
    const line = annotation.where.kind === "diff" && annotation.where.side === "deletions" ? undefined : startLine;
    void postNative("link.openPath", line ? { path, line } : { path }).catch(() => undefined);
    return false;
  }
  if (elsewhere) return elsewhere(annotation, false);
  const range = sourceRange(doc, annotation.source);
  const element = range?.startContainer.parentElement;
  if (!range || !element) return false;
  element.scrollIntoView({ block: "center", behavior: "instant" as ScrollBehavior });
  return true;
}

/** Opens an annotation's editor at its text. */
export function editAnnotation(sessionId: string, annotation: ResponseAnnotation) {
  revealAnnotation(annotation);
  // A file's annotation is edited in its viewer.
  if (annotation.where) return;
  openAnnotationEditor(sessionId, { id: annotation.id, mode: "edit" });
}

/** Marks a sent annotation's text for a moment after a click goes to it. */
export function flashAnnotation(annotation: ResponseAnnotation) {
  if (elsewhere) return void elsewhere(annotation, true);
  const registry = (globalThis.CSS as unknown as { highlights?: Map<string, unknown> } | undefined)?.highlights;
  const Highlight = (globalThis as unknown as { Highlight?: new (...ranges: Range[]) => unknown }).Highlight;
  const range = sourceRange(document, annotation.source);
  if (!registry || !Highlight || !range) return;
  registry.set("cmux-response-annotation-flash", new Highlight(range));
  setTimeout(() => registry.delete("cmux-response-annotation-flash"), 1200);
}
