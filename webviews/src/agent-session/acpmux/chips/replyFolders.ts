// The folders a reply's own paths are in, for its bare file names (Leo 2026-10-22, of a reply that
// linked `chromium-base-see-through.png` and then named `chromium-fixed-see-through.png` and
// `chromium-fixed-opaque.png` as plain text beside it: "can you just enable all these"). A name with
// no folder is a chip only when the host says that file is in one of these folders; otherwise it
// stays as written, so `Next.js` or `config.json` in prose never turns into a chip.
import { createContext, useContext } from "react";
import { codePath, isPathShape, linkPath, textLinks } from "./paths";

/// At most this many folders are asked about for each bare name.
export const MAX_REPLY_FOLDERS = 4;

const NONE: readonly string[] = [];
const EMPTY_BARE_NAMES: { start: number; end: number; name: string }[] = [];
const MAX_CACHE_ENTRIES = 1024;
const MAX_CACHE_CHARS = 4096;
let bareFileCurr = new Map<string, { start: number; end: number; name: string }[]>();
let bareFilePrev = new Map<string, { start: number; end: number; name: string }[]>();
let replyFoldersCurr = new Map<string, readonly string[]>();
let replyFoldersPrev = new Map<string, readonly string[]>();

/// Drops pure reply-folder and bare-filename scan memoization maps when a page hides.
export function trimReplyFoldersCacheForHidden(): number {
  const dropped = bareFileCurr.size + bareFilePrev.size + replyFoldersCurr.size + replyFoldersPrev.size;
  if (dropped === 0) return 0;
  bareFileCurr = new Map();
  bareFilePrev = new Map();
  replyFoldersCurr = new Map();
  replyFoldersPrev = new Map();
  return dropped;
}

export const ReplyFoldersContext = createContext<readonly string[]>(NONE);

/// The folders the reply being drawn names (empty outside a reply).
export function useReplyFolders(): readonly string[] {
  return useContext(ReplyFoldersContext);
}

const UNICODE_WS_RE = /\s/;

function isParenOrWs(source: string, i: number): boolean {
  const c = source.charCodeAt(i);
  if (c <= 41) return c === 32 || c === 40 || c === 41 || (c >= 9 && c <= 13);
  if (c < 128) return false;
  if (
    c === 0x00a0 ||
    c === 0xfeff ||
    c === 0x1680 ||
    c === 0x2028 ||
    c === 0x2029 ||
    c === 0x202f ||
    c === 0x205f ||
    c === 0x3000
  )
    return true;
  if (c >= 0x2000 && c <= 0x200a) return true;
  return UNICODE_WS_RE.test(source[i]!);
}

function scanReplyFolders(source: string): readonly string[] {
  if (!source.includes("/")) return NONE;
  const len = source.length;
  const found: { at: number; path: string }[] = [];

  if (source.includes("](")) {
    let idx = source.indexOf("](");
    while (idx >= 0) {
      let end = idx + 2;
      while (end < len && !isParenOrWs(source, end)) end += 1;
      if (end > idx + 2 && end < len && source.charCodeAt(end) === 41) {
        const href = source.slice(idx + 2, end);
        const path = linkPath(href);
        if (path && isPathShape(path)) found.push({ at: idx, path });
        idx = source.indexOf("](", end + 1);
      } else {
        idx = source.indexOf("](", idx + 2);
      }
    }
  }

  if (source.includes("`")) {
    let open = source.indexOf("`");
    while (open >= 0) {
      const close = source.indexOf("`", open + 1);
      if (close < 0) break;
      const nl = source.indexOf("\n", open + 1);
      if (nl >= 0 && nl < close) {
        open = source.indexOf("`", nl + 1);
        continue;
      }
      if (close > open + 1) {
        const slash = source.indexOf("/", open + 1);
        if (slash >= 0 && slash < close) {
          const path = codePath(source.slice(open + 1, close));
          if (path) found.push({ at: open, path });
        }
        open = source.indexOf("`", close + 1);
      } else {
        open = source.indexOf("`", close);
      }
    }
  }

  for (const link of textLinks(source))
    if (link.kind === "path" && link.path && isPathShape(link.path)) found.push({ at: link.start, path: link.path });
  if (found.length === 0) return NONE;
  if (found.length > 1) found.sort((a, b) => a.at - b.at);
  const folders: string[] = [];
  for (let i = 0; i < found.length; i += 1) {
    const path = found[i]!.path;
    const folder = path.endsWith("/") ? path : path.slice(0, path.lastIndexOf("/") + 1);
    if (folder && !folders.includes(folder)) folders.push(folder);
    if (folders.length === MAX_REPLY_FOLDERS) break;
  }
  return folders.length ? folders : NONE;
}

/// The folders of every path `source` names, in reading order: Markdown links, code spans and
/// prose. A folder path is its own folder. Relative paths stay relative (the host resolves them
/// from the session's folder, as it does for their chips).
export function replyFolders(source: string): readonly string[] {
  if (source.length <= MAX_CACHE_CHARS) {
    const hit = replyFoldersCurr.get(source);
    if (hit !== undefined) return hit;
    const prevHit = replyFoldersPrev.get(source);
    if (prevHit !== undefined) {
      if (replyFoldersCurr.size >= MAX_CACHE_ENTRIES) {
        replyFoldersPrev = replyFoldersCurr;
        replyFoldersCurr = new Map();
      }
      replyFoldersCurr.set(source, prevHit);
      return prevHit;
    }
    const result = scanReplyFolders(source);
    if (replyFoldersCurr.size >= MAX_CACHE_ENTRIES) {
      replyFoldersPrev = replyFoldersCurr;
      replyFoldersCurr = new Map();
    }
    replyFoldersCurr.set(source, result);
    return result;
  }
  return scanReplyFolders(source);
}

// ASCII character-class bitmasks matching `BARE_NAME` / `WHOLE_NAME` exactly.
const B_WORD = 1; // [A-Za-z0-9_]
const B_ALPHA = 2; // [A-Za-z]
const B_DIGIT = 4; // [0-9]
const B_ALNUM = 6; // [A-Za-z0-9]
const B_NAME_START = 8; // [\w@+-]
const B_NAME_BODY = 16; // [\w.@+-]
const B_LEFT_BLOCK = 32; // [\w/.:~@+-]
const B_RIGHT_BLOCK = 64; // [\w/@+-]

const BC = new Uint8Array(128);
for (let c = 48; c <= 57; c += 1) BC[c] |= B_WORD | B_DIGIT | B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK;
for (let c = 65; c <= 90; c += 1) BC[c] |= B_WORD | B_ALPHA | B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK;
for (let c = 97; c <= 122; c += 1)
  BC[c] |= B_WORD | B_ALPHA | B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK;
BC[95] |= B_WORD | B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK; // _
BC[64] |= B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK; // @
BC[43] |= B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK; // +
BC[45] |= B_NAME_START | B_NAME_BODY | B_LEFT_BLOCK | B_RIGHT_BLOCK; // -
BC[46] |= B_NAME_BODY | B_LEFT_BLOCK; // .
BC[47] |= B_LEFT_BLOCK | B_RIGHT_BLOCK; // /
BC[58] |= B_LEFT_BLOCK; // :
BC[126] |= B_LEFT_BLOCK; // ~

const MIN_EXT_LEN = 2;
const MAX_EXT_LEN = 9;

function lowerAscii(c: number): number {
  return c >= 65 && c <= 90 ? c | 32 : c;
}

function pack2(s: string, a: number): number {
  return (lowerAscii(s.charCodeAt(a)) << 8) | lowerAscii(s.charCodeAt(a + 1));
}
function pack3(s: string, a: number): number {
  return (lowerAscii(s.charCodeAt(a)) << 16) | (lowerAscii(s.charCodeAt(a + 1)) << 8) | lowerAscii(s.charCodeAt(a + 2));
}
function pack4(s: string, a: number): number {
  return (
    ((lowerAscii(s.charCodeAt(a)) << 24) |
      (lowerAscii(s.charCodeAt(a + 1)) << 16) |
      (lowerAscii(s.charCodeAt(a + 2)) << 8) |
      lowerAscii(s.charCodeAt(a + 3))) >>>
    0
  );
}

function eqLowerAt(s: string, start: number, lower: string): boolean {
  for (let i = 0; i < lower.length; i += 1) {
    if (lowerAscii(s.charCodeAt(start + i)) !== lower.charCodeAt(i)) return false;
  }
  return true;
}

/// Zero-allocation extension check matching all 59 known bare-file extensions case-insensitively.
function isBareExtensionRange(text: string, start: number, len: number): boolean {
  if (len === 2) {
    switch (pack2(text, start)) {
      case 0x6d64: // md
      case 0x677a: // gz
      case 0x7473: // ts
      case 0x6a73: // js
      case 0x7273: // rs
      case 0x7079: // py
      case 0x7368: // sh
      case 0x676f: // go
      case 0x7262: // rb
      case 0x6363: // cc
      case 0x6d6d: // mm
        return true;
      default:
        return false;
    }
  }
  if (len === 3) {
    switch (pack3(text, start)) {
      case 0x706e67: // png
      case 0x6a7067: // jpg
      case 0x676966: // gif
      case 0x737667: // svg
      case 0x6d7034: // mp4
      case 0x6d6f76: // mov
      case 0x6d3461: // m4a
      case 0x6d7033: // mp3
      case 0x776176: // wav
      case 0x706466: // pdf
      case 0x68746d: // htm
      case 0x747874: // txt
      case 0x6c6f67: // log
      case 0x637376: // csv
      case 0x747376: // tsv
      case 0x796d6c: // yml
      case 0x786d6c: // xml
      case 0x7a6970: // zip
      case 0x74677a: // tgz
      case 0x746172: // tar
      case 0x646d67: // dmg
      case 0x697061: // ipa
      case 0x697073: // ips
      case 0x747378: // tsx
      case 0x6a7378: // jsx
      case 0x6d6a73: // mjs
      case 0x637373: // css
      case 0x637070: // cpp
      case 0x687070: // hpp
      case 0x7a6967: // zig
      case 0x73716c: // sql
        return true;
      default:
        return false;
    }
  }
  if (len === 4) {
    switch (pack4(text, start)) {
      case 0x6a706567: // jpeg
      case 0x77656270: // webp
      case 0x68656963: // heic
      case 0x7765626d: // webm
      case 0x68746d6c: // html
      case 0x6a736f6e: // json
      case 0x79616d6c: // yaml
      case 0x746f6d6c: // toml
      case 0x64696666: // diff
        return true;
      default:
        return false;
    }
  }
  if (len === 5) {
    const c0 = lowerAscii(text.charCodeAt(start));
    if (c0 === 106) return eqLowerAt(text, start, "jsonl");
    if (c0 === 99) return eqLowerAt(text, start, "crash");
    if (c0 === 116) return eqLowerAt(text, start, "trace");
    if (c0 === 112) return eqLowerAt(text, start, "patch") || eqLowerAt(text, start, "plist");
    if (c0 === 115) return eqLowerAt(text, start, "swift");
    return false;
  }
  if (len === 7) return eqLowerAt(text, start, "strings");
  if (len === 9) return eqLowerAt(text, start, "xcstrings");
  return false;
}

function isBareRightBoundary(text: string, pos: number): boolean {
  const len = text.length;
  if (pos >= len) return true;
  const c = text.charCodeAt(pos);
  if (c < 128 && (BC[c]! & B_RIGHT_BLOCK) !== 0) return false;
  if (c === 46 && pos + 1 < len) {
    const next = text.charCodeAt(pos + 1);
    if (next < 128 && (BC[next]! & B_WORD) !== 0) return false;
  }
  if (c === 58 && pos + 1 < len) {
    const next = text.charCodeAt(pos + 1);
    if (next >= 48 && next <= 57) return false;
  }
  return true;
}

function scanBareFileNames(text: string): { start: number; end: number; name: string }[] {
  const len = text.length;
  let dot = text.indexOf(".");
  if (dot < 0) return EMPTY_BARE_NAMES;
  let out: { start: number; end: number; name: string }[] | undefined;
  let minStart = 0;

  while (dot >= 0) {
    const c1 = dot + 1 < len ? text.charCodeAt(dot + 1) : 0;
    if (c1 >= 128 || (BC[c1]! & B_ALPHA) === 0) {
      dot = text.indexOf(".", dot + 1);
      continue;
    }
    let extEnd = dot + 2;
    const extCap = Math.min(len, dot + 1 + MAX_EXT_LEN + 1);
    while (extEnd < extCap) {
      const c = text.charCodeAt(extEnd);
      if (c < 128 && (BC[c]! & B_ALNUM) !== 0) extEnd += 1;
      else break;
    }
    const extLen = extEnd - (dot + 1);
    if (
      extLen < MIN_EXT_LEN ||
      extLen > MAX_EXT_LEN ||
      !isBareExtensionRange(text, dot + 1, extLen) ||
      !isBareRightBoundary(text, extEnd)
    ) {
      dot = text.indexOf(".", dot + 1);
      continue;
    }

    // Walk backward across `[\w.@+-]` to find the unique left-unblocked token start.
    let start = dot;
    while (start > minStart) {
      const c = text.charCodeAt(start - 1);
      if (c < 128 && (BC[c]! & B_NAME_BODY) !== 0) start -= 1;
      else break;
    }
    if (start < dot) {
      const first = text.charCodeAt(start);
      const firstOk = first < 128 && (BC[first]! & B_NAME_START) !== 0;
      const leftOk =
        start === 0 || text.charCodeAt(start - 1) >= 128 || (BC[text.charCodeAt(start - 1)]! & B_LEFT_BLOCK) === 0;
      if (firstOk && leftOk) {
        (out ??= []).push({ start, end: extEnd, name: text.slice(start, extEnd) });
        minStart = extEnd;
        dot = text.indexOf(".", extEnd);
        continue;
      }
    }
    dot = text.indexOf(".", dot + 1);
  }
  return out ?? EMPTY_BARE_NAMES;
}

/// Every bare file name in plain text, with where it is.
export function bareFileNames(text: string): { start: number; end: number; name: string }[] {
  if (text.length <= MAX_CACHE_CHARS) {
    const hit = bareFileCurr.get(text);
    if (hit !== undefined) return hit;
    const prevHit = bareFilePrev.get(text);
    if (prevHit !== undefined) {
      if (bareFileCurr.size >= MAX_CACHE_ENTRIES) {
        bareFilePrev = bareFileCurr;
        bareFileCurr = new Map();
      }
      bareFileCurr.set(text, prevHit);
      return prevHit;
    }
    const result = scanBareFileNames(text);
    if (bareFileCurr.size >= MAX_CACHE_ENTRIES) {
      bareFilePrev = bareFileCurr;
      bareFileCurr = new Map();
    }
    bareFileCurr.set(text, result);
    return result;
  }
  return scanBareFileNames(text);
}

/// Whether a code span's text is one bare file name.
export function isBareFileName(text: string): boolean {
  const len = text.length;
  if (len < 4) return false;
  const dot = text.lastIndexOf(".");
  if (dot <= 0) return false;
  const extLen = len - (dot + 1);
  if (extLen < MIN_EXT_LEN || extLen > MAX_EXT_LEN) return false;
  const first = text.charCodeAt(0);
  if (first >= 128 || (BC[first]! & B_NAME_START) === 0) return false;
  for (let i = 1; i < dot; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 128 || (BC[c]! & B_NAME_BODY) === 0) return false;
  }
  for (let i = dot + 1; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c >= 128 || (BC[c]! & B_ALNUM) === 0) return false;
  }
  return isBareExtensionRange(text, dot + 1, extLen);
}
