// The pixel work of an attached image: its metadata-free preview and its chip's thumbnail. It runs
// in the image worker (imageWorker.ts, through imagePool.ts) so a pasted Retina screenshot never
// stalls typing (Leo, 2026-10-24: "they freeze the composer... this cannot be acceptable"), and
// here on the page only where no worker starts. Nothing in it touches the DOM.

/** Conservative shared preview size; original files stay available through session tools.
 * https://platform.claude.com/docs/en/build-with-claude/vision */
export const MAX_IMAGE_SIDE = 1568;
/** The bytes one attached image may have: past this it is re-encoded (as JPEG) or scaled down. */
export const IMAGE_BUDGET_BYTES = 1536 * 1024;

/// The steps an image that does not fit takes, in order: its longest side, then the JPEG quality.
/// A PNG source tries PNG at each side first (a screenshot's text stays sharp). Past the last step
/// the smallest try goes anyway: an image is never refused for its size (Leo, 2026-10-24: "we
/// shouldn't have this limit").
export const FIT_STEPS = [
  { side: MAX_IMAGE_SIDE, quality: 0.9 },
  { side: MAX_IMAGE_SIDE, quality: 0.8 },
  { side: 1200, quality: 0.75 },
  { side: 800, quality: 0.7 },
  { side: 512, quality: 0.6 },
] as const;

/** The most pixels a picture is decoded at to make its preview: past it, it goes as a file. A
 * 12K x 8K photo (96 MP) is about 400 MB of pixels while it is scaled. */
export const MAX_DECODE_PIXELS = 100_000_000;

/// How far into a JPEG its frame header is looked for: past its metadata segments (an iPhone's
/// can pass 64 KiB), at most this far.
const JPEG_SCAN_BYTES = 16 * 1024 * 1024;

type Base64Uint8Array = Uint8Array & { toBase64?: () => string };
type Base64Uint8ArrayConstructor = Uint8ArrayConstructor & { fromBase64?: (base64: string) => Uint8Array<ArrayBuffer> };

/// A PNG, GIF, JPEG or WebP's size from its header, without decoding it: `known` with no size when
/// it is one of those but its size cannot be read (it is then not decoded either); undefined for
/// another type.
export async function imageSize(
  file: Blob,
  cancelled?: () => boolean,
): Promise<{ known: true; width?: number; height?: number } | undefined> {
  const bytes = new Uint8Array(await file.slice(0, 64).arrayBuffer());
  const len = bytes.length;
  if (len < 2) return undefined;
  const b0 = bytes[0]!;
  const b1 = bytes[1]!;
  if (b0 === 0x89 && b1 === 0x50 && len >= 4 && bytes[2] === 0x4e && bytes[3] === 0x47) {
    if (len >= 24 && bytes[12] === 0x49 && bytes[13] === 0x48 && bytes[14] === 0x44 && bytes[15] === 0x52) {
      return {
        known: true,
        width: ((bytes[16]! << 24) | (bytes[17]! << 16) | (bytes[18]! << 8) | bytes[19]!) >>> 0,
        height: ((bytes[20]! << 24) | (bytes[21]! << 16) | (bytes[22]! << 8) | bytes[23]!) >>> 0,
      };
    }
    return { known: true };
  }
  if (b0 === 0x47 && b1 === 0x49 && len >= 3 && bytes[2] === 0x46) {
    return len >= 10
      ? { known: true, width: bytes[6]! | (bytes[7]! << 8), height: bytes[8]! | (bytes[9]! << 8) }
      : { known: true };
  }
  if (
    b0 === 0x52 &&
    b1 === 0x49 &&
    len >= 12 &&
    bytes[2] === 0x46 &&
    bytes[3] === 0x46 &&
    bytes[8] === 0x57 &&
    bytes[9] === 0x45 &&
    bytes[10] === 0x42 &&
    bytes[11] === 0x50
  ) {
    if (len >= 16 && bytes[12] === 0x56 && bytes[13] === 0x50 && bytes[14] === 0x38) {
      const tag = bytes[15]!;
      if (tag === 0x58 && len >= 30) {
        return {
          known: true,
          width: 1 + (bytes[24]! | (bytes[25]! << 8) | (bytes[26]! << 16)),
          height: 1 + (bytes[27]! | (bytes[28]! << 8) | (bytes[29]! << 16)),
        };
      }
      if (tag === 0x4c && len >= 25) {
        const bits = (bytes[21]! | (bytes[22]! << 8) | (bytes[23]! << 16) | (bytes[24]! << 24)) >>> 0;
        return { known: true, width: 1 + (bits & 0x3fff), height: 1 + ((bits >> 14) & 0x3fff) };
      }
      if (tag === 0x20 && len >= 30) {
        return {
          known: true,
          width: (bytes[26]! | (bytes[27]! << 8)) & 0x3fff,
          height: (bytes[28]! | (bytes[29]! << 8)) & 0x3fff,
        };
      }
    }
    return { known: true };
  }
  if (b0 === 0xff && b1 === 0xd8) {
    const dims = await jpegSize(file, cancelled);
    return dims ? { known: true, width: dims.width, height: dims.height } : { known: true };
  }
  return undefined;
}

/// A JPEG's size from its frame header (SOF0..SOF15 but DHT, JPG and DAC), segment by segment from
/// the file (reading only each segment's head), within JPEG_SCAN_BYTES.
async function jpegSize(file: Blob, cancelled?: () => boolean): Promise<{ width: number; height: number } | undefined> {
  let offset = 2;
  const end = Math.min(file.size, JPEG_SCAN_BYTES);
  while (offset + 9 <= end && !cancelled?.()) {
    const head = new Uint8Array(await file.slice(offset, offset + 9).arrayBuffer());
    if (head.length < 4 || head[0] !== 0xff) return undefined;
    const marker = head[1]!;
    if (marker === 0xff) {
      offset += 1;
      continue;
    }
    // Markers with no length: TEM and RST0..RST7.
    if (marker === 0x01 || (marker >= 0xd0 && marker <= 0xd7)) {
      offset += 2;
      continue;
    }
    if (marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc) {
      if (head.length < 9) return undefined;
      return { width: (head[7]! << 8) | head[8]!, height: (head[5]! << 8) | head[6]! };
    }
    if (marker === 0xd9 || marker === 0xda) return undefined;
    offset += 2 + ((head[2]! << 8) | head[3]!);
  }
  return undefined;
}

/** The largest picture of a type whose size is not read here (HEIC, TIFF, BMP, AVIF) that is
 * decoded: a 48 MP iPhone ProRAW HEIC is about 25 MB. */
export const MAX_UNSIZED_DECODE_BYTES = 40 * 1024 * 1024;

function isSizedType(type: string): boolean {
  return type === "image/png" || type === "image/jpeg" || type === "image/gif" || type === "image/webp";
}

export type Thumb = { url: string; width: number; height: number };
/// A fitted image: its type, its bytes as base64, and its chip's thumbnail when one could be drawn.
export type PreparedImage = { mimeType: "image/png" | "image/jpeg"; data: string; thumb?: Thumb };

export function base64(bytes: Uint8Array): string {
  const native = (bytes as Base64Uint8Array).toBase64;
  if (typeof native === "function") return native.call(bytes);
  let binary = "";
  for (let at = 0; at < bytes.length; at += 0x8000) binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
  return btoa(binary);
}

function canDraw(): boolean {
  return typeof createImageBitmap === "function" && typeof OffscreenCanvas === "function";
}

async function decodeFile(file: Blob): Promise<ImageBitmap | undefined> {
  if (!canDraw()) return undefined;
  // A picture past the pixel budget is never decoded (a 200-megapixel PNG is 800 MB of pixels):
  // it goes as a file, linked or uploaded, which the agent opens itself.
  // One whose size cannot be read is not decoded either: it may be any size. A picture the engine
  // converts (an iPhone's HEIC, TIFF, BMP, AVIF) has no header read here: past a file size no
  // phone photo reaches, it goes as a file.
  if (!isSizedType(file.type) && file.size > MAX_UNSIZED_DECODE_BYTES) return undefined;
  const size = await imageSize(file);
  if (size && (size.width === undefined || size.height === undefined)) return undefined;
  if (size?.width !== undefined && size.height !== undefined && size.width * size.height > MAX_DECODE_PIXELS)
    return undefined;
  return createImageBitmap(file);
}

/// A local file's display thumbnail. Only the small canvas result crosses back to the composer.
export async function fileThumbnail(file: Blob): Promise<Thumb | undefined> {
  const bitmap = await decodeFile(file);
  if (!bitmap) return undefined;
  try {
    return await drawThumb(bitmap, 160, true);
  } finally {
    bitmap.close();
  }
}

/// Always decode and reencode pixels to strip metadata, including small images. The preview keeps
/// aspect ratio and never upscales, at most 1568 px on its long edge (the conservative standard
/// Claude vision tier: https://platform.claude.com/docs/en/build-with-claude/vision). Its original
/// remains accessible by session path. Undefined when the engine cannot decode it.
export async function prepareImage(file: Blob): Promise<PreparedImage | undefined> {
  let bitmap: ImageBitmap | undefined;
  try {
    bitmap = await decodeFile(file);
    if (!bitmap) return undefined;
    const fitted = await fit(bitmap, file.type);
    if (!fitted) return undefined;
    const thumb = await drawThumb(bitmap);
    return thumb ? { mimeType: fitted.mimeType, data: fitted.data, thumb } : fitted;
  } catch {
    return undefined;
  } finally {
    bitmap?.close();
  }
}

async function fit(bitmap: ImageBitmap, type: string): Promise<Omit<PreparedImage, "thumb"> | undefined> {
  const longest = Math.max(bitmap.width, bitmap.height, 1);
  let smallest: Blob | undefined;
  let triedPng = 0;
  for (const step of FIT_STEPS) {
    const scale = Math.min(1, step.side / longest);
    const width = Math.max(1, Math.round(bitmap.width * scale));
    const height = Math.max(1, Math.round(bitmap.height * scale));
    if (type !== "image/jpeg" && triedPng !== width) {
      triedPng = width;
      const canvas = new OffscreenCanvas(width, height);
      const context = canvas.getContext("2d");
      if (!context) return undefined;
      context.drawImage(bitmap, 0, 0, width, height);
      const png = await canvas.convertToBlob({ type: "image/png" });
      if (png.size <= IMAGE_BUDGET_BYTES)
        return { mimeType: "image/png", data: base64(new Uint8Array(await png.arrayBuffer())) };
    }
    const flat = new OffscreenCanvas(width, height);
    const context = flat.getContext("2d");
    if (!context) return undefined;
    context.fillStyle = "#fff";
    context.fillRect(0, 0, width, height);
    context.drawImage(bitmap, 0, 0, width, height);
    smallest = await flat.convertToBlob({ type: "image/jpeg", quality: step.quality });
    if (smallest.size <= IMAGE_BUDGET_BYTES) break;
  }
  return smallest && { mimeType: "image/jpeg", data: base64(new Uint8Array(await smallest.arrayBuffer())) };
}

/// The width-to-height ratio of a `width` x `height` image's thumbnail (drawThumb): its own shape,
/// held between 0.4:1 and 4:1, so a wide screenshot shows whole, as Messages draws it, not the
/// middle half of it cropped to 2:1.
export function thumbRatio(width: number, height: number): number {
  return Math.min(4, Math.max(0.4, width / height));
}

/// CSS px tall a thumbnail in the composer's text is at most (markdownField.css
/// `--acpmux-inline-image-height`); drawThumb draws it at twice that, sharp on a Retina display.
export const INLINE_THUMB_HEIGHT = 120;

/// Device pixels per CSS pixel a whole thumbnail (a linked file's, shown in the sent bubble) is
/// drawn at: a Mac's Retina display is 2x. The worker has no `devicePixelRatio` of its own.
export const WHOLE_THUMB_DENSITY = 2;

/// The scale a whole thumbnail draws a `width` x `height` image at. A linked file shares its preview
/// with the sent bubble, which shows the whole picture in a box up to `boxHeight` x 480 CSS px
/// (userBubbleModel.ts `sentImageSize`): drawn at WHOLE_THUMB_DENSITY device pixels per CSS pixel,
/// so it is sharp on a Retina display, never a 1x picture scaled up, and never past the image's own
/// pixels (https://github.com/manaflow-ai/cmux/issues/59858).
export function wholeThumbScale(width: number, height: number, boxHeight = 160): number {
  return Math.min(1, (WHOLE_THUMB_DENSITY * boxHeight) / height, (WHOLE_THUMB_DENSITY * 480) / width);
}

/// A thumbnail of an image attachment `height`px tall (as a data: URL), in the image's own shape
/// between 0.4:1 and 4:1, its center cropped only past those bounds, so a wide screenshot shows as
/// itself rather than a sliver of its text (Leo, 2026-10-14) and a chip never hands a
/// multi-megabyte image to a small <img>, with the image's natural size (its hover name says it).
export async function drawThumb(
  bitmap: ImageBitmap,
  height = 2 * INLINE_THUMB_HEIGHT,
  whole = false,
): Promise<Thumb | undefined> {
  if (!bitmap.width || !bitmap.height) return undefined;
  const ratio = whole ? bitmap.width / bitmap.height : thumbRatio(bitmap.width, bitmap.height);
  const [sourceWidth, sourceHeight] =
    bitmap.width / bitmap.height > ratio
      ? [bitmap.height * ratio, bitmap.height]
      : [bitmap.width, bitmap.width / ratio];
  const scale = whole ? wholeThumbScale(sourceWidth, sourceHeight, height) : height / sourceHeight;
  const canvas = new OffscreenCanvas(
    Math.max(1, Math.round(sourceWidth * scale)),
    Math.max(1, Math.round(sourceHeight * scale)),
  );
  const context = canvas.getContext("2d");
  if (!context) return undefined;
  context.drawImage(
    bitmap,
    (bitmap.width - sourceWidth) / 2,
    (bitmap.height - sourceHeight) / 2,
    sourceWidth,
    sourceHeight,
    0,
    0,
    canvas.width,
    canvas.height,
  );
  const blob = await canvas.convertToBlob({ type: "image/png" });
  return {
    url: `data:image/png;base64,${base64(new Uint8Array(await blob.arrayBuffer()))}`,
    width: bitmap.width,
    height: bitmap.height,
  };
}

/// The thumbnail of a staged image's base64 bytes (a chip restored from a draft has no thumbnail
/// yet). Undefined when the engine cannot decode the image or has no OffscreenCanvas.
export async function thumbnailOf(image: { mimeType: string; data: string }): Promise<Thumb | undefined> {
  if (!canDraw()) return undefined;
  let bitmap: ImageBitmap | undefined;
  try {
    const fromBase64 = (Uint8Array as Base64Uint8ArrayConstructor).fromBase64;
    let bytes: Uint8Array<ArrayBuffer>;
    if (typeof fromBase64 === "function") {
      bytes = fromBase64(image.data);
    } else {
      const binary = atob(image.data);
      bytes = new Uint8Array(binary.length);
      for (let at = 0; at < binary.length; at += 1) bytes[at] = binary.charCodeAt(at);
    }
    bitmap = await createImageBitmap(new Blob([bytes], { type: image.mimeType }));
    return await drawThumb(bitmap);
  } catch {
    return undefined;
  } finally {
    bitmap?.close();
  }
}
