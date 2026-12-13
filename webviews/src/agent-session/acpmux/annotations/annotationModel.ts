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
import type { PasteRange } from "../conversation/promptCollapse";
import { MAX_ANNOTATION_ATTACHMENTS } from "../../../annotations/attachmentLimits";
import type { ComposerAttachment } from "../attachments";

/** Where an annotation's text is: a reply row (`data-row-id`) and character offsets in its text. */
export type AnnotationSource = { messageId: string; startOffset: number; endOffset: number };

/** Where an annotation made outside the transcript is: a file a viewer shows, with its 1-based
 *  lines, or lines of one side of a repository's diff. The source's offsets then count in the
 *  viewer's text. Absent for a reply's annotation. */
export type AnnotationWhere =
  | { kind: "file"; path: string; startLine?: number; endLine?: number }
  | { kind: "diff"; root: string; path: string; side: DiffSide; startLine: number; endLine: number }
  | BrowserWhere;

/** A browser design mode pick: the page, the picked element's selector, and what the agent reads of
 *  it (`details`: tag, selectors, styles, HTML). `tab` names the browser tab that drew its pin. */
export type BrowserWhere = { kind: "browser"; tab: string; url: string; selector: string; details?: string };

/** A diff's side: `deletions` are the old lines, `additions` the new ones (and unchanged context). */
export type DiffSide = "additions" | "deletions";

export type ResponseAnnotation = {
  id: string;
  number?: number;
  /** The selected text, trimmed, as Copy reads it. */
  text: string;
  /** The person's comment, trimmed; absent when empty. */
  annotation?: string;
  source: AnnotationSource;
  /** Set for an annotation made in a viewer. */
  where?: AnnotationWhere;
  /** A browser pick's crop of its element (base64, no data: prefix): drawn in the chip's list and
   *  sent after the prompt's text as an image. Never in the block the agent reads. */
  image?: AnnotationImage;
  /** Files the person attached to the comment (Leo, 2026-12-12: "attachment support for the
   *  annotations should be doable"), read by the composer's reader (attachments.ts readAttachments):
   *  an image's metadata-free preview, a PDF, or a text file. Sent after the prompt's text as the
   *  composer's own attachments are (designSelection.ts annotationShots); the block the agent reads
   *  names them. */
  attachments?: readonly AnnotationAttachment[];
};

/** A file on an annotation's comment: the composer attachment's own fields for an image, PDF or text. */
export type AnnotationAttachment = Pick<ComposerAttachment, "id" | "name" | "mimeType" | "size" | "data" | "text"> & {
  kind: "image" | "document" | "text";
};

export { MAX_ANNOTATION_ATTACHMENTS };
/** The most characters (base64 bytes and text) a chat's annotations' files carry together: 20 MiB, so
 *  a message with all of them stays under acpmux's 31 MiB bound (attachments.ts MAX_DOCUMENT_BYTES)
 *  with room for the composer's own files. A 10 MB PDF (13.4 MiB of base64) fits. */
export const MAX_ANNOTATION_ATTACHMENT_CHARS = 20 * 1024 * 1024;

/** The characters one file carries (its base64 bytes, or its text). */
export function attachmentChars(attachment: Pick<AnnotationAttachment, "data" | "text">): number {
  return (attachment.data?.length ?? 0) + (attachment.text?.length ?? 0);
}

/** `attachments` as an annotation keeps them: image, PDF and text files with their content, at most
 *  MAX_ANNOTATION_ATTACHMENTS after the ones it `has`, and MAX_ANNOTATION_ATTACHMENT_CHARS with those
 *  and the chat's `others` (characters its other annotations' files carry); `refused` counts what did
 *  not fit. Any other attachment (a link, a recording) is not an annotation's. */
export function fittingAttachments(
  has: readonly AnnotationAttachment[],
  attachments: readonly ComposerAttachment[],
  others = 0,
): { kept: AnnotationAttachment[]; refused: string[] } {
  let count = has.length;
  let chars = others + has.reduce((sum, item) => sum + attachmentChars(item), 0);
  const ids = new Set(has.map((item) => item.id));
  const kept: AnnotationAttachment[] = [];
  const refused: string[] = [];
  const nameOf = (value: unknown) => {
    const name = value && typeof value === "object" ? (value as { name?: unknown }).name : undefined;
    return typeof name === "string" && name ? name : "file";
  };
  for (const attachment of attachments) {
    const item = attachmentOf(attachment);
    if (!item || ids.has(item.id)) {
      refused.push(nameOf(attachment));
      continue;
    }
    const size = attachmentChars(item);
    if (count >= MAX_ANNOTATION_ATTACHMENTS || chars + size > MAX_ANNOTATION_ATTACHMENT_CHARS) {
      refused.push(item.name);
      continue;
    }
    count++;
    chars += size;
    ids.add(item.id);
    kept.push(item);
  }
  return { kept, refused };
}

/** The short mono tag a list row shows for where an annotation is: a browser pick's selector, a file's
 *  or a diff's name and lines (`notes.md:4-6`). Null for a reply's annotation: its quote says it all. */
export function annotationTag(annotation: Pick<ResponseAnnotation, "where">): string | null {
  const where = annotation.where;
  if (!where) return null;
  if (where.kind === "browser") return where.selector || null;
  const name = where.path.split("/").filter(Boolean).pop() ?? where.path;
  const { startLine, endLine } = where;
  if (startLine === undefined) return name;
  return endLine !== undefined && endLine !== startLine ? `${name}:${startLine}-${endLine}` : `${name}:${startLine}`;
}

export type AnnotationImage = { mimeType: "image/png" | "image/jpeg"; data: string };

/** The largest crop an annotation keeps (base64 characters, about 512 KB of image). */
export const MAX_ANNOTATION_IMAGE = 700_000;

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
/** Chats this pane changed since its last write to storage. */
const dirty = new Set<string>();

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage ?? undefined;
  } catch {
    return undefined;
  }
}

function parseRecord(raw: string | null | undefined): Map<string, ResponseAnnotation[]> {
  const out = new Map<string, ResponseAnnotation[]>();
  if (!raw) return out;
  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    for (const [session, list] of Object.entries(parsed)) {
      const annotations = Array.isArray(list) ? list.flatMap((item) => annotationOf(item) ?? []) : [];
      if (annotations.length) out.set(session, annotations);
    }
  } catch {
    // A broken record is dropped: the next write replaces it.
  }
  return out;
}

function load() {
  if (loaded) return;
  loaded = true;
  for (const [session, annotations] of parseRecord(storage()?.getItem(STORAGE_KEY)))
    drafts.set(session, { annotations });
  // Every pane of the app shares the record: another pane's save of a chat this pane did not change
  // shows here too.
  globalThis.addEventListener?.("storage", heardStorage);
  globalThis.addEventListener?.("pagehide", flushAnnotationDrafts);
}

/** Another pane wrote the record. */
function heardStorage(event: StorageEvent) {
  if (event.key !== STORAGE_KEY) return;
  const stored = parseRecord(event.newValue);
  for (const session of new Set([...drafts.keys(), ...stored.keys()])) {
    if (dirty.has(session)) continue;
    const annotations = stored.get(session) ?? [];
    const draft = drafts.get(session);
    if (JSON.stringify(draft?.annotations ?? []) === JSON.stringify(annotations)) continue;
    drafts.set(session, { ...draft, annotations, editing: annotations.length ? draft?.editing : undefined });
    emit(session);
  }
}

/** Forgets every draft and stops listening (tests). */
export function resetAnnotationStore() {
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = undefined;
  globalThis.removeEventListener?.("storage", heardStorage);
  globalThis.removeEventListener?.("pagehide", flushAnnotationDrafts);
  drafts.clear();
  dirty.clear();
  loaded = false;
  pendingSent.clear();
  sentById.clear();
  sentByNumber.clear();
  lastSent = [];
  sentVersion++;
  pendingVersion++;
  for (const listener of pendingListeners) listener();
}

/** Writes the chats this pane changed into the shared record, leaving every other chat's as stored
 *  (at once: a page hiding, a test). */
export function flushAnnotationDrafts() {
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = undefined;
  if (!dirty.size) return;
  try {
    const store = storage();
    const record = parseRecord(store?.getItem(STORAGE_KEY));
    for (const session of dirty) {
      const annotations = drafts.get(session)?.annotations ?? [];
      if (annotations.length) record.set(session, [...annotations]);
      else record.delete(session);
    }
    dirty.clear();
    if (!record.size) store?.removeItem(STORAGE_KEY);
    else
      try {
        store?.setItem(STORAGE_KEY, JSON.stringify(Object.fromEntries(record)));
      } catch {
        // Full with crops or files: the words survive a reload, the crops and files only live for this page.
        const words = [...record].map(([session, list]) => [
          session,
          list.map(({ image: _, attachments: __, ...item }) => item),
        ]);
        store?.setItem(STORAGE_KEY, JSON.stringify(Object.fromEntries(words)));
      }
  } catch {
    // Storage full or off: the draft still lives for this page.
  }
}

function save(session: string) {
  dirty.add(session);
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = setTimeout(flushAnnotationDrafts, SAVE_DELAY_MS);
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
  if (persist) save(session);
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

/** Adds files to annotation `id`'s comment, as many as fit (`fittingAttachments`); the names of those
 *  that did not.
 *  An annotation gone while its files were read takes none. */
export function addAnnotationAttachments(
  session: string,
  id: string,
  attachments: readonly ComposerAttachment[],
): { added: number; refused: string[] } {
  const draft = annotationDraft(session);
  const target = draft.annotations.find((item) => item.id === id);
  if (!target) return { added: 0, refused: attachments.map((file) => file.name) };
  const others = draft.annotations.reduce(
    (sum, item) =>
      item.id === id ? sum : sum + (item.attachments ?? []).reduce((total, file) => total + attachmentChars(file), 0),
    0,
  );
  const { kept, refused } = fittingAttachments(target.attachments ?? [], attachments, others);
  if (!kept.length) return { added: 0, refused };
  const annotations = draft.annotations.map((item) =>
    item.id === id ? { ...item, attachments: [...(item.attachments ?? []), ...kept] } : item,
  );
  write(session, { ...draft, annotations }, true);
  return { added: kept.length, refused };
}

/** Takes file `attachmentId` off annotation `id`'s comment. */
export function removeAnnotationAttachment(session: string, id: string, attachmentId: string) {
  const draft = annotationDraft(session);
  let changed = false;
  const annotations = draft.annotations.map((item) => {
    if (item.id !== id || !item.attachments?.some((file) => file.id === attachmentId)) return item;
    changed = true;
    const { attachments: _, ...rest } = item;
    const left = item.attachments.filter((file) => file.id !== attachmentId);
    return left.length ? { ...rest, attachments: left } : rest;
  });
  if (changed) write(session, { ...draft, annotations }, true);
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

// ---- Annotations made in a viewer -------------------------------------------------------------

/** A viewer's change to one of its annotations (the host's `annotations` event): `put` adds it or
 *  replaces it by id, `remove` drops it, `send` sends it at once (⌘Return in the viewer), alone or
 *  with the draft's annotations `with` names (the browser dock's Send: every pick in one message). */
export type ViewerAnnotationChange =
  | { op: "put"; annotation: ResponseAnnotation }
  | { op: "remove"; id: string }
  | { op: "send"; annotation: ResponseAnnotation; with?: readonly string[] };

/** The change a host event carries, or undefined for a malformed one. */
export function viewerAnnotationChange(value: unknown): ViewerAnnotationChange | undefined {
  const raw = (value ?? {}) as { op?: unknown; id?: unknown; annotation?: unknown; with?: unknown };
  if (raw.op === "remove") return typeof raw.id === "string" && raw.id ? { op: "remove", id: raw.id } : undefined;
  if (raw.op !== "put" && raw.op !== "send") return undefined;
  const annotation = annotationOf(raw.annotation);
  // Only a viewer's annotation comes this way: a reply's is the transcript's own.
  if (!annotation?.where) return undefined;
  if (raw.op === "put") return { op: "put", annotation };
  const others = Array.isArray(raw.with)
    ? raw.with.filter((id): id is string => typeof id === "string" && id !== "")
    : [];
  return others.length ? { op: "send", annotation, with: others } : { op: "send", annotation };
}

/** Applies a viewer's change to chat `session`'s draft. */
export function applyViewerAnnotation(session: string, change: ViewerAnnotationChange) {
  const draft = annotationDraft(session);
  if (change.op === "remove") return removeAnnotation(session, change.id);
  if (change.op === "send") {
    // Sent at once, with the annotations `with` names; the draft keeps them until the chat takes
    // them, as the transcript's ⌘Return does.
    applyViewerAnnotation(session, { op: "put", annotation: change.annotation });
    const composer = composers.get(session);
    if (!composer) return;
    const named = new Set(change.with ?? []);
    const others = annotationDraft(session).annotations.filter(
      (item) => named.has(item.id) && item.id !== change.annotation.id,
    );
    const sent = [...others, change.annotation];
    composer.send(sent, () => {
      for (const item of sent) removeAnnotation(session, item.id);
    });
    return;
  }
  const at = draft.annotations.findIndex((item) => item.id === change.annotation.id);
  const annotations =
    at === -1
      ? [...draft.annotations, change.annotation]
      : draft.annotations.map((item, index) => (index === at ? change.annotation : item));
  write(session, { ...draft, annotations }, true);
}

/** The draft's annotations made in viewers, for the host to show in them. */
export function viewerAnnotations(
  draft: AnnotationDraft,
  session?: string,
): (ResponseAnnotation & { number: number })[] {
  // Each keeps its number in the whole draft, the one the agent reads, so a viewer's marker shows it.
  // A crop and files stay in the chat: the viewers need the place and the number, not the bytes.
  return numberedAnnotations(draft.annotations, session).flatMap(({ image: _, attachments: __, ...item }) =>
    item.where ? [item] : [],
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
  /** Sends the annotations alone; `taken` runs once the chat took them (never on a refusal). */
  send(annotations: readonly ResponseAnnotation[], taken: () => void): boolean;
  /** Puts focus back in the prompt. */
  focusPrompt(): void;
  /** Whether the chat's agent takes images (`promptCapabilities.image`); a comment's picture is refused otherwise. */
  takesImages?(): boolean;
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
  "Each item contains text selected from an earlier response, or from a file when it names one (with its lines; `side` old means removed lines of the diff, new means the current file), or an element picked on a web page when it names a `page` (its `where.details` describe the element), and may include a user comment. Each item has an `index` identifying its running Annotation number. Use every selection as context and address every comment. " +
  `For every annotation you address, include \`:${ANNOTATION_DIRECTIVE}{index="N" id="ID"}\`, where N is the item's running index and ID is its exact id (omit the id attribute if absent). Do not use unstructured annotation labels.`;

/** The block the agent reads before the person's words; empty for no annotations. */
export function annotationsBlock(annotations: readonly ResponseAnnotation[], session?: string): string {
  if (!annotations.length) return "";
  // A crop and the comment's files go after the text (designSelection.ts annotationShots), not in the
  // block: the block names the files, each as it goes ("Annotation 2 - plan.png").
  const items = numberedAnnotations(annotations, session).map(
    ({ id, text, annotation, source, where, attachments, number }) => {
      const files = attachments?.length
        ? { attachments: attachments.map((file) => annotationAttachmentName(number, file.name)) }
        : {};
      return where?.kind === "browser"
        ? { id, index: number, text, annotation, ...files, page: where.url, source, where }
        : where
          ? {
              id,
              index: number,
              text,
              annotation,
              ...files,
              file: where.path,
              lines: linesOf(where),
              ...(where.kind === "diff" ? { side: where.side === "deletions" ? "old" : "new" } : {}),
              source,
              where,
            }
          : { id, index: number, text, annotation, ...files, source };
    },
  );
  return `\n${ANNOTATIONS_HEADING}\n${INSTRUCTION}\n${ANNOTATIONS_OPEN}\n${JSON.stringify(items)}\n${ANNOTATIONS_CLOSE}\n`;
}

/** The name a comment's file goes by, after the prompt and in the block: "Annotation 2 - plan.png". */
export function annotationAttachmentName(number: number, name: string): string {
  return `Annotation ${number} - ${name}`;
}

/** A file annotation's lines as the agent reads them: "12" or "12-18"; absent with no lines. */
function linesOf(where: Exclude<AnnotationWhere, BrowserWhere>): string | undefined {
  if (!where.startLine) return undefined;
  const end = where.endLine ?? where.startLine;
  return end > where.startLine ? `${where.startLine}-${end}` : String(where.startLine);
}

/** The prompt as it goes: the annotations block, then the person's words under "## My request:". */
export function withAnnotations(prompt: string, annotations: readonly ResponseAnnotation[], session?: string): string {
  const block = annotationsBlock(annotations, session);
  return block ? `${block}\n${REQUEST_HEADING}\n${prompt}` : prompt;
}

function annotationOf(value: unknown): ResponseAnnotation | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { id, text, annotation, source, where, image, attachments } = value as Record<string, unknown>;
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
    ...whereOf(where),
    ...imageOf(image),
    ...attachmentsOf(attachments),
  };
}

/** A stored or sent annotation's files: each one checked, within the caps (`fittingAttachments`). */
function attachmentsOf(value: unknown): { attachments?: AnnotationAttachment[] } {
  if (!Array.isArray(value)) return {};
  const { kept } = fittingAttachments([], value as ComposerAttachment[]);
  return kept.length ? { attachments: kept } : {};
}

/** One file as an annotation keeps it, or undefined: an image or PDF with its base64 bytes, or a
 *  text file with its text; a name, a type and a size. */
function attachmentOf(value: unknown): AnnotationAttachment | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { id, kind, name, mimeType, size, data, text } = value as Record<string, unknown>;
  if (typeof id !== "string" || !id || typeof name !== "string" || !name || typeof mimeType !== "string")
    return undefined;
  const bytes = typeof size === "number" && Number.isFinite(size) && size >= 0 ? size : 0;
  if (kind === "image" || kind === "document") {
    if (typeof data !== "string" || !data) return undefined;
    return { id, kind, name, mimeType, size: bytes, data };
  }
  if (kind === "text") {
    if (typeof text !== "string") return undefined;
    return { id, kind, name, mimeType, size: bytes, text };
  }
  return undefined;
}

function imageOf(value: unknown): { image?: AnnotationImage } {
  const raw = (value ?? {}) as Record<string, unknown>;
  if (raw.mimeType !== "image/png" && raw.mimeType !== "image/jpeg") return {};
  if (typeof raw.data !== "string" || !raw.data || raw.data.length > MAX_ANNOTATION_IMAGE) return {};
  return { image: { mimeType: raw.mimeType, data: raw.data } };
}

function whereOf(value: unknown): { where?: AnnotationWhere } {
  const raw = (value ?? {}) as Record<string, unknown>;
  if (raw.kind === "browser") {
    const text = (item: unknown) => (typeof item === "string" && item ? item : undefined);
    const tab = text(raw.tab),
      url = text(raw.url),
      selector = text(raw.selector),
      details = text(raw.details);
    if (!tab || !url || !selector) return {};
    return { where: { kind: "browser", tab, url, selector, ...(details ? { details } : {}) } };
  }
  if (typeof raw.path !== "string" || !raw.path) return {};
  const line = (item: unknown) => (Number.isInteger(item) && (item as number) >= 1 ? (item as number) : undefined);
  const startLine = line(raw.startLine);
  const endLine = line(raw.endLine);
  if (raw.kind === "diff") {
    const side = raw.side === "deletions" || raw.side === "additions" ? raw.side : undefined;
    if (typeof raw.root !== "string" || !raw.root || !side || !startLine) return {};
    const end = Math.max(endLine ?? startLine, startLine);
    return { where: { kind: "diff", root: raw.root, path: raw.path, side, startLine, endLine: end } };
  }
  if (raw.kind !== "file") return {};
  return {
    where: { kind: "file", path: raw.path, ...(startLine ? { startLine } : {}), ...(endLine ? { endLine } : {}) },
  };
}

export type AnnotatedPrompt = {
  annotations: ResponseAnnotation[];
  request: string;
  /** Where the person's words start in the sent text (the block's length with its heading). */
  requestStart: number;
};

/** A sent prompt's annotations and the person's own words, or undefined when it has no block. */
export function parseAnnotatedPrompt(text: string): AnnotatedPrompt | undefined {
  const lead = text.startsWith("\n") ? 1 : 0;
  const start = lead ? text.slice(1) : text;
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
  const annotations = items.flatMap((item) => {
    const annotation = annotationOf(item);
    if (!annotation) return [];
    if (Number.isSafeInteger(item.index) && item.index > 0) annotation.number = item.index;
    return [annotation];
  });
  let at = close + ANNOTATIONS_CLOSE.length + 1;
  while (at < start.length && /\s/.test(start[at]!)) at++;
  if (start.startsWith(REQUEST_HEADING, at)) {
    at += REQUEST_HEADING.length;
    while (start[at] === " " || start[at] === "\t") at++;
    if (start[at] === "\n") at++;
  }
  return { annotations, request: start.slice(at).replace(/\n$/, ""), requestStart: at + lead };
}

/** A sent row with its annotations block taken out of its text and text parts (the bubble's words). */
export function withoutAnnotationsRow<
  Row extends { text?: string; inlineParts?: { kind: string; text?: string }[]; pasted?: PasteRange[] },
>(row: Row): Row {
  const parsed = row.text === undefined ? undefined : parseAnnotatedPrompt(row.text);
  const text = parsed ? parsed.request : row.text;
  let changed = text !== row.text;
  // A paste's range counts from the sent text's start: it moves back by the block taken out.
  const shift = parsed?.requestStart ?? 0;
  const pasted =
    parsed && row.pasted
      ? row.pasted.flatMap((range) => {
          const start = range.start - shift;
          const end = Math.min(range.end - shift, parsed.request.length);
          return end > 0 && end > start ? [{ start: Math.max(0, start), end }] : [];
        })
      : undefined;
  const parts = row.inlineParts?.flatMap((part) => {
    if (part.kind !== "text" || typeof part.text !== "string") return [part];
    const kept = withoutAnnotationsBlock(part.text);
    if (kept === part.text) return [part];
    changed = true;
    return kept ? [{ ...part, text: kept }] : [];
  });
  if (!changed) return row;
  return {
    ...row,
    ...(text !== undefined ? { text } : {}),
    ...(parts ? { inlineParts: parts } : {}),
    ...(pasted ? { pasted } : {}),
  } as Row;
}

/** `text` without its annotations block: the person's words alone. */
export function withoutAnnotationsBlock(text: string): string {
  return parseAnnotatedPrompt(text)?.request ?? text;
}

/** A sent prompt with its words replaced and its annotations block kept (a queued prompt edited). */
export function withRequest(original: string, request: string): string {
  const parsed = parseAnnotatedPrompt(original);
  return parsed ? original.slice(0, parsed.requestStart) + request : request;
}

// ---- Sent annotations, for a reply's "Annotation N" ------------------------------------------

const DEFAULT_SESSION = "__default__";
const sentById = new Map<string, { annotation: ResponseAnnotation; index: number }>();
const sentByNumber = new Map<number, ResponseAnnotation>();
let lastSent: readonly ResponseAnnotation[] = [];
let sentVersion = 0;
const sentListeners = new Set<() => void>();
const pendingSent = new Map<string, ResponseAnnotation[]>();
let pendingVersion = 0;
const pendingListeners = new Set<() => void>();

function sessionKey(session?: string): string {
  return session || DEFAULT_SESSION;
}

function allPending(): ResponseAnnotation[] {
  return [...pendingSent.values()].flat();
}

/** Gives pending annotations the numbers the person and agent share. Draft items follow outstanding sent items. */
export function numberedAnnotations(
  annotations: readonly ResponseAnnotation[],
  session?: string,
  extend = true,
): (ResponseAnnotation & { number: number })[] {
  const pending = pendingSent.get(sessionKey(session)) ?? [];
  const numbers = new Map(pending.map((annotation, index) => [annotation.id, index + 1]));
  let next = extend ? pending.length + 1 : 1;
  return annotations.map((annotation) => ({
    ...annotation,
    number: extend
      ? (numbers.get(annotation.id) ?? next++)
      : (annotation.number ?? sentById.get(annotation.id)?.index ?? next++),
  }));
}

/** The running numbers a chip names, as runs: [2, 3, 4] reads "2–4", [2, 5] "2, 5", [1, 2, 3, 5] "1–3, 5". */
export function annotationNumberRuns(numbers: readonly number[]): string {
  const sorted = [...new Set(numbers)].sort((a, b) => a - b);
  const runs: string[] = [];
  for (let start = 0; start < sorted.length;) {
    let end = start;
    while (end + 1 < sorted.length && sorted[end + 1] === sorted[end] + 1) end++;
    runs.push(end > start ? `${sorted[start]}\u2013${sorted[end]}` : `${sorted[start]}`);
    start = end + 1;
  }
  return runs.join(", ");
}

/** Re-renders when pending annotation numbers change. */
export function useAnnotationNumberVersion(): number {
  return useSyncExternalStore(
    (listener) => {
      pendingListeners.add(listener);
      return () => void pendingListeners.delete(listener);
    },
    () => pendingVersion,
    () => pendingVersion,
  );
}

function emitPending() {
  pendingVersion++;
  for (const listener of pendingListeners) listener();
}

/** Records a newly accepted send and extends the running annotation sequence. */
export function trackSentAnnotations(session: string | undefined, annotations: readonly ResponseAnnotation[]) {
  if (!annotations.length) return;
  const key = sessionKey(session);
  const current = pendingSent.get(key) ?? [];
  const ids = new Set(current.map((annotation) => annotation.id));
  const added = annotations.filter((annotation) => !ids.has(annotation.id));
  added.forEach((annotation, index) => {
    const number = current.length + index + 1;
    sentById.set(annotation.id, { annotation, index: number });
    sentByNumber.set(number, annotation);
  });
  rememberSentAnnotations(annotations);
  if (!added.length) return;
  pendingSent.set(key, [...current, ...added]);
  emitPending();
}

/** Removes annotations from the pending sequence when an accepted send later fails. */
export function untrackSentAnnotations(session: string | undefined, annotations: readonly ResponseAnnotation[]) {
  const ids = new Set(annotations.map((annotation) => annotation.id));
  const key = sessionKey(session);
  const current = pendingSent.get(key) ?? [];
  const next = current.filter((annotation) => !ids.has(annotation.id));
  if (next.length === current.length) return;
  if (next.length) pendingSent.set(key, next);
  else pendingSent.delete(key);
  emitPending();
}

/** Marks a cited annotation answered, removing it from the running sequence. */
export function markAnnotationAnswered(index: number, id?: string) {
  const annotation = sentAnnotation(index, id);
  if (!annotation) return;
  let changed = false;
  for (const [key, current] of pendingSent) {
    const next = current.filter((item) => item.id !== annotation.id);
    if (next.length !== current.length) {
      changed = true;
      if (next.length) pendingSent.set(key, next);
      else pendingSent.delete(key);
    }
  }
  if (changed) emitPending();
}

/** Notes a sent prompt's annotations, so a reply's marker can say what it points at. A reply drawn
 *  before its prompt's bubble (a cold open) hears it and draws its card then. */
export function rememberSentAnnotations(annotations: readonly ResponseAnnotation[]) {
  let added = false;
  annotations.forEach((annotation, index) => {
    if (sentById.get(annotation.id)?.annotation.text !== annotation.text) added = true;
    const existing = sentById.get(annotation.id);
    const number = annotation.number ?? existing?.index ?? index + 1;
    sentById.set(annotation.id, { annotation, index: number });
    sentByNumber.set(number, annotation);
  });
  if (annotations.length) lastSent = annotations;
  if (!added) return;
  sentVersion++;
  for (const listener of sentListeners) listener();
}

/** Re-renders when a sent prompt's annotations are noted; the version number. */
export function useSentAnnotationsVersion(): number {
  return useSyncExternalStore(
    (listener) => {
      sentListeners.add(listener);
      return () => void sentListeners.delete(listener);
    },
    () => sentVersion,
    () => sentVersion,
  );
}

/** The sent annotation a reply's marker names: by id, else by its one-based place in the latest list. */
export function sentAnnotation(index: number, id?: string): ResponseAnnotation | undefined {
  // An id names one annotation: an unknown one is no other turn's (or chat's) by its number.
  if (id) return sentById.get(id)?.annotation;
  return (
    sentByNumber.get(index) ??
    allPending().find((annotation, pendingIndex) => pendingIndex + 1 === index) ??
    lastSent[index - 1]
  );
}

/** `:cmux-annotation{index="N" id="ID"}`, the id optional. */
export const DIRECTIVE_RE = /:cmux-annotation\{index="([1-9]\d*)"(?:\s+id="([^"]*)")?\s*\}/g;
