// One shape for an attached video, from its paste to its sent message (Leo, 2026-11-10: "the preview
// placeholder boxes are incongruent between the initial load, then the second load, and the chat
// attachment itself. the calculations are not right"). The shape is the video's own width over
// height, held between VIDEO_RATIO's bounds, read once from the file's header when it is pasted,
// dropped or picked (a few small reads, never its media). The composer's loading tile, its chip with
// or without the poster, and the sent message's tile all draw that one shape, each at its own
// height; a video whose header gives no size is the square (Leo, 2026-10-26: "Just do the square").
// The host's read (`video.info`) only fills the box with the poster: it never sizes it.

/// The narrowest and widest a video's tile draws, as width over height, in the composer and in the
/// sent message alike (conversation/userBubbleModel.ts sentVideoSize reads this rule too, so the two
/// are one shape; Leo, 2026-11-22: "having this square is kinda strange"). As wide as an image's
/// thumbnail goes (imageWork.ts thumbRatio, 4:1), so a 16:9 or a short wide screen recording is its
/// own shape, whole; a tall phone recording is cropped to 3:4 rather than drawn as a sliver the play
/// glyph and its × do not fit.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

export const VIDEO_RATIO = { min: 0.75, max: 4 } as const;

/// The tile's width over its height for a video of `size`: its own shape within VIDEO_RATIO, the
/// square while no size is known.
export function videoRatio(size: { width?: number; height?: number } | undefined): number {
  if (!size?.width || !size.height) return 1;
  return Math.min(VIDEO_RATIO.max, Math.max(VIDEO_RATIO.min, size.width / size.height));
}

/// A chip's tile shape, kept from the paste on (`ComposerAttachment.videoShape`); for a chip that came
/// without one (a draft read back with its video), its video's.
export function chipVideoRatio(chip: { videoShape?: number; video?: { width: number; height: number } }): number {
  return chip.videoShape ?? videoRatio(chip.video);
}

/// The style that gives a video's tile its shape: its CSS (composerAttachments.css, markdownField.css
/// `[data-video-shape]`) makes the width this ratio of the tile's height, wherever the tile is drawn.
export function videoShapeStyle(ratio: number | undefined): Record<string, string> {
  return { "--acpmux-video-ratio": String(ratio ?? 1) };
}

/// How long a video's header may take to give its shape (its tile shows after attachmentIntakeModel.ts
/// SHAPE_WAIT_MS whatever, square until then): past this it stays square.
// motion-allow: a header read timeout, not a motion
export const VIDEO_HEADER_WAIT_MS = 120;

type Size = { width: number; height: number };
type Read = (at: number, length: number) => Promise<DataView>;

/// Nearby movie and track headers share one small file read. A recording with its metadata after
/// the media skips straight there, usually reading two 256-byte windows in total.
function headerReader(file: Blob): Read {
  let start = 0;
  let chunk = new ArrayBuffer(0);
  return async (at, length) => {
    const end = Math.min(file.size, at + length);
    if (at < start || end > start + chunk.byteLength) {
      chunk = await file.slice(at, at + Math.max(length, 256)).arrayBuffer();
      start = at;
    }
    const offset = at - start;
    return new DataView(chunk, offset, Math.min(end - at, chunk.byteLength - offset));
  };
}

const kind = (view: DataView, at: number) =>
  String.fromCharCode(view.getUint8(at), view.getUint8(at + 1), view.getUint8(at + 2), view.getUint8(at + 3));

/// Each box from `start` to `end`, its type and its body's bounds.
async function* boxes(read: Read, start: number, end: number) {
  let at = start;
  // A movie's top level has a handful of boxes and a track a few more: a bound against a corrupt file.
  for (let count = 0; at + 8 <= end && count < 64; count += 1) {
    const head = await read(at, 16);
    if (head.byteLength < 8) return;
    let size = head.getUint32(0);
    let body = at + 8;
    if (size === 1) {
      if (head.byteLength < 16) return;
      size = Number(head.getBigUint64(8));
      body = at + 16;
    } else if (size === 0) size = end - at;
    if (size < body - at || at + size > end) return;
    yield { type: kind(head, 4), body, end: at + size };
    at += size;
  }
}

/// The display size a track header (`tkhd`) gives: its width and height (16.16 fixed point) turned
/// by its matrix, so a phone recording held upright is tall. Undefined for a track with no picture.
function trackSize(view: DataView): Size | undefined {
  if (!view.byteLength) return undefined;
  const version = view.getUint8(0);
  // The matrix and size follow the version's times: 32-bit in version 0, 64-bit in version 1.
  const matrix = version === 1 ? 52 : 40;
  if (view.byteLength < matrix + 44) return undefined;
  const width = view.getUint32(matrix + 36) / 65536;
  const height = view.getUint32(matrix + 40) / 65536;
  if (!(width > 0 && height > 0)) return undefined;
  // a and b of the matrix (16.16): a quarter turn has a = 0.
  const a = view.getInt32(matrix);
  const b = view.getInt32(matrix + 4);
  const turned = a === 0 && b !== 0;
  return turned ? { width: height, height: width } : { width, height };
}

/// The picture size of the movie `file` (QuickTime or MP4) from its track headers, wherever its
/// `moov` is (a screen recording writes it after its media): undefined for a file that is not one.
export async function videoHeaderSize(file: Blob): Promise<Size | undefined> {
  const read = headerReader(file);
  for await (const top of boxes(read, 0, file.size)) {
    if (top.type !== "moov") continue;
    for await (const trak of boxes(read, top.body, top.end)) {
      if (trak.type !== "trak") continue;
      for await (const box of boxes(read, trak.body, trak.end)) {
        if (box.type !== "tkhd") continue;
        const size = trackSize(await read(box.body, Math.min(96, box.end - box.body)));
        if (size) return { width: Math.round(size.width), height: Math.round(size.height) };
        break;
      }
    }
    return undefined;
  }
  return undefined;
}

/// Each pasted file's one header read: the loading tile and the chip it becomes ask the same read.
const reads = new WeakMap<Blob, Promise<number | undefined>>();

/// The shape `file`'s tile takes from its first frame: its header's ratio (videoRatio) when the
/// header answers within VIDEO_HEADER_WAIT_MS, undefined after that (the tile is then square). Asked
/// again for the same file, the same answer: a late header never reshapes a tile already shown.
export function videoShapeOf(file: Blob): Promise<number | undefined> {
  let read = reads.get(file);
  if (!read) {
    read = new Promise<number | undefined>((resolve) => {
      const start = Date.now();
      let done = false;
      let deadline: ReturnType<typeof setTimeout> | undefined;
      let unsubscribe = () => {};
      const finish = (value: number | undefined) => {
        if (done) return;
        done = true;
        if (deadline !== undefined) {
          clearTimeout(deadline);
          deadline = undefined;
        }
        unsubscribe();
        resolve(value);
      };
      const arm = (now = Date.now()) => {
        if (done || deadline !== undefined || isPageHidden()) return;
        const remaining = Math.max(0, VIDEO_HEADER_WAIT_MS - Math.max(0, now - start));
        if (remaining === 0) {
          finish(undefined);
          return;
        }
        // timeout: an unreadable file must not hold its tile unseen (hibernates while hidden)
        deadline = setTimeout(() => {
          deadline = undefined;
          if (!done && !isPageHidden()) finish(undefined);
        }, remaining);
      };
      arm(start);
      if (!done) {
        unsubscribe = onPageVisibilityChange((hidden) => {
          if (hidden) {
            if (deadline !== undefined) {
              clearTimeout(deadline);
              deadline = undefined;
            }
            return;
          }
          arm();
        });
      }
      void videoHeaderSize(file)
        .catch(() => undefined)
        .then((size) => finish(size ? videoRatio(size) : undefined));
    });
    reads.set(file, read);
  }
  return read;
}
