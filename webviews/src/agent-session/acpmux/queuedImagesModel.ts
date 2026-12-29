import type { PromptContentPart, QueuedPromptImage } from "./model";
import { isVideoFrameName } from "./composer/videoPrompt";
import { linkedImagePath } from "./conversation/userBubbleModel";
import { sentImageEntry } from "./conversation/imageEntries";
import { attachmentPath } from "./fileAttachmentModel";

/// The most tiles a row draws when not edited: past it, the last place is "+N".
export const QUEUED_TILES_SHOWN = 6;
const VIDEO_FRAME_RE = /^(.+) frame at ([\d:.]+)$/;

function parseFrameTimestamp(raw: string): number {
  let total = 0;
  let start = 0;
  while (start <= raw.length) {
    const colon = raw.indexOf(":", start);
    const end = colon < 0 ? raw.length : colon;
    total = total * 60 + Number(raw.slice(start, end));
    if (colon < 0) break;
    start = colon + 1;
  }
  return total;
}

/// One tile of a queued prompt: an image (inline bytes or linked local file), or a video with every frame of it the prompt carries.
export type QueuedTile =
  | { kind: "image"; image: QueuedPromptImage; linkedPath?: string }
  | { kind: "video"; name: string; poster: QueuedPromptImage; ids: string[]; durationMs?: number };

/// One non-image file attachment of a queued prompt (PDF, linked file/folder, audio, frameless video, or fallback chip).
export type QueuedFileAttachment = {
  key: string;
  kind: "file" | "document" | "audio" | "image";
  name: string;
  mimeType?: string;
  path?: string;
};

/// One video the prompt carries, as its file part says (`video`): its name, length and how many
/// frames it sent, for its tile.
export type QueuedVideo = { name: string; durationMs?: number; frames?: number };

/// `images` as tiles, in order: a video's frames go in one tile, at its first frame. A video's frames
/// come together and in time order (composer/videoPrompt.ts `videoFrameBlocks`), so a frame joins
/// the tile just before it when that tile is its video's and has frames left. `videos`, the prompt's
/// videos in order, gives each tile its own video's length and frame count, so two videos of one
/// name stay two tiles even when the times go on across them; a video the parts don't describe (a
/// record from before a reload) ends where the time stops going on or passes its length (a frame's name rounds it to a tenth).
/// Linked image files from `inlineParts` (pasted/dropped local image files, oversized original links)
/// become image tiles too, using any primed thumbnail immediately.
export function queuedTiles(
  images: readonly QueuedPromptImage[],
  videos?: readonly QueuedVideo[],
  inlineParts?: readonly PromptContentPart[],
): QueuedTile[] {
  const tiles: QueuedTile[] = [];
  const unused = [...(videos ?? [])];
  let lastAt = -1;
  let left: number | undefined;
  let lengthMs: number | undefined;
  for (const image of images) {
    const frame = isVideoFrameName(image.name) ? VIDEO_FRAME_RE.exec(image.name!) : null;
    if (!frame) {
      tiles.push({ kind: "image", image });
      continue;
    }
    const name = frame[1]!;
    const at = parseFrameTimestamp(frame[2]!);
    const last = tiles.at(-1);
    const goesOn =
      left === undefined ? at > lastAt && (lengthMs === undefined || at * 1000 <= lengthMs + 50) : left > 0;
    if (last?.kind === "video" && last.name === name && goesOn) {
      last.ids.push(image.id);
      if (left !== undefined) left--;
    } else {
      const index = unused.findIndex((video) => video.name === name);
      const video = index < 0 ? undefined : unused.splice(index, 1)[0];
      const durationMs = video?.durationMs;
      tiles.push({ kind: "video", name, poster: image, ids: [image.id], ...(durationMs ? { durationMs } : {}) });
      left = video?.frames ? video.frames - 1 : undefined;
      lengthMs = durationMs;
    }
    lastAt = at;
  }
  if (inlineParts?.length) {
    const seenPaths = new Set<string>();
    for (const part of inlineParts) {
      const path = linkedImagePath(part);
      if (!path || seenPaths.has(path)) continue;
      seenPaths.add(path);
      const id = `file:${path}`;
      const primed = sentImageEntry(id)?.src;
      const mimeType = "mimeType" in part && part.mimeType ? part.mimeType : "image/png";
      const slash = path.lastIndexOf("/");
      const name = "name" in part && part.name ? part.name : (slash < 0 ? path : path.slice(slash + 1)) || "image";
      const source = "source" in part ? part.source : undefined;
      tiles.push({
        kind: "image",
        image: {
          id,
          mimeType,
          name,
          ...(primed ? { src: primed } : {}),
          local: true,
          ...(source ? { source } : {}),
        },
        linkedPath: path,
      });
    }
  }
  return tiles;
}

/// Non-image file, document, audio and frameless-video attachments from a queued prompt's `inlineParts`.
export function queuedFileAttachments(
  inlineParts?: readonly PromptContentPart[],
  videos?: readonly QueuedVideo[],
  images?: readonly QueuedPromptImage[],
): QueuedFileAttachment[] {
  if (!inlineParts?.length) return [];
  let videoTileNames: Set<string> | undefined;
  const hasVideoTile = (name: string): boolean => {
    if (!videoTileNames) {
      videoTileNames = new Set<string>();
      const built = queuedTiles(images ?? [], videos);
      for (let i = 0; i < built.length; i += 1) {
        const tile = built[i]!;
        if (tile.kind === "video") videoTileNames.add(tile.name);
      }
    }
    return videoTileNames.has(name);
  };
  const files: QueuedFileAttachment[] = [];
  for (let index = 0; index < inlineParts.length; index += 1) {
    const part = inlineParts[index]!;
    if (part.kind === "text" || part.kind === "image" || part.kind === "pasted") continue;
    if (part.kind === "file") {
      if (part.companionOf !== undefined || linkedImagePath(part) || !part.uri) continue;
      if (part.video && hasVideoTile(part.name)) continue;
      files.push({
        key: `file-${index}-${part.name}`,
        kind: part.mimeType?.startsWith("image/") ? "image" : "file",
        name: part.name,
        ...(part.mimeType ? { mimeType: part.mimeType } : {}),
        path: attachmentPath(part.uri),
      });
      continue;
    }
    files.push({
      key: `${part.kind}-${index}-${part.name}`,
      kind: part.kind,
      name: part.name,
      ...(part.mimeType ? { mimeType: part.mimeType } : {}),
    });
  }
  return files;
}
