import type { PromptContentPart, QueuedPromptImage } from "./model";
import { linkedImagePath } from "./conversation/userBubbleModel";
import { sentImageEntry } from "./conversation/imageEntries";
import { attachmentPath } from "./fileAttachmentModel";

/// The most tiles a row draws when not edited: past it, the last place is "+N".
export const QUEUED_TILES_SHOWN = 6;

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

const FRAME_MARKER = " frame at ";

function isDigit(code: number): boolean {
  return code >= 48 && code <= 57;
}

function isVideoExtBefore(rawName: string, end: number): boolean {
  if (end < 4 || rawName.charCodeAt(end - 4) !== 46) return false;
  const c1 = rawName.charCodeAt(end - 3) | 32;
  if (c1 !== 109) return false; // 'm'
  const raw2 = rawName.charCodeAt(end - 2);
  const raw3 = rawName.charCodeAt(end - 1);
  const c2 = raw2 | 32;
  const c3 = raw3 | 32;
  // mov, mp4, m4v
  return (c2 === 111 && c3 === 118) || (c2 === 112 && raw3 === 52) || (raw2 === 52 && c3 === 118);
}

/// Zero-regex equivalent of `isVideoFrameName(rawName)` + `/^(.+) frame at ([\d:.]+)$/` +
/// colon-separated timestamp seconds calculation.
function parseVideoFrame(rawName: string | undefined): { name: string; at: number } | null {
  if (typeof rawName !== "string") return null;
  const len = rawName.length;
  // Shortest valid form: `.mp4 frame at 0:00.0` (20 chars)
  if (len < 20) return null;
  // Suffix must end with `:\d\d.\d`
  if (rawName.charCodeAt(len - 2) !== 46 || rawName.charCodeAt(len - 5) !== 58) return null;
  const dTenths = rawName.charCodeAt(len - 1) - 48;
  const dSec1 = rawName.charCodeAt(len - 4) - 48;
  const dSec2 = rawName.charCodeAt(len - 3) - 48;
  if (dTenths < 0 || dTenths > 9 || dSec1 < 0 || dSec1 > 9 || dSec2 < 0 || dSec2 > 9) return null;
  const secs = dSec1 * 10 + dSec2 + dTenths / 10;

  // Walk backwards over either `\d+` (MM:SS.d) or `\d+:\d\d` (HH:MM:SS.d)
  let pos = len - 6;
  let midVal = 0;
  let hasHour = false;
  let hourVal = 0;
  if (
    pos >= 3 &&
    rawName.charCodeAt(pos - 2) === 58 &&
    isDigit(rawName.charCodeAt(pos - 1)) &&
    isDigit(rawName.charCodeAt(pos))
  ) {
    // Check if there is at least one digit before the second colon (`HH:MM:SS.d`)
    if (pos >= 3 && isDigit(rawName.charCodeAt(pos - 3))) {
      hasHour = true;
      midVal = (rawName.charCodeAt(pos - 1) - 48) * 10 + (rawName.charCodeAt(pos) - 48);
      pos -= 3;
      const numEnd = pos + 1;
      while (pos >= 0 && isDigit(rawName.charCodeAt(pos))) pos -= 1;
      const numStart = pos + 1;
      let acc = 0;
      for (let i = numStart; i < numEnd; i += 1) acc = acc * 10 + (rawName.charCodeAt(i) - 48);
      hourVal = acc;
    }
  }
  if (!hasHour) {
    const numEnd = pos + 1;
    while (pos >= 0 && isDigit(rawName.charCodeAt(pos))) pos -= 1;
    const numStart = pos + 1;
    if (numStart === numEnd) return null;
    let acc = 0;
    for (let i = numStart; i < numEnd; i += 1) acc = acc * 10 + (rawName.charCodeAt(i) - 48);
    midVal = acc;
  }

  const markerStart = pos + 1 - FRAME_MARKER.length;
  if (markerStart < 4 || !rawName.startsWith(FRAME_MARKER, markerStart)) return null;
  if (!isVideoExtBefore(rawName, markerStart)) return null;
  return {
    name: rawName.slice(0, markerStart),
    at: hasHour ? (hourVal * 60 + midVal) * 60 + secs : midVal * 60 + secs,
  };
}

function videoFrameVideoName(rawName: string | undefined): string | null {
  const parsed = parseVideoFrame(rawName);
  return parsed ? parsed.name : null;
}

function pathFileName(path: string): string {
  const slash = path.lastIndexOf("/");
  return (slash >= 0 ? path.slice(slash + 1) : path) || "image";
}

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
  let videoQueue: Map<string, { list: QueuedVideo[]; cursor: number }> | undefined;
  let lastAt = -1;
  let left: number | undefined;
  let lengthMs: number | undefined;
  for (let i = 0; i < images.length; i += 1) {
    const image = images[i]!;
    const frame = parseVideoFrame(image.name);
    if (!frame) {
      tiles.push({ kind: "image", image });
      continue;
    }
    const { name, at } = frame;
    const last = tiles.length > 0 ? tiles[tiles.length - 1] : undefined;
    const goesOn =
      left === undefined ? at > lastAt && (lengthMs === undefined || at * 1000 <= lengthMs + 50) : left > 0;
    if (last?.kind === "video" && last.name === name && goesOn) {
      last.ids.push(image.id);
      if (left !== undefined) left -= 1;
    } else {
      let video: QueuedVideo | undefined;
      if (videos && videos.length > 0) {
        if (videoQueue === undefined) {
          videoQueue = new Map();
          for (let v = 0; v < videos.length; v += 1) {
            const entry = videos[v]!;
            const bucket = videoQueue.get(entry.name);
            if (bucket) bucket.list.push(entry);
            else videoQueue.set(entry.name, { list: [entry], cursor: 0 });
          }
        }
        const bucket = videoQueue.get(name);
        if (bucket && bucket.cursor < bucket.list.length) {
          video = bucket.list[bucket.cursor++];
        }
      }
      const durationMs = video?.durationMs;
      const tile: QueuedTile = { kind: "video", name, poster: image, ids: [image.id] };
      if (durationMs) tile.durationMs = durationMs;
      tiles.push(tile);
      left = video?.frames ? video.frames - 1 : undefined;
      lengthMs = durationMs;
    }
    lastAt = at;
  }
  if (inlineParts?.length) {
    const seenPaths = new Set<string>();
    for (let i = 0; i < inlineParts.length; i += 1) {
      const part = inlineParts[i]!;
      const path = linkedImagePath(part);
      if (!path || seenPaths.has(path)) continue;
      seenPaths.add(path);
      const id = `file:${path}`;
      const primed = sentImageEntry(id)?.src;
      const mimeType = "mimeType" in part && part.mimeType ? part.mimeType : "image/png";
      const name = "name" in part && part.name ? part.name : pathFileName(path);
      const source = "source" in part ? part.source : undefined;
      const queuedImage: QueuedPromptImage = { id, mimeType, name, local: true };
      if (primed) queuedImage.src = primed;
      if (source) queuedImage.source = source;
      tiles.push({ kind: "image", image: queuedImage, linkedPath: path });
    }
  }
  return tiles;
}

function collectVideoTileNames(images: readonly QueuedPromptImage[] | undefined): Set<string> {
  const names = new Set<string>();
  if (!images) return names;
  for (let i = 0; i < images.length; i += 1) {
    const name = videoFrameVideoName(images[i]!.name);
    if (name !== null) names.add(name);
  }
  return names;
}

/// Non-image file, document, audio and frameless-video attachments from a queued prompt's `inlineParts`.
export function queuedFileAttachments(
  inlineParts?: readonly PromptContentPart[],
  _videos?: readonly QueuedVideo[],
  images?: readonly QueuedPromptImage[],
): QueuedFileAttachment[] {
  if (!inlineParts?.length) return [];
  let videoTileNames: Set<string> | undefined;
  const files: QueuedFileAttachment[] = [];
  for (let index = 0; index < inlineParts.length; index += 1) {
    const part = inlineParts[index]!;
    if (part.kind === "text" || part.kind === "image" || part.kind === "pasted") continue;
    if (part.kind === "file") {
      if (part.companionOf !== undefined) continue;
      if (linkedImagePath(part)) continue;
      if (!part.uri) continue;
      if (part.video) {
        if (videoTileNames === undefined) videoTileNames = collectVideoTileNames(images);
        if (videoTileNames.has(part.name)) continue;
      }
      const entry: QueuedFileAttachment = {
        key: `file-${index}-${part.name}`,
        kind: part.mimeType?.startsWith("image/") ? "image" : "file",
        name: part.name,
        path: attachmentPath(part.uri),
      };
      if (part.mimeType) entry.mimeType = part.mimeType;
      files.push(entry);
      continue;
    }
    const entry: QueuedFileAttachment = {
      key: `${part.kind}-${index}-${part.name}`,
      kind: part.kind,
      name: part.name,
    };
    if (part.mimeType) entry.mimeType = part.mimeType;
    files.push(entry);
  }
  return files;
}
