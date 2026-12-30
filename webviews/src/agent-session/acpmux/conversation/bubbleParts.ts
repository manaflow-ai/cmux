// The parts a recorded prompt's bubble draws in their order (UserBubble.tsx), read without React,
// so Find (chatFind.ts) and the row's height estimate (model.ts) read exactly what the bubble draws.
import type { AcpmuxRow, PromptContentPart } from "../model";
import { isImageOriginal, withoutFileNotes } from "./userBubbleModel";
import { withoutVideoFrames } from "../composer/videoPrompt";
import { inlineBubbleParts, isStripMedia } from "./promptCollapse";
import { readsAsText } from "./inlinePromptContentModel";
import { sentVideosOf, withoutRepeatedVideos } from "./sentVideos";
import type { AttachmentView } from "../composerSettings";

/// The paths of the originals a prompt's images kept (an image the composer converted sends its
/// original file after it).
const EMPTY_ORIGINALS: ReadonlySet<string> = new Set();

export function imageOriginals(row: Pick<AcpmuxRow, "retryAttachments">): ReadonlySet<string> {
  const files = row.retryAttachments;
  if (!files || files.length === 0) return EMPTY_ORIGINALS;
  let set: Set<string> | undefined;
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    if (file.kind === "image" && file.originalPath) {
      if (!set) set = new Set();
      set.add(file.originalPath);
    }
  }
  return set ?? EMPTY_ORIGINALS;
}

/// Whether a prompt gives its bubble nothing to read: blank text, and every recorded part an
/// attachment or blank text. UserBubble.tsx draws such a prompt's attachments in the strip above no
/// bubble, in every attachment view, and the row's height estimate (model.ts) reserves that strip,
/// so the two agree. A legacy prompt whose parts are only its files (direct.ts keeps them for the
/// band) keeps its typed text, so its bubble draws.
export function attachmentOnly(parts: readonly PromptContentPart[] | undefined, text: string | undefined): boolean {
  return !text?.trim() && Boolean(parts?.length) && parts!.every((part) => !readsAsText(part));
}

/// `attachmentOnly` of a row's text and recorded parts as UserBubble.tsx reads them (less its
/// images' retained originals).
export function attachmentOnlyPrompt(row: Pick<AcpmuxRow, "text" | "inlineParts" | "retryAttachments">): boolean {
  const inlineParts = row.inlineParts;
  if (!inlineParts || inlineParts.length === 0 || row.text?.trim()) return false;
  const originals = imageOriginals(row);
  let hasPart = false;
  for (let i = 0; i < inlineParts.length; i += 1) {
    const part = inlineParts[i]!;
    if (isImageOriginal(part, originals)) continue;
    if (readsAsText(part)) return false;
    hasPart = true;
  }
  return hasPart;
}

/// The parts a recorded prompt's bubble draws in their order in the pane's attachment view
/// (`bubbleLayout`), or undefined when it keeps the legacy bands above a bubble of its recorded text:
/// its parts without its videos' frames and notes (which went to the agent only) and its images'
/// retained originals, less the attachments that draw in the band above it (every one in the strip
/// view; none in the inline view, which draws an unplaced one at the bubble's end).
/// UserBubble.tsx draws these; Find searches their text, so it never reads a part the bubble does
/// not draw, nor misses words the band's leaving joined.
export function bubbleParts(
  row: Pick<AcpmuxRow, "text" | "images" | "inlineParts" | "pasted" | "retryAttachments">,
  view: AttachmentView,
): PromptContentPart[] | undefined {
  return bubbleLayout(row, view)?.parts;
}

/// A prompt drawn in its parts' order as UserBubble.tsx lays it out in the pane's attachment view
/// (composerSettings.ts `attachmentView`): `parts` in its bubble, and `band`, the attachments it
/// draws in the row above the bubble. One place per view, never both (Leo, 2026-11-27: inline was
/// showing "inline + top bar"): the strip view draws every attachment in the band and leaves the
/// bubble its text; the inline view draws none in the band, each where the composer placed it and
/// one it did not place (a chip left in its strip) at the end of the bubble, after the text.
/// Undefined for a prompt that keeps the legacy bands. The row's estimate (model.ts) measures both,
/// so a strip prompt is not estimated as an inline one.
export function bubbleLayout(
  row: Pick<AcpmuxRow, "text" | "images" | "inlineParts" | "pasted" | "retryAttachments">,
  view: AttachmentView,
): { parts: PromptContentPart[]; band: Exclude<PromptContentPart, { kind: "text" }>[] } | undefined {
  const recorded = withoutFileNotes(withoutVideoFrames(row)).inlineParts;
  if (!recorded) return undefined;
  const originals = imageOriginals(row);
  const parts = recorded.filter((part) => !isImageOriginal(part, originals));
  const inline = inlineBubbleParts(parts);
  if (!inline) return undefined;
  // A video attached twice is one tile (sentVideos.ts `withoutRepeatedVideos`).
  const sentVideos = sentVideosOf(row);
  if (view === "strip") {
    const nonMedia: PromptContentPart[] = [];
    const media: Exclude<PromptContentPart, { kind: "text" }>[] = [];
    for (let i = 0; i < parts.length; i += 1) {
      const part = parts[i]!;
      if (isStripMedia(part)) media.push(part);
      else nonMedia.push(part);
    }
    return {
      parts: withoutRepeatedVideos(nonMedia, sentVideos),
      band: withoutRepeatedVideos(media, sentVideos),
    };
  }
  return { parts: withoutRepeatedVideos(inlineOrder(parts, inline), sentVideos), band: [] };
}

/// A prompt's parts in the inline view: `inline` (promptCollapse.ts `inlineBubbleParts`, each placed
/// attachment at its place in the text), then the attachments the composer left unplaced, at the
/// end of the bubble rather than in a band above it.
export function inlineOrder(
  parts: readonly PromptContentPart[],
  inline: readonly PromptContentPart[],
): PromptContentPart[] {
  const inlineSet = inline.length > 0 ? new Set(inline) : undefined;
  const out = inline.slice();
  for (let i = 0; i < parts.length; i += 1) {
    const part = parts[i]!;
    if (isStripMedia(part) && !inlineSet?.has(part)) out.push(part);
  }
  return out;
}

/// The attachments an attachment-only prompt draws in its strip (UserBubble.tsx `stripMedia`), in
/// their order: its recorded parts less its videos' frames and its images' retained originals. The
/// row's estimate (model.ts) measures each at its own sent size.
export function stripAttachments(
  row: Pick<AcpmuxRow, "text" | "images" | "inlineParts" | "retryAttachments">,
): Exclude<PromptContentPart, { kind: "text" }>[] {
  const inlineParts = withoutFileNotes(withoutVideoFrames(row)).inlineParts;
  if (!inlineParts || inlineParts.length === 0) return [];
  const originals = imageOriginals(row);
  const out: Exclude<PromptContentPart, { kind: "text" }>[] = [];
  for (let i = 0; i < inlineParts.length; i += 1) {
    const part = inlineParts[i]!;
    if (!isImageOriginal(part, originals) && isStripMedia(part)) out.push(part);
  }
  return out;
}
