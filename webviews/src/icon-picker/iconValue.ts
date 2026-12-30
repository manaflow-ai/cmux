// The one icon value every object uses (plans/cmux-next/icons.md): exactly one of an emoji, an
// SF Symbol name, a raster image asset or a sanitized SVG asset. Assets are content addressed
// (`sha256-<64 hex>`) and stored once by the object's owner (the daemon's blob store for
// daemon-owned objects; its refs are `blob:sha256-<hex>`).
//
// Wire form: the existing `icon` string field (workspace-metadata-v1 and the other icon fields)
// carries the value as one string, so old readers and stored rows stay valid:
//   one RGI emoji        -> {emoji}
//   [a-z0-9.]+           -> {symbol}
//   image:sha256-<hex>   -> {image}
//   svg:sha256-<hex>     -> {svg}

export type IconValue =
  | { readonly emoji: string }
  | { readonly symbol: string }
  | { readonly image: string }
  | { readonly svg: string };

export type IconKind = "emoji" | "symbol" | "image" | "svg";

/** One RGI emoji: a single code point, keycap, flag, tag, tone or ZWJ sequence. */
// Built at run time: the `v` flag (Unicode sets) postdates the TypeScript target; WebKit and
// JavaScriptCore support it.
const EMOJI = new RegExp("^\\p{RGI_Emoji}$", "v");
const MAX_EMOJI_BYTES = 32;

/** Computes UTF-8 byte length identically to `TextEncoder.encode(text).length` with zero allocations. */
export function utf8ByteLengthExceeds(text: string, limit: number): boolean {
  const len = text.length;
  // Fast upper bound: each UTF-16 code unit encodes to at most 3 UTF-8 bytes.
  if (len * 3 <= limit) return false;
  // Fast lower bound: each UTF-16 code unit encodes to at least 1 UTF-8 byte (surrogate pair = 2 units -> 4 bytes).
  if (len > limit) return true;
  let bytes = 0;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 0x80) {
      bytes += 1;
    } else if (c < 0x800) {
      bytes += 2;
    } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < len) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 4;
        i += 1;
      } else {
        // Lone surrogate encodes to U+FFFD (3 UTF-8 bytes) in TextEncoder.
        bytes += 3;
      }
    } else {
      bytes += 3;
    }
    if (bytes > limit) return true;
  }
  return false;
}

function isSymbolName(text: string): boolean {
  const len = text.length;
  if (len === 0 || len > 128) return false;
  let segmentLen = 0;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if ((c >= 97 && c <= 122) || (c >= 48 && c <= 57)) {
      segmentLen += 1;
    } else if (c === 46) {
      if (segmentLen === 0) return false;
      segmentLen = 0;
    } else {
      return false;
    }
  }
  return segmentLen > 0;
}

export function iconKind(value: IconValue): IconKind {
  if ("emoji" in value) return "emoji";
  if ("symbol" in value) return "symbol";
  if ("image" in value) return "image";
  return "svg";
}

export function isEmoji(text: string): boolean {
  const len = text.length;
  if (len === 0 || len > MAX_EMOJI_BYTES) return false;
  // Every RGI emoji contains at least one non-ASCII code unit (keycaps include U+20E3).
  let hasNonAscii = false;
  let bytes = 0;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c < 0x80) {
      bytes += 1;
    } else {
      hasNonAscii = true;
      if (c < 0x800) {
        bytes += 2;
      } else if (c >= 0xd800 && c <= 0xdbff && i + 1 < len) {
        const next = text.charCodeAt(i + 1);
        if (next >= 0xdc00 && next <= 0xdfff) {
          bytes += 4;
          i += 1;
        } else {
          bytes += 3;
        }
      } else {
        bytes += 3;
      }
    }
    if (bytes > MAX_EMOJI_BYTES) return false;
  }
  return hasNonAscii && EMOJI.test(text);
}

export function isAssetID(text: string): boolean {
  if (text.length !== 71 || !text.startsWith("sha256-")) return false;
  for (let i = 7; i < 71; i += 1) {
    const c = text.charCodeAt(i);
    if (!((c >= 48 && c <= 57) || (c >= 97 && c <= 102))) return false;
  }
  return true;
}

/** The wire string of a value. */
export function encodeIcon(value: IconValue): string {
  if ("emoji" in value) return value.emoji;
  if ("symbol" in value) return value.symbol;
  if ("image" in value) return `image:${value.image}`;
  return `svg:${value.svg}`;
}

/** A wire `icon` string as a value; null when it is none of the four forms. */
export function decodeIcon(text: string | null | undefined): IconValue | null {
  if (!text) return null;
  if (text.startsWith("image:")) {
    const id = text.slice(6);
    return isAssetID(id) ? { image: id } : null;
  }
  if (text.startsWith("svg:")) {
    const id = text.slice(4);
    return isAssetID(id) ? { svg: id } : null;
  }
  if (isSymbolName(text)) return { symbol: text };
  if (isEmoji(text)) return { emoji: text };
  return null;
}

/** A stable key for recents and equality ("emoji:👍", "symbol:star", "image:sha256-…"). */
export function iconKey(value: IconValue): string {
  const kind = iconKind(value);
  return `${kind}:${(value as Record<string, string>)[kind]}`;
}
