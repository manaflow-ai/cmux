// What a click on an annotation does: go to its text, open its editor, light its text a moment.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { openAnnotationEditor, type ResponseAnnotation } from "./annotationModel";
import { sourceRange } from "./textAnchor";
import { postNative } from "../native";

const FLASH_HIGHLIGHT_NAME = "cmux-response-annotation-flash";
const FLASH_DURATION_MS = 1200;

let activeFlashClear: (() => void) | undefined;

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

/** Marks a sent annotation's text for a moment after a click goes to it, hibernating while hidden. */
export function flashAnnotation(annotation: ResponseAnnotation) {
  const registry = (globalThis.CSS as unknown as { highlights?: Map<string, unknown> } | undefined)?.highlights;
  const Highlight = (globalThis as unknown as { Highlight?: new (...ranges: Range[]) => unknown }).Highlight;
  const range = sourceRange(document, annotation.source);
  if (!registry || !Highlight || !range) return;
  activeFlashClear?.();
  registry.set(FLASH_HIGHLIGHT_NAME, new Highlight(range));

  const nowAt = Date.now();
  const dueAt = nowAt + FLASH_DURATION_MS;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let done = false;

  const stop = () => {
    if (done) return;
    done = true;
    stopVisibility();
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
    if (activeFlashClear === stop) activeFlashClear = undefined;
    registry.delete(FLASH_HIGHLIGHT_NAME);
  };

  const arm = (delay: number) => {
    if (done || timer !== undefined) return;
    // timeout: remove temporary annotation flash highlight after duration while page is visible
    timer = setTimeout(() => {
      timer = undefined;
      if (done || isPageHidden()) return;
      const remaining = dueAt - Date.now();
      if (remaining > 0) {
        arm(remaining);
        return;
      }
      stop();
    }, delay);
  };

  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (done) return;
    if (hidden) {
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      return;
    }
    const remaining = dueAt - Date.now();
    if (remaining > 0) arm(remaining);
    else stop();
  });

  activeFlashClear = stop;
  if (!isPageHidden()) arm(FLASH_DURATION_MS);
}
