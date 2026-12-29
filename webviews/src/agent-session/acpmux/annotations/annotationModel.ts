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
import type { ComposerAttachment, DroppedKind, KnownPaths } from "../attachments";
import type { UploadResult } from "../cloudUploads";
import { isVideoName, parseVideoInfo } from "../composer/videoAttachments";

const IMAGE_LINK_NAME = /\.(png|jpe?g|gif|webp|heic|heif|tiff?|bmp|avif|svg)$/i;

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

/** A file on an annotation's comment: the composer attachment's own fields for an image, PDF, text or media link. */
export type AnnotationAttachment = Pick<
  ComposerAttachment,
  "id" | "name" | "mimeType" | "size" | "data" | "text" | "path" | "saved" | "originalPath" | "originalName" | "video"
> & {
  /** A `link` is a video (or fallback image) kept by its path, as the composer keeps it;
   *  `poster` is a video's first frame (a small JPEG `data:` URL) for the editor's thumbnail. */
  kind: "image" | "document" | "text" | "link";
  poster?: string;
};

export { MAX_ANNOTATION_ATTACHMENTS };
/** The most characters (base64 bytes and text) a chat's annotations' files carry together: 20 MiB, so
 *  a message with all of them stays under acpmux's 31 MiB bound (attachments.ts MAX_DOCUMENT_BYTES)
 *  with room for the composer's own files. A 10 MB PDF (13.4 MiB of base64) fits. */
export const MAX_ANNOTATION_ATTACHMENT_CHARS = 20 * 1024 * 1024;

/** Why a file did not go on a comment: ten files already, the same file twice, past the size cap, not a file
 *  an annotation keeps, or the annotation was deleted while the file was read. */
export type AttachmentRefusal = "limit" | "duplicate" | "size" | "unsupported" | "gone";

/** The characters one file carries (its base64 bytes, text, or video poster/frames). */
export function attachmentChars(attachment: Pick<AnnotationAttachment, "data" | "text" | "poster" | "video">): number {
  const videoChars = attachment.video
    ? attachment.video.poster.length + attachment.video.frames.reduce((sum, frame) => sum + frame.data.length, 0)
    : (attachment.poster?.length ?? 0);
  return (attachment.data?.length ?? 0) + (attachment.text?.length ?? 0) + videoChars;
}

/** `attachments` as an annotation keeps them: image, PDF and text files with their content, at most
 *  MAX_ANNOTATION_ATTACHMENTS after the ones it `has`, and MAX_ANNOTATION_ATTACHMENT_CHARS with those
 *  and the chat's `others` (characters its other annotations' files carry); `refused` counts what did
 *  not fit. Any other attachment (a link, a recording) is not an annotation's. */
export function fittingAttachments(
  has: readonly AnnotationAttachment[],
  attachments: readonly ComposerAttachment[],
  others = 0,
): { kept: AnnotationAttachment[]; refused: string[]; reasons: AttachmentRefusal[] } {
  let count = has.length;
  let chars = others;
  const ids = new Set<string>();
  for (let i = 0; i < has.length; i += 1) {
    const item = has[i]!;
    chars += attachmentChars(item);
    ids.add(item.id);
  }
  const kept: AnnotationAttachment[] = [];
  const refused: string[] = [];
  const reasons: AttachmentRefusal[] = [];
  const nameOf = (value: unknown) => {
    const name = value && typeof value === "object" ? (value as { name?: unknown }).name : undefined;
    return typeof name === "string" && name ? name : "file";
  };
  for (const attachment of attachments) {
    const item = attachmentOf(attachment);
    if (!item || ids.has(item.id)) {
      refused.push(nameOf(attachment));
      reasons.push(item ? "duplicate" : "unsupported");
      continue;
    }
    const size = attachmentChars(item);
    if (count >= MAX_ANNOTATION_ATTACHMENTS || chars + size > MAX_ANNOTATION_ATTACHMENT_CHARS) {
      refused.push(item.name);
      reasons.push(count >= MAX_ANNOTATION_ATTACHMENTS ? "limit" : "size");
      continue;
    }
    count++;
    chars += size;
    ids.add(item.id);
    kept.push(item);
  }
  return { kept, refused, reasons };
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
/** The most characters the shared record carries in storage. WebKit's localStorage holds about 5 MB per
 *  origin, far under the 20 MiB a chat's files may total in memory (MAX_ANNOTATION_ATTACHMENT_CHARS): past
 *  this the record is written words-only (marked, `BYTES_DROPPED`) and the files live for this page. */
const STORAGE_BUDGET_CHARS = 4_000_000;

const drafts = new Map<string, AnnotationDraft>();
const listeners = new Map<string, Set<() => void>>();
let loaded = false;
let saveTimer: ReturnType<typeof setTimeout> | undefined;
/** Chats this pane changed since its last write to storage. */
const dirty = new Set<string>();
/** The ids of annotations stored with files or a crop this pane does not hold (another pane's full storage wrote
 *  them words-only, `BYTES_DROPPED`): a save of their chat here keeps the mark, so the pane that does hold the
 *  bytes keeps them. A pane clears an id only by holding its bytes (or removing them). */
const unheld = new Set<string>();
/** What this pane last wrote or heard of the record: an unchanged one is neither written nor read again. */
let lastRaw: string | null | undefined;

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage ?? undefined;
  } catch {
    return undefined;
  }
}

/** The mark a full storage's words-only write puts on an annotation whose crop or files it left out
 *  (`flushAnnotationDrafts`): a pane that hears it keeps the bytes it holds, since nobody removed them. */
const BYTES_DROPPED = "bytesDropped";

/** The stored record; `dropped` collects the ids written without their bytes (`BYTES_DROPPED`). */
export function parseRecord(raw: string | null | undefined, dropped?: Set<string>): Map<string, ResponseAnnotation[]> {
  const out = new Map<string, ResponseAnnotation[]>();
  if (!raw) return out;
  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return out;
    for (const session in parsed) {
      if (!Object.hasOwn(parsed, session)) continue;
      const list = parsed[session];
      if (!Array.isArray(list) || list.length === 0) continue;
      const annotations: ResponseAnnotation[] = [];
      for (let i = 0; i < list.length; i += 1) {
        const item = list[i];
        const annotation = annotationOf(item);
        if (!annotation) continue;
        if (dropped && (item as Record<string, unknown>)[BYTES_DROPPED] === true) dropped.add(annotation.id);
        annotations.push(annotation);
      }
      if (annotations.length) out.set(session, annotations);
    }
  } catch {
    // A broken record is dropped: the next write replaces it.
  }
  return out;
}

function holdsBytes(item: ResponseAnnotation): boolean {
  return Boolean(item.image || item.attachments?.length);
}

function load() {
  if (loaded) return;
  loaded = true;
  const raw = storage()?.getItem(STORAGE_KEY);
  lastRaw = raw;
  const dropped = new Set<string>();
  for (const [session, annotations] of parseRecord(raw, dropped))
    drafts.set(session, { annotations: withinDraftCap(annotations) });
  for (const id of dropped) unheld.add(id);
  // Every pane of the app shares the record: another pane's save of a chat this pane did not change
  // shows here too.
  globalThis.addEventListener?.("storage", heardStorage);
  globalThis.addEventListener?.("pagehide", flushAnnotationDrafts);
}

function sameWhere(a: AnnotationWhere | undefined, b: AnnotationWhere | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.kind !== b.kind) return false;
  if (a.kind === "file" && b.kind === "file") {
    return a.path === b.path && a.startLine === b.startLine && a.endLine === b.endLine;
  }
  if (a.kind === "diff" && b.kind === "diff") {
    return (
      a.root === b.root &&
      a.path === b.path &&
      a.side === b.side &&
      a.startLine === b.startLine &&
      a.endLine === b.endLine
    );
  }
  if (a.kind === "browser" && b.kind === "browser") {
    return a.tab === b.tab && a.url === b.url && a.selector === b.selector && a.details === b.details;
  }
  return false;
}

function sameAnnotation(a: ResponseAnnotation, b: ResponseAnnotation): boolean {
  if (a === b) return true;
  if (
    a.id !== b.id ||
    a.number !== b.number ||
    a.text !== b.text ||
    a.annotation !== b.annotation ||
    a.source.messageId !== b.source.messageId ||
    a.source.startOffset !== b.source.startOffset ||
    a.source.endOffset !== b.source.endOffset ||
    (a.image ? a.image.data.length : undefined) !== (b.image ? b.image.data.length : undefined) ||
    !sameWhere(a.where, b.where)
  ) {
    return false;
  }
  const filesA = a.attachments;
  const filesB = b.attachments;
  if (filesA === filesB) return true;
  if (!filesA || !filesB || filesA.length !== filesB.length) return false;
  for (let i = 0; i < filesA.length; i += 1) {
    const fa = filesA[i]!;
    const fb = filesB[i]!;
    if (fa.id !== fb.id || attachmentChars(fa) !== attachmentChars(fb)) return false;
  }
  return true;
}

/** What makes two annotation lists the same to a viewer of the chat: their words, ids, and which crop and
 *  files they carry (by id and size), never the bytes compared. */
export function sameAnnotations(a: readonly ResponseAnnotation[], b: readonly ResponseAnnotation[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (!sameAnnotation(a[i]!, b[i]!)) return false;
  }
  return true;
}

/** Another pane wrote the record. */
function heardStorage(event: StorageEvent) {
  if (event.key !== STORAGE_KEY) return;
  if (event.newValue === lastRaw) return;
  lastRaw = event.newValue;
  const dropped = new Set<string>();
  const stored = parseRecord(event.newValue, dropped);
  const sessions = new Set<string>();
  for (const session of drafts.keys()) sessions.add(session);
  for (const session of stored.keys()) sessions.add(session);
  for (const session of sessions) {
    if (dirty.has(session)) continue;
    const draft = drafts.get(session);
    const existing = draft?.annotations ?? [];
    // A words-only write (another pane's storage was full) left the bytes out, it did not remove
    // them: the crop and files this pane holds stay on the comment.
    let held: Map<string, ResponseAnnotation> | undefined;
    if (dropped.size > 0 && existing.length > 0) {
      held = new Map();
      for (let i = 0; i < existing.length; i += 1) {
        const item = existing[i]!;
        held.set(item.id, item);
      }
    }
    const storedList = stored.get(session) ?? [];
    const hydrated: ResponseAnnotation[] = [];
    for (let i = 0; i < storedList.length; i += 1) {
      const item = storedList[i]!;
      if (!dropped.has(item.id)) {
        unheld.delete(item.id);
        hydrated.push(item);
        continue;
      }
      const live = held?.get(item.id);
      if (!live || !holdsBytes(live)) {
        unheld.add(item.id);
        hydrated.push(item);
        continue;
      }
      const merged: ResponseAnnotation = { ...item };
      if (live.image) merged.image = live.image;
      if (live.attachments) merged.attachments = live.attachments;
      hydrated.push(merged);
    }
    const annotations = withinDraftCap(hydrated);
    if (sameAnnotations(existing, annotations)) continue;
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
  unheld.clear();
  reading.clear();
  lastRaw = undefined;
  loaded = false;
  pendingSent.clear();
  sentById.clear();
  sentByNumber.clear();
  lastSent = [];
  sentVersion++;
  pendingVersion++;
  for (const listener of pendingListeners) listener();
}

/** The characters an annotation's crop and files take in the record (field names counted loosely). */
function bytesOf(item: ResponseAnnotation): number {
  let total = item.image?.data.length ?? 0;
  const attachments = item.attachments;
  if (attachments) {
    for (let i = 0; i < attachments.length; i += 1) total += attachmentChars(attachments[i]!) + 200;
  }
  return total;
}

// One annotation's JSON, made once per object (a save of a chat re-writes the ones it did not change as they were).
const wordsJson = new WeakMap<object, string>();
const fullJson = new WeakMap<object, string>();
function jsonOf(item: ResponseAnnotation, bytes: boolean, marked: boolean): string {
  const cache = bytes ? fullJson : wordsJson;
  let text = marked ? undefined : cache.get(item);
  if (text === undefined) {
    const { image: _image, attachments: _attachments, ...words } = item;
    const body = bytes ? item : words;
    text = JSON.stringify(marked ? { ...body, [BYTES_DROPPED]: true } : body);
    if (!marked) cache.set(item, text);
  }
  return text;
}

/** Writes the chats this pane changed into the shared record, leaving every other chat's as stored
 *  (at once: a page hiding, a test). The record stays within STORAGE_BUDGET_CHARS: past it the largest
 *  crops and files (of any chat) go out first, their annotations written with the mark and their words,
 *  the holding pane keeping the bytes in memory. */
export function flushAnnotationDrafts() {
  if (saveTimer !== undefined) clearTimeout(saveTimer);
  saveTimer = undefined;
  if (!dirty.size) return;
  try {
    const store = storage();
    // The record's marks stay: a save of this pane's chats must not clear the mark another pane's words-only
    // write put on a chat (its holding pane would take the missing files as removed). Of this pane's own
    // chats the mark stays only on a comment whose bytes this pane does not hold.
    const marked = new Set<string>();
    const record = parseRecord(store?.getItem(STORAGE_KEY), marked);
    for (const session of dirty) {
      const annotations = drafts.get(session)?.annotations ?? [];
      for (const item of annotations) {
        marked.delete(item.id);
        if (!holdsBytes(item) && unheld.has(item.id)) marked.add(item.id);
      }
      if (annotations.length) record.set(session, [...annotations]);
      else record.delete(session);
    }
    dirty.clear();
    if (!record.size) {
      store?.removeItem(STORAGE_KEY);
      lastRaw = null;
      return;
    }
    let total = 2;
    let byteHolders: { item: ResponseAnnotation; bytes: number }[] | undefined;
    for (const list of record.values()) {
      for (let i = 0; i < list.length; i += 1) {
        const item = list[i]!;
        total += jsonOf(item, false, false).length + 2;
        if (holdsBytes(item)) {
          const bytes = bytesOf(item);
          total += bytes;
          byteHolders ??= [];
          byteHolders.push({ item, bytes });
        }
      }
    }
    let dropped: Set<string> | undefined;
    if (total > STORAGE_BUDGET_CHARS && byteHolders) {
      if (byteHolders.length > 1) byteHolders.sort((one, two) => two.bytes - one.bytes);
      dropped = new Set<string>();
      for (let i = 0; i < byteHolders.length; i += 1) {
        if (total <= STORAGE_BUDGET_CHARS) break;
        const holder = byteHolders[i]!;
        dropped.add(holder.item.id);
        total -= holder.bytes;
      }
    }
    const build = (dropAllBytes: boolean) => {
      let out = "{";
      let firstSession = true;
      for (const [session, list] of record) {
        if (!firstSession) out += ",";
        firstSession = false;
        out += JSON.stringify(session) + ":[";
        for (let i = 0; i < list.length; i += 1) {
          if (i > 0) out += ",";
          const item = list[i]!;
          const hasBytes = holdsBytes(item);
          const dropBytes = dropAllBytes || (dropped !== undefined && dropped.has(item.id));
          out += jsonOf(item, !dropBytes && hasBytes, marked.has(item.id) || (dropBytes && hasBytes));
        }
        out += "]";
      }
      return out + "}";
    };
    let text = build(false);
    try {
      if (store && store.getItem(STORAGE_KEY) !== text) store.setItem(STORAGE_KEY, text);
    } catch {
      // Full still (other pages' data share the quota): the words alone, the bytes only live for this page.
      text = build(true);
      if (store && store.getItem(STORAGE_KEY) !== text) store.setItem(STORAGE_KEY, text);
    }
    lastRaw = text;
  } catch {
    // Storage full or off, even for the words: the draft still lives for this page.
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
  return () => {
    set.delete(listener);
    if (set.size === 0 && listeners.get(session) === set) listeners.delete(session);
  };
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

/** A loaded draft's files within the draft-wide cap (each annotation's were checked alone as parsed):
 *  files past it are left out, first come first kept. */
export function withinDraftCap(annotations: ResponseAnnotation[]): ResponseAnnotation[] {
  let others = 0;
  let changed = false;
  const out = annotations.map((item) => {
    if (!item.attachments?.length) return item;
    const { kept } = fittingAttachments([], item.attachments, others);
    others += kept.reduce((sum, file) => sum + attachmentChars(file), 0);
    if (kept.length === item.attachments.length) return item;
    changed = true;
    const { attachments: _, ...rest } = item;
    return kept.length ? { ...rest, attachments: kept } : rest;
  });
  return changed ? out : annotations;
}

/** Adds files to annotation `id`'s comment, as many as fit (`fittingAttachments`); the names of those
 *  that did not.
 *  An annotation gone while its files were read takes none. */
export function addAnnotationAttachments(
  session: string,
  id: string,
  attachments: readonly ComposerAttachment[],
): { added: number; refused: string[]; reasons: AttachmentRefusal[]; saved: boolean } {
  const draft = annotationDraft(session);
  const target = draft.annotations.find((item) => item.id === id);
  if (!target)
    return {
      added: 0,
      refused: attachments.map((file) => file.name),
      reasons: attachments.map(() => "gone"),
      saved: true,
    };
  const others = draft.annotations.reduce(
    (sum, item) =>
      item.id === id ? sum : sum + (item.attachments ?? []).reduce((total, file) => total + attachmentChars(file), 0),
    0,
  );
  const { kept, refused, reasons } = fittingAttachments(target.attachments ?? [], attachments, others);
  if (!kept.length) return { added: 0, refused, reasons, saved: true };
  const annotations = draft.annotations.map((item) =>
    item.id === id ? { ...item, attachments: [...(item.attachments ?? []), ...kept] } : item,
  );
  write(session, { ...draft, annotations }, true);
  unheld.delete(id);
  // Whether the files will be in the record after a reload (past the storage budget the largest go out).
  const stored = [...drafts.values()].reduce(
    (sum, one) => sum + one.annotations.reduce((total, item) => total + bytesOf(item) + 400, 0),
    0,
  );
  return { added: kept.length, refused, reasons, saved: stored <= STORAGE_BUDGET_CHARS };
}

/** Files being read for a chat's annotations (not on a comment yet), by chat. */
const reading = new Map<string, { count: number; waiters: Array<(settled: boolean) => void> }>();

/** Marks a read of files for an annotation of `session` begun; the returned function marks it ended. The
 *  composer's send waits for them (`annotationReadsSettled`): a send in between would go without the
 *  files, and they would then land on an annotation already gone. */
export function beginAnnotationRead(session: string): () => void {
  const entry = reading.get(session) ?? { count: 0, waiters: [] };
  entry.count++;
  reading.set(session, entry);
  let ended = false;
  return () => {
    if (ended) return;
    ended = true;
    entry.count--;
    if (entry.count > 0) return;
    if (reading.get(session) === entry) reading.delete(session);
    for (const wake of entry.waiters.splice(0)) wake(true);
  };
}

/** How many reads of this chat's annotation files are under way. */
export function annotationFilesReading(session: string | undefined): number {
  return session ? (reading.get(session)?.count ?? 0) : 0;
}

/** How long a send waits for a read of files to land before it says so and stops waiting. */
export const READ_WAIT_MS = 15_000;

/** Resolves true once no read of this chat's annotation files is under way; false after `ms` with one still
 *  running (a file that never finishes): that read is let go, so it holds no later send. */
export function annotationReadsSettled(session: string, ms = READ_WAIT_MS): Promise<boolean> {
  const entry = reading.get(session);
  if (!entry || entry.count === 0) return Promise.resolve(true);
  return new Promise((resolve) => {
    const timer = setTimeout(() => {
      if (reading.get(session) === entry) reading.delete(session);
      for (const wake of entry.waiters.splice(0)) wake(false);
    }, ms);
    entry.waiters.push((settled) => {
      clearTimeout(timer);
      resolve(settled);
    });
  });
}

/** The most characters of files and crops one message carries: acpmux's 31 MiB bound less room for the words. */
export const MAX_MESSAGE_FILE_CHARS = 30 * 1024 * 1024;

/** Whether `files` (a message's attachments: the composer's and the annotations') are too large for one message. */
export function filesTooLargeForMessage(
  files: readonly Partial<Pick<AnnotationAttachment, "data" | "text">>[],
): boolean {
  return files.reduce((sum, file) => sum + attachmentChars(file), 0) > MAX_MESSAGE_FILE_CHARS;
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
  if (changed) {
    unheld.delete(id);
    write(session, { ...draft, annotations }, true);
  }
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
  const have = new Set<string>();
  for (let i = 0; i < draft.annotations.length; i += 1) have.add(draft.annotations[i]!.id);
  const annotations = draft.annotations.slice();
  for (let i = 0; i < restored.length; i += 1) {
    const item = restored[i]!;
    if (!have.has(item.id)) annotations.push(item);
  }
  write(session, { ...draft, annotations }, true);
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
    const after = annotationDraft(session).annotations;
    const others = after.filter((item) => named.has(item.id) && item.id !== change.annotation.id);
    // The draft's copy: the put kept the files the chat holds for it.
    const sent = [...others, after.find((item) => item.id === change.annotation.id) ?? change.annotation];
    composer.send(sent, () => {
      const removed = new Set<string>();
      for (let i = 0; i < sent.length; i += 1) removed.add(sent[i]!.id);
      const current = annotationDraft(session);
      const annotations = current.annotations.filter((item) => !removed.has(item.id));
      const editing = current.editing && removed.has(current.editing.id) ? undefined : current.editing;
      write(session, editing ? { annotations, editing } : { annotations }, true);
    });
    return;
  }
  const at = draft.annotations.findIndex((item) => item.id === change.annotation.id);
  // A viewer never holds a comment's files or a pick's crop (viewerAnnotations): its put keeps the ones the chat has.
  const kept = (item: ResponseAnnotation): ResponseAnnotation => {
    const files = item.attachments && !change.annotation.attachments ? { attachments: item.attachments } : {};
    const crop = item.image && !change.annotation.image ? { image: item.image } : {};
    return files.attachments || crop.image ? { ...change.annotation, ...files, ...crop } : change.annotation;
  };
  const annotations =
    at === -1
      ? [...draft.annotations, change.annotation]
      : draft.annotations.map((item, index) => (index === at ? kept(item) : item));
  write(session, { ...draft, annotations }, true);
}

/** The draft's annotations made in viewers, for the host to show in them. */
export function viewerAnnotations(
  draft: AnnotationDraft,
  session?: string,
): (ResponseAnnotation & { number: number })[] {
  // Each keeps its number in the whole draft, the one the agent reads, so a viewer's marker shows it.
  // A crop and files stay in the chat: the viewers need the place and the number, not the bytes.
  const numbered = numberedAnnotations(draft.annotations, session);
  const out: (ResponseAnnotation & { number: number })[] = [];
  for (let i = 0; i < numbered.length; i += 1) {
    const entry = numbered[i]!;
    if (!entry.where) continue;
    const { image: _, attachments: __, ...item } = entry;
    out.push(item);
  }
  return out;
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
  /** Where on this Mac picked, pasted or dropped files are (the composer's own lookup), for videos and fallback images. */
  localPaths?(kind: DroppedKind, files: File[], gestureAt?: number): Promise<KnownPaths | undefined>;
  /** Uploads files to the session's machine when no local path exists (e.g. Cloud/remote chats). */
  upload?(files: File[]): Promise<UploadResult>;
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

/** One file as an annotation keeps it, or undefined: an image or PDF with its base64 bytes, a
 *  text file with its text, or a video/image link with its absolute path; a name, a type and a size. */
function attachmentOf(value: unknown): AnnotationAttachment | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { id, kind, name, mimeType, size, data, text, path, saved, originalPath, originalName, video } =
    value as Record<string, unknown>;
  if (typeof id !== "string" || !id || typeof name !== "string" || !name || typeof mimeType !== "string")
    return undefined;
  const bytes = typeof size === "number" && Number.isFinite(size) && size >= 0 ? size : 0;
  if (kind === "image") {
    if (typeof data !== "string" || !data) return undefined;
    const origPath = typeof originalPath === "string" && originalPath.startsWith("/") ? originalPath : undefined;
    const origName = typeof originalName === "string" && originalName ? originalName : undefined;
    return {
      id,
      kind,
      name,
      mimeType,
      size: bytes,
      data,
      ...(origPath ? { originalPath: origPath } : {}),
      ...(origPath && origName ? { originalName: origName } : {}),
    };
  }
  if (kind === "document") {
    if (typeof data !== "string" || !data) return undefined;
    return { id, kind, name, mimeType, size: bytes, data };
  }
  if (kind === "text") {
    if (typeof text !== "string") return undefined;
    return { id, kind, name, mimeType, size: bytes, text };
  }
  if (kind === "link") {
    if (typeof path !== "string" || !path.startsWith("/")) return undefined;
    const isMedia =
      isVideoName(path) || mimeType.startsWith("video/") || IMAGE_LINK_NAME.test(path) || mimeType.startsWith("image/");
    if (!isMedia) return undefined;
    const parsedVideo = parseVideoInfo(video);
    const rawPoster = (value as { poster?: unknown }).poster ?? parsedVideo?.poster;
    const poster = typeof rawPoster === "string" && rawPoster.startsWith("data:image/") ? rawPoster : undefined;
    return {
      id,
      kind,
      name,
      mimeType,
      size: bytes,
      path,
      ...(saved === true ? { saved: true } : {}),
      ...(parsedVideo ? { video: parsedVideo } : {}),
      ...(poster ? { poster } : {}),
    };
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
  const annotations: ResponseAnnotation[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i];
    const annotation = annotationOf(item);
    if (!annotation) continue;
    if (Number.isSafeInteger(item.index) && item.index > 0) annotation.number = item.index;
    annotations.push(annotation);
  }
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
  let pasted: PasteRange[] | undefined;
  if (parsed && row.pasted) {
    pasted = [];
    for (let i = 0; i < row.pasted.length; i += 1) {
      const range = row.pasted[i]!;
      const start = range.start - shift;
      const end = Math.min(range.end - shift, parsed.request.length);
      if (end > 0 && end > start) pasted.push({ start: Math.max(0, start), end });
    }
  }
  let parts: { kind: string; text?: string }[] | undefined;
  if (row.inlineParts) {
    for (let i = 0; i < row.inlineParts.length; i += 1) {
      const part = row.inlineParts[i]!;
      if (part.kind === "text" && typeof part.text === "string") {
        const kept = withoutAnnotationsBlock(part.text);
        if (kept !== part.text) {
          if (!parts) parts = row.inlineParts.slice(0, i);
          changed = true;
          if (kept) parts.push({ ...part, text: kept });
          continue;
        }
      }
      if (parts) parts.push(part);
    }
  }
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
const pendingSent = new Map<string, (ResponseAnnotation & { number: number })[]>();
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
  if (annotations.length === 0) return [];
  const pending = pendingSent.get(sessionKey(session));
  let numbers: Map<string, number> | undefined;
  if (extend && pending && pending.length > 0) {
    numbers = new Map();
    for (let i = 0; i < pending.length; i += 1) {
      const entry = pending[i]!;
      numbers.set(entry.id, entry.number);
    }
  }
  let next = extend && pending && pending.length > 0 ? pending[pending.length - 1]!.number + 1 : 1;
  const out: (ResponseAnnotation & { number: number })[] = [];
  for (let i = 0; i < annotations.length; i += 1) {
    const annotation = annotations[i]!;
    out.push({
      ...annotation,
      number: extend
        ? (numbers?.get(annotation.id) ?? next++)
        : (annotation.number ?? sentById.get(annotation.id)?.index ?? next++),
    });
  }
  return out;
}

/** The running numbers a chip names, as runs: [2, 3, 4] reads "2–4", [2, 5] "2, 5", [1, 2, 3, 5] "1–3, 5". */
export function annotationNumberRuns(numbers: readonly number[]): string {
  const len = numbers.length;
  if (len === 0) return "";
  if (len === 1) return `${numbers[0]}`;
  let strictlyIncreasing = true;
  for (let i = 1; i < len; i += 1) {
    if (!(numbers[i]! > numbers[i - 1]!)) {
      strictlyIncreasing = false;
      break;
    }
  }
  const sorted = strictlyIncreasing ? numbers : Array.from(new Set(numbers)).sort((a, b) => a - b);
  let out = "";
  for (let start = 0; start < sorted.length;) {
    let end = start;
    while (end + 1 < sorted.length && sorted[end + 1] === sorted[end]! + 1) end += 1;
    if (out) out += ", ";
    out += end > start ? `${sorted[start]}\u2013${sorted[end]}` : `${sorted[start]}`;
    start = end + 1;
  }
  return out;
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
  let fresh: readonly ResponseAnnotation[] = annotations;
  if (current.length > 0) {
    const ids = new Set<string>();
    for (let i = 0; i < current.length; i += 1) ids.add(current[i]!.id);
    const filtered: ResponseAnnotation[] = [];
    for (let i = 0; i < annotations.length; i += 1) {
      const annotation = annotations[i]!;
      if (!ids.has(annotation.id)) filtered.push(annotation);
    }
    fresh = filtered;
  }
  const added = numberedAnnotations(fresh, session);
  if (!added.length) return;
  pendingSent.set(key, current.length > 0 ? [...current, ...added] : added);
  rememberSentAnnotations(added);
  emitPending();
}

/** Removes annotations from the pending sequence when an accepted send later fails. */
export function untrackSentAnnotations(session: string | undefined, annotations: readonly ResponseAnnotation[]) {
  if (!annotations.length) return;
  const key = sessionKey(session);
  const current = pendingSent.get(key);
  if (!current || current.length === 0) return;
  const ids = new Set<string>();
  for (let i = 0; i < annotations.length; i += 1) ids.add(annotations[i]!.id);
  const next: (ResponseAnnotation & { number: number })[] = [];
  for (let i = 0; i < current.length; i += 1) {
    const entry = current[i]!;
    if (!ids.has(entry.id)) next.push(entry);
  }
  if (next.length === current.length) return;
  if (next.length) pendingSent.set(key, next);
  else pendingSent.delete(key);
  emitPending();
}

/** Marks a cited annotation answered, removing it and any earlier uncited annotations before it from the running sequence. */
export function markAnnotationAnswered(index: number, id?: string) {
  const annotation = sentAnnotation(index, id);
  if (!annotation) return;
  let changed = false;
  for (const [key, current] of pendingSent) {
    const answered = current.find((item) => item.id === annotation.id);
    if (!answered) continue;
    // Prune both the cited annotation and any earlier uncited items in this session's sequence
    // so an uncited #1/#2 never pins every subsequent single annotation to #3 forever.
    const next = current.filter((item) => item.number > answered.number);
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
