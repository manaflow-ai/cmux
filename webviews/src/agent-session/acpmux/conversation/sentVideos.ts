// The videos a sent prompt carried, read back from what it sent the agent (Leo, 2026-10-25: "also
// why dont we have previews of videos we should"): each video's frames note (composer/videoPrompt.ts
// `framesNote`) gives its name, length and size, its link its path, and its first frame image its
// poster. acpmux keeps all three through a reload and a fork, so the bubble's tile comes back with
// them. A video the agent got no frames for (its read failed or timed out, a chat on another
// machine, an agent that takes no images, a prompt past its budget) has no note, but it is still a
// video: it is the same tile, square while its size is unknown, its poster read from the file when
// the host can (SentVideoTile.tsx), never a file chip (Leo, 2026-11-06: "how come this didn't give
// a preview and only has file name?"; 2026-10-26: "We know it's a video. ... Just do the square.").
import type { AcpmuxRow, PromptContentPart, PromptImage } from "../model";
import { attachmentPath } from "../fileAttachmentModel";
import { lengthOf } from "../composer/videoPrompt";
import { isVideoName } from "../composer/videoAttachments";
import { localDraftShape } from "../composer/draftMediaShape";
import { chipVideoRatio } from "../composer/videoShape";

/// A video a prompt sent, as its bubble draws it (SentVideoTile.tsx).
export type SentVideo = {
  name: string;
  path: string;
  /// `m:ss` or `h:mm:ss`, as the note says it; unset for a video sent without frames until its
  /// tile reads it.
  length?: string;
  width?: number;
  height?: number;
  /// Its tile's width over height as the composer's chip drew it (composer/videoShape.ts): the sent
  /// tile keeps that box. Unset for one read back from acpmux alone: its size's.
  shape?: number;
  /// Its first frame, the image the prompt sent it as; before acpmux's echo, the composer chip's poster.
  poster?: PromptImage;
};

const NOTE_PREFIX = "Frames from the video ";
const NOTE_HEAD = /^Frames from the video (.+) \((\d+(?::\d{2}){1,2}), (\d+)×(\d+)\), in order, at: /;

const FRAME_AT = " frame at ";

function collectFramedFromText(
  text: string,
  getPath: (name: string) => string | undefined,
  seen: Set<string>,
  framed: SentVideo[],
  getPoster: (name: string) => PromptImage | undefined,
) {
  let pos = text.indexOf(NOTE_PREFIX);
  while (pos >= 0) {
    if (pos === 0 || text.charCodeAt(pos - 1) === 10) {
      const nl = text.indexOf("\n", pos);
      const line = nl < 0 ? text.slice(pos) : text.slice(pos, nl);
      const note = NOTE_HEAD.exec(line);
      const name = note?.[1];
      if (note && name && !seen.has(name)) {
        const path = getPath(name);
        if (path) {
          seen.add(name);
          const poster = getPoster(name);
          const entry: SentVideo = {
            name,
            path,
            length: note[2]!,
            width: Number(note[3]),
            height: Number(note[4]),
          };
          if (poster) entry.poster = poster;
          framed.push(entry);
        }
      }
      pos = nl < 0 ? -1 : text.indexOf(NOTE_PREFIX, nl + 1);
    } else {
      pos = text.indexOf(NOTE_PREFIX, pos + 1);
    }
  }
}

/// The videos `row` sent, in the order their notes come, then those that went without frames. Read
/// from the row as acpmux recorded it, before the bubble leaves the notes and frames out
/// (`withoutVideoFrames`).
export function sentVideosOf(
  row: Pick<AcpmuxRow, "text" | "images" | "inlineParts" | "retryAttachments">,
): SentVideo[] {
  // The pane's own send, before acpmux's echo: the row keeps the chips it sent (direct.ts), and a
  // video is its tile from the first frame, its poster the chip's, so the echo changes nothing on
  // screen (Leo, 2026-11-07: "know beforehand the size we're going to go for"; "it just sort of
  // needs to readjust and pop up for the video preview").
  const chips = composerVideos(row);
  if (chips.length && chips.every((chip) => chip.poster)) return chips;
  const inlineParts = row.inlineParts;
  const textHasNote = Boolean(row.text && row.text.includes(NOTE_PREFIX));
  let partsHaveNote = false;
  let partsHaveFile = false;
  if (inlineParts) {
    for (let i = 0; i < inlineParts.length; i += 1) {
      const part = inlineParts[i]!;
      if (part.kind === "text") {
        if (!partsHaveNote && part.text.includes(NOTE_PREFIX)) partsHaveNote = true;
      } else if (part.kind === "file") {
        partsHaveFile = true;
      }
    }
  }
  if (!textHasNote && !partsHaveNote && !partsHaveFile) {
    return chips;
  }

  let posterByName: Map<string, PromptImage> | undefined;
  const getPoster = (name: string): PromptImage | undefined => {
    if (posterByName === undefined) {
      posterByName = new Map<string, PromptImage>();
      const indexImage = (image: PromptImage) => {
        const imgName = image.name;
        if (!imgName) return;
        let idx = imgName.indexOf(FRAME_AT);
        while (idx >= 0) {
          const prefix = imgName.slice(0, idx);
          if (!posterByName!.has(prefix)) posterByName!.set(prefix, image);
          idx = imgName.indexOf(FRAME_AT, idx + 1);
        }
      };
      if (row.images) {
        for (let i = 0; i < row.images.length; i += 1) indexImage(row.images[i]!);
      }
      if (inlineParts) {
        for (let i = 0; i < inlineParts.length; i += 1) {
          const part = inlineParts[i]!;
          if (part.kind === "image") indexImage(part as PromptContentPart & PromptImage);
        }
      }
    }
    return posterByName.get(name);
  };

  let pathByName: Map<string, string> | undefined;
  const getPath = (name: string): string | undefined => {
    if (pathByName === undefined) {
      pathByName = new Map<string, string>();
      if (inlineParts) {
        for (let i = 0; i < inlineParts.length; i += 1) {
          const part = inlineParts[i]!;
          if (part.kind === "file" && part.uri && !pathByName.has(part.name)) {
            const path = attachmentPath(part.uri);
            if (path) pathByName.set(part.name, path);
          }
        }
      }
      const attachments = row.retryAttachments;
      if (attachments) {
        for (let i = 0; i < attachments.length; i += 1) {
          const chip = attachments[i]!;
          if (chip.kind === "link" && chip.path && !pathByName.has(chip.name)) {
            pathByName.set(chip.name, chip.path);
          }
        }
      }
    }
    return pathByName.get(name);
  };

  const framed: SentVideo[] = [];
  if (textHasNote || partsHaveNote) {
    const seen = new Set<string>();
    if (textHasNote && row.text) collectFramedFromText(row.text, getPath, seen, framed, getPoster);
    if (partsHaveNote && inlineParts) {
      for (let i = 0; i < inlineParts.length; i += 1) {
        const part = inlineParts[i]!;
        if (part.kind === "text" && part.text.includes(NOTE_PREFIX)) {
          collectFramedFromText(part.text, getPath, seen, framed, getPoster);
        }
      }
    }
  }

  if (chips.length) {
    // A chip the host never read takes what its note says, when it went with frames all the same; a
    // second copy of one recording (another path, the same name) takes it too.
    let byNamePath: Map<string, SentVideo> | undefined;
    let byName: Map<string, SentVideo> | undefined;
    if (framed.length > 4 && chips.length > 4) {
      byNamePath = new Map<string, SentVideo>();
      byName = new Map<string, SentVideo>();
      for (let i = 0; i < framed.length; i += 1) {
        const video = framed[i]!;
        const npKey = `${video.name}\u0000${video.path ?? ""}`;
        if (!byNamePath.has(npKey)) byNamePath.set(npKey, video);
        if (!byName.has(video.name)) byName.set(video.name, video);
      }
    }
    const merged: SentVideo[] = [];
    for (let i = 0; i < chips.length; i += 1) {
      const chip = chips[i]!;
      let note: SentVideo | undefined;
      if (!chip.poster && framed.length > 0) {
        if (byNamePath && byName) {
          note = byNamePath.get(`${chip.name}\u0000${chip.path ?? ""}`) ?? byName.get(chip.name);
        } else {
          note = sentVideoFor(chip, framed);
        }
      }
      // Its note's poster and length, in the box its chip had, at its own path.
      if (note) {
        const entry: SentVideo = { ...note, path: chip.path };
        if (chip.shape) entry.shape = chip.shape;
        merged.push(entry);
      } else {
        merged.push(chip);
      }
    }
    return merged;
  }

  if (!partsHaveFile || !inlineParts) return framed;

  // acpmux's record of a video that went as its link alone: its file part, a movie by its type or name.
  // Every file part is a video of its own path: the same recording attached twice went as two
  // uploads, one name at two paths, and only the first had a tile while the second drew as a
  // "Screen Recording ... .mov 179.9 MB" file chip under it (Leo, 2026-11-22: "what is this situation
  // with these attachments"). A copy takes its note's poster and length: one note names them both.
  const framedCount = framed.length;
  const out: SentVideo[] = framedCount ? [...framed] : [];
  const outKeys = new Set<string>();
  const framedByName = framedCount > 0 ? new Map<string, SentVideo>() : undefined;
  for (let i = 0; i < framedCount; i += 1) {
    const video = framed[i]!;
    outKeys.add(`${video.name}\u0000${video.path ?? ""}`);
    if (!framedByName!.has(video.name)) framedByName!.set(video.name, video);
  }
  for (let i = 0; i < inlineParts.length; i += 1) {
    const part = inlineParts[i]!;
    if (part.kind !== "file" || !isVideoFile(part.name, part.mimeType)) continue;
    const path = attachmentPath(part.uri);
    if (!path) continue;
    const key = `${part.name}\u0000${path}`;
    if (outKeys.has(key)) continue;
    outKeys.add(key);
    const note = framedByName?.get(part.name);
    // Its size: its note's, else what acpmux kept with its part (the pane sends it,
    // hub/prompt_images.rs), else the host's read of its file this page made (`noteVideoSize`), so its
    // tile has its box at once.
    const entry: SentVideo = note ? { ...note, path } : { name: part.name, path };
    if (!(note?.width && note.height)) {
      if (part.width && part.height) {
        entry.width = part.width;
        entry.height = part.height;
      } else {
        const size = readVideoSize(path);
        if (size) {
          entry.width = size.width;
          entry.height = size.height;
        }
      }
    }
    out.push(entry);
  }
  return out;
}

/// The videos the pane's own row sent, read from the composer's chips (their poster, length and
/// size, composer/videoAttachments.ts): the row the pane draws the moment it sends has no frames
/// note (its text is what the bubble reads). A chip the host could not read, or whose frames were
/// left off (`withoutFrames`), is still its tile, with what the chip knows.
function composerVideos(row: Pick<AcpmuxRow, "retryAttachments">): SentVideo[] {
  const attachments = row.retryAttachments;
  if (!attachments || attachments.length === 0) return [];
  // The same recording attached twice is one video (`withoutRepeatedVideos`).
  let seen: Set<string> | undefined;
  const out: SentVideo[] = [];
  for (let i = 0; i < attachments.length; i += 1) {
    const chip = attachments[i]!;
    if (chip.kind !== "link" || !chip.path || !isVideoFile(chip.path, chip.mimeType)) continue;
    const key = `${chip.name}\n${chip.size}`;
    if (seen === undefined) seen = new Set();
    if (seen.has(key)) continue;
    seen.add(key);
    const shape =
      chip[localDraftShape]?.forSend() ?? (chip.videoShape || chip.video ? chipVideoRatio(chip) : undefined);
    const entry: SentVideo = { name: chip.name, path: chip.path };
    const video = chip.video;
    if (video) {
      entry.length = lengthOf(video.durationMs);
      entry.width = video.width;
      entry.height = video.height;
      entry.poster = { id: `${chip.id}:poster`, mimeType: "image/jpeg", src: video.poster };
    }
    if (shape) entry.shape = shape;
    out.push(entry);
  }
  return out;
}

/// Whether a sent file is a video: its type says so, or its name is a movie's the host reads.
function isVideoFile(name: string, mimeType: string | undefined): boolean {
  return Boolean(mimeType?.startsWith("video/")) || isVideoName(name);
}

/// Whether a recorded file part is one of `videos`: the tile draws it, not a file chip. By its
/// path, else by its name: the same recording attached a second time goes as a second upload of it
/// (another path), and it is still that video, never a file chip beside its tile (Leo, 2026-11-22:
/// "What is this situation man with these attachments!?").
export function sentVideoOf(
  part: Exclude<PromptContentPart, { kind: "text" | "image" }>,
  videos: readonly SentVideo[],
): SentVideo | undefined {
  if (part.kind !== "file" || !part.uri) return undefined;
  return sentVideoFor({ name: part.name, path: attachmentPath(part.uri) }, videos);
}

/// The video of `videos` a file of `name` at `path` is (`sentVideoOf`): the one at its path, else
/// the one of its name.
export function sentVideoFor(
  file: { name: string; path?: string },
  videos: readonly SentVideo[],
): SentVideo | undefined {
  let fallback: SentVideo | undefined;
  for (let i = 0; i < videos.length; i += 1) {
    const video = videos[i]!;
    if (video.name !== file.name) continue;
    if (video.path === file.path) return video;
    if (fallback === undefined) fallback = video;
  }
  return fallback;
}

/// `parts` with each video once: a second part that is a video already drawn (the same recording
/// attached again: its name and size, whichever upload of it the part names) draws nothing, so one
/// video is one tile. UserBubble.tsx draws these and the row's estimate (bubbleParts.ts
/// `bubbleLayout`) measures them.
export function withoutRepeatedVideos<T extends PromptContentPart>(
  parts: readonly T[],
  videos: readonly SentVideo[],
): T[] {
  if (videos.length === 0) return parts.slice();
  let byNamePath: Map<string, SentVideo> | undefined;
  let byName: Map<string, SentVideo> | undefined;
  if (videos.length > 4 && parts.length > 4) {
    byNamePath = new Map<string, SentVideo>();
    byName = new Map<string, SentVideo>();
    for (let i = 0; i < videos.length; i += 1) {
      const video = videos[i]!;
      const npKey = `${video.name}\u0000${video.path ?? ""}`;
      if (!byNamePath.has(npKey)) byNamePath.set(npKey, video);
      if (!byName.has(video.name)) byName.set(video.name, video);
    }
  }
  const drawn = new Set<string>();
  const out: T[] = [];
  for (let i = 0; i < parts.length; i += 1) {
    const given = parts[i]!;
    const part: PromptContentPart = given;
    if (part.kind === "text" || part.kind === "image") {
      out.push(given);
      continue;
    }
    let video: SentVideo | undefined;
    if (part.kind === "file" && part.uri) {
      if (byNamePath && byName) {
        const fallback = byName.get(part.name);
        if (fallback) {
          const path = attachmentPath(part.uri);
          video = (path !== undefined ? byNamePath.get(`${part.name}\u0000${path}`) : undefined) ?? fallback;
        }
      } else {
        video = sentVideoOf(part, videos);
      }
    }
    if (!video) {
      out.push(given);
      continue;
    }
    const key = `${video.name}\n${part.size ?? ""}`;
    if (drawn.has(key)) continue;
    drawn.add(key);
    out.push(given);
  }
  return out;
}

/// The sizes the host read of videos sent without frames (SentVideoTile.tsx `video.info`), by path:
/// a tile drawn again, and the row's estimate (model.ts), take the box the read gave from the first
/// frame. The most recent READ_SIZES_KEPT are kept.
const readSizes = new Map<string, { width: number; height: number }>();
const READ_SIZES_KEPT = 256;

function readVideoSize(path: string): { width: number; height: number } | undefined {
  const size = readSizes.get(path);
  if (size) {
    readSizes.delete(path);
    readSizes.set(path, size);
  }
  return size;
}

/// Keeps the size the host read of the video at `path`.
export function noteVideoSize(path: string, size: { width: number; height: number }): void {
  readSizes.delete(path);
  readSizes.set(path, { width: size.width, height: size.height });
  if (readSizes.size > READ_SIZES_KEPT) readSizes.delete(readSizes.keys().next().value!);
}
