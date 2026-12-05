// The markdown page's copy of the chat's draft, for the open file (MarkdownAnnotations.tsx). The chat
// holds the annotations: its list comes as the `annotations` page command. A change made here shows
// at once and stays pending until the chat's echo agrees, so a stale echo never undoes it.
/** A viewer annotation as the chat's draft keeps it (acpmux annotationModel `ResponseAnnotation`). */
export type FileAnnotation = {
  id: string;
  text: string;
  annotation?: string;
  source: { messageId: string; startOffset: number; endOffset: number };
  where: { kind: "file"; path: string; startLine?: number; endLine?: number };
  /** Its place in the chat's draft (the agent reads it as "Annotation N"), set by the chat. */
  number?: number;
};

let fromChat: FileAnnotation[] = [];
/** The file the copy is for: another file starts a new copy. */
let shownPath: string | undefined;
/** Added or changed here and not yet echoed by the chat, by id (a stale echo does not undo them). */
const pending = new Map<string, FileAnnotation | null>();
const listeners = new Set<() => void>();
let snapshot: readonly FileAnnotation[] = [];

function recompute() {
  const byId = new Map(fromChat.map((item) => [item.id, item]));
  for (const [id, item] of pending) {
    if (item) byId.set(id, item);
    else byId.delete(id);
  }
  snapshot = [...byId.values()];
  for (const listener of listeners) listener();
}

/** The chat's viewer annotations (the `annotations` page command), for this file. */
export function receiveFileAnnotations(value: unknown, path: string | undefined) {
  const list = (value as { annotations?: unknown } | null)?.annotations;
  const items = Array.isArray(list) ? list.flatMap((item) => fileAnnotationOf(item, path) ?? []) : [];
  if (path !== shownPath) pending.clear();
  shownPath = path;
  fromChat = items;
  // An echo that agrees with a pending change settles it.
  for (const [id, item] of [...pending]) {
    const echoed = items.find((one) => one.id === id);
    if (item ? echoed && sameAnnotation(echoed, item) : !echoed) pending.delete(id);
  }
  recompute();
}

/** The same annotation in the parts the chat keeps (the host's JSON can reorder keys). */
export function sameAnnotation(a: FileAnnotation, b: FileAnnotation): boolean {
  return (
    a.id === b.id &&
    a.text === b.text &&
    (a.annotation ?? "") === (b.annotation ?? "") &&
    a.source.messageId === b.source.messageId &&
    a.source.startOffset === b.source.startOffset &&
    a.source.endOffset === b.source.endOffset &&
    a.where.path === b.where.path &&
    a.where.startLine === b.where.startLine &&
    a.where.endLine === b.where.endLine
  );
}

/** The host refused a change (an invalid one, or a send nothing could take): the page's own copy
 *  drops it, so it shows only what the chat holds. With no agent chat for the file, the host takes a
 *  put and the page keeps it as pending until it is sent (ViewerAnnotationRelay). */
export function refuseFileAnnotation(id: string) {
  if (!pending.delete(id)) return;
  recompute();
}

function fileAnnotationOf(value: unknown, path: string | undefined): FileAnnotation | undefined {
  const raw = (value ?? {}) as Partial<FileAnnotation>;
  if (typeof raw.id !== "string" || typeof raw.text !== "string" || !raw.source || !raw.where) return undefined;
  if (raw.where.kind !== "file" || raw.where.path !== path) return undefined;
  return raw as FileAnnotation;
}

/** A change made here, shown until the chat's echo agrees (`null`: removed). */
export function changeFileAnnotation(id: string, item: FileAnnotation | null) {
  pending.set(id, item);
  recompute();
}

/** Lets the chat's echo decide annotation `id` again (a send: dropped once sent, kept if refused). */
export function settleFileAnnotation(id: string) {
  if (pending.delete(id)) recompute();
}

export const fileAnnotationsNow = (): readonly FileAnnotation[] => snapshot;

export function subscribeFileAnnotations(listener: () => void) {
  listeners.add(listener);
  return () => void listeners.delete(listener);
}
