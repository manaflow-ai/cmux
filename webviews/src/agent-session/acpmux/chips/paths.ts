// Which reply text names a local path, for its chip (decision D4). The page only decides how a
// path looks; the host checks every open again (file.open: the pane's roots and a user gesture).
// A path on the deny list draws as plain text here, and the host refuses it as well.

// ASCII character-class bitmasks for zero-regex O(N) scanning.
const C_WORD = 1; // [A-Za-z0-9_]
const C_ALPHA = 2; // [A-Za-z]
const C_DIGIT = 4; // [0-9]
const C_ALNUM = 6; // [A-Za-z0-9]
const C_PATH_BODY = 8; // [\w@+-]
const C_PATH_SEG = 16; // [\w.@+-]
const C_LEFT_BLOCK = 32; // [\w/.:~@+-]
const C_URL_STOP = 64; // [\s<>()"'`]
const C_ABS_FORBID = 128; // [\t\n`'"<>|*?$;&(){}[\]]

const CC = new Uint8Array(128);
for (let c = 48; c <= 57; c += 1) CC[c] |= C_WORD | C_DIGIT | C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK;
for (let c = 65; c <= 90; c += 1) CC[c] |= C_WORD | C_ALPHA | C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK;
for (let c = 97; c <= 122; c += 1) CC[c] |= C_WORD | C_ALPHA | C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK;
CC[95] |= C_WORD | C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK; // _
CC[64] |= C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK; // @
CC[43] |= C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK; // +
CC[45] |= C_PATH_BODY | C_PATH_SEG | C_LEFT_BLOCK; // -
CC[46] |= C_PATH_SEG | C_LEFT_BLOCK; // .
CC[47] |= C_LEFT_BLOCK; // /
CC[58] |= C_LEFT_BLOCK; // :
CC[126] |= C_LEFT_BLOCK; // ~

for (const c of [9, 10, 11, 12, 13, 32, 60, 62, 40, 41, 34, 39, 96]) CC[c] |= C_URL_STOP;
for (const c of [9, 10, 96, 39, 34, 60, 62, 124, 42, 63, 36, 59, 38, 40, 41, 123, 125, 91, 93]) CC[c] |= C_ABS_FORBID;

const UNICODE_WS_RE = /\s/;
const EMPTY_TEXT_LINKS: TextLink[] = [];
const TEMPLATE_PATH_RE = /\$\{|\{\{|[<>*]/;
const MAX_TEXT_LINKS_CACHE = 1024;
const MAX_TEXT_LINKS_KEY_CHARS = 4096;
let textLinksCurr = new Map<string, TextLink[]>();
let textLinksPrev = new Map<string, TextLink[]>();

/// Drops pure text-link scan memoization maps when a page hides (recomputed lazily on render).
export function trimTextLinksCacheForHidden(): number {
  const dropped = textLinksCurr.size + textLinksPrev.size;
  if (dropped === 0) return 0;
  textLinksCurr = new Map();
  textLinksPrev = new Map();
  return dropped;
}

function isUrlStop(text: string, i: number): boolean {
  const c = text.charCodeAt(i);
  if (c < 128) return (CC[c]! & C_URL_STOP) !== 0;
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
  return UNICODE_WS_RE.test(text[i]!);
}

function isFileUrlPrefix(s: string): boolean {
  return (
    s.length >= 7 &&
    (s.charCodeAt(0) | 32) === 102 && // f
    (s.charCodeAt(1) | 32) === 105 && // i
    (s.charCodeAt(2) | 32) === 108 && // l
    (s.charCodeAt(3) | 32) === 101 && // e
    s.charCodeAt(4) === 58 && // :
    s.charCodeAt(5) === 47 && // /
    s.charCodeAt(6) === 47 // /
  );
}

/// Fast path for clean `file:///...` and `file://localhost/...` URLs without allocating `new URL()`.
/// Returns `null` when URL normalization (`..`, `.`, `?`, `#`, `\`, non-ASCII, control chars, or
/// encoded path separators) requires falling back to `new URL()`.
function fastFileUrlPath(href: string): string | undefined | null {
  const len = href.length;
  let pathStart = -1;
  if (len >= 8 && href.charCodeAt(7) === 47) {
    pathStart = 7;
  } else if (
    len >= 17 &&
    (href.charCodeAt(7) | 32) === 108 && // l
    (href.charCodeAt(8) | 32) === 111 && // o
    (href.charCodeAt(9) | 32) === 99 && // c
    (href.charCodeAt(10) | 32) === 97 && // a
    (href.charCodeAt(11) | 32) === 108 && // l
    (href.charCodeAt(12) | 32) === 104 && // h
    (href.charCodeAt(13) | 32) === 111 && // o
    (href.charCodeAt(14) | 32) === 115 && // s
    (href.charCodeAt(15) | 32) === 116 && // t
    href.charCodeAt(16) === 47 // /
  ) {
    pathStart = 16;
  } else {
    return null;
  }
  let hasPercent = false;
  for (let i = pathStart; i < len; i += 1) {
    const c = href.charCodeAt(i);
    if (c <= 32 || c >= 127 || c === 63 || c === 35 || c === 92) return null; // ws/ctrl/non-ASCII/?/#/\
    if (c === 46 && i > pathStart && href.charCodeAt(i - 1) === 47) {
      // `/.` or `/..` segment needs URL dot-segment normalization
      const next = i + 1 < len ? href.charCodeAt(i + 1) : -1;
      if (next < 0 || next === 47 || (next === 46 && (i + 2 === len || href.charCodeAt(i + 2) === 47))) return null;
    }
    if (c === 37) {
      hasPercent = true;
      if (i + 2 >= len) return null;
      const h1 = href.charCodeAt(i + 1) | 32;
      const h2 = href.charCodeAt(i + 2) | 32;
      // Encoded `.` (%2e), `/` (%2f), `\` (%5c) can affect URL normalization: use `new URL()`.
      if ((h1 === 50 && (h2 === 101 || h2 === 102)) || (h1 === 53 && h2 === 99)) return null;
    }
  }
  const rawPath = href.slice(pathStart);
  if (!hasPercent) return stripLine(rawPath);
  try {
    return stripLine(decodeURIComponent(rawPath));
  } catch {
    return undefined;
  }
}

function hasSchemePrefix(s: string): boolean {
  const len = s.length;
  if (len < 2) return false;
  const c0 = s.charCodeAt(0);
  if (c0 >= 128 || (CC[c0]! & C_ALPHA) === 0) return false;
  for (let i = 1; i < len; i += 1) {
    const c = s.charCodeAt(i);
    if (c === 58) return true;
    if (c < 128 && ((CC[c]! & C_ALNUM) !== 0 || c === 43 || c === 46 || c === 45)) continue;
    return false;
  }
  return false;
}

/// Checks `/\.[A-Za-z0-9]{1,12}$/` on `text[start..end)` with zero slicing.
function hasFileExt(text: string, start: number, end: number): boolean {
  const len = end - start;
  if (len < 2) return false;
  const minDot = Math.max(start, end - 13);
  for (let i = end - 1; i >= minDot; i -= 1) {
    const c = text.charCodeAt(i);
    if (c === 46) return i < end - 1;
    if (c >= 128 || (CC[c]! & C_ALNUM) === 0) return false;
  }
  return false;
}

/// Returns the start index of a trailing `:\d+(?::\d+)?` suffix in `text[0..end)`, or `end` if none.
function lineSuffixStart(text: string, end: number): number {
  let i = end - 1;
  while (i >= 0) {
    const c = text.charCodeAt(i);
    if (c < 48 || c > 57) break;
    i -= 1;
  }
  if (i === end - 1 || i < 0 || text.charCodeAt(i) !== 58) return end;
  const firstColon = i;
  let j = firstColon - 1;
  while (j >= 0) {
    const c = text.charCodeAt(j);
    if (c < 48 || c > 57) break;
    j -= 1;
  }
  if (j < firstColon - 1 && j >= 0 && text.charCodeAt(j) === 58) return j;
  return firstColon;
}

/// Matches `^\.?[\w@+-]+\/(?:[\w.@+-]+\/)*[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}$` on `s[start..end)`.
function isRelativePathBody(s: string, start: number, end: number): boolean {
  let i = start;
  if (i >= end) return false;
  if (s.charCodeAt(i) === 46) i += 1;
  const seg0Start = i;
  while (i < end) {
    const c = s.charCodeAt(i);
    if (c < 128 && (CC[c]! & C_PATH_BODY) !== 0) i += 1;
    else break;
  }
  if (i === seg0Start || i >= end || s.charCodeAt(i) !== 47) return false;
  i += 1;
  let lastSegStart = i;
  while (i < end) {
    const c = s.charCodeAt(i);
    if (c === 47) {
      if (i === lastSegStart) return false;
      i += 1;
      lastSegStart = i;
    } else if (c < 128 && (CC[c]! & C_PATH_SEG) !== 0) {
      i += 1;
    } else {
      return false;
    }
  }
  if (lastSegStart >= end) return false;
  const first = s.charCodeAt(lastSegStart);
  if (first >= 128 || (CC[first]! & C_PATH_BODY) === 0) return false;
  return hasFileExt(s, lastSegStart + 1, end);
}

/// Matches `^(?:~|\.{1,2})?\/[^\t\n`'"<>|*?$;&(){}[\]]+$`.
function isAbsoluteCodePath(s: string): boolean {
  const len = s.length;
  if (len < 2) return false;
  let i = 0;
  const c0 = s.charCodeAt(0);
  if (c0 === 126) i = 1;
  else if (c0 === 46) {
    i = 1;
    if (len > 1 && s.charCodeAt(1) === 46) i = 2;
  }
  if (i >= len || s.charCodeAt(i) !== 47) return false;
  i += 1;
  if (i >= len) return false;
  for (; i < len; i += 1) {
    const c = s.charCodeAt(i);
    if (c < 128 && (CC[c]! & C_ABS_FORBID) !== 0) return false;
  }
  return true;
}

/// Checks `^https?:\/\/[^/?#]*[A-Za-z0-9]` on `value[start..end)` (after scheme `http://` or `https://`).
function hasHttpHostAlnum(value: string, hostStart: number, end: number): boolean {
  for (let i = hostStart; i < end; i += 1) {
    const c = value.charCodeAt(i);
    if (c === 47 || c === 63 || c === 35) return false;
    if (c < 128 && (CC[c]! & C_ALNUM) !== 0) return true;
  }
  return false;
}

function trimTrailingLinkPunctEnd(text: string, start: number, end: number): number {
  let e = end;
  while (e > start) {
    const c = text.charCodeAt(e - 1);
    if (
      c === 46 || // .
      c === 44 || // ,
      c === 59 || // ;
      c === 58 || // :
      c === 33 || // !
      c === 63 || // ?
      c === 42 || // *
      c === 95 // _
    ) {
      e -= 1;
    } else {
      break;
    }
  }
  return e;
}

/// A local path a link points at: absolute (`/Users/…/README.md`), from home (`~/…`), a `file://`
/// URL, or relative (`./notes.md`, `docs/a.md`), which the host resolves from the session's folder.
export function linkPath(href: string): string | undefined {
  if (isFileUrlPrefix(href)) {
    const fast = fastFileUrlPath(href);
    if (fast !== null) return fast && !isTemplatePath(fast) ? fast : undefined;
    if (isTemplatePath(safeDecode(href))) return undefined;
    try {
      const url = new URL(href);
      if (url.host && url.host !== "localhost") return undefined;
      return stripLine(decodeURIComponent(url.pathname));
    } catch {
      return undefined;
    }
  }
  if (isTemplatePath(safeDecode(href))) return undefined;
  const c0 = href.charCodeAt(0);
  if (href.startsWith("//") || c0 === 35 || c0 === 63 || (href.includes(":") && hasSchemePrefix(href)))
    return undefined;
  let cut = href.length;
  const q = href.indexOf("?");
  if (q >= 0 && q < cut) cut = q;
  const h = href.indexOf("#");
  if (h >= 0 && h < cut) cut = h;
  const head = cut < href.length ? href.slice(0, cut) : href;
  const path = stripLine(safeDecode(head));
  return path || undefined;
}

/// An inline code span that is a path: absolute, from home, `./` or `../` relative, or a
/// `file://` URL, with either a file name with an extension or a trailing slash (`/tmp/app.log`,
/// `~/repo/src/`, also with a space as in `Application Support`), optionally with a
/// `:line[:col]` suffix. Shell commands, globs and flags stay code.
function fastTrim(text: string): string {
  const len = text.length;
  if (len === 0) return text;
  return text.charCodeAt(0) <= 32 || text.charCodeAt(len - 1) <= 32 ? text.trim() : text;
}

export function codePath(text: string): string | undefined {
  if (!text.includes("/")) return undefined;
  const value = fastTrim(text);
  if (isFileUrlPrefix(value)) {
    const path = linkPath(value);
    return path && isPathShape(path) ? path : undefined;
  }
  // `src/app.ts:12`: relative, as a compiler writes it, with its line (TEXT_LINK's last group).
  if (value.includes(":")) {
    const bodyEnd = lineSuffixStart(value, value.length);
    if (bodyEnd < value.length && isRelativePathBody(value, 0, bodyEnd)) return value.slice(0, bodyEnd);
  }
  if (!isAbsoluteCodePath(value) || value.includes(" -")) return undefined;
  const path = stripLine(value);
  return isPathShape(path) ? path : undefined;
}

/// An inline code span that is a path from the session's folder with no `./` (`outputs/lab/a.html`,
/// `.github/workflows/ci.yml`): folders, a name and an extension, no line. `owner/name.js` reads the
/// same, so it draws as a chip only when the host finds the file (SiblingFileChip), else as code.
/// Its first folder has no dot inside, so `example.com/a.js` is not one.
export function relativeCodePath(text: string): string | undefined {
  if (!text.includes("/") || !text.includes(".")) return undefined;
  const value = fastTrim(text);
  return isRelativePathBody(value, 0, value.length) ? value : undefined;
}

/// The one shape every written path has, in prose, code and links alike (D4): `/`, `~/`, `./` or
/// `../` first; a folder and a name (one name after `./`); and a file extension or a trailing
/// slash (a folder). `/usr`, `and/or` and `~/notes` stay text.
export function isPathShape(path: string): boolean {
  const len = path.length;
  if (len === 0) return false;
  let relative = false;
  const c0 = path.charCodeAt(0);
  if (c0 === 47) {
    // `/`
  } else if (c0 === 126 && path.charCodeAt(1) === 47) {
    // `~/`
  } else if (c0 === 46 && path.charCodeAt(1) === 47) {
    // `./`
    relative = true;
  } else if (c0 === 46 && path.charCodeAt(1) === 46 && path.charCodeAt(2) === 47) {
    // `../`
    relative = true;
  } else {
    return false;
  }
  let count = 0;
  let lastStart = 0;
  let lastEnd = 0;
  let pos = 0;
  while (pos < len) {
    const slash = path.indexOf("/", pos);
    const end = slash < 0 ? len : slash;
    const partLen = end - pos;
    if (partLen > 0) {
      let skip = false;
      if (partLen === 1) {
        const ch = path.charCodeAt(pos);
        skip = ch === 126 || ch === 46;
      } else if (partLen === 2) {
        skip = path.charCodeAt(pos) === 46 && path.charCodeAt(pos + 1) === 46;
      }
      if (!skip) {
        count += 1;
        lastStart = pos;
        lastEnd = end;
      }
    }
    if (slash < 0) break;
    pos = slash + 1;
  }
  if (count < (relative ? 1 : 2)) return false;
  if (path.charCodeAt(len - 1) === 47) return true;
  return hasFileExt(path, lastStart, lastEnd);
}

/// A path or URL in plain reply text: `kind`, where it is and, for a path, the path to open (a
/// `file://` URL decoded, a line suffix dropped). Paths have the shape of `isPathShape` and no
/// spaces (prose has no quotes to bound one); a URL is http or https with a host. Trailing
/// sentence punctuation stays text.
/// `line`: the `:12` of `src/app.ts:12`, which the chip's label keeps.
export type TextLink = {
  kind: "path" | "url";
  start: number;
  end: number;
  value: string;
  path?: string;
  line?: number;
};

/// Checks `(?![\w/])` at index `pos`.
function notWordOrSlash(text: string, pos: number): boolean {
  if (pos >= text.length) return true;
  const c = text.charCodeAt(pos);
  return c >= 128 || ((CC[c]! & C_WORD) === 0 && c !== 47);
}

/// Tries to match optional `:\d+(?::\d+)?` (or mandatory when `requireLine` is true) after `baseEnd`
/// such that the resulting end satisfies `(?![\w/])`. Returns the matched end, or -1 on failure.
function matchLineSuffixWithBoundary(text: string, baseEnd: number, requireLine: boolean): number {
  const len = text.length;
  if (baseEnd < len && text.charCodeAt(baseEnd) === 58) {
    let i = baseEnd + 1;
    while (i < len) {
      const c = text.charCodeAt(i);
      if (c < 48 || c > 57) break;
      i += 1;
    }
    if (i > baseEnd + 1) {
      // Try `:\d+:\d+` first (greedy).
      if (i < len && text.charCodeAt(i) === 58) {
        let j = i + 1;
        while (j < len) {
          const c = text.charCodeAt(j);
          if (c < 48 || c > 57) break;
          j += 1;
        }
        if (j > i + 1 && notWordOrSlash(text, j)) return j;
      }
      if (notWordOrSlash(text, i)) return i;
    }
  }
  if (requireLine) return -1;
  return notWordOrSlash(text, baseEnd) ? baseEnd : -1;
}

/// Scans a filename `[\w@+-][\w.@+-]*\.[A-Za-z0-9]{1,12}` starting at `segStart`, greedy with
/// exact regex backtracking across dots + line suffix + `(?![\w/])`. Returns match end or -1.
function matchFilenameTail(text: string, segStart: number, requireLine: boolean): number {
  const len = text.length;
  if (segStart >= len) return -1;
  const first = text.charCodeAt(segStart);
  if (first >= 128 || (CC[first]! & C_PATH_BODY) === 0) return -1;
  let segEnd = segStart + 1;
  while (segEnd < len) {
    const c = text.charCodeAt(segEnd);
    if (c < 128 && (CC[c]! & C_PATH_SEG) !== 0) segEnd += 1;
    else break;
  }
  // Try each `.` in `text[segStart + 1 .. segEnd)` from rightmost to leftmost (greedy prefix).
  for (let dot = segEnd - 1; dot > segStart; dot -= 1) {
    if (text.charCodeAt(dot) !== 46) continue;
    let extEnd = dot + 1;
    const extMax = Math.min(segEnd, dot + 13);
    while (extEnd < extMax) {
      const c = text.charCodeAt(extEnd);
      if (c < 128 && (CC[c]! & C_ALNUM) !== 0) extEnd += 1;
      else break;
    }
    if (extEnd === dot + 1) continue;
    const end = matchLineSuffixWithBoundary(text, extEnd, requireLine);
    if (end >= 0) return end;
  }
  return -1;
}

/// Checks `(?![\w@+-]|\.\w)` at index `pos` (trailing folder boundary in TEXT_LINK branch 2).
function isFolderBoundary(text: string, pos: number): boolean {
  const len = text.length;
  if (pos >= len) return true;
  const c = text.charCodeAt(pos);
  if (c < 128 && (CC[c]! & C_PATH_BODY) !== 0) return false;
  if (c === 46 && pos + 1 < len) {
    const next = text.charCodeAt(pos + 1);
    if (next < 128 && (CC[next]! & C_WORD) !== 0) return false;
  }
  return true;
}

function scanTextLinks(text: string): TextLink[] {
  const len = text.length;
  let searchFrom = text.indexOf("/");
  if (searchFrom < 0) return EMPTY_TEXT_LINKS;
  let out: TextLink[] | undefined;
  let lastRawEnd = 0;

  while (searchFrom >= 0 && searchFrom < len) {
    // Every prefix before the first `/` in all 4 TEXT_LINK branches consists strictly of C_LEFT_BLOCK
    // chars (`[\w/.:~@+-]`), so walking back over C_LEFT_BLOCK lands on the unique candidate start
    // that satisfies `(?<![\w/.:~@+-])`.
    let start = searchFrom;
    while (start > 0) {
      const c = text.charCodeAt(start - 1);
      if (c < 128 && (CC[c]! & C_LEFT_BLOCK) !== 0) start -= 1;
      else break;
    }
    if (start < lastRawEnd) {
      let skip = searchFrom + 1;
      while (skip < len) {
        const c = text.charCodeAt(skip);
        if (c < 128 && (CC[c]! & C_LEFT_BLOCK) !== 0) skip += 1;
        else break;
      }
      searchFrom = text.indexOf("/", skip);
      continue;
    }

    const c0 = text.charCodeAt(start);
    let rawEnd = -1;

    // Branch 1: `file://(?:localhost)?/[^\s<>()"'`]+`
    if (
      c0 === 102 && // f
      start + 7 < len &&
      text.charCodeAt(start + 1) === 105 &&
      text.charCodeAt(start + 2) === 108 &&
      text.charCodeAt(start + 3) === 101 &&
      text.charCodeAt(start + 4) === 58 &&
      text.charCodeAt(start + 5) === 47 &&
      text.charCodeAt(start + 6) === 47
    ) {
      let body = start + 7;
      if (text.startsWith("localhost/", body)) body += 10;
      else if (text.charCodeAt(body) === 47) body += 1;
      else body = -1;
      if (body >= 0 && body < len && !isUrlStop(text, body)) {
        let end = body + 1;
        while (end < len && !isUrlStop(text, end)) end += 1;
        rawEnd = end;
        const trimmedEnd = trimTrailingLinkPunctEnd(text, start, rawEnd);
        const value = text.slice(start, trimmedEnd);
        const path = linkPath(value);
        const line = lineOf(value);
        if (path && isPathShape(path)) {
          (out ??= []).push(
            line
              ? { kind: "path", start, end: trimmedEnd, value, path, line }
              : { kind: "path", start, end: trimmedEnd, value, path },
          );
        }
      }
    }

    // Branch 3: `https?://[A-Za-z0-9][^\s<>()"'`]*`
    if (
      rawEnd < 0 &&
      c0 === 104 && // h
      start + 7 < len &&
      text.charCodeAt(start + 1) === 116 &&
      text.charCodeAt(start + 2) === 116 &&
      text.charCodeAt(start + 3) === 112
    ) {
      let hostStart = -1;
      if (text.charCodeAt(start + 4) === 58 && text.charCodeAt(start + 5) === 47 && text.charCodeAt(start + 6) === 47) {
        hostStart = start + 7;
      } else if (
        text.charCodeAt(start + 4) === 115 &&
        start + 8 < len &&
        text.charCodeAt(start + 5) === 58 &&
        text.charCodeAt(start + 6) === 47 &&
        text.charCodeAt(start + 7) === 47
      ) {
        hostStart = start + 8;
      }
      if (hostStart >= 0 && hostStart < len) {
        const ch = text.charCodeAt(hostStart);
        if (ch < 128 && (CC[ch]! & C_ALNUM) !== 0) {
          let end = hostStart + 1;
          while (end < len && !isUrlStop(text, end)) end += 1;
          rawEnd = end;
          const trimmedEnd = trimTrailingLinkPunctEnd(text, start, rawEnd);
          if (hasHttpHostAlnum(text, hostStart, trimmedEnd)) {
            (out ??= []).push({ kind: "url", start, end: trimmedEnd, value: text.slice(start, trimmedEnd) });
          }
        }
      }
    }

    // Branch 2: `(?:~|\.{1,2})?/(?:[\w.@+-]+/)+(?:<filename>(?::\d+(?::\d+)?)?(?![\w/])|(?![\w@+-]|\.\w))`
    if (rawEnd < 0) {
      let slash0 = -1;
      if (c0 === 47) slash0 = start;
      else if (c0 === 126 && start + 1 < len && text.charCodeAt(start + 1) === 47) slash0 = start + 1;
      else if (c0 === 46) {
        if (start + 1 < len && text.charCodeAt(start + 1) === 47) slash0 = start + 1;
        else if (start + 2 < len && text.charCodeAt(start + 1) === 46 && text.charCodeAt(start + 2) === 47)
          slash0 = start + 2;
      }
      if (slash0 >= 0) {
        let pos = slash0 + 1;
        let lastSlashAfterDir = -1;
        while (pos < len) {
          const segStart = pos;
          while (pos < len) {
            const c = text.charCodeAt(pos);
            if (c < 128 && (CC[c]! & C_PATH_SEG) !== 0) pos += 1;
            else break;
          }
          if (pos > segStart && pos < len && text.charCodeAt(pos) === 47) {
            pos += 1;
            lastSlashAfterDir = pos;
          } else {
            break;
          }
        }
        if (lastSlashAfterDir >= 0) {
          const fileEnd = matchFilenameTail(text, lastSlashAfterDir, false);
          if (fileEnd >= 0) {
            rawEnd = fileEnd;
          } else if (isFolderBoundary(text, lastSlashAfterDir)) {
            rawEnd = lastSlashAfterDir;
          }
          if (rawEnd >= 0) {
            const value = text.slice(start, rawEnd);
            const cut = lineSuffixStart(value, value.length);
            const path = cut === value.length ? value : value.slice(0, cut);
            const line = cut === value.length ? undefined : lineOf(value);
            if (path && isPathShape(path)) {
              (out ??= []).push(
                line
                  ? { kind: "path", start, end: rawEnd, value, path, line }
                  : { kind: "path", start, end: rawEnd, value, path },
              );
            }
          }
        }
      }
    }

    // Branch 4: `\.?[\w@+-]+/(?:[\w.@+-]+/)*<filename>:\d+(?::\d+)?(?![\w/])`
    if (rawEnd < 0) {
      let pos = start;
      if (pos < len && text.charCodeAt(pos) === 46) pos += 1;
      const seg0Start = pos;
      while (pos < len) {
        const c = text.charCodeAt(pos);
        if (c < 128 && (CC[c]! & C_PATH_BODY) !== 0) pos += 1;
        else break;
      }
      if (pos > seg0Start && pos < len && text.charCodeAt(pos) === 47) {
        pos += 1;
        let lastSlash = pos;
        while (pos < len) {
          const segStart = pos;
          while (pos < len) {
            const c = text.charCodeAt(pos);
            if (c < 128 && (CC[c]! & C_PATH_SEG) !== 0) pos += 1;
            else break;
          }
          if (pos > segStart && pos < len && text.charCodeAt(pos) === 47) {
            pos += 1;
            lastSlash = pos;
          } else {
            break;
          }
        }
        const fileEnd = matchFilenameTail(text, lastSlash, true);
        if (fileEnd >= 0) {
          rawEnd = fileEnd;
          const value = text.slice(start, rawEnd);
          const cut = lineSuffixStart(value, value.length);
          const path = cut === value.length ? value : value.slice(0, cut);
          (out ??= []).push({ kind: "path", start, end: rawEnd, value, path, line: lineOf(value) });
        }
      }
    }

    if (rawEnd >= 0) {
      lastRawEnd = rawEnd;
      searchFrom = text.indexOf("/", rawEnd);
    } else {
      let skip = searchFrom + 1;
      while (skip < len) {
        const c = text.charCodeAt(skip);
        if (c < 128 && (CC[c]! & C_LEFT_BLOCK) !== 0) skip += 1;
        else break;
      }
      searchFrom = text.indexOf("/", skip);
    }
  }
  return out ?? EMPTY_TEXT_LINKS;
}

export function textLinks(text: string): TextLink[] {
  const len = text.length;
  if (len <= MAX_TEXT_LINKS_KEY_CHARS) {
    const hit = textLinksCurr.get(text);
    if (hit !== undefined) return hit;
    const prevHit = textLinksPrev.get(text);
    if (prevHit !== undefined) {
      if (textLinksCurr.size >= MAX_TEXT_LINKS_CACHE) {
        textLinksPrev = textLinksCurr;
        textLinksCurr = new Map();
      }
      textLinksCurr.set(text, prevHit);
      return prevHit;
    }
    const result = scanTextLinks(text);
    if (textLinksCurr.size >= MAX_TEXT_LINKS_CACHE) {
      textLinksPrev = textLinksCurr;
      textLinksCurr = new Map();
    }
    textLinksCurr.set(text, result);
    return result;
  }
  return scanTextLinks(text);
}

/// Its ids in order, at most `max + 1` of them: a caller with a cap learns it is passed without
/// collecting every id of a text made of ids.
export function foreignFileIds(text: string, max = Infinity): { start: number; end: number; value: string }[] {
  let nextLib = text.indexOf("libfile_");
  let nextScheme = text.indexOf("://");
  if (nextLib < 0 && nextScheme < 0) return [];
  const len = text.length;
  const out: { start: number; end: number; value: string }[] = [];
  let minStart = 0;

  while (nextLib >= 0 || nextScheme >= 0) {
    const takeLib = nextLib >= 0 && (nextScheme < 0 || nextLib <= nextScheme - 12);
    if (takeLib) {
      const idx = nextLib;
      nextLib = text.indexOf("libfile_", idx + 1);
      if (idx < minStart) continue;
      if (idx > 0) {
        const prev = text.charCodeAt(idx - 1);
        if (prev < 128 && ((CC[prev]! & C_WORD) !== 0 || prev === 47)) continue;
      }
      let end = idx + 8;
      while (end < len) {
        const c = text.charCodeAt(end);
        if (c < 128 && (CC[c]! & C_ALNUM) !== 0) end += 1;
        else break;
      }
      if (end - (idx + 8) >= 8) {
        out.push({ start: idx, end, value: text.slice(idx, end) });
        minStart = end;
        if (out.length > max) break;
      }
    } else {
      const sep = nextScheme;
      nextScheme = text.indexOf("://", sep + 3);
      let start = -1;
      if (sep >= 12 && text.startsWith("file-service", sep - 12)) start = sep - 12;
      else if (sep >= 8 && text.startsWith("sediment", sep - 8)) start = sep - 8;
      if (start < 0 || start < minStart) continue;
      if (start > 0) {
        const prev = text.charCodeAt(start - 1);
        if (prev < 128 && ((CC[prev]! & C_WORD) !== 0 || prev === 47)) continue;
      }
      let end = sep + 3;
      while (end < len) {
        const c = text.charCodeAt(end);
        if (c < 128 && ((CC[c]! & C_WORD) !== 0 || c === 46 || c === 45)) end += 1;
        else break;
      }
      while (end > sep + 3 && text.charCodeAt(end - 1) === 46) end -= 1;
      if (end > sep + 3) {
        out.push({ start, end, value: text.slice(start, end) });
        minStart = end;
        if (out.length > max) break;
      }
    }
  }
  return out;
}

/// `text` when it is one foreign file id and nothing else (a code span's text, an image's source).
export function foreignFileId(text: string): string | undefined {
  const trimmed = text.trim();
  const [id, more] = foreignFileIds(trimmed, 1);
  return id && !more && id.value === trimmed ? id.value : undefined;
}

/// The line of a `:12` or `:12:4` suffix.
export function lineOf(value: string): number | undefined {
  const len = value.length;
  if (len < 2 || !value.includes(":")) return undefined;
  let i = len - 1;
  while (i >= 0) {
    const c = value.charCodeAt(i);
    if (c < 48 || c > 57) break;
    i -= 1;
  }
  if (i === len - 1 || i < 0 || value.charCodeAt(i) !== 58) return undefined;
  let numStart = i + 1;
  let numEnd = len;
  let j = i - 1;
  while (j >= 0) {
    const c = value.charCodeAt(j);
    if (c < 48 || c > 57) break;
    j -= 1;
  }
  if (j < i - 1 && j >= 0 && value.charCodeAt(j) === 58) {
    numStart = j + 1;
    numEnd = i;
  }
  let line = 0;
  for (let k = numStart; k < numEnd; k += 1) {
    line = line * 10 + (value.charCodeAt(k) - 48);
    if (line > 10_000_000) return undefined;
  }
  return line > 0 ? line : undefined;
}

/// A raster image the pane draws as a thumbnail: PNG, JPEG, GIF or WebP, by file extension.
function hasImageExtension(path: string): boolean {
  const len = path.length;
  if (len >= 4 && path.charCodeAt(len - 4) === 46) {
    const c1 = path.charCodeAt(len - 3) | 32;
    const c2 = path.charCodeAt(len - 2) | 32;
    const c3 = path.charCodeAt(len - 1) | 32;
    if (
      (c1 === 112 && c2 === 110 && c3 === 103) ||
      (c1 === 106 && c2 === 112 && c3 === 103) ||
      (c1 === 103 && c2 === 105 && c3 === 102)
    ) {
      return true;
    }
  }
  if (len >= 5 && path.charCodeAt(len - 5) === 46) {
    const c1 = path.charCodeAt(len - 4) | 32;
    const c2 = path.charCodeAt(len - 3) | 32;
    const c3 = path.charCodeAt(len - 2) | 32;
    const c4 = path.charCodeAt(len - 1) | 32;
    if (
      (c1 === 106 && c2 === 112 && c3 === 101 && c4 === 103) ||
      (c1 === 119 && c2 === 101 && c3 === 98 && c4 === 112)
    ) {
      return true;
    }
  }
  return false;
}

export function isImagePath(path: string): boolean {
  return hasImageExtension(path) && !isTemplatePath(path);
}

/// A path that is a template or placeholder, not a file: it holds `${`, `{{`, `<` or `>`, or a glob
/// `*` (`/src/${variant}-320.png`, `{{name}}.md`, `<file>.png`, `out/*.png`), as code or a command
/// line spells one. It stays plain text: no chip, no thumbnail, no Open (Leo, 2026-10-31: "THE OPEN
/// BUTTON DOESN'T WORK" on `${variant}-320.png`).
export function isTemplatePath(path: string): boolean {
  return TEMPLATE_PATH_RE.test(path);
}

/// An https address of a raster image (its path ends in an image extension), such as a PR's media
/// on raw.githubusercontent.com.
export function isImageUrl(url: string): boolean {
  if (url.length < 10) return false;
  let start = 0;
  while (start < url.length && url.charCodeAt(start) <= 32) start += 1;
  if (url.length - start < 10 || (url.charCodeAt(start) | 32) !== 104) return false;
  if (url.indexOf("\t", start) < 0 && url.indexOf("\n", start) < 0 && url.indexOf("\r", start) < 0) {
    if (
      (url.charCodeAt(start + 1) | 32) !== 116 ||
      (url.charCodeAt(start + 2) | 32) !== 116 ||
      (url.charCodeAt(start + 3) | 32) !== 112 ||
      (url.charCodeAt(start + 4) | 32) !== 115 ||
      url.charCodeAt(start + 5) !== 58
    )
      return false;
  }
  try {
    const parsed = new URL(url);
    return parsed.protocol === "https:" && hasImageExtension(parsed.pathname);
  } catch {
    return false;
  }
}

/// The path without a `:12` or `:12:4` line suffix (the open takes the file).
function stripLine(path: string): string {
  if (!path.includes(":")) return path;
  const cut = lineSuffixStart(path, path.length);
  return cut === path.length ? path : path.slice(0, cut);
}

function safeDecode(text: string): string {
  if (!text.includes("%")) return text;
  try {
    return decodeURIComponent(text);
  } catch {
    return text;
  }
}

/// Folders under a home folder that hold credentials, and secret file names (D4). The folders are
/// written down once for every chat pane in schemas/web-media/policy.json `local` (the hosts'
/// CmuxEgress WebMedia.deniedFolders); web-media-policy.test.ts fails when this list differs.
export const DENIED_FOLDERS: readonly string[] = [".ssh", ".gnupg", "Library/Keychains", ".aws", ".config/gh"];
const DENIED_FOLDER_NEEDLES: readonly string[] = DENIED_FOLDERS.map((folder) => `/${folder}`);

function hasDeniedFolder(path: string): boolean {
  if (!path.includes("/.") && !path.includes("/Library/Keychains")) return false;
  const len = path.length;
  for (let i = 0; i < DENIED_FOLDER_NEEDLES.length; i += 1) {
    const needle = DENIED_FOLDER_NEEDLES[i]!;
    let at = path.indexOf(needle);
    while (at >= 0) {
      const end = at + needle.length;
      if (end === len || path.charCodeAt(end) === 47) return true;
      at = path.indexOf(needle, at + 1);
    }
  }
  return false;
}

function lastPathComponent(path: string): string {
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return "";
  const slash = path.lastIndexOf("/", end - 1);
  return path.slice(slash + 1, end);
}

/// Whether `path` is on the deny list: plain text, no action.
export function isDeniedPath(path: string): boolean {
  if (hasDeniedFolder(path)) return true;
  let end = path.length;
  while (end > 0 && path.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return false;
  const start = path.lastIndexOf("/", end - 1) + 1;
  const nameLen = end - start;
  if (nameLen >= 4) {
    if (
      path.charCodeAt(start) === 46 &&
      (path.charCodeAt(start + 1) | 32) === 101 &&
      (path.charCodeAt(start + 2) | 32) === 110 &&
      (path.charCodeAt(start + 3) | 32) === 118
    ) {
      return true;
    }
    if (path.charCodeAt(end - 4) === 46) {
      const c1 = path.charCodeAt(end - 3) | 32;
      const c2 = path.charCodeAt(end - 2) | 32;
      const c3 = path.charCodeAt(end - 1) | 32;
      if ((c1 === 112 && c2 === 101 && c3 === 109) || (c1 === 107 && c2 === 101 && c3 === 121)) return true;
    }
  }
  return false;
}

/// The chip's name: the last component (a folder keeps its slash off).
export function pathName(path: string): string {
  return lastPathComponent(path) || path;
}

/// Where `file.open` shows the file: always a tab of the pane, which is cmux's file pages (the
/// markdown page for Markdown, the code editor page for any other text, a preview for images and
/// PDFs). They show a file as text and never run it, so a page type is safe there too.
export function openTarget(_path: string): "tab" {
  return "tab";
}
