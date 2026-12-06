// The diff page's copy of the chats' annotations of its code (DiffChatAnnotations.tsx draws them), and
// the host call that sends the page's changes to the chat that owns the tab.
import {
  createViewerAnnotationStore,
  type ViewerAnnotation,
  type ViewerAnnotationChange,
} from "../annotations/viewerAnnotationStore";
import { DIFF_PAGE_ANNOTATE_OP } from "../diff/page";
import type { PageClient } from "../pages/shared/pageClient";

export type DiffSide = "additions" | "deletions";
type DiffWhere = { kind: "diff"; root: string; path: string; side: DiffSide; startLine: number; endLine: number };
export type DiffAnnotation = ViewerAnnotation<DiffWhere>;

export const diffAnnotations = createViewerAnnotationStore<DiffAnnotation, string>((value, root) => {
  const raw = (value ?? {}) as Partial<DiffAnnotation>;
  if (typeof raw.id !== "string" || typeof raw.text !== "string" || !raw.source || !raw.where) return undefined;
  if (raw.where.kind !== "diff" || raw.where.root !== root) return undefined;
  return raw as DiffAnnotation;
});

/** The host's side of the page's annotations: each change goes to the chat; a refused one leaves the
 *  page's copy. */
export function diffAnnotate(page: PageClient | null) {
  return (change: ViewerAnnotationChange<DiffAnnotation>) => {
    const id = change.op === "remove" ? change.id : change.annotation.id;
    if (!page) return diffAnnotations.refuse(id);
    void page.call(DIFF_PAGE_ANNOTATE_OP, { change }).catch(() => diffAnnotations.refuse(id));
  };
}
