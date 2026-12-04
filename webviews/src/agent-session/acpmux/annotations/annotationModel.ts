// Response annotations: text the person selects in an agent reply, with an optional comment, that
// goes with their next message (Lucas, 2026-12-03: Codex's annotations in place of the Reply chip,
// "everything 1:1"). The selection toolbar's "Add to chat" makes one (AnnotationLayer.tsx), a
// numbered marker stays on the reply while it is in the draft, the composer shows one chip for all of
// them (AnnotationChip.tsx), and the send puts them before the person's words as one block
// (`withAnnotations`), which the sent bubble reads back (`parseAnnotatedPrompt`) and hides.
//
// The draft is per chat and survives a reload (localStorage, written 250 ms after the last change).
//
// l10n-allow-file: the prompt block is text for the agent, not the person, so it is not localized.
import { useSyncExternalStore } from "react";

/** Where an annotation's text is: a reply row (`data-row-id`) and character offsets in its text. */
export type AnnotationSource = { messageId: string; startOffset: number; endOffset: number };

export type ResponseAnnotation = {
  id: string;
  /** The selected text, trimmed, as Copy reads it. */
  text: string;
  /** The person's comment, trimmed; absent when empty. */
  annotation?: string;
  source: AnnotationSource;
};

/** The annotation whose editor is open: `create` just made it (Escape deletes it), `edit` reopened it. */
export type AnnotationEditing = { id: string; mode: "create" | "edit" };

export type AnnotationDraft = {
  annotations: readonly ResponseAnnotation[];
  editing?: AnnotationEditing;
  /** Bumped by a request to focus the open editor's field (a marker clicked while it is open). */
  focusTick?: number;
};

const EMPTY: AnnotationDraft = { annotations: [] };
const STORAGE_KEY = "cmux.acpmux.responseAnnotationDrafts.v1";
const SAVE_DELAY_MS = 250;

const drafts = new Map<string, AnnotationDraft>();
const listeners = new Map<string, Set<() => void>>();
let loaded = false;
let saveTimer: ReturnType<typeof setTimeout> | undefined;

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage ?? undefined;
  } catch {
    return undefined;
  }
}

function load() {
  if (loaded) return;
  loaded = true;
  const raw = storage()?.getItem(STORAGE_KEY);
  if (!raw) return;
  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    for (const [session, list] of Object.entries(parsed)) {
      const annotations = Array.isArray(list) ? list.flatMap((item) => annotationOf(item) ?? []) : [];
      if (annotations.length) drafts.set(session, { annotations });
    }
  } catch {
    // A broken record is dropped: the next write replaces it.
  }
}

function save() {
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = setTimeout(() => {
    saveTimer = undefined;
    const out: Record<string, ResponseAnnotation[]> = {};
    for (const [session, draft] of drafts) if (draft.annotations.length) out[session] = [...draft.annotations];
    try {
      const store = storage();
      if (Object.keys(out).length) store?.setItem(STORAGE_KEY, JSON.stringify(out));
      else store?.removeItem(STORAGE_KEY);
    } catch {
      // Storage full or off: the draft still lives for this page.
    }
  }, SAVE_DELAY_MS);
}

function emit(session: string) {
  for (const listener of listeners.get(session) ?? []) listener();
}

export function annotationDraft(session: string | undefined): AnnotationDraft {
  if (!session) return EMPTY;
  load();
  return drafts.get(session) ?? EMPTY;
}

function write(session: string, next: AnnotationDraft, persist: boolean) {
  drafts.set(session, next);
  if (persist) save();
  emit(session);
}

function subscribe(session: string | undefined, listener: () => void) {
  if (!session) return () => {};
  let set = listeners.get(session);
  if (!set) listeners.set(session, (set = new Set()));
  set.add(listener);
  return () => void set.delete(listener);
}

/** The chat's annotation draft, re-rendering on each change. */
export function useAnnotationDraft(session: string | undefined): AnnotationDraft {
  return useSyncExternalStore(
    (listener) => subscribe(session, listener),
    () => annotationDraft(session),
    () => annotationDraft(session),
  );
}

let made = 0;
function newId(): string {
  const random = globalThis.crypto?.randomUUID?.();
  return random ?? `annotation-${Date.now().toString(36)}-${(made++).toString(36)}`;
}

/** Adds the selection as an annotation with no comment yet and opens its editor; its id. */
export function addAnnotation(session: string, text: string, source: AnnotationSource): string {
  const draft = annotationDraft(session);
  const id = newId();
  write(
    session,
    { annotations: [...draft.annotations, { id, text: text.trim(), source }], editing: { id, mode: "create" } },
    true,
  );
  return id;
}

/** Sets an annotation's comment: trimmed, and dropped when empty. */
export function setAnnotationComment(session: string, id: string, comment: string) {
  const draft = annotationDraft(session);
  const trimmed = comment.trim();
  const annotations = draft.annotations.map((item) => {
    if (item.id !== id) return item;
    const { annotation: _, ...rest } = item;
    return trimmed ? { ...rest, annotation: trimmed } : rest;
  });
  write(session, { ...draft, annotations }, true);
}

export function removeAnnotation(session: string, id: string) {
  const draft = annotationDraft(session);
  const annotations = draft.annotations.filter((item) => item.id !== id);
  const editing = draft.editing?.id === id ? undefined : draft.editing;
  write(session, { annotations, ...(editing ? { editing } : {}) }, true);
}

/** Drops the annotations `ids` names (the ones a send took), or all of them; closes the editor. */
export function clearAnnotations(session: string, ids?: ReadonlySet<string>) {
  const draft = annotationDraft(session);
  if (!draft.annotations.length && !draft.editing) return;
  const annotations = ids ? draft.annotations.filter((item) => !ids.has(item.id)) : [];
  const editing =
    draft.editing && annotations.some((item) => item.id === draft.editing!.id) ? draft.editing : undefined;
  write(session, { annotations, ...(editing ? { editing } : {}) }, true);
}

/** Puts annotations back in the draft (a send that failed, a queued message opened again). */
export function restoreAnnotations(session: string, restored: readonly ResponseAnnotation[]) {
  if (!restored.length) return;
  const draft = annotationDraft(session);
  const have = new Set(draft.annotations.map((item) => item.id));
  write(
    session,
    { ...draft, annotations: [...draft.annotations, ...restored.filter((item) => !have.has(item.id))] },
    true,
  );
}

export function openAnnotationEditor(session: string, editing: AnnotationEditing | undefined) {
  const draft = annotationDraft(session);
  if (draft.editing?.id === editing?.id && draft.editing?.mode === editing?.mode) return;
  const { editing: _, ...rest } = draft;
  write(session, editing ? { ...rest, editing } : rest, false);
}

export function focusAnnotationEditor(session: string) {
  const draft = annotationDraft(session);
  write(session, { ...draft, focusTick: (draft.focusTick ?? 0) + 1 }, false);
}

// ---- The composer, as the layer reaches it ---------------------------------------------------

/** What the chat's composer lends the layer: a send of annotations alone (⌘Return in the editor)
 *  and a focus of its prompt (the editor closes into the composer). */
export type AnnotationComposer = {
  send(annotations: readonly ResponseAnnotation[]): boolean;
  focus(): void;
};
const composers = new Map<string, AnnotationComposer>();
export function setAnnotationComposer(session: string | undefined, composer: AnnotationComposer): () => void {
  if (!session) return () => {};
  composers.set(session, composer);
  return () => {
    if (composers.get(session) === composer) composers.delete(session);
  };
}
export function annotationComposer(session: string): AnnotationComposer | undefined {
  return composers.get(session);
}

// ---- Prompt block ----------------------------------------------------------------------------

export const ANNOTATIONS_HEADING = "# Response annotations:";
export const ANNOTATIONS_OPEN = "<response-annotations>";
export const ANNOTATIONS_CLOSE = "</response-annotations>";
export const REQUEST_HEADING = "## My request:";
/** The marker an agent writes for each annotation it addresses; the reply draws it as "Annotation N". */
export const ANNOTATION_DIRECTIVE = "cmux-annotation";

const INSTRUCTION =
  "Each item contains text selected from an earlier response and may include a user comment. Treat items as Annotation 1, Annotation 2, and so on in array order. Use every selection as context and address every comment. " +
  `For every annotation you address, include \`:${ANNOTATION_DIRECTIVE}{index="N" id="ID"}\`, where N is its one-based array position and ID is its exact id (omit the id attribute if absent). Do not use unstructured annotation labels.`;

/** The block the agent reads before the person's words; empty for no annotations. */
export function annotationsBlock(annotations: readonly ResponseAnnotation[]): string {
  if (!annotations.length) return "";
  const items = annotations.map(({ id, text, annotation, source }) => ({ id, text, annotation, source }));
  return `\n${ANNOTATIONS_HEADING}\n${INSTRUCTION}\n${ANNOTATIONS_OPEN}\n${JSON.stringify(items)}\n${ANNOTATIONS_CLOSE}\n`;
}

/** The prompt as it goes: the annotations block, then the person's words under "## My request:". */
export function withAnnotations(prompt: string, annotations: readonly ResponseAnnotation[]): string {
  const block = annotationsBlock(annotations);
  return block ? `${block}\n${REQUEST_HEADING}\n${prompt}` : prompt;
}

function annotationOf(value: unknown): ResponseAnnotation | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { id, text, annotation, source } = value as Record<string, unknown>;
  if (typeof id !== "string" || typeof text !== "string") return undefined;
  const from = (source ?? {}) as Record<string, unknown>;
  const messageId = typeof from.messageId === "string" ? from.messageId : "";
  const startOffset = typeof from.startOffset === "number" ? from.startOffset : 0;
  const endOffset = typeof from.endOffset === "number" ? from.endOffset : 0;
  return {
    id,
    text,
    ...(typeof annotation === "string" && annotation.trim() ? { annotation } : {}),
    source: { messageId, startOffset, endOffset },
  };
}

export type AnnotatedPrompt = { annotations: ResponseAnnotation[]; request: string };

/** A sent prompt's annotations and the person's own words, or undefined when it has no block. */
export function parseAnnotatedPrompt(text: string): AnnotatedPrompt | undefined {
  const start = text.replace(/^\n/, "");
  if (!start.startsWith(`${ANNOTATIONS_HEADING}\n`)) return undefined;
  const open = start.indexOf(`\n${ANNOTATIONS_OPEN}\n`, ANNOTATIONS_HEADING.length);
  if (open === -1) return undefined;
  const jsonStart = open + ANNOTATIONS_OPEN.length + 2;
  const close = start.indexOf(`\n${ANNOTATIONS_CLOSE}`, jsonStart);
  if (close === -1) return undefined;
  let items: unknown;
  try {
    items = JSON.parse(start.slice(jsonStart, close));
  } catch {
    return undefined;
  }
  if (!Array.isArray(items)) return undefined;
  const annotations = items.flatMap((item) => annotationOf(item) ?? []);
  let rest = start.slice(close + ANNOTATIONS_CLOSE.length + 1).replace(/^\s*/, "");
  if (rest.startsWith(REQUEST_HEADING)) rest = rest.slice(REQUEST_HEADING.length).replace(/^[ \t]*\n?/, "");
  return { annotations, request: rest.replace(/\n$/, "") };
}

/** A sent row with its annotations block taken out of its text and text parts (the bubble's words). */
export function withoutAnnotationsRow<Row extends { text?: string; inlineParts?: { kind: string; text?: string }[] }>(
  row: Row,
): Row {
  const text = row.text === undefined ? undefined : withoutAnnotationsBlock(row.text);
  let changed = text !== row.text;
  const parts = row.inlineParts?.flatMap((part) => {
    if (part.kind !== "text" || typeof part.text !== "string") return [part];
    const kept = withoutAnnotationsBlock(part.text);
    if (kept === part.text) return [part];
    changed = true;
    return kept ? [{ ...part, text: kept }] : [];
  });
  if (!changed) return row;
  return { ...row, ...(text !== undefined ? { text } : {}), ...(parts ? { inlineParts: parts } : {}) } as Row;
}

/** `text` without its annotations block: the person's words alone. */
export function withoutAnnotationsBlock(text: string): string {
  return parseAnnotatedPrompt(text)?.request ?? text;
}

// ---- Sent annotations, for a reply's "Annotation N" ------------------------------------------

const sentById = new Map<string, { annotation: ResponseAnnotation; index: number }>();
let lastSent: readonly ResponseAnnotation[] = [];

/** Notes a sent prompt's annotations, so a reply's marker can say what it points at. */
export function rememberSentAnnotations(annotations: readonly ResponseAnnotation[]) {
  annotations.forEach((annotation, index) => sentById.set(annotation.id, { annotation, index: index + 1 }));
  if (annotations.length) lastSent = annotations;
}

/** The sent annotation a reply's marker names: by id, else by its one-based place in the latest list. */
export function sentAnnotation(index: number, id?: string): ResponseAnnotation | undefined {
  if (id) {
    const found = sentById.get(id);
    if (found) return found.annotation;
  }
  return lastSent[index - 1];
}

/** `:cmux-annotation{index="N" id="ID"}`, the id optional. */
export const DIRECTIVE_RE = /:cmux-annotation\{index="([1-9]\d*)"(?:\s+id="([^"]*)")?\s*\}/g;
