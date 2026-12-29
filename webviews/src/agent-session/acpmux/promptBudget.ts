/// A prompt is one acpmux message, and acpmux refuses one over `rpc::MAX_MESSAGE_BYTES` (31 MiB) as
/// `message.too_large`. No attachment has a size cap (Leo, 2026-10-26: "arbitarrily large file
/// sizes"), and each kind's own cap (an image preview's IMAGE_BUDGET_BYTES, a recording's
/// MAX_AUDIO_BYTES) caps nothing about their sum: ten screenshots' previews passed it (Leo,
/// 2026-10-31: "this is completely hardlocked bc of message size").
import { promptBlocks, type ComposerAttachment, type InlineReadOptions, type PromptBlock } from "./attachments";
import { withoutFrames } from "./composer/videoPrompt";
import { fitFrames } from "./composer/videoFramePick";

/// The bytes a prompt's blocks may carry: under acpmux's 31 MiB, with room for the message's
/// envelope (its ids, `_meta`, the bubble's display parts).
export const PROMPT_INLINE_BUDGET = 28 * 1024 * 1024;

/// Room in one message, besides its blocks, for the prompt's envelope: its `_meta` (the hidden
/// context, at most 16 KiB; the bubble's display parts), and the escaping of its quotes when the
/// message goes inside another (the app's bridge, bridgeSocket.ts).
const ENVELOPE_SLACK = 512 * 1024;

/// The budget of a prompt sent over `socket`: acpmux's, or less when the socket takes smaller
/// messages (`maxMessageBytes`). The app's bridge takes at most 4 MiB a call (bridgeSocket.ts
/// `BRIDGE_FRAME_BYTES`): over it, a prompt went nowhere and its row waited five minutes (Leo,
/// 2026-11-17, two screen recordings dragged in).
export function promptBudgetFor(socket: unknown): number {
  const max = (socket as { maxMessageBytes?: unknown } | null | undefined)?.maxMessageBytes;
  return typeof max === "number" && Number.isFinite(max) && max > 0
    ? Math.min(PROMPT_INLINE_BUDGET, Math.max(0, max - ENVELOPE_SLACK))
    : PROMPT_INLINE_BUDGET;
}

/// What each block adds to the message besides its own strings (its keys and quotes).
const BLOCK_OVERHEAD = 64;

/// About the bytes `blocks` take in the prompt's JSON: base64 as it is, text as escaped UTF-8.
export function inlineBytes(blocks: readonly PromptBlock[]): number {
  let total = 0;
  for (let i = 0; i < blocks.length; i += 1) {
    const block = blocks[i]!;
    total += BLOCK_OVERHEAD;
    if (block.type === "text") total += jsonBytes(block.text);
    else if (block.type === "resource_link") total += jsonBytes(block.uri) + jsonBytes(block.name);
    else
      total += block.data.length + block.mimeType.length + ("name" in block && block.name ? jsonBytes(block.name) : 0);
  }
  return total;
}

/// The UTF-8 bytes of `text` as a JSON string's contents: a quote, a backslash or a control
/// character is escaped (two bytes, or six for `\uXXXX`).
function jsonBytes(text: string): number {
  const len = text.length;
  let extra = 0;
  for (let index = 0; index < len; index += 1) {
    const code = text.charCodeAt(index);
    if (code >= 0x20 && code < 0x80) {
      if (code === 0x22 || code === 0x5c) extra += 1;
    } else if (code < 0x20) {
      extra += code === 0x0a || code === 0x0d || code === 0x09 ? 1 : 5;
    } else if (code < 0x800) {
      extra += 1;
    } else if (code >= 0xd800 && code <= 0xdfff) {
      // A surrogate pair is one four-byte character: two UTF-16 units of two bytes each.
      extra += 1;
    } else {
      extra += 2;
    }
  }
  return len + extra;
}

function fitPromptBudgetInternal(
  input: string,
  attachments: ComposerAttachment[],
  options: InlineReadOptions,
  budget: number,
): { fitted: ComposerAttachment[]; total: number; exact: boolean } {
  let total = inlineBytes(promptBlocks(input, attachments, options));
  if (total <= budget) return { fitted: attachments, total, exact: true };
  const previews: ComposerAttachment[] = [];
  const byOriginalPath = new Map<string, ComposerAttachment[]>();
  for (let i = 0; i < attachments.length; i += 1) {
    const chip = attachments[i]!;
    if (chip.kind === "image" && chip.data && chip.originalPath) {
      previews.push(chip);
      const group = byOriginalPath.get(chip.originalPath);
      if (group) group.push(chip);
      else byOriginalPath.set(chip.originalPath, [chip]);
    }
  }
  if (previews.length > 1) previews.sort((a, b) => b.data!.length - a.data!.length);
  const linked = new Map<string, ComposerAttachment>();
  for (let i = 0; i < previews.length; i += 1) {
    if (total <= budget) break;
    const image = previews[i]!;
    if (linked.has(image.id)) continue;
    // Its copies in the draft (attachments.ts `inlineCopyId`) share its original, and go with it: the
    // sent bubble would hide a link whose path a kept preview names as its own original.
    const copies = byOriginalPath.get(image.originalPath!)!;
    for (let j = 0; j < copies.length; j += 1) {
      const copy = copies[j]!;
      if (linked.has(copy.id)) continue;
      linked.set(copy.id, originalLink(copy));
      total -= copy.data!.length + copy.mimeType.length + jsonBytes(copy.name) + BLOCK_OVERHEAD;
    }
  }
  let fitted = attachments;
  if (linked.size > 0) {
    fitted = [];
    for (let i = 0; i < attachments.length; i += 1) {
      const chip = attachments[i]!;
      fitted.push(linked.get(chip.id) ?? chip);
    }
  }
  // Still too large: the videos keep fewer frames, an equal share of the room left each, spread over
  // the video (videoFramePick.ts `fitFrames`); with no room, each goes as its link alone
  // (composer/videoPrompt.ts).
  if (total > budget) {
    let videos = 0;
    for (let i = 0; i < fitted.length; i += 1) {
      if (fitted[i]!.video?.frames.length) videos += 1;
    }
    if (videos > 0) {
      const bare = withoutFrames(fitted);
      const bareTotal = inlineBytes(promptBlocks(input, bare, options));
      // Each frame's own label and note lines, besides its base64, take a little of the share.
      const share = Math.floor((budget - bareTotal) / videos) - FRAME_SLACK;
      if (share > 0) {
        const fewer: ComposerAttachment[] = [];
        for (let i = 0; i < fitted.length; i += 1) {
          const chip = fitted[i]!;
          fewer.push(
            chip.video?.frames.length
              ? { ...chip, video: { ...chip.video, frames: fitFrames(chip.video.frames, share) } }
              : chip,
          );
        }
        const fewerTotal = inlineBytes(promptBlocks(input, fewer, options));
        if (fewerTotal <= budget) return { fitted: fewer, total: fewerTotal, exact: true };
      }
      if (bareTotal < total) return { fitted: bare, total: bareTotal, exact: true };
    }
  }
  return { fitted, total, exact: linked.size === 0 };
}

/// `attachments` with the largest image previews going as the links to their originals, largest
/// first, until the prompt's blocks fit `budget`. Only an image whose original is saved on the
/// chat's machine (`originalPath`) goes so: its preview is a copy, and the link to its original
/// already goes beside it. The person's draft and chips stay as they are; this is only what the
/// prompt carries. The same array when it already fits.
export function fitPromptBudget(
  input: string,
  attachments: ComposerAttachment[],
  options: InlineReadOptions = {},
  budget = PROMPT_INLINE_BUDGET,
): ComposerAttachment[] {
  return fitPromptBudgetInternal(input, attachments, options, budget).fitted;
}

/// What a video's frames add besides their base64 (each frame's label and image block, the note).
const FRAME_SLACK = 16 * 1024;

/// Whether a send must wait for originals still uploading (`uploading`, by chip id) before it goes:
/// the prompt is over `budget` even with every saved original linked, and an image still uploading
/// its original would let it fit. Never for a prompt that fits: it goes at once, its originals
/// staying for the next prompt. Except an image whose original is the point (`needsOriginal`: a
/// capture over the image cap, whose preview is a reduced copy): the send waits for it at any size.
export function awaitsOriginals(
  input: string,
  attachments: readonly ComposerAttachment[],
  uploading: (id: string) => boolean,
  options: InlineReadOptions = {},
  budget = PROMPT_INLINE_BUDGET,
  needsOriginal: (id: string) => boolean = () => false,
): boolean {
  let hasWaiting = false;
  for (let i = 0; i < attachments.length; i += 1) {
    const chip = attachments[i]!;
    if (chip.kind === "image" && chip.data && !chip.originalPath && uploading(chip.id)) {
      if (needsOriginal(chip.id)) return true;
      hasWaiting = true;
    }
  }
  if (!hasWaiting) return false;
  const res = fitPromptBudgetInternal(input, attachments.slice(), options, budget);
  const finalTotal = res.exact ? res.total : inlineBytes(promptBlocks(input, res.fitted, options));
  return finalTotal > budget;
}

/// An image as the link to its original on the chat's machine, in its place: its id stays, so it
/// sits where the composer put it, and the agent reads the file there. No type or size: the chip's
/// are its preview's, not the original's, and the prompt's note would name them (`promptText`).
function originalLink(image: ComposerAttachment): ComposerAttachment {
  const path = image.originalPath!;
  const name = image.originalName || path.slice(path.lastIndexOf("/") + 1) || image.name;
  const link: ComposerAttachment = {
    id: image.id,
    kind: "link",
    name,
    mimeType: "",
    size: 0,
    path,
    saved: true,
  };
  if (image.inline) link.inline = true;
  return link;
}

/// The attachments that must upload at the Send for the prompt to fit `budget` once the saved
/// originals are linked (`fitPromptBudget`): the largest inline image, PDF or recording with no saved
/// copy first, until the rest fits. Empty when the prompt already fits. They go as links to their
/// uploads (sendUploads.ts), so no attachment has a size cap and none is left out.
export function uploadsToFit(
  input: string,
  attachments: ComposerAttachment[],
  options: InlineReadOptions = {},
  budget = PROMPT_INLINE_BUDGET,
): ComposerAttachment[] {
  const res = fitPromptBudgetInternal(input, attachments, options, budget);
  const fitted = res.fitted;
  let total = res.exact ? res.total : inlineBytes(promptBlocks(input, fitted, options));
  if (total <= budget) return [];
  // A text file's or a large paste's contents go inline as text, so they can be what is too large too.
  // Precompute each chip's carried bytes once before sorting so multi-MB text/paste chips are not
  // scanned by jsonBytes() O(N log N) times inside the comparator.
  const inline: { chip: ComposerAttachment; bytes: number }[] = [];
  for (let i = 0; i < fitted.length; i += 1) {
    const chip = fitted[i]!;
    const bytes =
      (chip.kind === "image" || chip.kind === "document" || chip.kind === "audio") && chip.data
        ? chip.data.length + chip.mimeType.length
        : (chip.kind === "text" || chip.kind === "pasted") && chip.text
          ? jsonBytes(chip.text)
          : 0;
    if (bytes > 0) inline.push({ chip, bytes });
  }
  if (inline.length > 1) inline.sort((a, b) => b.bytes - a.bytes);
  const picked: ComposerAttachment[] = [];
  for (let i = 0; i < inline.length; i += 1) {
    if (total <= budget) break;
    const entry = inline[i]!;
    picked.push(entry.chip);
    total -= entry.bytes + jsonBytes(entry.chip.name) + BLOCK_OVERHEAD;
  }
  return picked;
}
