// The pixel work of an attached image: its metadata-free preview and its chip's thumbnail. It runs
// in the image worker (imageWorker.ts, through imagePool.ts) so a pasted Retina screenshot never
// stalls typing (Leo, 2026-10-24: "they freeze the composer... this cannot be acceptable"), and
// here on the page only where no worker starts. Nothing in it touches the DOM.

/// To a daemon that fits images (it lists `fitsImages`), the page never scales the picture it
/// sends (Leo, "What every coder should know about gamma"; claude-sr2-coord, 2026-11-17:
/// "Composer image fit: do it in Rust, not JS"): a canvas scales sRGB codes, so a 1 px black and
/// white checkerboard came out 127 grey where its light is 188. A PNG or JPEG goes as the
/// person's own file, with no decode or re-encode here; acpmux removes its metadata (EXIF, GPS,
/// PNG text) as it takes the prompt and scales it to the model's edge and bytes in linear light,
/// upright as its EXIF says (cmux-tui acpmux `image_privacy.rs`, `model_copies::fit_inline`). Any
/// other picture (HEIC, TIFF, GIF, WebP) is drawn at its own size and encoded again as PNG.
/// Only the chip's thumbnail (drawThumb) is scaled here: that is for the person's eyes alone.
///
/// A daemon that does not list it (an older build, or a peer's) writes the picture to the agent
/// as it comes, and the model refuses one past its size: for it the page still fits the picture
/// itself, as it always did (fitForModel).

/** Conservative shared preview size for a daemon that does not fit images; original files stay
 * available through session tools. https://platform.claude.com/docs/en/build-with-claude/vision */
export const MAX_IMAGE_SIDE = 1568;
/** The bytes one attached image may have, for a daemon that does not fit images: past this it is
 * re-encoded (as JPEG) or scaled down. */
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

/// What the connected daemon does with a prompt's picture. `daemonFits`: it lists `fitsImages`
/// (see the top of this file).
export type PrepareOptions = { daemonFits?: boolean };

/** The most pixels a picture is decoded at to make its preview: past it, it goes as a file. A
 * 12K x 8K photo (96 MP) is about 400 MB of pixels while it is scaled. */
export const MAX_DECODE_PIXELS = 100_000_000;

/// How far into a JPEG its frame header is looked for: past its metadata segments (an iPhone's
/// can pass 64 KiB), at most this far.
const JPEG_SCAN_BYTES = 16 * 1024 * 1024;

/// A PNG, GIF, JPEG or WebP's size from its header, without decoding it: `known` with no size when
/// it is one of those but its size cannot be read (it is then not decoded either); undefined for
/// another type.
export async function imageSize(
  file: Blob,
  cancelled?: () => boolean,
): Promise<{ known: true; width?: number; height?: number } | undefined> {
  const bytes = new Uint8Array(await file.slice(0, 64).arrayBuffer());
  const view = new DataView(bytes.buffer);
  const at = (offset: number, ...sig: number[]) => sig.every((byte, index) => bytes[offset + index] === byte);
  const u24 = (offset: number) => bytes[offset]! | (bytes[offset + 1]! << 8) | (bytes[offset + 2]! << 16);
  if (at(0, 0x89, 0x50, 0x4e, 0x47))
    return bytes.length >= 24 && at(12, 0x49, 0x48, 0x44, 0x52)
      ? { known: true, width: view.getUint32(16), height: view.getUint32(20) }
      : { known: true };
  if (at(0, 0x47, 0x49, 0x46))
    return bytes.length >= 10
      ? { known: true, width: view.getUint16(6, true), height: view.getUint16(8, true) }
      : { known: true };
  if (at(0, 0x52, 0x49, 0x46, 0x46) && at(8, 0x57, 0x45, 0x42, 0x50)) {
    if (at(12, 0x56, 0x50, 0x38, 0x58) && bytes.length >= 30)
      return { known: true, width: 1 + u24(24), height: 1 + u24(27) };
    if (at(12, 0x56, 0x50, 0x38, 0x4c) && bytes.length >= 25) {
      const bits = view.getUint32(21, true);
      return { known: true, width: 1 + (bits & 0x3fff), height: 1 + ((bits >> 14) & 0x3fff) };
    }
    if (at(12, 0x56, 0x50, 0x38, 0x20) && bytes.length >= 30)
      return { known: true, width: view.getUint16(26, true) & 0x3fff, height: view.getUint16(28, true) & 0x3fff };
    return { known: true };
  }
  if (at(0, 0xff, 0xd8)) return { known: true, ...(await jpegSize(file, cancelled)) };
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
  // The engine's own encoder where it has one (Chromium 140, Safari 18.2): a 15 MB file in a
  // few ms, where joining its bytes as a string takes tens.
  const native = (bytes as Uint8Array & { toBase64?: () => string }).toBase64;
  if (typeof native === "function") return native.call(bytes);
  let binary = "";
  for (let at = 0; at < bytes.length; at += 0x8000) binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000));
  return btoa(binary);
}

function canDraw(): boolean {
  return typeof createImageBitmap === "function" && typeof OffscreenCanvas === "function";
}

<<<<<<< ours
/// The picture a prompt sends for `file`, and its chip's thumbnail (see the top of this file). To a
/// daemon that fits images, a PNG or JPEG goes as its own bytes (the daemon removes its metadata)
/// and any other picture drawn at its own size. To any other daemon, the pixels are always decoded
/// and encoded again, which leaves the metadata behind, fitted to the model as the page always did
/// (aspect ratio kept, never upscaled, at most 1568 px on its long edge: the conservative standard
/// Claude vision tier, https://platform.claude.com/docs/en/build-with-claude/vision). Its original
=======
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
>>>>>>> theirs
/// remains accessible by session path. Undefined when the engine cannot decode it.
<<<<<<< ours
export async function prepareImage(file: Blob, options: PrepareOptions = {}): Promise<PreparedImage | undefined> {
  if (!canDraw()) return undefined;
=======
export async function prepareImage(file: Blob): Promise<PreparedImage | undefined> {
>>>>>>> theirs
  let bitmap: ImageBitmap | undefined;
  try {
<<<<<<< ours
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
    const own = options.daemonFits ? await ownType(file) : undefined;
    if (own) {
      // Its bytes as they are, read while its thumbnail is drawn; a picture the engine cannot
      // decode goes as a file, as before.
      const decoding = createImageBitmap(file);
      const [data, decodedBitmap] = await Promise.all([
        file.arrayBuffer().then((b) => base64(new Uint8Array(b))),
        decoding,
      ]);
      bitmap = decodedBitmap;
      const thumb = await drawThumb(bitmap);
      return { mimeType: own, data, ...(thumb ? { thumb } : {}) };
    }
    bitmap = await createImageBitmap(file);
    const fitted = options.daemonFits ? await ownSize(bitmap) : await fitForModel(bitmap, file.type);
=======
    bitmap = await decodeFile(file);
    if (!bitmap) return undefined;
    const fitted = await fit(bitmap, file.type);
>>>>>>> theirs
    if (!fitted) return undefined;
    const thumb = await drawThumb(bitmap);
    return { ...fitted, ...(thumb ? { thumb } : {}) };
  } catch {
    return undefined;
  } finally {
    bitmap?.close();
  }
}

/// `file`'s type when its bytes are a PNG or JPEG (by their signature, not its name), which the
/// daemon reads as they are.
async function ownType(file: Blob): Promise<"image/png" | "image/jpeg" | undefined> {
  const head = new Uint8Array(await file.slice(0, 8).arrayBuffer());
  const at = (...sig: number[]) => sig.every((byte, index) => head[index] === byte);
  if (at(0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)) return "image/png";
  if (at(0xff, 0xd8, 0xff)) return "image/jpeg";
  return undefined;
}

/// A picture the daemon does not read as it is (HEIC, TIFF, GIF, WebP) at its own size, one canvas
/// pixel for each of its own (no scaling, so no averaging of sRGB codes), as PNG without its
/// metadata. acpmux fits it to the model (see the top of this file).
async function ownSize(bitmap: ImageBitmap): Promise<Omit<PreparedImage, "thumb"> | undefined> {
  const canvas = new OffscreenCanvas(Math.max(1, bitmap.width), Math.max(1, bitmap.height));
  const context = canvas.getContext("2d");
  if (!context) return undefined;
  context.drawImage(bitmap, 0, 0);
  const png = await canvas.convertToBlob({ type: "image/png" });
  return { mimeType: "image/png", data: base64(new Uint8Array(await png.arrayBuffer())) };
}

/// The picture fitted to the model on the page, for a daemon that does not fit images (see the
/// top of this file): FIT_STEPS, within IMAGE_BUDGET_BYTES.
async function fitForModel(bitmap: ImageBitmap, type: string): Promise<Omit<PreparedImage, "thumb"> | undefined> {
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
/// held between 0.7:1 and 2:1.
export function thumbRatio(width: number, height: number): number {
  return Math.min(2, Math.max(0.7, width / height));
}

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
/// between 0.7:1 and 2:1, its center cropped only past those bounds, so a wide screenshot shows as
/// itself rather than a sliver of its text (Leo, 2026-10-14) and a chip never hands a
/// multi-megabyte image to a small <img>, with the image's natural size (its hover name says it).
export async function drawThumb(bitmap: ImageBitmap, height = 160, whole = false): Promise<Thumb | undefined> {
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
    const binary = atob(image.data);
    const bytes = new Uint8Array(binary.length);
    for (let at = 0; at < binary.length; at += 1) bytes[at] = binary.charCodeAt(at);
    bitmap = await createImageBitmap(new Blob([bytes], { type: image.mimeType }));
    return await drawThumb(bitmap);
  } catch {
    return undefined;
  } finally {
    bitmap?.close();
  }
}
