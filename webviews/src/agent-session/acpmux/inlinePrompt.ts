import {
  attachmentBlocks,
  attachmentSource,
  hasInlineMarks,
  inlineToken,
  orderedDraftParts,
  promptText,
  type AttachmentSource,
  type ComposerAttachment,
  type PromptBlock,
} from "./attachments";
import { translate } from "./i18n";
import type { AcpmuxRow, PromptContentPart } from "./model";
import { parseVideoInfo } from "./composer/videoAttachments";
import { frameTextOf, isFramesNote, isVideoFrameName, rowImageNames, videoFromFrames } from "./composer/videoPrompt";
import { knownImageSize, matchSentImages } from "./conversation/imageEntries";
/// `placed`: the composer put the prompt's attachments in its text (`inlinePrompt`), so this part
/// sits in the composer's order; acpmux keeps it (hub/prompt_images.rs) and the sent bubble draws
/// only such a prompt in its recorded order (conversation/UserBubble.tsx). A prompt sent in the
/// old shape (its text, then its attachments) has none.
///
/// One attachment block's display metadata (`_meta.acpmux.inlineParts`), which acpmux validates and
/// keeps with the prompt (prompt_images.rs): its name and size, and the app it came from, so the
/// transcript's copy wears its source after a reload. A block's own `_meta` never reaches acpmux.
type DisplayPart = {
  kind: string;
  blockIndex: number;
  placed?: true;
  name?: string;
  mimeType?: string;
  size?: number;
  pageCount?: number;
  companionOf?: number;
  /// A video's picture size (its host read), kept so its sent tile has its box after a reload.
  width?: number;
  height?: number;
  source?: AttachmentSource;
};
export function inlinePrompt(input: string, attachments: ComposerAttachment[]) {
  if (!hasInlineMarks(input, attachments)) return undefined;
  const parts: PromptContentPart[] = [];
  const display: DisplayPart[] = [];
  let blockIndex = 0;
  for (const run of orderedDraftParts(input, attachments)) {
    if (run.type === "text") {
      if (run.text) {
        parts.push({ kind: "text", text: run.text });
        blockIndex += 1;
      }
      continue;
    }
    const a = run.attachment;
    // Only an attachment the composer put in the text is placed; the strip's goes after it, unmarked.
    const placed = run.strip ? {} : { placed: true as const };
    const kind = a.kind === "link" || a.kind === "text" ? "file" : a.kind;
    const text = a.kind === "text" ? promptText("", [a]) : a.kind === "pasted" ? a.text : undefined;
    const blocks: PromptBlock[] = text ? [{ type: "text", text }] : attachmentBlocks(a);
    if (!blocks.length) continue;
    display.push({
      kind,
      blockIndex,
      ...placed,
      name: a.name,
      ...(a.mimeType ? { mimeType: a.mimeType } : {}),
      ...knownSize(a),
      ...(a.pageCount ? { pageCount: a.pageCount } : {}),
      ...(a.video ? { width: a.video.width, height: a.video.height } : {}),
      ...(a.source ? { source: a.source } : {}),
    });
    if (a.kind === "image") {
      const src = a.data ? `data:${a.mimeType};base64,${a.data}` : undefined;
      // Its size from its bytes (the header the composer's tile read), so the sent row is laid out
      // and drawn at its final shape from the send, never a square that reshapes once it decodes
      // (Leo, 2026-11-07: "know beforehand the size we're going to go for").
      const shape = src ? knownImageSize(src) : undefined;
      parts.push({
        kind: "image",
        id: a.id,
        attachmentId: a.id,
        blockIndex,
        mimeType: a.mimeType,
        name: a.name,
        ...placed,
        ...(src ? { src } : {}),
        ...(shape ? { width: shape.width, height: shape.height } : {}),
        ...(a.source ? { source: a.source } : {}),
      });
    } else {
      const first = blocks[0];
      parts.push({
        kind,
        attachmentId: a.id,
        name: a.name,
        mimeType: a.mimeType,
        ...knownSize(a),
        ...placed,
        ...(text ? { text } : {}),
        ...(a.pageCount ? { pageCount: a.pageCount } : {}),
        ...("uri" in first ? { uri: first.uri } : {}),
        ...(a.video ? { video: a.video, width: a.video.width, height: a.video.height } : {}),
        ...(a.source ? { source: a.source } : {}),
      } as PromptContentPart);
    }
    if (a.kind === "image" && blocks[1]?.type === "resource_link") {
      const original = blocks[1];
      parts.push({ kind: "file", name: original.name, uri: original.uri, companionOf: blockIndex, ...placed });
      display.push({
        kind: "file",
        blockIndex: blockIndex + 1,
        ...placed,
        name: original.name,
        companionOf: blockIndex,
      });
    }
    blockIndex += blocks.length;
  }
  return { parts, display };
}
/// `{size}` when the chip knows its file's size: a link chip (a dropped file's, an image past the
/// budget gone as its original's link, promptBudget.ts `originalLink`) has neither a type nor a
/// size, and its 0 is no size, so the sent bubble never names it "0 byte" (Leo, 2026-11-22: "WHAT
/// is this situation man with these attachments!?"). stripFileDisplay keeps the same rule.
type FilePromptPart = Exclude<PromptContentPart, { kind: "text" } | { kind: "image" }>;
const ATTACHMENT_KINDS = new Set(["file", "document", "audio", "pasted", "resource_link"]);
const FRAMES_NOTE_VIDEO_RE = /^Frames from the video (.+) \(\d[\d:]*, \d+×\d+\)/;
const FRAME_AT_SUFFIX_RE = / frame at [\d:.]+$/;
const NEW_SCENE_SUFFIX = " (new scene)";

function knownSize(a: Pick<ComposerAttachment, "mimeType" | "size">): { size?: number } {
  return a.mimeType || a.size > 0 ? { size: a.size } : {};
}
export function normalizePromptContentPart(value: unknown): PromptContentPart | undefined {
  if (!value || typeof value !== "object") return undefined;
  const raw = value as Record<string, unknown>;
  const kind = raw.kind ?? raw.type;
  const placed = raw.placed === true ? { placed: true as const } : {};
  if (kind === "text" && typeof raw.text === "string")
    return raw.pasted === true
      ? { kind: "pasted", name: translate("composer.pastedText"), text: raw.text, ...placed }
      : { kind: "text", text: raw.text };
  if (kind === "image" && typeof raw.mimeType === "string" && typeof raw.id === "string")
    return {
      kind,
      id: raw.id,
      ...(typeof raw.attachmentId === "string" && raw.attachmentId.length > 0
        ? { attachmentId: raw.attachmentId }
        : {}),
      mimeType: raw.mimeType,
      ...(typeof raw.name === "string" ? { name: raw.name } : {}),
      ...(raw.persisted === false ? { persisted: false } : {}),
      ...(Number.isSafeInteger(raw.blockIndex) && Number(raw.blockIndex) >= 0
        ? { blockIndex: Number(raw.blockIndex) }
        : {}),
      ...(typeof raw.width === "number" ? { width: raw.width } : {}),
      ...(typeof raw.height === "number" ? { height: raw.height } : {}),
      // This pane's own row keeps its image's bytes until acpmux, which names it otherwise, echoes it.
      ...(typeof raw.src === "string" && raw.src.startsWith("data:") ? { src: raw.src } : {}),
      ...placed,
      ...sourceField(raw.source),
    };
  if (!ATTACHMENT_KINDS.has(String(kind))) return undefined;
  return {
    kind: kind === "resource_link" ? "file" : kind,
    name: typeof raw.name === "string" ? raw.name : String(kind),
    ...(typeof raw.uri === "string" ? { uri: raw.uri } : {}),
    ...(typeof raw.text === "string" ? { text: raw.text } : {}),
    ...(typeof raw.mimeType === "string" ? { mimeType: raw.mimeType } : {}),
    // A recorded 0 with no type is a link chip's unknown size (`knownSize`), never "0 byte".
    ...(typeof raw.size === "number" && (raw.size > 0 || (typeof raw.mimeType === "string" && raw.mimeType))
      ? { size: raw.size }
      : {}),
    ...(typeof raw.pageCount === "number" ? { pageCount: raw.pageCount } : {}),
    ...(positiveInteger(raw.width) && positiveInteger(raw.height) ? { width: raw.width, height: raw.height } : {}),
    ...(Number.isSafeInteger(raw.companionOf) && Number(raw.companionOf) >= 0
      ? { companionOf: Number(raw.companionOf) }
      : {}),
    ...placed,
    ...sourceField(raw.source),
  } as PromptContentPart;
}

const positiveInteger = (value: unknown): value is number => Number.isSafeInteger(value) && Number(value) > 0;

/// `{source}` when acpmux kept a valid one with the part, else nothing.
function sourceField(value: unknown) {
  const source = attachmentSource(value);
  return source ? { source } : {};
}
export function recordedPromptParts(msg: any, known?: readonly PromptContentPart[]): PromptContentPart[] | undefined {
  const rawInline = msg?.inlineParts;
  if (!Array.isArray(rawInline)) return undefined;
  const parts: PromptContentPart[] = [];
  const echoedImages: Extract<PromptContentPart, { kind: "image" }>[] = [];
  for (let i = 0; i < rawInline.length; i += 1) {
    const normalized = normalizePromptContentPart(rawInline[i]);
    if (!normalized) continue;
    parts.push(normalized);
    if (isImagePart(normalized)) echoedImages.push(normalized);
  }
  // Each echoed image's own part in the pane's row, by its identity (imageEntries.ts
  // matchSentImages): never by position, since the echo adds a video's note and frames.
  const knownImages: Extract<PromptContentPart, { kind: "image" }>[] = [];
  let knownFileByUri: Map<string | undefined, FilePromptPart> | undefined;
  if (known) {
    for (let i = 0; i < known.length; i += 1) {
      const candidate = known[i]!;
      if (isImagePart(candidate)) {
        knownImages.push(candidate);
      } else if (candidate.kind === "file") {
        if (!knownFileByUri) knownFileByUri = new Map<string | undefined, FilePromptPart>();
        if (!knownFileByUri.has(candidate.uri)) knownFileByUri.set(candidate.uri, candidate);
      }
    }
  }
  const imageMatches = knownImages.length ? matchSentImages(echoedImages, knownImages) : [];
  let imageAt = 0;
  const out: PromptContentPart[] = [];
  for (let index = 0; index < parts.length; index += 1) {
    let part = parts[index]!;
    const old = known?.[index];
    // This pane placed the prompt it sent; an acpmux from before the marker records none.
    if (part.kind !== "text" && old?.kind === part.kind && old.placed && !part.placed) part = { ...part, placed: true };
    if (part.kind === "file") {
      const file = knownFileByUri?.get(part.uri);
      const video = file ? parseVideoInfo(file.video) : undefined;
      out.push({
        ...part,
        ...(video ? { video } : {}),
        ...(old?.kind === "file" &&
        old.uri === part.uri &&
        old.companionOf !== undefined &&
        part.companionOf === undefined
          ? { companionOf: old.companionOf }
          : {}),
      });
      continue;
    }
    if (part.kind !== "image") {
      out.push(part);
      continue;
    }
    // The pane's own bytes and their size, so the echo draws the image at the shape it landed with;
    // only for the part that is surely this image, else it is read by its id.
    const match = imageMatches[imageAt++];
    const own = match?.sent === undefined ? undefined : knownImages[match.sent];
    const size = match && !(part.width && part.height) ? knownImageSize(match.src) : undefined;
    const shaped = match ? { ...part, src: match.src, ...(size && { width: size.width, height: size.height }) } : part;
    const ids = own?.kind === "image" ? own : old?.kind === "image" ? old : undefined;
    if (!ids) {
      out.push(shaped);
      continue;
    }
    out.push({
      ...shaped,
      attachmentId: ids.attachmentId,
      ...(part.blockIndex === undefined && ids.blockIndex !== undefined ? { blockIndex: ids.blockIndex } : {}),
    });
  }
  return out;
}
/// `input` as text a person reads and edits: its words and the text of its pasted and text chips,
/// each other attachment's token taken out and kept by where it was (`marks`).
function plainRuns(input: string, attachments: readonly ComposerAttachment[]) {
  let plain = "";
  const marks: { at: number; token: string }[] = [];
  // A chip left in the strip goes after the words as its own paragraph, as an unedited send puts it.
  const apart = (id: string) => (!input.includes(inlineToken(id)) && plain && !plain.endsWith("\n\n") ? "\n\n" : "");
  for (const run of orderedDraftParts(input, [...attachments])) {
    if (run.type === "text") plain += run.text;
    else if (run.attachment.kind === "pasted") plain += apart(run.attachment.id) + (run.attachment.text ?? "");
    else if (run.attachment.kind === "text") plain += apart(run.attachment.id) + promptText("", [run.attachment]);
    else marks.push({ at: plain.length, token: inlineToken(run.attachment.id) });
  }
  return { plain, marks };
}

/// The text of a draft `input` a queued row shows and edits (`carryInline` puts its tokens back):
/// never an attachment's token, whose id is no text the person wrote (#41016).
export function inlinePlainText(input: string, attachments: readonly ComposerAttachment[]): string {
  return plainRuns(input, attachments).plain;
}

/// Move complete attachment tokens across a plain-text edit. Literal U+FFFC stays ordinary text.
export function carryInline(input: string, text: string, attachments: ComposerAttachment[]): string {
  const { plain, marks } = plainRuns(input, attachments);
  let head = 0,
    tail = 0;
  while (head < plain.length && head < text.length && plain[head] === text[head]) head += 1;
  while (
    tail < plain.length - head &&
    tail < text.length - head &&
    plain[plain.length - 1 - tail] === text[text.length - 1 - tail]
  )
    tail += 1;
  let out = "",
    from = 0;
  for (const mark of marks) {
    const at = Math.max(
      from,
      mark.at <= head
        ? mark.at
        : mark.at >= plain.length - tail
          ? mark.at + text.length - plain.length
          : text.length - tail,
    );
    out += text.slice(from, at) + mark.token;
    from = at;
  }
  return out + text.slice(from);
}
/** Whether Retry can send a prompt's attachments again without dropping one (`resendPrompt`): the
 * ones this page sent and kept, else every recorded part `restoreInline` rebuilds (an image read
 * back by id, a linked or inline-text file, a paste), else its `images` read back by id. A recorded
 * document or audio block, or a file with neither a path nor its text, cannot be rebuilt once the
 * kept attachments are gone (a reload, a reconnect), so an attachment-only prompt offers no Retry. */
export function canResendAttachments(row: Pick<AcpmuxRow, "retryAttachments" | "inlineParts" | "images">): boolean {
  if (row.retryAttachments?.length) return true;
  const parts = row.inlineParts;
  if (!parts?.length) return true;
  let imageBlocks: Set<number> | undefined;
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (part.kind === "text" || part.kind === "image") continue;
    if (part.kind === "pasted") {
      if (!part.text) return false;
      continue;
    }
    if (part.kind === "file") {
      if (part.uri || part.text) continue;
      if (part.companionOf === undefined) return false;
      if (!imageBlocks) {
        imageBlocks = new Set<number>();
        for (let j = 0; j < parts.length; j += 1) {
          const candidate = parts[j]!;
          if (candidate.kind === "image" && candidate.blockIndex !== undefined) imageBlocks.add(candidate.blockIndex);
        }
      }
      if (!imageBlocks.has(part.companionOf)) return false;
      continue;
    }
    return false;
  }
  return true;
}
/// A prompt with attachments that Retry can all send again (``canResendAttachments``): what an
/// attachment-only prompt resends, so it keeps Retry under the prompt (UserBubble) and on its turn's
/// footer (turns.ts isRetryablePrompt) only when this holds.
export function resendsAttachments(row: Pick<AcpmuxRow, "retryAttachments" | "inlineParts" | "images">): boolean {
  const has = Boolean(
    row.images?.length || row.retryAttachments?.length || row.inlineParts?.some((part) => part.kind !== "text"),
  );
  return has && canResendAttachments(row);
}
export async function restoreInline(
  row: AcpmuxRow,
  text: string,
  read: (id: string) => Promise<{ mimeType: string; data: string } | undefined>,
) {
  const attachments: ComposerAttachment[] = [];
  let input = "";
  const isFrame = frameTextOf(rowImageNames(row));
  // A video's frames, note and labels go back on its chip, not in the draft (composer/videoPrompt.ts):
  // each video's note and its frames as read back, on the chip they follow (the nearest one before
  // them of that video's name: two videos of one name keep their own).
  const saved = new Map<
    ComposerAttachment,
    { note?: string; frames: { name: string; data: string; scene: boolean }[] }
  >();
  const of = (video: string) => {
    let chip: ComposerAttachment | undefined;
    for (let at = attachments.length - 1; at >= 0 && !chip; at--)
      if (attachments[at]!.kind === "link" && attachments[at]!.name === video) chip = attachments[at];
    if (!chip) return undefined;
    return saved.get(chip) ?? saved.set(chip, { frames: [] }).get(chip)!;
  };
  const inlineParts = row.inlineParts ?? [];
  const imageBlocks = new Set<number>();
  const inlineImageIds = new Set<string>();
  const companionByBlock = new Map<number, FilePromptPart>();
  for (let i = 0; i < inlineParts.length; i += 1) {
    const part = inlineParts[i]!;
    if (part.kind === "image") {
      inlineImageIds.add(part.id);
      if (part.blockIndex !== undefined) imageBlocks.add(part.blockIndex);
    } else if (part.kind === "file" && part.companionOf !== undefined && !companionByBlock.has(part.companionOf)) {
      companionByBlock.set(part.companionOf, part);
    }
  }
  let scene = false;
  for (let index = 0; index < inlineParts.length; index += 1) {
    const part = inlineParts[index]!;
    // Only a note, label or frame that follows its video's chip is the chip's; one with no such chip
    // (a frame restored before as an image of its own) stays what it was.
    let owner: { note?: string; frames: { name: string; data: string; scene: boolean }[] } | undefined;
    if (part.kind === "text" && isFrame(part.text)) {
      if (isFramesNote(part.text)) {
        owner = of(FRAMES_NOTE_VIDEO_RE.exec(part.text)?.[1] ?? "");
      } else {
        const withoutScene = part.text.endsWith(NEW_SCENE_SUFFIX)
          ? part.text.slice(0, -NEW_SCENE_SUFFIX.length)
          : part.text;
        owner = of(withoutScene.replace(FRAME_AT_SUFFIX_RE, ""));
      }
    } else if (part.kind === "image" && isVideoFrameName(part.name)) {
      owner = of(part.name!.replace(FRAME_AT_SUFFIX_RE, ""));
    }
    if (owner && part.kind === "text") {
      if (isFramesNote(part.text)) owner.note = part.text;
      scene = part.text.endsWith(NEW_SCENE_SUFFIX);
      continue;
    }
    if (owner && part.kind === "image") {
      // A frame that cannot be read back fails the restore, as any other image does: a resend never
      // goes without it.
      const data = await read(part.id);
      if (!data) throw new Error(translate("attachment.unavailable", { name: part.name ?? part.id }));
      owner.frames.push({ name: part.name!, data: data.data, scene });
      scene = false;
      continue;
    }
    if (part.kind === "text") {
      input += part.text;
      continue;
    }
    if (part.kind === "file" && part.text && !part.uri) {
      input += part.text;
      continue;
    }
    if (part.kind === "file" && part.companionOf !== undefined && imageBlocks.has(part.companionOf)) continue;
    const id = `sent-${row.id}-${index}`;
    let attachment: ComposerAttachment;
    if (part.kind === "image") {
      const data = await read(part.id);
      if (!data) throw new Error(translate("attachment.unavailable", { name: part.name ?? part.id }));
      const companion = part.blockIndex === undefined ? undefined : companionByBlock.get(part.blockIndex);
      attachment = {
        id,
        kind: "image",
        name: part.name ?? "image",
        ...data,
        size: Math.floor((data.data.length * 3) / 4),
        ...(companion?.uri ? { originalPath: localPath(companion.uri), originalName: companion.name } : {}),
        ...(part.source ? { source: part.source } : {}),
      };
    } else if (part.kind === "file" && part.uri) {
      attachment = {
        id,
        kind: "link",
        name: part.name,
        mimeType: part.mimeType ?? "",
        size: part.size ?? 0,
        path: localPath(part.uri),
        ...(part.video ? { video: part.video } : {}),
        ...(part.source ? { source: part.source } : {}),
      };
    } else if (part.kind === "pasted" && part.text)
      attachment = {
        id,
        kind: "pasted",
        name: part.name,
        mimeType: "text/plain",
        size: part.text.length,
        text: part.text,
        ...(part.source ? { source: part.source } : {}),
      };
    else throw new Error(translate("attachment.unavailable", { name: part.name }));
    attachments.push(attachment);
    input += inlineToken(id);
  }
  // An image recorded only in the legacy `images` shape beside inline-recorded parts (UserBubble
  // draws it as a loose image) goes back too, read back by id: Retry never drops it.
  for (const image of row.images ?? []) {
    if (inlineImageIds.has(image.id)) continue;
    const data = await read(image.id);
    if (!data) throw new Error(translate("attachment.unavailable", { name: image.name ?? image.id }));
    attachments.push({
      id: `sent-${image.id}`,
      kind: "image",
      name: image.name ?? "image",
      ...data,
      size: Math.floor((data.data.length * 3) / 4),
      ...(image.source ? { source: image.source } : {}),
    });
  }
  for (const [index, chip] of attachments.entries()) {
    const frames = chip.kind === "link" && !chip.video ? saved.get(chip) : undefined;
    const video = frames && videoFromFrames(frames.note, frames.frames);
    if (video) attachments[index] = { ...chip, video };
  }
  if (text === (row.resend ?? row.text)) return { input, attachments };
  return { input: carryInline(input, text, attachments), attachments: attachments.filter((a) => a.kind !== "pasted") };
}
function localPath(value: string): string {
  const uri = new URL(value);
  if (uri.protocol !== "file:" || (uri.hostname && uri.hostname !== "localhost"))
    throw new Error(translate("attachment.notLocal"));
  return decodeURIComponent(uri.pathname);
}

/** Display metadata for strip-mode file links. It follows the actual ACP block indexes, so
 * acpmux persists the same filename and byte count without changing the prompt or its order. */
export function stripFileDisplay(
  blocks: readonly PromptBlock[],
  attachments: readonly ComposerAttachment[],
): DisplayPart[] {
  const originals = new Map<string, ComposerAttachment[]>();
  const links = new Map<string, ComposerAttachment>();
  const imagesByData = new Map<string | undefined, ComposerAttachment[]>();
  const docsByData = new Map<string | undefined, ComposerAttachment[]>();
  const audiosByData = new Map<string | undefined, ComposerAttachment[]>();
  for (let i = 0; i < attachments.length; i += 1) {
    const attachment = attachments[i]!;
    if (attachment.kind === "image") {
      const dataList = imagesByData.get(attachment.data);
      if (dataList) dataList.push(attachment);
      else imagesByData.set(attachment.data, [attachment]);
      const aBlocks = attachmentBlocks(attachment);
      for (let j = 0; j < aBlocks.length; j += 1) {
        const block = aBlocks[j]!;
        if (block.type !== "resource_link") continue;
        const list = originals.get(block.uri);
        if (list) list.push(attachment);
        else originals.set(block.uri, [attachment]);
      }
    } else if (attachment.kind === "link") {
      const aBlocks = attachmentBlocks(attachment);
      for (let j = 0; j < aBlocks.length; j += 1) {
        const block = aBlocks[j]!;
        if (block.type === "resource_link") links.set(block.uri, attachment);
      }
    } else if (attachment.kind === "document") {
      const list = docsByData.get(attachment.data);
      if (list) list.push(attachment);
      else docsByData.set(attachment.data, [attachment]);
    } else if (attachment.kind === "audio") {
      const list = audiosByData.get(attachment.data);
      if (list) list.push(attachment);
      else audiosByData.set(attachment.data, [attachment]);
    }
  }
  // Each image block is its own attachment's, taken in order, so byte-identical images keep
  // their own sources (or none).
  // A document's and an audio file's likewise.
  const taken = new Set<ComposerAttachment>();
  const out: DisplayPart[] = [];
  for (let blockIndex = 0; blockIndex < blocks.length; blockIndex += 1) {
    const block = blocks[blockIndex]!;
    if (block.type === "image") {
      const candidates = imagesByData.get(block.data);
      let image: ComposerAttachment | undefined;
      if (candidates) {
        for (let j = 0; j < candidates.length; j += 1) {
          const one = candidates[j]!;
          if (!taken.has(one) && one.name === block.name && one.mimeType === block.mimeType) {
            image = one;
            break;
          }
        }
      }
      if (image) {
        taken.add(image);
        if (image.source) out.push({ kind: "image", blockIndex, source: image.source });
      }
      continue;
    }
    if (block.type === "document" || block.type === "audio") {
      const candidates = (block.type === "document" ? docsByData : audiosByData).get(block.data);
      let file: ComposerAttachment | undefined;
      if (candidates) {
        for (let j = 0; j < candidates.length; j += 1) {
          const one = candidates[j]!;
          if (!taken.has(one)) {
            file = one;
            break;
          }
        }
      }
      if (file) {
        taken.add(file);
        if (file.source) out.push({ kind: block.type, blockIndex, source: file.source });
      }
      continue;
    }
    if (block.type !== "resource_link") continue;
    const previous = blocks[blockIndex - 1];
    if (previous?.type === "image") {
      const origList = originals.get(block.uri);
      if (origList) {
        let matched = false;
        for (let j = 0; j < origList.length; j += 1) {
          const image = origList[j]!;
          if (image.data === previous.data && image.name === previous.name && image.mimeType === previous.mimeType) {
            matched = true;
            break;
          }
        }
        if (matched) {
          out.push({ kind: "file", blockIndex, name: block.name, companionOf: blockIndex - 1 });
          continue;
        }
      }
    }
    const file = links.get(block.uri);
    if (!file) continue;
    // A video keeps its own display; it carries only its source and its picture's size, so its
    // sent tile has its box after a reload (conversation/sentVideos.ts).
    if (file.mimeType.startsWith("video/")) {
      if (file.source || file.video) {
        out.push({
          kind: "file",
          blockIndex,
          ...(file.video ? { width: file.video.width, height: file.video.height } : {}),
          ...(file.source ? { source: file.source } : {}),
        });
      }
      continue;
    }
    out.push({
      kind: "file",
      blockIndex,
      name: file.name,
      ...(file.mimeType ? { mimeType: file.mimeType } : {}),
      ...(file.mimeType || file.size > 0 ? { size: file.size } : {}),
      ...(file.video ? { width: file.video.width, height: file.video.height } : {}),
      ...(file.source ? { source: file.source } : {}),
    });
  }
  return out;
}
function isImagePart(part: PromptContentPart): part is Extract<PromptContentPart, { kind: "image" }> {
  return part.kind === "image";
}
