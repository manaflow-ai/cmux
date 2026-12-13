// The markdown page's copy of the chat's draft, for the open file (MarkdownAnnotations.tsx): one
// viewer store (annotations/viewerAnnotationStore.ts) whose scope is the file's path. The chat's list
// comes as the `annotations` page command.
import {
  createViewerAnnotationStore,
  sameViewerAnnotation,
  type ViewerAnnotation,
} from "../../annotations/viewerAnnotationStore";

/** A file viewer's annotation as the chat's draft keeps it. */
export type FileAnnotation = ViewerAnnotation<{ kind: "file"; path: string; startLine?: number; endLine?: number }>;

export const fileAnnotations = createViewerAnnotationStore<FileAnnotation, string>((value, path) => {
  const raw = (value ?? {}) as Partial<FileAnnotation>;
  if (typeof raw.id !== "string" || typeof raw.text !== "string" || !raw.source || !raw.where) return undefined;
  if (raw.where.kind !== "file" || raw.where.path !== path) return undefined;
  return raw as FileAnnotation;
});

/** The chat's viewer annotations (the `annotations` page command), for this file. */
export const receiveFileAnnotations = (value: unknown, path: string | undefined) =>
  fileAnnotations.receive(value, path);
/** The same annotation in the parts the chat keeps (the host's JSON can reorder keys). */
export const sameAnnotation = (a: FileAnnotation, b: FileAnnotation) => sameViewerAnnotation(a, b);
/** The host refused a change (no agent chat opened the file). */
export const refuseFileAnnotation = (id: string) => fileAnnotations.refuse(id);
/** A change made here, shown until the chat's echo agrees (`null`: removed). */
export const changeFileAnnotation = (id: string, item: FileAnnotation | null) => fileAnnotations.change(id, item);
/** Lets the chat's echo decide annotation `id` again. */
export const settleFileAnnotation = (id: string) => fileAnnotations.settle(id);
export const fileAnnotationsNow = () => fileAnnotations.now();
export const subscribeFileAnnotations = (listener: () => void) => fileAnnotations.subscribe(listener);
