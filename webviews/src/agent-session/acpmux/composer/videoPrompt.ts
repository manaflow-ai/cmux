// What an agent gets for an attached video: its link, then a note naming the video and the time of
// each frame, then each frame as a one-line label with its time (and whether a scene starts there)
// and its image block (Leo, 2026-11-01, after a 16 s mp4 went
// to Claude Code as its path alone and the agent ran ffmpeg to see it: "i feel like cmux-next should
// give u better tools to deal with this kind of thing"). An agent cannot watch a video; the frames
// the host read on attach (`video.info`, videoAttachments.ts) are what it looks at. The note and the
// frames are for the agent: the sent bubble draws the video's own tile, never them
// (`withoutVideoFrames`), before acpmux's echo and after a reload alike.
import type { ComposerAttachment, PromptBlock } from "../attachments";
import type { PromptContentPart, PromptImage } from "../model";
import type { VideoFrame, VideoInfo } from "./videoAttachments";

/// A time in a video as the note and each frame's name say it: `m:ss.d`, or `h:mm:ss.d` from an hour.
export function frameTime(ms: number): string {
  const tenths = Math.max(0, Math.round(ms / 100));
  const h = Math.floor(tenths / 36_000);
  const m = Math.floor((tenths % 36_000) / 600);
  const s = (tenths % 600) / 10;
  const ss = s.toFixed(1).padStart(4, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${ss}` : `${m}:${ss}`;
}

/// A video's length as the note says it: `m:ss`, or `h:mm:ss`.
export function lengthOf(ms: number): string {
  const total = Math.max(1, Math.round(ms / 1000));
  const h = Math.floor(total / 3600);
  const m = Math.floor((total % 3600) / 60);
  const s = String(total % 60).padStart(2, "0");
  return h > 0 ? `${h}:${String(m).padStart(2, "0")}:${s}` : `${m}:${s}`;
}

/// The name of a frame's image block: the video's name and the frame's time. The bubble knows a
/// frame by it (`isVideoFrameName`); acpmux keeps it with the image (prompt_images.rs `decode`).
export function frameName(video: string, atMs: number): string {
  // l10n-allow: an image block's name for the agent (prompt_images.rs), matched by FRAME_NAME, not UI.
  return `${video} frame at ${frameTime(atMs)}`;
}

const FRAME_NAME = /\.(mov|mp4|m4v) frame at \d+(:\d{2}){1,2}\.\d$/i;
const VIDEO_HEAD_RE = /^Frames from the video .+ \((\d[\d:]*), (\d+)×(\d+)\), in order, at: /;
const FRAME_AT_RE = / frame at (\d+(?::\d{2}){1,2}\.\d)$/;
const VIDEO_NAME_STRIP_RE = / frame at [\d:.]+$/;
const FRAMES_NOTE_PARSE_RE = /^Frames from the video (.+) \((\d[\d:]*), \d+×\d+\), in order, at: (.+)\.$/;
const MULTI_NL_RE = /\n{3,}/g;
const TRAIL_NL_RE = /\n+$/;
const FRAMES_NOTE_PREFIX = "Frames from the video ";

/// Whether `name` is a video frame's image block name (`frameName`).
export function isVideoFrameName(name: string | undefined): boolean {
  return typeof name === "string" && name.length >= 20 && name.includes(":") && FRAME_NAME.test(name);
}

/// The label that goes before a frame's image: its name, and where a scene starts, so.
export function frameLabel(video: string, atMs: number, scene: boolean): string {
  // l10n-allow: text for the agent, sent in the prompt, not UI.
  return scene ? `${frameName(video, atMs)} (new scene)` : frameName(video, atMs);
}

/// A `m:ss[.d]` or `h:mm:ss[.d]` time in milliseconds, or undefined.
function timeMs(text: string): number | undefined {
  const c1 = text.indexOf(":");
  if (c1 < 0) return undefined;
  const c2 = text.indexOf(":", c1 + 1);
  if (c2 < 0) {
    const m = Number(text.slice(0, c1));
    const s = Number(text.slice(c1 + 1));
    if (!Number.isFinite(m) || !Number.isFinite(s)) return undefined;
    return Math.round((m * 60 + s) * 1000);
  }
  if (text.indexOf(":", c2 + 1) >= 0) return undefined;
  const h = Number(text.slice(0, c1));
  const m = Number(text.slice(c1 + 1, c2));
  const s = Number(text.slice(c2 + 1));
  if (!Number.isFinite(h) || !Number.isFinite(m) || !Number.isFinite(s)) return undefined;
  return Math.round(((h * 60 + m) * 60 + s) * 1000);
}

/// The video a sent prompt's saved frames make again (for Retry and Edit after a reload, whose file
/// part keeps no `video`): its frames note (`framesNote`) gives its length and size, each frame's
/// image name (`frameName`) its time, and its label whether a scene starts there. Undefined without
/// the note or a frame.
export function videoFromFrames(
  note: string | undefined,
  frames: readonly { name: string; data: string; scene: boolean }[],
): VideoInfo | undefined {
  if (!note || !note.startsWith(FRAMES_NOTE_PREFIX)) return undefined;
  const head = VIDEO_HEAD_RE.exec(note);
  const durationMs = head ? timeMs(head[1]!) : undefined;
  if (!head || durationMs === undefined) return undefined;
  const kept: VideoFrame[] = [];
  for (let i = 0; i < frames.length; i += 1) {
    const frame = frames[i]!;
    const at = FRAME_AT_RE.exec(frame.name);
    const atMs = at ? timeMs(at[1]!) : undefined;
    if (atMs !== undefined) {
      const entry: VideoFrame = { atMs, data: frame.data };
      if (frame.scene) entry.scene = true;
      kept.push(entry);
    }
  }
  if (kept.length === 0) return undefined;
  return {
    durationMs,
    width: Number(head[2]),
    height: Number(head[3]),
    poster: `data:image/jpeg;base64,${kept[0]!.data}`,
    frames: kept,
  };
}

const NO_FRAME_TEXT: FrameText = () => false;

/// A matcher for the text a prompt carried for the agent only, given the names of the prompt's images:
/// a frames note of a video whose frames it carries, and the label of each such frame (its image's
/// name, with or without "(new scene)"). Text only like one, with no such frame image in the prompt,
/// is the person's own and stays.
export type FrameText = (text: string) => boolean;
export function frameTextOf(names: Iterable<string | undefined>): FrameText {
  let labels: Set<string> | undefined;
  let notes: string[] | undefined;
  for (const name of names) {
    if (!isVideoFrameName(name)) continue;
    if (labels === undefined) labels = new Set();
    if (notes === undefined) notes = [];
    labels.add(name!).add(`${name} (new scene)`);
    const video = name!.replace(VIDEO_NAME_STRIP_RE, "");
    // l10n-allow: matches framesNote's text for the agent, not UI.
    const head = `${FRAMES_NOTE_PREFIX}${video} (`;
    if (!notes.includes(head)) notes.push(head);
  }
  if (!labels) return NO_FRAME_TEXT;
  const labelSet = labels;
  const noteHeads = notes!;
  return (text) => {
    if (labelSet.has(text)) return true;
    if (!isFramesNote(text)) return false;
    for (let i = 0; i < noteHeads.length; i += 1) {
      if (text.startsWith(noteHeads[i]!)) return true;
    }
    return false;
  };
}

/// The names of the images in `blocks` (a prompt's), for `frameTextOf`.
export function imageNames(blocks: readonly PromptBlock[]): (string | undefined)[] {
  const out: (string | undefined)[] = [];
  for (let i = 0; i < blocks.length; i += 1) {
    const block = blocks[i]!;
    if (block.type === "image") out.push(block.name);
  }
  return out;
}

/// The names of a row's images and image parts, for `frameTextOf`.
export function rowImageNames(row: {
  images?: readonly { name?: string }[];
  inlineParts?: readonly PromptContentPart[];
}): (string | undefined)[] {
  const out: (string | undefined)[] = [];
  if (row.images) {
    for (let i = 0; i < row.images.length; i += 1) out.push(row.images[i]!.name);
  }
  if (row.inlineParts) {
    for (let i = 0; i < row.inlineParts.length; i += 1) {
      const part = row.inlineParts[i]!;
      if (part.kind === "image") out.push(part.name);
    }
  }
  return out;
}

/// The note that comes before a video's frames: one line, so the bubble can leave it out whole.
export function framesNote(video: string, durationMs: number, width: number, height: number, times: number[]) {
  let at = "";
  for (let i = 0; i < times.length; i += 1) {
    if (i > 0) at += ", ";
    at += frameTime(times[i]!);
  }
  // l10n-allow: text for the agent, sent in the prompt, not UI.
  return `Frames from the video ${video} (${lengthOf(durationMs)}, ${width}×${height}), in order, at: ${at}.`;
}

const NOTE = /^Frames from the video .+ \(\d[\d:]*, \d+×\d+\), in order, at: \d[\d:., ]*\.$/;
/// What a video's frames note (`framesNote`) says of it: its name, its length and how many frames
/// follow. Undefined for any other text.
export function framesNoteVideo(text: string): { name: string; durationMs: number; frames: number } | undefined {
  if (!isFramesNote(text)) return undefined;
  const head = FRAMES_NOTE_PARSE_RE.exec(text);
  const durationMs = head ? timeMs(head[2]!) : undefined;
  if (!head || durationMs === undefined) return undefined;
  const list = head[3]!;
  let frames = 1;
  for (let at = list.indexOf(", "); at >= 0; at = list.indexOf(", ", at + 2)) frames += 1;
  return { name: head[1]!, durationMs, frames };
}
/// Whether `text` is a video's frames note (`framesNote`).
export function isFramesNote(text: string): boolean {
  return text.startsWith(FRAMES_NOTE_PREFIX) && NOTE.test(text);
}

/// The blocks that go after a video link chip's resource_link: its frames note and its frames.
/// Nothing for any other chip, or a video whose frames were not read.
export function videoFrameBlocks(attachment: ComposerAttachment): PromptBlock[] {
  const video = attachment.kind === "link" ? attachment.video : undefined;
  if (!video?.frames.length) return [];
  const frames = video.frames;
  const times: number[] = [];
  for (let i = 0; i < frames.length; i += 1) times.push(frames[i]!.atMs);
  const blocks: PromptBlock[] = [
    {
      type: "text",
      text: framesNote(attachment.name, video.durationMs, video.width, video.height, times),
    },
  ];
  for (let i = 0; i < frames.length; i += 1) {
    const frame = frames[i]!;
    blocks.push(
      { type: "text", text: frameLabel(attachment.name, frame.atMs, frame.scene === true) },
      { type: "image", mimeType: "image/jpeg", data: frame.data, name: frameName(attachment.name, frame.atMs) },
    );
  }
  return blocks;
}

/// `chips` without their videos' frames: for an agent that takes no images, and for a prompt too
/// large for one acpmux message once its previews went as links (promptBudget.ts).
export function withoutFrames(chips: ComposerAttachment[]): ComposerAttachment[] {
  let hasFrames = false;
  for (let i = 0; i < chips.length; i += 1) {
    if (chips[i]!.video?.frames.length) {
      hasFrames = true;
      break;
    }
  }
  if (!hasFrames) return chips;
  const out: ComposerAttachment[] = [];
  for (let i = 0; i < chips.length; i += 1) {
    const chip = chips[i]!;
    out.push(chip.video?.frames.length ? { ...chip, video: { ...chip.video, frames: [] } } : chip);
  }
  return out;
}

/// A sent prompt's row without its videos' frames, frames notes and frame labels, which went to the
/// agent only: its images, its recorded parts, and the note and label lines of its text. With paste
/// ranges only its last lines go (a strip prompt's attachments, and so their notes, come after its
/// text and pastes, so no range moves); without, every such line goes (a video placed mid-text).
export function withoutVideoFrames<
  Row extends { text?: string; images?: PromptImage[]; inlineParts?: PromptContentPart[]; pasted?: unknown[] },
>(row: Row): Row {
  let hasVideoFrame = false;
  if (row.images) {
    for (let i = 0; i < row.images.length; i += 1) {
      if (isVideoFrameName(row.images[i]!.name)) {
        hasVideoFrame = true;
        break;
      }
    }
  }
  if (!hasVideoFrame && row.inlineParts) {
    for (let i = 0; i < row.inlineParts.length; i += 1) {
      const part = row.inlineParts[i]!;
      if (part.kind === "image" && isVideoFrameName(part.name)) {
        hasVideoFrame = true;
        break;
      }
    }
  }
  if (!hasVideoFrame) return row;

  const isFrame = frameTextOf(rowImageNames(row));
  const images = row.images?.filter((image) => !isVideoFrameName(image.name));
  const parts = row.inlineParts?.filter((part) =>
    part.kind === "image" ? !isVideoFrameName(part.name) : !(part.kind === "text" && isFrame(part.text)),
  );
  const text = row.text === undefined ? undefined : withoutFramesNotes(row.text, isFrame, !row.pasted?.length);
  if (images?.length === row.images?.length && parts?.length === row.inlineParts?.length && text === row.text)
    return row;
  const next: Row = { ...row };
  if (row.images) next.images = images;
  if (row.inlineParts) next.inlineParts = parts;
  if (text !== undefined) next.text = text;
  return next;
}

/// `text` without the frames notes and frame labels (`isFrame`, from `frameTextOf`) on its last lines,
/// or on any line (`anywhere`).
export function withoutFramesNotes(text: string, isFrame: FrameText, anywhere = false): string {
  if (isFrame === NO_FRAME_TEXT) return text;
  const lines = text.split("\n");
  if (anywhere) {
    let kept: string[] | undefined;
    for (let i = 0; i < lines.length; i += 1) {
      const line = lines[i]!;
      if (isFrame(line)) {
        if (kept === undefined) kept = lines.slice(0, i);
      } else if (kept) {
        kept.push(line);
      }
    }
    return kept ? kept.join("\n").replace(MULTI_NL_RE, "\n\n").replace(TRAIL_NL_RE, "") : text;
  }
  let end = lines.length;
  while (end > 0 && isFrame(lines[end - 1]!)) end -= 1;
  return end === lines.length ? text : lines.slice(0, end).join("\n").replace(TRAIL_NL_RE, "");
}
