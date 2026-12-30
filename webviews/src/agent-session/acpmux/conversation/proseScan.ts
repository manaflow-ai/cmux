// Single-pass charCode pre-scanner for inline Markdown and plain prose.
// Every bit is a sound necessary condition (superset) for its downstream matcher, so
// clearing a bit guarantees that matcher cannot match and can be skipped with zero regexes
// and zero allocations.

/** `:c` — required for `:cmux-annotation{` directives (avoids triggering on plain `Note:` / `Todo:`). */
export const PROSE_ANNOTATION = 1 << 0;
/** `` — embedded `TimeToken` marker produced by `decorateTimes`. */
export const PROSE_TIME = 1 << 1;
/** `#` — required for GitHub issue/PR references (`#N`, `repo#N`). */
export const PROSE_HASH = 1 << 2;
/** Contiguous run of >= 7 `[0-9a-f]` containing at least one digit and one `[a-f]`. */
export const PROSE_HEX_SHA = 1 << 3;
/** Contiguous run of >= 9 `[0-9]` — required for Actions run / nightly build IDs. */
export const PROSE_RUN_DIGITS = 1 << 4;
/** `/` — required for URLs, file paths, `://` deeplinks, and `sediment://`/`file-service://`. */
export const PROSE_SLASH = 1 << 5;
/** `_` with `l` at `i - 7` and `e` at `i - 1` — required for `libfile_` foreign file IDs. */
export const PROSE_LIBFILE = 1 << 6;
/** `.` followed by `[A-Za-z]` — required for `bareFileNames`. */
export const PROSE_DOT_ALPHA = 1 << 7;
/** Contiguous run of >= 24 non-ASCII-whitespace chars — superset of `/\S{24}/` for `softBreaks`. */
export const PROSE_LONG_TOKEN = 1 << 8;
/** Any character that can start a branch of `INLINE_RE`: `` ` * ~ _ [ \n $ \ < ``. */
export const PROSE_INLINE_SYNTAX = 1 << 9;
/** `` ` `` — required for code spans. */
export const PROSE_BACKTICK = 1 << 10;
/** `\` — required for backslash escapes and escaped backticks. */
export const PROSE_BACKSLASH = 1 << 11;
/** `\n` — required for line breaks and multiline CommonMark code-span block breaks. */
export const PROSE_NEWLINE = 1 << 12;
/** `://` — required for app deeplinks (`cmux://`, `sediment://`, `file-service://`). */
export const PROSE_SCHEME = 1 << 13;
/** Only prose containing a Codex directive needs the extended inline expression. */
export const PROSE_CODEX = 1 << 14;

function codexAt(text: string, i: number): boolean {
  return text.startsWith(":codex-file-citation{", i) || text.startsWith("::browser-complete{", i);
}

/** All bits that can affect `proseText` (excluding inline-Markdown-only syntax bits). */
export const PROSE_ONLY_MASK =
  PROSE_ANNOTATION |
  PROSE_TIME |
  PROSE_HASH |
  PROSE_HEX_SHA |
  PROSE_RUN_DIGITS |
  PROSE_SLASH |
  PROSE_LIBFILE |
  PROSE_DOT_ALPHA |
  PROSE_LONG_TOKEN |
  PROSE_SCHEME;

/** Bits that can produce a GitHub reference, commit SHA, or Actions run/build ID in `proseIds`. */
export const PROSE_IDS_MASK = PROSE_HASH | PROSE_HEX_SHA | PROSE_RUN_DIGITS;

/** Bits that can produce a deeplink, URL/path chip, foreign file ref, or bare file name in `linkedText`. */
export const PROSE_LINKS_MASK = PROSE_SLASH | PROSE_LIBFILE | PROSE_DOT_ALPHA | PROSE_SCHEME;

/** Scans `text` in one linear charCode pass and returns a bitmask of possible syntax/link features. */
export function scanProseFlags(text: string): number {
  const len = text.length;
  let flags = 0;
  let hexRun = 0;
  let hexHasDigit = false;
  let hexHasAlpha = false;
  let digitRun = 0;
  let nonWsRun = 0;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 32 || (c >= 9 && c <= 13)) {
      nonWsRun = 0;
      hexRun = 0;
      hexHasDigit = false;
      hexHasAlpha = false;
      digitRun = 0;
      if (c === 10) flags |= PROSE_INLINE_SYNTAX | PROSE_NEWLINE;
      continue;
    }
    nonWsRun += 1;
    if (nonWsRun === 24) flags |= PROSE_LONG_TOKEN;

    if (c >= 48 && c <= 57) {
      hexRun += 1;
      hexHasDigit = true;
      digitRun += 1;
      if (digitRun === 9) flags |= PROSE_RUN_DIGITS;
      if (hexRun >= 7 && hexHasAlpha) flags |= PROSE_HEX_SHA;
      continue;
    }
    if (c >= 97 && c <= 102) {
      hexRun += 1;
      hexHasAlpha = true;
      digitRun = 0;
      if (hexRun >= 7 && hexHasDigit) flags |= PROSE_HEX_SHA;
      continue;
    }

    hexRun = 0;
    hexHasDigit = false;
    hexHasAlpha = false;
    digitRun = 0;

    if ((c >= 103 && c <= 122) || (c >= 65 && c <= 90)) continue;

    switch (c) {
      case 46: // '.'
        if (i + 1 < len) {
          const next = text.charCodeAt(i + 1) | 32;
          if (next >= 97 && next <= 122) flags |= PROSE_DOT_ALPHA;
        }
        break;
      case 47: // '/'
        flags |= PROSE_SLASH;
        break;
      case 58: // ':'
        if (i + 1 < len) {
          const next = text.charCodeAt(i + 1);
          if (next === 99) flags |= PROSE_ANNOTATION;
          if ((next === 99 || next === 58) && codexAt(text, i)) flags |= PROSE_INLINE_SYNTAX | PROSE_CODEX;
          else if (next === 47 && i + 2 < len && text.charCodeAt(i + 2) === 47) flags |= PROSE_SCHEME;
        }
        break;
      case 35: // '#'
        flags |= PROSE_HASH;
        break;
      case 95: // '_'
        flags |= PROSE_INLINE_SYNTAX;
        if (i >= 7 && text.charCodeAt(i - 1) === 101 && text.charCodeAt(i - 7) === 108) {
          flags |= PROSE_LIBFILE;
        }
        break;
      case 96: // '`'
        flags |= PROSE_INLINE_SYNTAX | PROSE_BACKTICK;
        break;
      case 92: // '\'
        flags |= PROSE_INLINE_SYNTAX | PROSE_BACKSLASH;
        break;
      case 42: // '*'
      case 126: // '~'
      case 91: // '['
      case 36: // '$'
      case 60: // '<'
        flags |= PROSE_INLINE_SYNTAX;
        break;
      case 0xe000:
        flags |= PROSE_TIME;
        break;
    }
  }
  return flags;
}

/** Whether `text` contains any character that can start an `INLINE_RE` branch. */
export function hasInlineSyntax(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (
      (c === 58 && codexAt(text, i)) ||
      c === 96 || // '`'
      c === 42 || // '*'
      c === 126 || // '~'
      c === 95 || // '_'
      c === 91 || // '['
      c === 10 || // '\n'
      c === 36 || // '$'
      c === 92 || // '\'
      c === 60 // '<'
    ) {
      return true;
    }
  }
  return false;
}

/**
 * Whether `source` needs `keepCodeSpans` stand-in rewriting before matching `INLINE_RE`.
 * Clean single-backtick spans with no `\`, `\n`, multi-backtick runs, or nested inline delimiters
 * are matched directly by `INLINE_RE`'s first branch `` (`[^`]+`) `` identically without rewriting.
 */
export function needsCodeSpanStandIns(source: string, flags: number): boolean {
  if ((flags & PROSE_BACKTICK) === 0) return false;
  if ((flags & (PROSE_BACKSLASH | PROSE_NEWLINE)) !== 0) return true;
  const len = source.length;
  let pos = 0;
  while (pos < len) {
    const open = source.indexOf("`", pos);
    if (open < 0) return false;
    const close = source.indexOf("`", open + 1);
    if (close < 0) return false;
    if (close === open + 1 || (close + 1 < len && source.charCodeAt(close + 1) === 96)) return true;
    for (let i = open + 1; i < close; i += 1) {
      const c = source.charCodeAt(i);
      if (
        c === 42 || // '*'
        c === 126 || // '~'
        c === 95 || // '_'
        c === 91 || // '['
        c === 93 || // ']'
        c === 40 || // '('
        c === 41 || // ')'
        c === 36 || // '$'
        c === 60 || // '<'
        c === 0xe000 // stand-in sentinel
      ) {
        return true;
      }
    }
    pos = close + 1;
  }
  return false;
}
