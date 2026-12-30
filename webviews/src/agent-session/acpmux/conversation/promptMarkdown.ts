// Whether a sent prompt's typed text is written in Markdown (PromptText.tsx PromptTyped). Only real
// Markdown goes through the transcript renderer: block syntax at the start of a line, or inline
// syntax that is paired. A lone character never does, so `snake_case`, "$5", "#123", "a<b", "x|y"
// and a bare address stay the literal text the person typed, line breaks and all (Leo 2026-10-29:
// "how do you want to detect if it's Markdown?"). Copy and Edit keep the source either way.
//
// Each pattern is a subset of what Markdown.tsx parses, so a prompt sent there renders as Markdown,
// and each runs in linear time: a prompt can be a 64k paste of `|` or `[`, tested while drawing.

/// Block syntax at a line start, as Markdown.tsx parses it: after any indent, a quote (`> `), a list
/// item (`- `, `* `, `+ `, `1. `, `1) `, with a number of any length as LIST_RE takes it) or a
/// ```` ``` ```` fence; at the line's very start, a heading (`#` to `######` and a space). `#123`
/// and `#tag` have no space, so they are text. Handles `\r\n`, `\r`, and `\n` directly without
/// copying the input string.
const BLOCK = /(?:^|\r\n?|\n)(?:[ \t]*(?:>(?:[ \t]|$)|[-*+][ \t]+\S|\d+[.)][ \t]+\S|```)|#{1,6}[ \t]+\S)/;

/// Paired inline syntax, as Markdown.tsx's INLINE_RE reads it: a code span (`` `x` ``), strong
/// text (`**x**`, no `*` inside and no space just inside its markers) or a link (`[t](url)`, an
/// image's `![t](url)` included). No class can run past the next opener, so no match backtracks
/// over the text after it. Excludes `\r` alongside `\n` so CRLF/CR text needs no normalization copy.
const INLINE =
  /`[^`\r\n]+`|\*\*[^*\s](?:[^*\r\n]*[^*\s])?\*\*|!?\[[^[\]\r\n]+\]\((?:[^()\s]|\([^()\s]*\))+\)|!\[\]\((?:[^()\s]|\([^()\s]*\))+\)/;

const PROMPT_CACHE_CAP = 512;
const PROMPT_CACHE_MAX_CHARS = 32_768;
const PROMPT_CACHE_TOTAL_CHARS = 512_000;
let promptCachePrev = new Map<string, boolean>();
let promptCacheCurr = new Map<string, boolean>();
let promptCacheCurrChars = 0;

function cachedPromptLookup(text: string): boolean | undefined {
  const hit = promptCacheCurr.get(text);
  if (hit !== undefined) return hit;
  const old = promptCachePrev.get(text);
  if (old !== undefined) {
    promptCacheCurr.set(text, old);
    promptCacheCurrChars += text.length;
    if (promptCacheCurr.size >= PROMPT_CACHE_CAP || promptCacheCurrChars >= PROMPT_CACHE_TOTAL_CHARS) {
      promptCachePrev = promptCacheCurr;
      promptCacheCurr = new Map();
      promptCacheCurrChars = 0;
    }
  }
  return old;
}

function cachedPromptStore(text: string, value: boolean): void {
  promptCacheCurr.set(text, value);
  promptCacheCurrChars += text.length;
  if (promptCacheCurr.size >= PROMPT_CACHE_CAP || promptCacheCurrChars >= PROMPT_CACHE_TOTAL_CHARS) {
    promptCachePrev = promptCacheCurr;
    promptCacheCurr = new Map();
    promptCacheCurrChars = 0;
  }
}

/// Finds the end of the line starting at `start` (stops at `\n`, `\r`, or `len`).
function findLineEnd(text: string, start: number, len: number, hasCr: boolean): number {
  const nl = text.indexOf("\n", start);
  if (!hasCr) return nl < 0 ? len : nl;
  const cr = text.indexOf("\r", start);
  if (nl < 0) return cr < 0 ? len : cr;
  if (cr < 0) return nl;
  return cr < nl ? cr : nl;
}

/// Finds the start of the line containing `pos` (after the preceding `\n` or `\r`).
function findLineStart(text: string, pos: number, hasCr: boolean): number {
  const nl = pos > 0 ? text.lastIndexOf("\n", pos - 1) : -1;
  if (!hasCr) return nl + 1;
  const cr = pos > 0 ? text.lastIndexOf("\r", pos - 1) : -1;
  return (cr > nl ? cr : nl) + 1;
}

/// A table's separator row (`---|---`, `| :-- | --: |`, `|---|`), as Markdown.tsx reads it.
function isTableSeparator(text: string, start: number, end: number): boolean {
  let i = start;
  while (i < end && (text.charCodeAt(i) === 32 || text.charCodeAt(i) === 9)) i += 1;
  if (i < end && text.charCodeAt(i) === 124) {
    i += 1;
    while (i < end && (text.charCodeAt(i) === 32 || text.charCodeAt(i) === 9)) i += 1;
  }
  if (i < end && text.charCodeAt(i) === 58) i += 1;
  const firstDash = i;
  while (i < end && text.charCodeAt(i) === 45) i += 1;
  if (i - firstDash < 2) return false;
  if (i < end && text.charCodeAt(i) === 58) i += 1;
  while (i < end && (text.charCodeAt(i) === 32 || text.charCodeAt(i) === 9)) i += 1;

  while (i < end && text.charCodeAt(i) === 124) {
    i += 1;
    while (i < end && (text.charCodeAt(i) === 32 || text.charCodeAt(i) === 9)) i += 1;
    if (i === end) return true;
    if (text.charCodeAt(i) === 58) i += 1;
    const dashStart = i;
    while (i < end && text.charCodeAt(i) === 45) i += 1;
    if (i - dashStart < 2) return false;
    if (i < end && text.charCodeAt(i) === 58) i += 1;
    while (i < end && (text.charCodeAt(i) === 32 || text.charCodeAt(i) === 9)) i += 1;
  }
  return i === end;
}

/// A pipe table: a row holding a `|`, then a separator row holding one.
/// Jumps directly to `--` occurrences via SIMD `indexOf` instead of allocating a line array via `split("\n")`.
function hasTable(text: string): boolean {
  if (!text.includes("|")) return false;
  let dashPos = text.indexOf("--");
  if (dashPos < 0) return false;
  const len = text.length;
  const hasCr = text.includes("\r");
  while (dashPos >= 0) {
    const lineStart = findLineStart(text, dashPos, hasCr);
    const lineEnd = findLineEnd(text, dashPos + 2, len, hasCr);
    if (lineStart > 0) {
      const pipeInCur = text.indexOf("|", lineStart);
      if (pipeInCur >= 0 && pipeInCur < lineEnd && isTableSeparator(text, lineStart, lineEnd)) {
        let prevEnd = lineStart - 1;
        if (prevEnd > 0 && text.charCodeAt(prevEnd) === 10 && text.charCodeAt(prevEnd - 1) === 13) {
          prevEnd -= 1;
        }
        const prevStart = findLineStart(text, prevEnd, hasCr);
        const pipeInPrev = text.indexOf("|", prevStart);
        if (pipeInPrev >= 0 && pipeInPrev < prevEnd) return true;
      }
    }
    if (lineEnd >= len) break;
    dashPos = text.indexOf("--", lineEnd + 1);
  }
  return false;
}

function detectPromptMarkdown(text: string): boolean {
  if (text.length === 0) return false;
  if (BLOCK.test(text)) return true;
  // Fast SIMD presence gate avoids running the multi-branch inline regex on plain prose/logs.
  if ((text.includes("`") || text.includes("**") || text.includes("](")) && INLINE.test(text)) {
    return true;
  }
  return hasTable(text);
}

/// True when `text` holds Markdown the bubble should render rather than draw literally.
/// Line endings are read as Markdown.tsx reads them (`src.replace(/\r\n?/g, "\n")`), so a `\r\n` or
/// lone `\r` paste gates the same as its `\n` form.
export function isPromptMarkdown(text: string): boolean {
  if (text.length <= PROMPT_CACHE_MAX_CHARS) {
    const cached = cachedPromptLookup(text);
    if (cached !== undefined) return cached;
    const result = detectPromptMarkdown(text);
    cachedPromptStore(text, result);
    return result;
  }
  return detectPromptMarkdown(text);
}
