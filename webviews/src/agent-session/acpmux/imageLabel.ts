/// What an attached image is called on hover and in the viewer (Leo, 2026-10-20: every pasted
/// image read "image.png"). WebKit names pasted image data "image.png", so that name says nothing:
/// a pasted image reads "Screenshot · 2458×2324" at its natural size instead, or
/// "<source> screenshot · …" when the app it came from is known. A real file name (a dropped file,
/// a capture named for when it was taken) shows as itself.
import type { Translate } from "./i18n";

export type ImageFacts = {
  /** The attachment\x27s file name, if any. */
  name?: string;
  /** The app the image was copied from, when the host knows it. */
  source?: string;
  /** The image\x27s natural size, once it has loaded. */
  width?: number;
  height?: number;
};

/// Names a clipboard or the pane gives an image that has no name of its own: WebKit\x27s
/// "image.png" for pasted data, macOS\x27s "Pasted Graphic", "Untitled", the composer\x27s "file", and
/// the "image-2" a Retry or Edit gives a sent image acpmux kept no name for.
const PLACEHOLDER_NAME = /^(?:image|pasted ?(?:image|graphic)|untitled|file|blob)(?:[ _-]?\d+)?(?:\.[a-z0-9]{2,5})?$/i;
const PLACEHOLDER_CACHE_LIMIT = 256;
const placeholderCache = new Map<string, boolean>();

function fastTrim(value: string | undefined): string {
  if (!value) return "";
  const len = value.length;
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(len - 1);
  if (first > 32 && first < 127 && last > 32 && last < 127) return value;
  return value.trim();
}

function isPlaceholderTrimmed(trimmed: string): boolean {
  const len = trimmed.length;
  if (len === 0) return true;
  if (trimmed === "image.png") return true;
  if (len < 4) return false;
  const c0 = trimmed.charCodeAt(0) | 32;
  if (c0 !== 105 && c0 !== 112 && c0 !== 117 && c0 !== 102 && c0 !== 98) return false;
  const cached = placeholderCache.get(trimmed);
  if (cached !== undefined) return cached;
  const result = PLACEHOLDER_NAME.test(trimmed);
  if (placeholderCache.size >= PLACEHOLDER_CACHE_LIMIT) placeholderCache.clear();
  placeholderCache.set(trimmed, result);
  return result;
}

export function isPlaceholderImageName(name: string | undefined): boolean {
  return isPlaceholderTrimmed(fastTrim(name));
}

export function imageLabel(t: Translate, { name, source, width, height }: ImageFacts): string {
  const trimmedName = fastTrim(name);
  if (trimmedName.length > 0 && !isPlaceholderTrimmed(trimmedName)) return trimmedName;
  const trimmedSource = fastTrim(source);
  const label = trimmedSource ? t("image.screenshotFrom", { source: trimmedSource }) : t("image.screenshot");
  return width && height ? t("image.withSize", { label, width, height }) : label;
}

/// A list\x27s name for each image in it, in the order given (Leo, 2026-11-05, on Session Info\x27s
/// Sources reading "image.png" five times: "instead of, like screenshot number one, two, three,
/// four"): an image with no name of its own is "Screenshot 1", "Screenshot 2", ... (or
/// "<source> screenshot 3") counting only those, so two pasted images never read alike; a real
/// file name shows as itself and takes no number.
export function numberedImageLabels(t: Translate, images: readonly Pick<ImageFacts, "name" | "source">[]): string[] {
  const len = images.length;
  const out: string[] = [];
  let number = 0;
  for (let i = 0; i < len; i += 1) {
    const item = images[i]!;
    const trimmedName = fastTrim(item.name);
    if (trimmedName.length > 0 && !isPlaceholderTrimmed(trimmedName)) {
      out.push(trimmedName);
      continue;
    }
    number += 1;
    const trimmedSource = fastTrim(item.source);
    out.push(
      trimmedSource
        ? t("image.screenshotFromNumbered", { source: trimmedSource, number })
        : t("image.screenshotNumbered", { number }),
    );
  }
  return out;
}
