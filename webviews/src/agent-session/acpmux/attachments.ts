/// Dropped files go to session storage and are linked from the prompt (composer/intakeFiles.ts).
/// Images go as a metadata-free ACP image block preview plus their original session path.
/// Older persisted drafts' document/text chips stay readable.
import { latin1Decoder, utf8FatalDecoder } from "../../ui/utf8";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { base64 } from "./composer/imageWork";
import type { localDraftShape, LocalDraftShape } from "./composer/draftMediaShape";
import type { DictationRecording } from "./dictationText";
import {
  decoded,
  keepThumb,
  localImagePreview,
  prepareImageOffThread,
  thumbnailOffThread,
  type previewForFile,
} from "./composer/imagePool";
import { liftInlineImages } from "./inlineImages";
import { pastedPlainText } from "./pasteText";
import { PASTE_FILE_CHARS, pastedTextBlocks } from "./pastedText";

import type { StringKey } from "./i18n";
import type { VideoInfo } from "./composer/videoAttachments";
import { videoFrameBlocks } from "./composer/videoPrompt";
import type { VideoTranscript } from "./composer/videoTranscript";

export type ComposerAttachment = {
  [localDraftShape]?: LocalDraftShape;
  [localImagePreview]?: ReturnType<typeof previewForFile>;
  id: string;
  /** `pasted`: a large paste kept as a chip (pastedText.ts); its `text` goes as its own text block. */
  kind: "image" | "text" | "document" | "link" | "audio" | "pasted";
  /** Placed in the draft by the composer: its INLINE_ATTACHMENT_MARK is in the text. */
  inline?: boolean;
  name: string;
  mimeType: string;
  size: number;
  /** Base64 bytes (image, PDF, audio) without the data: prefix. */
  data?: string;
  /** A text file's contents, or a pasted chip's text. */
  text?: string;
  /** PDF page count, when its catalog can be counted cheaply. */
  pageCount?: number;
  /** A shell mode command's chip (shell/shellRuns.ts): text is the run's output, filled when the prompt goes. */
  shellRun?: string;
  /** A link's local file or folder (Attach files or folders): the agent reads it there. */
  path?: string;
  /** A file the host saved for the agent because the composer could not attach it; its chip says it goes as a path. */
  saved?: boolean;
  /** The original image on the session's machine; inline bytes are a metadata-free preview. */
  originalPath?: string;
  originalName?: string;
  /** A video link's poster, length and key frames from the host (composer/videoAttachments.ts). */
  video?: VideoInfo;
  /**
   * A video link's tile aspect (width/height), read from its file header (composer/videoShape.ts).
   * Loading tile, chip and sent tile all use it, so the poster never resizes the box. Unset: the video's.
   */
  videoShape?: number;
  /** The video's speech as the host heard it (composer/videoTranscript.ts); the prompt's hidden context. */
  transcript?: VideoTranscript;
  /** The source app per the host (composer/attachmentSources.ts); none when unknown. */
  source?: AttachmentSource;
  /**
   * A browser pick's element crop (designSelection.ts), base64 without the data: prefix;
   * goes as an image block right after the chip's text.
   */
  shot?: { mimeType: string; data: string };
};

/// The app an attachment came from (AttachmentSource.swift): name ("Google Chrome"), bundle id for its icon, and a download's site host.
export type AttachmentSource = { name: string; bundleId?: string; site?: string };

const BUNDLE_ID = /^[A-Za-z0-9_-][A-Za-z0-9._-]*\.[A-Za-z0-9._-]+$/;
const SITE = /^[a-z0-9.-]+$/;

function codePointsExceed(text: string, max: number): boolean {
  if (text.length <= max) return false;
  let count = 0;
  for (let i = 0; i < text.length;) {
    const cp = text.codePointAt(i)!;
    i += cp > 0xffff ? 2 : 1;
    count += 1;
    if (count > max) return true;
  }
  return false;
}

/// A host- or acpmux-sent source, fields validated; undefined otherwise.
export function attachmentSource(value: unknown): AttachmentSource | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { name, bundleId, site } = value as Record<string, unknown>;
  if (typeof name !== "string") return undefined;
  const trimmed = name.trim();
  if (!trimmed || codePointsExceed(trimmed, 64)) return undefined;
  if (bundleId !== undefined && (typeof bundleId !== "string" || bundleId.length > 255 || !BUNDLE_ID.test(bundleId)))
    return undefined;
  if (site !== undefined && (typeof site !== "string" || site.length > 253 || !SITE.test(site))) return undefined;
  const out: AttachmentSource = { name: trimmed };
  if (bundleId !== undefined) out.bundleId = bundleId;
  if (site !== undefined) out.site = site;
  return out;
}

/// Page-made files that already know their source (a cmux capture): their chips show it.
const fileSources = new WeakMap<File, AttachmentSource>();

/// `file`, known to come from `source`.
export function withSource(file: File, source: AttachmentSource | undefined): File {
  if (source) fileSources.set(file, source);
  return file;
}

/// The source given to a page-made file (`withSource`).
export function sourceOfFile(file: File): AttachmentSource | undefined {
  return fileSources.get(file);
}

export type AttachmentError = {
  name: string;
  reason: "tooLarge" | "unsupported" | "imagesUnsupported";
};
/// A refusal carrying its file, so a caller can send it another way (a chat's upload).
export type RefusedFile = AttachmentError & { file: File; unreadable?: boolean };

export type PromptBlock =
  | { type: "text"; text: string; _meta?: { cmux: { pasted: true } } }
  | { type: "image"; mimeType: string; data: string; name?: string }
  | { type: "document"; mimeType: "application/pdf"; data: string; name?: string }
  | { type: "resource_link"; uri: string; name: string }
  | { type: "audio"; mimeType: string; data: string };

/** Replacement character the editor stores for one inline attachment. */
export const INLINE_ATTACHMENT_MARK = "\uFFFC";

/// The draft names each inline attachment by id between two marks: the editor's inline node
/// (composer/inlineNode.ts) writes it, reopened or relaunched drafts restore it, and the prompt uses it
/// (`placeInline`). The id is percent-encoded to letters, digits, `.`, `-`, `%`, so any id (UUID, copy `~`
/// suffix, `link:/path with spaces`) round-trips and markdown sees no syntax (`~`, `_`). Older drafts
/// wrote a bare UUID or `uuid~suffix`; those still read. A lone U+FFFC is the person's text.
export const INLINE_TOKEN = /\uFFFC([\w.~%-]+)\uFFFC/g;
const TOKEN_AT = /\uFFFC([\w.~%-]+)\uFFFC/y;

const encodeInlineId = (id: string) =>
  encodeURIComponent(id).replace(
    /[^A-Za-z0-9.%-]/g,
    (char) => `%${char.charCodeAt(0).toString(16).toUpperCase().padStart(2, "0")}`,
  );

/// A token's chip id; an id that does not decode (stray `%`) is taken as written.
export function decodeInlineId(raw: string): string {
  if (!raw.includes("%")) return raw;
  try {
    return decodeURIComponent(raw);
  } catch {
    return raw;
  }
}

export function inlineToken(id: string): string {
  return `${INLINE_ATTACHMENT_MARK}${encodeInlineId(id)}${INLINE_ATTACHMENT_MARK}`;
}

/// The person's own U+FFFC is written between two word joiners (MarkdownField.tsx) when their text
/// holds a token shape (U+FFFC, id, U+FFFC), so it never reads as an attachment place. Only the
/// editor's nodes write a bare token (review of #26667).
const WORD_JOINER = "\u2060";
const ESCAPED_MARK = `${WORD_JOINER}${INLINE_ATTACHMENT_MARK}${WORD_JOINER}`;
const TOKEN_SHAPED = /\uFFFC[\w.~%-]+\uFFFC/;

/// `text`, the person's own text, as the draft writes it (`ESCAPED_MARK`).
export function escapeTextMarks(text: string): string {
  if (!text.includes(INLINE_ATTACHMENT_MARK)) return text;
  // Their word joiner beside a U+FFFC is escaped too, so reading back is exact.
  const shaped =
    TOKEN_SHAPED.test(text) ||
    text.includes(`${WORD_JOINER}${INLINE_ATTACHMENT_MARK}`) ||
    text.includes(`${INLINE_ATTACHMENT_MARK}${WORD_JOINER}`);
  return shaped ? text.replaceAll(INLINE_ATTACHMENT_MARK, ESCAPED_MARK) : text;
}

/// The person's text from the draft (`escapeTextMarks`).
export const unescapeTextMarks = (text: string) =>
  text.includes(ESCAPED_MARK) ? text.replaceAll(ESCAPED_MARK, INLINE_ATTACHMENT_MARK) : text;

/// Id of a copy pasted beside attachment `id` (composer/inlineNode.ts): the whole id (even a path's `~`), then `~copy-` and eight hex digits.
export const inlineCopyId = (id: string) => `${id}~copy-${crypto.randomUUID().slice(0, 8)}`;

/// An older composer gave a UUID's copy `uuid~` and eight hex digits.
const LEGACY_COPY = /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(~[0-9a-f]{8})$/;

/// The id a copy was made from (the prior copy for a copy of a copy); undefined if `id` is no copy.
export function inlineCopyParent(id: string): string | undefined {
  const copy = /~copy-[0-9a-f]{8}$/.exec(id)?.[0] ?? LEGACY_COPY.exec(id)?.[1];
  return copy === undefined ? undefined : id.slice(0, id.length - copy.length);
}

/// Whether `id` is a known attachment id.
export type InlineKnownIds = (id: string) => boolean;

/// `dropped`: ids of attachments removed before sending (a recording the model cannot hear); their tokens go as nothing.
export type InlineReadOptions = { dropped?: InlineKnownIds };

/// Ids placed in `text`, in order, each once (first place). Read against `known` so a person's U+FFFC before a word and a place stays text, as `placeInline` reads it. With no ids every token-shaped run counts, and `mark a mark b mark` is ambiguous.
export function inlineTokenIds(text: string, known: InlineKnownIds = () => true): string[] {
  if (!text.includes(INLINE_ATTACHMENT_MARK)) return [];
  const runs = inlineRuns(text, known);
  const ids: string[] = [];
  for (let i = 0; i < runs.length; i += 1) {
    const run = runs[i]!;
    if (run.type === "token") ids.push(run.id);
  }
  return ids;
}

/// A token-shaped run (`inlineTokenSpans`): `known` means an attachment's id; `place` its first token; otherwise its attachment is gone or it is a repeat of one id.
export type InlineTokenSpan = { from: number; to: number; id: string; place: boolean; known: boolean };

const NONE_PLACED: ReadonlySet<string> = new Set();

/// Tokens in `text`, in order, read against `opens` (is a token of `id` a place, given ids placed before). Other U+FFFC is the person's text, including a mark opening a token-shaped run whose closing mark opens a known token, so their U+FFFC before a place never takes its opening mark. Tokens are told from text by ids alone, never by what was placed before. With no ids `mark a mark b mark` is ambiguous.
export function inlineTokenSpans(
  text: string,
  opens: (id: string, placed: ReadonlySet<string>) => boolean,
): InlineTokenSpan[] {
  const spans: InlineTokenSpan[] = [];
  if (!text.includes(INLINE_ATTACHMENT_MARK)) return spans;
  const placed = new Set<string>();
  const known = (id: string) => opens(id, NONE_PLACED);
  const tokenAt = (at: number) => {
    TOKEN_AT.lastIndex = at;
    const match = TOKEN_AT.exec(text);
    return match ? { id: decodeInlineId(match[1]!), end: at + match[0].length } : undefined;
  };
  const opensKnown = (at: number) => {
    const token = tokenAt(at);
    return token !== undefined && known(token.id);
  };
  for (let at = text.indexOf(INLINE_ATTACHMENT_MARK); at >= 0;) {
    const token = tokenAt(at);
    const isKnown = token !== undefined && known(token.id);
    if (token && (isKnown || !opensKnown(token.end - 1))) {
      const place = isKnown && opens(token.id, placed);
      spans.push({ from: at, to: token.end, id: token.id, place, known: isKnown });
      if (place) placed.add(token.id);
      at = text.indexOf(INLINE_ATTACHMENT_MARK, token.end);
    } else at = text.indexOf(INLINE_ATTACHMENT_MARK, at + 1);
  }
  return spans;
}

type InlineRun = { type: "text"; text: string } | { type: "token"; id: string };

/// `text` read against `known` (`inlineTokenSpans`): each known id's first token is its place; other U+FFFC is the person's text. A text placing an attachment by id is the composer's, so its other tokens are stale and go as nothing. A text placing none keeps token-shaped runs as the person's words unless `dropped` names the id.
function inlineRuns(text: string, known: InlineKnownIds, dropped?: InlineKnownIds): InlineRun[] {
  if (!text.includes(INLINE_ATTACHMENT_MARK)) return text ? [{ type: "text", text }] : [];
  // Removed ids still resolve shared delimiters but never become placements.
  const spans = inlineTokenSpans(text, (id, placed) => (known(id) || dropped?.(id) === true) && !placed.has(id));
  const composers = spans.some((span) => known(span.id));
  const runs: InlineRun[] = [];
  let words = "";
  let start = 0;
  for (const span of spans) {
    if (!span.known && !composers && !dropped?.(span.id)) continue;
    words += text.slice(start, span.from);
    start = span.to;
    if (!span.place || !known(span.id)) continue;
    if (words) runs.push({ type: "text", text: words });
    words = "";
    runs.push({ type: "token", id: span.id });
  }
  words += text.slice(start);
  if (words) runs.push({ type: "text", text: words });
  return runs;
}

const idsOf = (attachments: readonly { id: string }[]): InlineKnownIds => {
  const ids = new Set<string>();
  for (let i = 0; i < attachments.length; i += 1) ids.add(attachments[i]!.id);
  return (id) => ids.has(id);
};

const placesSome = (runs: readonly InlineRun[]) => {
  for (let i = 0; i < runs.length; i += 1) if (runs[i]!.type === "token") return true;
  return false;
};

const wordsOf = (runs: readonly InlineRun[]) => {
  let out = "";
  for (let i = 0; i < runs.length; i += 1) {
    const run = runs[i]!;
    if (run.type === "text") out += run.text;
  }
  return out;
};

/// Whether `input` places any of `chips` by id (`inlineToken`).
const placesById = (input: string, chips: readonly ComposerAttachment[]) =>
  input.includes(INLINE_ATTACHMENT_MARK) && placesSome(inlineRuns(input, idsOf(chips)));

/// Whether an older composer wrote `input`: one bare mark per `inline` attachment, in order.
const legacyMarks = (input: string, chips: readonly ComposerAttachment[]) => {
  let inline = 0;
  for (let i = 0; i < chips.length; i += 1) if (chips[i]!.inline) inline += 1;
  if (!inline) return false;
  let marks = 0;
  let at = input.indexOf(INLINE_ATTACHMENT_MARK);
  while (at >= 0) {
    marks += 1;
    if (marks > inline) return false;
    at = input.indexOf(INLINE_ATTACHMENT_MARK, at + INLINE_ATTACHMENT_MARK.length);
  }
  return marks === inline;
};

/** Whether `input` places some of `chips`: by id (`inlineToken`) or, older style, one bare mark per `inline` attachment. Otherwise U+FFFC is the person's text, kept as written. */
export function hasInlineMarks(input: string, chips: readonly ComposerAttachment[]): boolean {
  return placesById(input, chips) || legacyMarks(input, chips);
}

/// The draft as it goes: placed attachments keep their id token (the person's U+FFFC stays text), first in text order and `inline`, then the strip's. Stale or repeated tokens, and ones `options.dropped` names, go as nothing (`inlineRuns`).
export function placeInline(
  text: string,
  attachments: readonly ComposerAttachment[],
  options: InlineReadOptions = {},
): { text: string; attachments: ComposerAttachment[] } {
  const byId = new Map<string, ComposerAttachment>();
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    byId.set(attachment.id, attachment);
  }
  const placedSet = new Set<ComposerAttachment>();
  const ordered: ComposerAttachment[] = [];
  let out = "";
  const runs = inlineRuns(text, (id) => byId.has(id), options.dropped);
  for (let i = 0; i < runs.length; i += 1) {
    const run = runs[i]!;
    if (run.type === "text") {
      out += run.text;
    } else {
      const attachment = byId.get(run.id)!;
      placedSet.add(attachment);
      ordered.push({ ...attachment, inline: true });
      out += inlineToken(run.id);
    }
  }
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    if (placedSet.has(attachment)) continue;
    const { inline: _, ...stripped } = attachment;
    ordered.push(stripped);
  }
  return { text: out, attachments: ordered };
}

/// `attachments` with the placed ones (`ids`, text order, first place) reordered into the slots they held, so the strip matches the prompt. Same array if already so.
export function orderedByMarks<T extends { id: string }>(attachments: readonly T[], ids: readonly string[]): T[] {
  const rank = new Map<string, number>();
  for (let i = 0; i < ids.length; i += 1) {
    const id = ids[i]!;
    if (!rank.has(id)) rank.set(id, rank.size);
  }
  const slots: number[] = [];
  const inOrder: T[] = [];
  for (let index = 0; index < attachments.length; index += 1) {
    const attachment = attachments[index]!;
    if (rank.has(attachment.id)) {
      slots.push(index);
      inOrder.push(attachment);
    }
  }
  if (slots.length < 2) return attachments as T[];
  inOrder.sort((a, b) => rank.get(a.id)! - rank.get(b.id)!);
  let alreadyOrdered = true;
  for (let i = 0; i < slots.length; i += 1) {
    if (inOrder[i] !== attachments[slots[i]!]) {
      alreadyOrdered = false;
      break;
    }
  }
  if (alreadyOrdered) return attachments as T[];
  const next = attachments.slice();
  for (let i = 0; i < slots.length; i += 1) next[slots[i]!] = inOrder[i]!;
  return next;
}

/// A prompt returning to the composer (Edit, failed send, queued prompt) in its sent shape (`placeInline`), its attachments losing `inline`. A by-id prompt returns as is, so binding twice changes nothing. An older prompt with one bare mark per `inline` attachment gets each token. Unmatched marks stay the person's text.
export function bindMarks(
  text: string,
  attachments: readonly ComposerAttachment[],
): { text: string; attachments: ComposerAttachment[] } {
  const own = attachments.map(({ inline: _, ...attachment }) => attachment);
  if (placesById(text, attachments) || !legacyMarks(text, attachments)) return { text, attachments: own };
  const placed = attachments.filter((attachment) => attachment.inline);
  let next = 0;
  return { text: text.replaceAll(INLINE_ATTACHMENT_MARK, () => inlineToken(placed[next++]!.id)), attachments: own };
}

/// `text` without attachment places, for hosts keeping text but not attachments (a new chat's `chat.unsentDraft`). Read against `known` like `placeInline`: the person's U+FFFC stays, and text placing none is theirs. With no ids every token-shaped run goes.
export function withoutInlineTokens(text: string, known: InlineKnownIds = () => true): string {
  return text.includes(INLINE_ATTACHMENT_MARK) ? wordsOf(inlineRuns(text, known)) : text;
}

/// `strip`: an attachment left in the strip, going after the text.
export type OrderedDraftPart =
  | { type: "text"; text: string }
  | { type: "attachment"; attachment: ComposerAttachment; strip?: true };

/** Anthropic's per-image limit; a larger preview is scaled down (composer/imageWork.ts). */
export const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
export { IMAGE_BUDGET_BYTES, MAX_IMAGE_SIDE, base64 } from "./composer/imageWork";
/** Max PDF bytes to go as a document block: its base64 (13.4 MiB) stays under acpmux's 31 MiB message bound (#23247), below the app's 32 MiB frame, leaving room for the prompt; same cap as ssh peer files (`_acpmux/file_put`). Larger PDFs go as a link (intakeFiles.ts). */
export const MAX_DOCUMENT_BYTES = 10 * 1024 * 1024;
/** A text file this large is already a lot of prompt. */
export const MAX_TEXT_BYTES = 256 * 1024;
const IMAGE_TYPES = new Set(["image/png", "image/jpeg", "image/gif", "image/webp"]);
const IMAGE_NAME = /\.(png|jpe?g|gif|webp)$/i;
/// Pictures models reject as-is (HEIC, TIFF, BMP, AVIF) but the engine can decode go as PNG or JPEG; undecodable ones go as files.
const CONVERTIBLE_TYPES = new Set(["image/heic", "image/heif", "image/tiff", "image/bmp", "image/avif"]);
const CONVERTIBLE_NAME = /\.(heic|heif|tiff?|bmp|avif)$/i;

/// Whether `file` is attached as an image (as is or converted), by type or name alone: its chip before bytes are read.
export function isImageFile(file: Pick<File, "name" | "type">): boolean {
  return (
    IMAGE_TYPES.has(file.type) ||
    CONVERTIBLE_TYPES.has(file.type) ||
    (!file.type && (IMAGE_NAME.test(file.name) || CONVERTIBLE_NAME.test(file.name)))
  );
}

function isPdf(file: File): boolean {
  return file.type === "application/pdf" || /\.pdf$/i.test(file.name);
}

/// Reads a batch of files for the composer; per-file size and type rules apply.
export async function readAttachments(
  files: File[],
  allowImages: boolean,
): Promise<{ attachments: ComposerAttachment[]; errors: RefusedFile[] }> {
  const attachments: ComposerAttachment[] = [];
  const errors: RefusedFile[] = [];
  for (const file of files) {
    // A dropped folder is a File with unreadable bytes.
    const result = await readAttachment(file, allowImages).catch((): RefusedFile => ({
      name: file.name,
      reason: "unsupported",
      file,
      unreadable: true,
    }));
    if ("reason" in result) errors.push({ ...result, file });
    else attachments.push(result);
  }
  return { attachments, errors };
}

export async function readAttachment(
  file: File,
  allowImages: boolean,
  id: string = crypto.randomUUID(),
): Promise<ComposerAttachment | AttachmentError> {
  const name = file.name || "file";
  if (isPdf(file)) {
    if (file.size > MAX_DOCUMENT_BYTES) return { name, reason: "tooLarge" };
    const bytes = new Uint8Array(await file.arrayBuffer());
    return {
      id,
      kind: "document",
      name,
      mimeType: "application/pdf",
      size: file.size,
      data: base64(bytes),
      pageCount: pdfPageCount(bytes),
    };
  }
  if (IMAGE_TYPES.has(file.type) || (!file.type && IMAGE_NAME.test(name))) {
    if (!allowImages) return { name, reason: "imagesUnsupported" };
    // An undecodable picture goes as a file.
    return (await imageChip(file, id, name)) ?? { name, reason: "unsupported" };
  }
  if (CONVERTIBLE_TYPES.has(file.type) || (!file.type && CONVERTIBLE_NAME.test(name))) {
    if (!allowImages) return { name, reason: "imagesUnsupported" };
    return (await imageChip(file, id, name)) ?? { name, reason: "unsupported" };
  }
  if (file.size > MAX_TEXT_BYTES) return { name, reason: "tooLarge" };
  const text = decodeText(new Uint8Array(await file.arrayBuffer()));
  if (text === undefined) return { name, reason: "unsupported" };
  return { id, kind: "text", name, mimeType: file.type || "text/plain", size: file.size, text };
}

/// An image's chip: metadata-free preview made off the main thread (composer/imagePool.ts), thumbnail kept. Undefined if undecodable.
async function imageChip(file: File, id: string, name: string): Promise<ComposerAttachment | undefined> {
  const prepared = await prepareImageOffThread(file);
  if (!prepared) return undefined;
  if (prepared.thumb) {
    keepThumb(id, prepared.thumb);
    // Decoded before the chip draws, so it replaces the loading tile with its picture from the first frame (Leo, 2026-11-11: "this 3 stage attachment thing is still there").
    await decoded(prepared.thumb.url);
  }
  let padding = 0;
  for (let i = prepared.data.length - 1; i >= 0 && prepared.data.charCodeAt(i) === 61; i -= 1) padding += 1;
  return {
    id,
    kind: "image",
    name: name.replace(IMAGE_EXT_RE, prepared.mimeType === "image/jpeg" ? ".jpg" : ".png"),
    mimeType: prepared.mimeType,
    size: Math.floor((prepared.data.length * 3) / 4) - padding,
    data: prepared.data,
  };
}

/// UTF-8 text without NUL bytes, else undefined (binary).
export function decodeText(bytes: Uint8Array): string | undefined {
  try {
    const text = utf8FatalDecoder.decode(bytes);
    return text.includes("\u0000") ? undefined : text;
  } catch {
    return undefined;
  }
}

/// Thumbnail of a staged image (composer/imageWork.ts) made off the main thread; undefined if undecodable, then the chip draws the image.
export const thumbnail = thumbnailOffThread;

/// Prompt text with each text file appended as a fenced block under its name; tokens read as `orderedDraftParts` does.
export function promptText(text: string, attachments: ComposerAttachment[], options: InlineReadOptions = {}): string {
  const runs = inlineRuns(text, idsOf(attachments), options.dropped);
  const visibleText = unescapeTextMarks(
    !placesSome(runs) && legacyMarks(text, attachments) ? text.replaceAll(INLINE_ATTACHMENT_MARK, "") : wordsOf(runs),
  );
  const parts: string[] = [];
  if (visibleText) parts.push(visibleText);
  let notes: string[] | undefined;
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    if (attachment.kind === "text") {
      const body = attachment.text ?? "";
      const fence = "`".repeat(Math.max(3, longestBacktickRun(body) + 1));
      parts.push(
        `${attachment.name}\n${fence}${fenceLanguage(attachment.name)}\n${body}${body.endsWith("\n") ? "" : "\n"}${fence}`,
      );
    } else if (attachment.kind === "link" && attachment.mimeType) {
      if (!notes) notes = [];
      // l10n-allow: agent text, not UI.
      notes.push(
        `Attached file: ${attachment.name} (${attachment.mimeType}, ${attachment.size} bytes). Read the linked file with your tools.`,
      );
    }
  }
  if (notes) {
    for (let i = 0; i < notes.length; i += 1) parts.push(notes[i]!);
  }
  return parts.join("\n\n");
}

/// The line `promptText` adds for a linked file: the agent's words, not the person's.
const ATTACHED_FILE_NOTE = /^Attached file: .+ \([^\s(),]+, \d+ bytes\)\. Read the linked file with your tools\.$/;

/// `text` minus the notes `promptText` added; bubble, Copy and editor show what the person typed.
export function withoutAttachedFileNotes(text: string): string {
  if (!text.includes("Attached file: ")) return text;
  let kept: string[] | undefined;
  let start = 0;
  let lineIndex = 0;
  while (start <= text.length) {
    const nl = text.indexOf("\n", start);
    const end = nl === -1 ? text.length : nl;
    const line = text.slice(start, end);
    if (ATTACHED_FILE_NOTE.test(line)) {
      if (!kept) {
        kept = [];
        if (lineIndex > 0) {
          let prev = 0;
          for (let k = 0; k < lineIndex; k += 1) {
            const pEnd = text.indexOf("\n", prev);
            kept.push(text.slice(prev, pEnd));
            prev = pEnd + 1;
          }
        }
      }
    } else if (kept) {
      kept.push(line);
    }
    if (nl === -1) break;
    start = nl + 1;
    lineIndex += 1;
  }
  if (!kept) return text;
  return kept.join("\n").replace(MULTI_NEWLINE_RE, "\n\n").replace(EDGE_NEWLINES_RE, "");
}

/// ACP prompt blocks: the text (with text files) first, then each pasted text (pastedText.ts), then
/// each image, PDF, recording and file or folder link.
/// A `data:` image written into the text goes as an image block, never as text (inlineImages.ts).
/** The editor's ordered runs: each attachment at its token, by id (`placeInline`), or at its bare
 * mark as an older composer wrote it; the person's own U+FFFC stays text, and a stale token (or one
 * of an attachment `options.dropped` names) goes as nothing (`inlineRuns`). Attachments not placed
 * go after the text, in their order. */
export function orderedDraftParts(
  input: string,
  chips: readonly ComposerAttachment[],
  options: InlineReadOptions = {},
): OrderedDraftPart[] {
  const byId = new Map<string, ComposerAttachment>();
  for (let i = 0; i < chips.length; i += 1) {
    const attachment = chips[i]!;
    byId.set(attachment.id, attachment);
  }
  const runs = inlineRuns(input, (id) => byId.has(id), options.dropped);
  if (placesSome(runs)) {
    const placed = new Set<string>();
    const parts: OrderedDraftPart[] = [];
    for (let i = 0; i < runs.length; i += 1) {
      const run = runs[i]!;
      if (run.type === "text") {
        parts.push({ type: "text", text: unescapeTextMarks(run.text) });
      } else {
        placed.add(run.id);
        parts.push({ type: "attachment", attachment: byId.get(run.id)! });
      }
    }
    for (let i = 0; i < chips.length; i += 1) {
      const attachment = chips[i]!;
      if (!placed.has(attachment.id)) parts.push({ type: "attachment", attachment, strip: true });
    }
    return parts;
  }
  if (!legacyMarks(input, chips)) {
    const words = unescapeTextMarks(wordsOf(runs));
    const parts: OrderedDraftPart[] = [];
    if (words) parts.push({ type: "text", text: words });
    for (let i = 0; i < chips.length; i += 1) parts.push({ type: "attachment", attachment: chips[i]! });
    return parts;
  }
  const parts: OrderedDraftPart[] = [];
  const inline = chips.filter((attachment) => attachment.inline);
  let start = 0;
  let next = 0;
  for (let at = input.indexOf(INLINE_ATTACHMENT_MARK); at >= 0; at = input.indexOf(INLINE_ATTACHMENT_MARK, at + 1)) {
    const text = input.slice(start, at);
    if (text) parts.push({ type: "text", text });
    const attachment = inline[next++];
    if (attachment) parts.push({ type: "attachment", attachment });
    start = at + INLINE_ATTACHMENT_MARK.length;
  }
  const tail = input.slice(start);
  if (tail) parts.push({ type: "text", text: tail });
  // Strip attachments (not placed) follow the text, in order.
  for (const attachment of chips) if (!attachment.inline) parts.push({ type: "attachment", attachment, strip: true });
  return parts;
}

/// A browser pick's crop as the image block after its text (designSelection.ts); none otherwise.
function shotBlocks(attachment: ComposerAttachment): PromptBlock[] {
  const shot = attachment.kind === "text" ? attachment.shot : undefined;
  return shot ? [{ type: "image", mimeType: shot.mimeType, data: shot.data, name: `${attachment.name}.png` }] : [];
}

export function attachmentBlocks(attachment: ComposerAttachment): PromptBlock[] {
  const blocks: PromptBlock[] = shotBlocks(attachment);
  if (attachment.kind === "image" && attachment.data)
    blocks.push({ type: "image", mimeType: attachment.mimeType, data: attachment.data, name: attachment.name });
  else if (attachment.kind === "document" && attachment.data)
    blocks.push({ type: "document", mimeType: "application/pdf", data: attachment.data, name: attachment.name });
  else if (attachment.kind === "audio" && attachment.data)
    blocks.push({ type: "audio", mimeType: attachment.mimeType, data: attachment.data });
  else if (attachment.kind === "link" && attachment.path)
    // A video's frames note and frames follow its link (composer/videoPrompt.ts).
    blocks.push(
      { type: "resource_link", uri: fileUri(attachment.path), name: attachment.name },
      ...videoFrameBlocks(attachment),
    );
  if (attachment.kind === "image" && attachment.originalPath)
    blocks.push({
      type: "resource_link",
      uri: fileUri(attachment.originalPath),
      name: attachment.originalName ?? attachment.name,
    });
  return blocks;
}

/** ACP content in editor order. Unmarked legacy drafts keep their old shape. */
export function promptBlocks(
  input: string,
  chips: ComposerAttachment[],
  options: InlineReadOptions = {},
): PromptBlock[] {
  const { text, attachments } = liftInlineImages(input, chips);
  const runs = inlineRuns(text, idsOf(attachments), options.dropped);
  if (!placesSome(runs) && !legacyMarks(text, attachments)) {
    const blocks: PromptBlock[] = [];
    const body = promptText(text, attachments, options);
    if (body) blocks.push({ type: "text", text: body });
    blocks.push(...pastedTextBlocks(attachments));
    for (const attachment of attachments) blocks.push(...attachmentBlocks(attachment));
    return blocks;
  }
  const blocks: PromptBlock[] = [];
  for (const part of orderedDraftParts(text, attachments, options)) {
    if (part.type === "text") {
      if (part.text) blocks.push({ type: "text", text: part.text });
      continue;
    }
    if (part.attachment.kind === "text") {
      const body = promptText("", [part.attachment]);
      if (body) blocks.push({ type: "text", text: body });
      blocks.push(...shotBlocks(part.attachment));
    } else if (part.attachment.kind === "pasted" && part.attachment.text) {
      blocks.push({ type: "text", text: part.attachment.text, _meta: { cmux: { pasted: true } } });
    } else blocks.push(...attachmentBlocks(part.attachment));
  }
  return blocks;
}

/// A local file or folder a link chip names (``linkAttachment``).
export type LinkItem = { path: string; folder: boolean };
/// The host's paths per dropped file, by index; none for a file it named no path for.
export type KnownPaths = readonly (LinkItem | undefined)[] & { dropId?: string };

/// How files came from the person's gesture, for the host's record (`chat.attach.dropped`): `drop`, `paste`, `choose` (file input, + > Attach files; linked in place like a drop on this Mac), or `external` (another app sent them: Send to cmux Chat service, image opened with cmux; composer/externalAttach.ts).
export type DroppedKind = "drop" | "paste" | "choose" | "external";
/// The gesture whose source the host is asked for (`chat.attach.source`).
export type SourceKind = DroppedKind;

/// The host's `{items: [{path, folder}]}` answer (`chat.attach.choose`, `chat.attach.dropped`), in
/// order: absolute paths only, a folder only when the host says so.
export function linkItems(value: unknown): LinkItem[] {
  const items = (value as { items?: unknown } | null | undefined)?.items;
  if (!Array.isArray(items)) return [];
  const out: LinkItem[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const { path, folder } = (items[i] ?? {}) as { path?: unknown; folder?: unknown };
    if (typeof path === "string" && path.startsWith("/")) out.push({ path, folder: folder === true });
  }
  return out;
}

/// A link chip for a file or folder on this computer (chosen in the host's panel, `chat.attach.choose`,
/// or dropped or pasted): named by its last component, a folder's with a trailing slash.
export function linkAttachment(path: string, folder: boolean): ComposerAttachment {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  const trimmed = end === 0 ? "/" : end === path.length ? path : path.slice(0, end);
  const name = trimmed.slice(trimmed.lastIndexOf("/") + 1) || trimmed;
  return {
    id: `link:${trimmed}`,
    kind: "link",
    name: folder ? `${name}/` : name,
    mimeType: "",
    size: 0,
    path: trimmed,
  };
}

/// A link chip for a file the composer could not attach, saved by the chat's host at `path`
/// (`chat.upload`): named as the person's file was, sent as a resource_link.
export function savedAttachment(path: string, name: string): ComposerAttachment {
  const link = linkAttachment(path, false);
  return { ...link, name: name || link.name, saved: true };
}

/// `file://` and the path, each segment percent-encoded.
function fileUri(path: string): string {
  let out = "file://";
  let start = 0;
  while (start <= path.length) {
    const slash = path.indexOf("/", start);
    if (slash === -1) {
      out += encodeURIComponent(path.slice(start));
      break;
    }
    out += encodeURIComponent(path.slice(start, slash)) + "/";
    start = slash + 1;
  }
  return out;
}

/// Whether a session takes voice input through its picked model: the harness advertises ACP
/// `promptCapabilities.audio` and, when its model options name input modalities
/// (`_meta.inputModalities`, cmux-codex-acp), the picked model lists `audio`. A harness naming no
/// modalities is taken at its word. A Codex model that cannot hear would only report the recording unreadable.
export function takesAudio(promptCapabilities: unknown, configOptions: unknown): boolean {
  if ((promptCapabilities as { audio?: unknown } | undefined)?.audio !== true) return false;
  const model = Array.isArray(configOptions)
    ? (configOptions as { category?: unknown; currentValue?: unknown; options?: unknown }[]).find(
        (option) => option?.category === "model",
      )
    : undefined;
  const options = Array.isArray(model?.options)
    ? (model.options as { value?: unknown; _meta?: { inputModalities?: unknown } }[])
    : [];
  if (!options.some((option) => Array.isArray(option?._meta?.inputModalities))) return true;
  const modalities = options.find((option) => option?.value === model?.currentValue)?._meta?.inputModalities;
  return Array.isArray(modalities) && modalities.includes("audio");
}

/// The largest recording a prompt carries. The host already caps audio at two minutes (3.84 MB of
/// 16 kHz PCM); this backs that up, since a bigger clip is one huge JSON line the model's API refuses.
export const MAX_AUDIO_BYTES = 4 * 1024 * 1024;

/// A dictation recording as a chip, for a harness with `promptCapabilities.audio`: it goes beside
/// the transcript. Undefined past `MAX_AUDIO_BYTES`.
export function audioAttachment(
  audio: { mimeType: string; data: string },
  name: string,
): ComposerAttachment | undefined {
  const padding = audio.data.endsWith("==") ? 2 : audio.data.endsWith("=") ? 1 : 0;
  const size = Math.floor((audio.data.length * 3) / 4) - padding;
  if (size > MAX_AUDIO_BYTES) return undefined;
  return {
    id: crypto.randomUUID(),
    kind: "audio",
    name,
    mimeType: audio.mimeType,
    size,
    data: audio.data,
  };
}

/// A finished recording for the composer. One that fits a prompt goes as an audio block; a longer
/// one goes as the saved WAV on this Mac (`local`). Undefined for a chat on another computer, which
/// cannot open that file (see `remoteRecordingAttachment`).
export function recordingAttachment(
  audio: DictationRecording,
  name: string,
  local: boolean,
): ComposerAttachment | undefined {
  if (audio.path)
    return local ? { ...savedAttachment(audio.path, `${name}.wav`), size: audio.byteCount ?? 0 } : undefined;
  return audio.data ? audioAttachment({ mimeType: audio.mimeType, data: audio.data }, name) : undefined;
}

/// A long recording for a chat on another computer (ssh peer, Cloud chat): the host sends its WAV
/// from its own disk to that machine (`dictation.recording.upload`, only for a recording the host gave
/// this page), and the chip links the copy. The page never reads the bytes. Undefined when the host
/// could not send it: the composer's pending chip (Composer.tsx `attachLater`) then fails with Retry,
/// and a prompt sent meanwhile waits until Retry succeeds or × removes it.
export async function remoteRecordingAttachment(
  audio: DictationRecording,
  name: string,
  call: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): Promise<ComposerAttachment | undefined> {
  if (!audio.path) return undefined;
  try {
    const path = ((await call("dictation.recording.upload", { path: audio.path })) as { path?: unknown } | null)?.path;
    if (typeof path !== "string" || !path.startsWith("/")) return undefined;
    return { ...savedAttachment(path, `${name}.wav`), size: audio.byteCount ?? 0 };
  } catch {
    return undefined;
  }
}

/// The notice for a recording that goes no further than its transcript: the host left it out
/// (`DictationUpdate.audioOmitted`), `audioAttachment` refused it past `MAX_AUDIO_BYTES`, its file
/// stays on this Mac for a chat running elsewhere, or the host could not save it (`writeFailed`).
export function recordingLeftOutNotice(
  reason: "tooLong" | "tooLarge" | "narrowband" | "elsewhere" | "writeFailed",
): StringKey {
  if (reason === "elsewhere") return "dictation.recordingElsewhere";
  if (reason === "writeFailed") return "dictation.recordingNotSaved";
  return reason === "narrowband" ? "dictation.recordingNarrowband" : "dictation.recordingTooLong";
}

/** Counts PDF page objects without parsing or rendering. */
const PDF_PAGE_RE = /\/Type\s*\/Page(?:\s|\/|>)/g;

function pdfPageCount(bytes: Uint8Array): number | undefined {
  try {
    const source = latin1Decoder.decode(bytes);
    let count = 0;
    for (const _ of source.matchAll(PDF_PAGE_RE)) count += 1;
    return count > 0 ? count : undefined;
  } catch {
    return undefined;
  }
}

const IMAGE_EXT_RE = /(\.[^./]*)?$/;
const MULTI_NEWLINE_RE = /\n{3,}/g;
const EDGE_NEWLINES_RE = /^\n+|\n+$/g;
const FENCE_LANG_RE = /^[a-z0-9+#-]{1,12}$/;
const HTML_IMG_PRESENCE_RE = /<img[\s>]/i;
const HTML_IMG_TAG_RE = /<img\b[^<>]*>/gi;
const HTML_IMG_SRC_RE = /\ssrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))/i;
const DATA_IMAGE_BASE64_RE = /^data:(image\/[a-z0-9.+-]+)(?:;[^,;]+)*;base64,([a-z0-9+/=\s]+)$/i;
const BASE64_WHITESPACE_RE = /\s+/g;

function longestBacktickRun(text: string): number {
  let longest = 0;
  let run = 0;
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) === 96) {
      run += 1;
      if (run > longest) longest = run;
    } else {
      run = 0;
    }
  }
  return longest;
}

function fenceLanguage(name: string): string {
  const dot = name.lastIndexOf(".");
  const extension = dot > 0 ? name.slice(dot + 1).toLowerCase() : "";
  return FENCE_LANG_RE.test(extension) ? extension : "";
}

/// The files in a drop or paste.
export function filesFrom(transfer: DataTransfer | null): File[] {
  if (!transfer) return [];
  if (transfer.files.length > 0) {
    const files: File[] = [];
    for (let i = 0; i < transfer.files.length; i += 1) files.push(transfer.files[i]!);
    return files;
  }
  const items = transfer.items;
  if (!items || items.length === 0) return [];
  const files: File[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    if (item.kind !== "file" || typeof item.getAsFile !== "function") continue;
    const file = item.getAsFile();
    if (file) files.push(file);
  }
  return files;
}

/// How long a gesture's chips wait for its twins' bytes (filesOnce): one frame.
const TWIN_READ_MS = 16;

/// A paste's or drop's files with each set of bytes once. A screenshot tool copying both the file and
/// its picture gave WebKit one image twice: two chips, uploads and images (Leo, 2026-11-06: "Why am I
/// seeing that, like the app is trying to attach doubled up screenshots?"). Only same-type, same-size
/// images are compared and read; other files with equal bytes (empty `__init__.py` and `py.typed`) are
/// meant, and a drop's paths match its files by count. Other gestures answer in their own task, and a
/// read past a frame keeps every file.
export function filesOnce(files: File[], wait = TWIN_READ_MS): File[] | Promise<File[]> {
  const groups = new Map<string, number[]>();
  for (let index = 0; index < files.length; index += 1) {
    const file = files[index]!;
    if (!file.type.startsWith("image/")) continue;
    const key = `${file.type}\n${file.size}`;
    const list = groups.get(key);
    if (list) list.push(index);
    else groups.set(key, [index]);
  }
  const twins: number[][] = [];
  for (const group of groups.values()) {
    if (group.length > 1) twins.push(group);
  }
  if (!twins.length) return files;
  const read = (index: number) => files[index]!.arrayBuffer().then((buffer) => new Uint8Array(buffer));
  const once = Promise.all(twins.map((group) => Promise.all(group.map(read)))).then(
    (bytes) => {
      const dropped = new Set<number>();
      for (let at = 0; at < twins.length; at += 1) {
        const group = twins[at]!;
        const groupBytes = bytes[at]!;
        for (let member = 1; member < group.length; member += 1) {
          const current = groupBytes[member]!;
          for (let earlier = 0; earlier < member; earlier += 1) {
            if (sameBytes(groupBytes[earlier]!, current)) {
              dropped.add(group[member]!);
              break;
            }
          }
        }
      }
      return files.filter((_, index) => !dropped.has(index));
    },
    // An unreadable file is the reader's to refuse: none is dropped here.
    () => files,
  );
  let timer: ReturnType<typeof setTimeout> | undefined;
  const late = new Promise<File[]>((resolve) => (timer = setTimeout(() => resolve(files), wait)));
  return Promise.race([once, late]).finally(() => clearTimeout(timer));
}

function sameBytes(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) return false;
  for (let index = 0; index < a.length; index++) if (a[index] !== b[index]) return false;
  return true;
}

/// Whether a paste of files carries no text but their own names: a file manager also puts each name
/// (or path, or file: URL list) on the clipboard as text, which must not become a prompt. Matches the
/// Home channel's composer (home-channels/Composer.tsx). Text withheld for the files but kept in the
/// HTML (text copied with an image, issue 59851) is the person's own.
export function pasteIsOnlyFileNames(transfer: DataTransfer): boolean {
  if (transfer.files.length === 0) return false;
  const text = transfer.getData("text/plain");
  if (!text) return !pastedPlainText(transfer).trim();
  for (let i = 0; i < transfer.types.length; i += 1) {
    if (transfer.types[i] === "text/uri-list") return true;
  }
  for (let i = 0; i < transfer.files.length; i += 1) {
    if (text.includes(transfer.files[i]!.name)) return true;
  }
  return false;
}

/// Smaller is a spacer or icon, not a copied image.
const MIN_HTML_IMAGE_BYTES = 256;

/// The `data:` images of pasted HTML (copied from a page or transcript, no file on the clipboard) as
/// files to attach, never markup. Only types an agent takes, nothing spacer-sized.
export function htmlImageFiles(html: string): File[] {
  if (!html || !HTML_IMG_PRESENCE_RE.test(html)) return [];
  const files: File[] = [];
  HTML_IMG_TAG_RE.lastIndex = 0;
  let tagMatch: RegExpExecArray | null;
  while ((tagMatch = HTML_IMG_TAG_RE.exec(html)) !== null) {
    const source = HTML_IMG_SRC_RE.exec(tagMatch[0]);
    const uri = DATA_IMAGE_BASE64_RE.exec((source?.[1] ?? source?.[2] ?? source?.[3] ?? "").trim());
    const file = uri && imageFile(uri[1]!.toLowerCase(), uri[2]!);
    if (file) files.push(file);
  }
  return files;
}

/// The markdown `data:` images of pasted text (a prompt copied from a sent bubble) as files to
/// attach; `text` is what the field gets instead.
export function textImageFiles(plain: string): { text: string; files: File[] } {
  // Text past a prompt's size goes as a file whole (pastedChips.ts): scanning 100 MB for images held
  // the paste's task 24 ms (about 70 ms on CI).
  if (plain.length > PASTE_FILE_CHARS) return { text: plain, files: [] };
  const lifted = liftInlineImages(plain);
  if (!lifted.attachments.length) return { text: plain, files: [] };
  // An image written into a prompt was meant: no size floor.
  const files: File[] = [];
  for (let i = 0; i < lifted.attachments.length; i += 1) {
    const chip = lifted.attachments[i]!;
    const file = imageFile(chip.mimeType, chip.data ?? "", 1);
    if (file) files.push(file);
  }
  return { text: lifted.text, files };
}

/// The images a paste carries other than as files (HTML `<img>`s, else the plain text's), plus the
/// plain text without its markdown images when it had any.
export function pastedImageFiles(transfer: DataTransfer | null): { text?: string; files: File[] } {
  const plain = transfer?.getData("text/plain") ?? "";
  const fromText = textImageFiles(plain);
  const text = fromText.text === plain ? undefined : fromText.text;
  const html = htmlImageFiles(transfer?.getData("text/html") ?? "");
  return { text, files: html.length ? html : fromText.files };
}

/// A file of base64 `data` of an image type an agent takes; none for another type, non-base64 data,
/// or fewer than `minimum` bytes.
function imageFile(mimeType: string, data: string, minimum = MIN_HTML_IMAGE_BYTES): File | undefined {
  if (!IMAGE_TYPES.has(mimeType)) return undefined;
  try {
    const binary = atob(data.replace(BASE64_WHITESPACE_RE, ""));
    if (binary.length < minimum) return undefined;
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i += 1) bytes[i] = binary.charCodeAt(i);
    return new File([bytes], `image.${mimeType === "image/jpeg" ? "jpg" : mimeType.slice(6)}`, {
      type: mimeType,
    });
  } catch {
    // Not base64 after all: nothing to attach.
    return undefined;
  }
}

export function dragHasFiles(transfer: DataTransfer | null): boolean {
  if (!transfer) return false;
  const types = transfer.types;
  for (let i = 0; i < types.length; i += 1) {
    if (types[i] === "Files") return true;
  }
  return false;
}

/// How often installFileDropLifecycle checks that a drag still sends dragovers.
export const STALE_DRAG_CHECK_MS = 1000;

/** Installs the document-level file-drop contract for the composer. `onActiveChange` gets the drag
 *  event that changed it (none on reset), so the drop overlay (composer/dropOverlayState.ts) can read
 *  the drag and refuse it (`dropEffect`). */
export function installFileDropLifecycle(
  onDrop: (files: File[]) => void,
  onActiveChange: (active: boolean, event?: DragEvent) => void,
  target: Document = document,
  view: Window = window,
): () => void {
  let depth = 0;
  // A drag over the page sends a dragover every few hundred ms, even with the pointer still. One
  // whose dragleave or drop never comes (the page busy as the drag left the window, a leave count
  // WebKit got wrong) would hold the composer's ring up until the next drag (Leo, 2026-11-29: "due
  // to lag this composer light bar thing with attachments or whatever got super broken it's just
  // staying now"). So a drag that goes quiet for two checks in a row ends: two, so a check that
  // runs right after a long task, ahead of the dragovers queued behind it, never ends a live drag.
  let watch: number | undefined;
  let stopVisibility: (() => void) | undefined;
  let quiet = 0;
  const stopWatch = () => {
    if (watch !== undefined) view.clearInterval(watch);
    watch = undefined;
    stopVisibility?.();
    stopVisibility = undefined;
  };
  const reset = () => {
    depth = 0;
    stopWatch();
    onActiveChange(false);
  };
  const beat = () => {
    if (isPageHidden(target)) {
      reset();
      return;
    }
    quiet = 0;
    if (watch === undefined) {
      if (typeof target.addEventListener === "function") {
        stopVisibility = onPageVisibilityChange((hidden) => {
          if (hidden) reset();
        }, target);
      }
      watch = view.setInterval(() => {
        if (isPageHidden(target)) {
          reset();
          return;
        }
        quiet += 1;
        if (quiet >= 2) reset();
      }, STALE_DRAG_CHECK_MS);
    }
  };
  const enter = (event: DragEvent) => {
    if (!dragHasFiles(event.dataTransfer)) return;
    if (isPageHidden(target)) {
      if (depth > 0 || watch !== undefined) reset();
      return;
    }
    event.preventDefault();
    depth += 1;
    beat();
    onActiveChange(true, event);
  };
  const over = (event: DragEvent) => {
    if (!dragHasFiles(event.dataTransfer)) return;
    if (isPageHidden(target)) {
      if (depth > 0 || watch !== undefined) reset();
      return;
    }
    event.preventDefault();
    beat();
    onActiveChange(true, event);
  };
  const leave = (event: DragEvent) => {
    if (!dragHasFiles(event.dataTransfer)) return;
    depth = Math.max(0, depth - 1);
    if (depth > 0) return;
    stopWatch();
    onActiveChange(false, event);
  };
  const drop = (event: DragEvent) => {
    if (!dragHasFiles(event.dataTransfer)) return;
    event.preventDefault();
    const files = filesFrom(event.dataTransfer);
    reset();
    onDrop(files);
  };
  target.addEventListener("dragenter", enter);
  target.addEventListener("dragover", over);
  target.addEventListener("dragleave", leave);
  target.addEventListener("drop", drop);
  target.addEventListener("dragend", reset);
  view.addEventListener("blur", reset);
  return () => {
    stopWatch();
    target.removeEventListener("dragenter", enter);
    target.removeEventListener("dragover", over);
    target.removeEventListener("dragleave", leave);
    target.removeEventListener("drop", drop);
    target.removeEventListener("dragend", reset);
    view.removeEventListener("blur", reset);
  };
}
