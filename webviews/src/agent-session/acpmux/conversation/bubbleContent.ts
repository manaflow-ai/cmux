// What a sent prompt draws, in its order and its place, read from its row without React: UserBubble.tsx draws it, and
// the app's Metal transcript is sent it (metalRows/promptWords.ts).
import { withoutAnnotationsRow } from "../annotations/annotationModel";
import type { AttachmentView } from "../composerSettings";
import { withoutVideoFrames } from "../composer/videoPrompt";
import type { FileAttachmentInfo } from "../FileAttachment";
import { recordedPromptParts } from "../inlinePrompt";
import type { AcpmuxRow, PromptContentPart, PromptImage } from "../model";
import { withoutSkillDollars, type SkillCatalog } from "../slashCommands";
import { attachmentOnly, imageOriginals, inlineOrder } from "./bubbleParts";
import { bubbleText } from "./bubbleText";
import { readsAsText } from "./inlinePromptContentModel";
import { inlineBubbleParts, isStripMedia } from "./promptCollapse";
import { sentVideoFor, sentVideosOf, withoutRepeatedVideos, type SentVideo } from "./sentVideos";
import { isImageOriginal, recordedFiles, withoutFileNotes } from "./userBubbleModel";

export type BubbleContent = {
  /// The row as the bubble reads it: less what went to the agent only (a video's frames and note, a linked file's note,
  /// the annotations before its words), a Codex skill as `/name`, not the sent `/$name`.
  row: AcpmuxRow;
  text: string;
  /// Its videos, each one tile, frames or not.
  videos: SentVideo[];
  /// Its files that are not an image's original or a video.
  files: FileAttachmentInfo[] | undefined;
  /// Whether its bubble draws `parts` in their order, else `text`.
  ordered: boolean;
  parts: PromptContentPart[];
  /// The attachments in the band over the bubble.
  strip: Exclude<PromptContentPart, { kind: "text" }>[];
  /// Images only `row.images` has, over the bubble of a prompt whose recorded parts are attachments alone.
  loose: readonly PromptImage[];
  /// Whether `row.images` and `videos`, then `files`, draw in bands of their own: `inBubble`, at the bubble's end, else over it.
  images: boolean;
  filed: boolean;
  inBubble: boolean;
  /// No text means no bubble: an images-only prompt is its images (an empty glass bubble read as a lost message; Leo 2026-10-21).
  bubble: boolean;
};

export function bubbleContent(
  given: AcpmuxRow,
  givenText: string,
  skills: SkillCatalog,
  view: AttachmentView,
): BubbleContent {
  const row = shownSkills(withoutFileNotes(withoutVideoFrames(withoutAnnotationsRow(given))), skills);
  // Read before the frames go: a video's note and first frame are its tile (sentVideos.ts).
  const videos = sentVideosOf(given);
  const text = bubbleText(given, givenText, skills);
  // Only a recorded companion relation or an exact retained original path ties a file to an image; an unrelated file after an image stays visible on replay. The ordered bubble skips them by the same rule.
  const originals = imageOriginals(row);
  const recorded = recordedFiles(row.inlineParts, originals);
  const files = (
    recorded?.length
      ? recorded
      : // A video, with or without frames, is its tile (sentVideos.ts), left out below.
        row.retryAttachments?.flatMap((file): FileAttachmentInfo[] =>
          file.kind === "link" ? [{ ...file, size: file.mimeType || file.size > 0 ? file.size : undefined }] : [],
        )
  )?.filter((file) => !sentVideoFor(file, videos));
  const ordered = recordedPromptParts(row)?.filter((part) => !isImageOriginal(part, originals));
  // A prompt whose attachments the composer placed draws in recorded order, each where it was put, the last part included (Leo, 2026-11-22: "there should be no problem doing so for inline attachments after send"; each at final size from the first frame, sentImageSize and sentVideoSize). Placed: the pane marked it `placed` (acpmux keeps it; inlinePrompt.ts), or text follows an attachment, which the old shape never has.
  // The old shape (text, pastes, attachments) keeps legacy bands: over the bubble at top, at its end inline (`inBubble`). Attachments with no text draw alone.
  // The row's height estimate reads the same rule (promptCollapse.ts `inlineBubbleParts`).
  const inline = ordered && inlineBubbleParts(ordered);
  // An attachment-only inline prompt has no text bubble to host its media. Keep its attachments in the legacy `images` strip, else the estimator reserves a thumbnail row the DOM never draws and the next virtualized row jumps.
  // The estimate reads the same rule (bubbleParts.ts `attachmentOnlyPrompt`).
  const alone = attachmentOnly(ordered, text);
  // One place per view (Leo, 2026-11-27: inline was showing "inline + top bar", and "pure inline isn't giving pure inline"): at top, every attachment in the band and none in the bubble; inline, the reverse. Attachments alone draw alone, the same in both.
  const banded = (view === "strip" && inline !== undefined) || alone;
  // Legacy bands draw `images` and files only when recorded parts do not: an attachment-only row carries both shapes, and drawing both showed every attachment twice.
  const legacy = !inline && !alone;
  // An attachment-only row whose recorded parts hold fewer images than `images` (one recorded only in the legacy shape beside an inline file) still draws those images.
  const placed = ordered?.filter((part) => part.kind === "image") ?? [];
  const loose =
    alone && (row.images?.length ?? 0) > placed.length
      ? row.images!.filter((image) => !placed.some((part) => part.id === image.id))
      : [];
  // The inline view bands nothing: an attachment left in the composer's strip (unmarked, beside placed ones) draws at the bubble's end (bubbleParts.ts `inlineOrder`).
  // A video attached twice is one tile (sentVideos.ts `withoutRepeatedVideos`), as the row's estimate measures it (bubbleParts.ts `bubbleLayout`).
  const strip = banded ? withoutRepeatedVideos(ordered?.filter(isStripMedia) ?? [], videos) : [];
  // These are bubbleParts.ts `bubbleParts` in the pane's view, which Find and the row's estimate read.
  const parts = withoutRepeatedVideos(
    !ordered ? [] : banded ? ordered.filter((part) => !isStripMedia(part)) : inlineOrder(ordered, inline ?? ordered),
    videos,
  );
  const bubble = banded ? parts.some(readsAsText) : inline !== undefined || Boolean(text.trim());
  return {
    row,
    text,
    videos,
    files,
    ordered: inline !== undefined,
    parts,
    strip,
    loose,
    images: legacy && (Boolean(row.images?.length) || videos.length > 0),
    filed: legacy && Boolean(files?.length),
    // A prompt with no recorded place for its attachments (sent before placing, or from a composer in
    // the strip view) draws them at the end of its bubble in the inline view, never in a band over it.
    inBubble: view === "inline" && legacy && bubble,
    bubble,
  };
}

/// `row` with prompt and placed text parts as the bubble reads them (`withoutSkillDollars`); `row` itself when no Codex skill is named.
function shownSkills(row: AcpmuxRow, skills: SkillCatalog): AcpmuxRow {
  const sent = [row.text, ...(row.inlineParts ?? []).map((part) => (part.kind === "text" ? part.text : ""))];
  if (!sent.some((text) => text?.includes("/$"))) return row;
  return {
    ...row,
    ...(row.text !== undefined && { text: withoutSkillDollars(row.text, skills) }),
    ...(row.inlineParts && {
      inlineParts: row.inlineParts.map((part) =>
        part.kind === "text" ? { ...part, text: withoutSkillDollars(part.text, skills) } : part,
      ),
    }),
  };
}
