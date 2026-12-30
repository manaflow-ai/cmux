// A turn's frames: pictures acpmux keeps of the chat's page while the turn ran (the sibling lane's
// `_acpmux/turn_frames`, capability `turn-frames-v1`). The strip under a turn's edited-files card
// (TurnFramesStrip.tsx) and the dockable preview (FramesDock.tsx) both read them. This file is the
// only place that knows the wire shape: the daemon's exact reply is fixed here, in `readFrame`
// and the two request builders, and nothing else changes.
//
// Wire shape coded against (adjust here when the daemon's lands):
//   `_acpmux/turn_frames {sessionId, turnId}`   -> {frames: [Frame]}
//   `_acpmux/turn_frames {sessionId, sinceSeq}` -> {frames: [Frame], seq}   (the newest since)
//   Frame = {index, trigger, at, thumb, full, width, height, distance}; `thumb` and `full` are data
//   URLs or `{mimeType, data}`. A `full` that is a handle, not a picture, falls back to the thumb.
// The CSP is `img-src data:`, so only data URLs ever reach an <img>.

export const TURN_FRAMES_CAPABILITY = "turn-frames-v1";
export const TURN_FRAMES_METHOD = "_acpmux/turn_frames";

export type TurnFrame = {
  index: number;
  /// What took the frame (`turn-start`, `edit`, `navigation`, `turn-end`, ...): shown as a caption.
  trigger: string;
  /// Epoch milliseconds.
  at: number;
  /// Data URL of the small picture.
  thumb: string;
  /// Data URL of the whole picture (the thumb when the daemon sent only a handle).
  full: string;
  width: number;
  height: number;
  /// How far this frame is from the one before it (0 for the first), `0..1`.
  distance: number;
};

const num = (value: unknown, fallback = 0): number =>
  typeof value === "number" && Number.isFinite(value) ? value : fallback;

const DATA_IMAGE_URL_RE = /^data:image\/[a-z0-9.+-]+;base64,/i;
const IMAGE_MIME_RE = /^image\/[a-z0-9.+-]+$/;

function isSubtypeChar(code: number): boolean {
  return (code >= 97 && code <= 122) || (code >= 48 && code <= 57) || code === 46 || code === 43 || code === 45;
}

function isDataImageBase64(value: string): boolean {
  if (value.length < 20) return false;
  // Fast path for standard lowercase `data:image/<subtype>;base64,` URLs.
  if (value.startsWith("data:image/")) {
    let i = 11;
    while (i < value.length && isSubtypeChar(value.charCodeAt(i))) i += 1;
    if (i > 11 && value.startsWith(";base64,", i)) return true;
  }
  return DATA_IMAGE_URL_RE.test(value);
}

function isImageMime(value: string): boolean {
  if (value.length < 7 || !value.startsWith("image/")) return false;
  if (value === "image/png" || value === "image/jpeg" || value === "image/webp") return true;
  return IMAGE_MIME_RE.test(value);
}

/// A data URL from a string that is one, or from `{mimeType, data}` (as `_acpmux/turn_shots` sends).
export function pictureOf(value: unknown): string | undefined {
  if (typeof value === "string") return isDataImageBase64(value) ? value : undefined;
  if (!value || typeof value !== "object") return undefined;
  const { mimeType, data } = value as { mimeType?: unknown; data?: unknown };
  if (typeof data !== "string" || !data) return undefined;
  const type = typeof mimeType === "string" && isImageMime(mimeType) ? mimeType : "image/png";
  return `data:${type};base64,${data}`;
}

/// One frame from the wire; undefined when it has no picture to draw.
export function readFrame(value: unknown, position = 0): TurnFrame | undefined {
  if (!value || typeof value !== "object") return undefined;
  const frame = value as Record<string, unknown>;
  const thumbPic = pictureOf(frame.thumb);
  const fullPic = pictureOf(frame.full);
  const thumb = thumbPic ?? fullPic;
  if (!thumb) return undefined;
  return {
    index: num(frame.index, position),
    trigger: typeof frame.trigger === "string" ? frame.trigger : "",
    at: num(frame.at),
    thumb,
    full: fullPic ?? thumb,
    width: num(frame.width),
    height: num(frame.height),
    distance: num(frame.distance),
  };
}

/// A reply's frames, in order and without duplicate indexes (the last of an index wins).
export function readFrames(reply: unknown): TurnFrame[] {
  const list = reply && typeof reply === "object" ? (reply as { frames?: unknown }).frames : undefined;
  if (!Array.isArray(list) || list.length === 0) return [];
  const out: TurnFrame[] = [];
  let lastIndex = -Infinity;
  let byIndex: Map<number, TurnFrame> | undefined;
  for (let position = 0; position < list.length; position += 1) {
    const frame = readFrame(list[position], position);
    if (!frame) continue;
    if (byIndex !== undefined) {
      byIndex.set(frame.index, frame);
    } else if (frame.index > lastIndex) {
      out.push(frame);
      lastIndex = frame.index;
    } else {
      byIndex = new Map<number, TurnFrame>();
      for (let i = 0; i < out.length; i += 1) {
        const existing = out[i]!;
        byIndex.set(existing.index, existing);
      }
      byIndex.set(frame.index, frame);
    }
  }
  if (byIndex === undefined) return out;
  return [...byIndex.values()].sort((a, b) => a.index - b.index);
}

/// The newest frame of a latest-since-seq reply and the seq to ask from next (the reply's own,
/// else the one asked from).
export function readLatest(reply: unknown, asked: number): { frame?: TurnFrame; seq: number } {
  if (!reply || typeof reply !== "object") return { frame: undefined, seq: asked };
  const record = reply as { frames?: unknown; seq?: unknown };
  const seq = num(record.seq, asked);
  const list = record.frames;
  if (!Array.isArray(list) || list.length === 0) return { frame: undefined, seq };
  // Walk backwards: replies usually arrive in ascending index order, and on duplicate indexes the
  // last valid occurrence wins. Once the highest index is seen, earlier lower-or-equal indexes skip
  // picture decoding entirely.
  let bestFrame: TurnFrame | undefined;
  let bestIndex = -Infinity;
  for (let position = list.length - 1; position >= 0; position -= 1) {
    const item = list[position];
    if (!item || typeof item !== "object") continue;
    const candidateIndex = num((item as Record<string, unknown>).index, position);
    if (bestFrame !== undefined && candidateIndex <= bestIndex) continue;
    const frame = readFrame(item, position);
    if (frame) {
      bestFrame = frame;
      bestIndex = frame.index;
    }
  }
  return { frame: bestFrame, seq };
}

export const turnFramesParams = (sessionId: string, turnId: string) => ({ sessionId, turnId });
/// One frame with its whole picture: the list leaves `full` out to keep the reply small.
export const frameFullParams = (sessionId: string, turnId: string, index: number) => ({ sessionId, turnId, index });
export const latestFrameParams = (sessionId: string, sinceSeq: number) => ({ sessionId, sinceSeq });

/// What the pane provides: the frames of the turn that holds a row, and the live read.
export type TurnFramesReader = {
  /// Changes when a turn ends, so cards re-read.
  version?: string;
  peek(rowId: string): { frames: TurnFrame[] } | undefined;
  read(rowId: string): Promise<TurnFrame[]>;
  /// Frame `index`'s whole picture (a data URL), fetched when the image viewer opens it; undefined
  /// when the daemon has none, and the viewer keeps the thumb.
  full?(rowId: string, index: number): Promise<string | undefined>;
};
