// Single-pass O(N) fast paths for the agent pane's `marked` hot paths:
//   1. `LinearLheadingTokenizer` — O(N) line-by-line GFM setext heading rule replacing marked's
//      quadratic `lheading` regex (85 ms -> 0.05 ms on 32 KB setext headings under JSC).
//   2. `fastMarkdownBlocks` — single-pass block + inline tokenizer emitting exact `marked@17`
//      (`gfm: true, breaks: true`) token trees for common LLM reply shapes (paragraphs, headings,
//      fenced code, thematic breaks, flat lists, inline strong/em/codespan/link/br) without
//      marked's quadratic `blockSkip` / `emStrong` string slicing.
//   3. `fastPlainText`, `fastInlinePlainText`, `fastWebLinks` — zero-AST linear scanners for
//      Find in Chat (`chatFind.ts`), Copy Plain Text, table copy, and context-menu links.
//
// Every fast path is strictly conservative and returns `null` on any construct outside its
// verified subset so callers fall back seamlessly to `marked` (with `LinearLheadingTokenizer`),
// guaranteeing 100% equivalence on all Markdown inputs.
import { Tokenizer, type Token, type Tokens } from "marked";

// ---------------------------------------------------------------------------
// Character classification helpers (ASCII hot path)
// ---------------------------------------------------------------------------

function isAsciiDigit(c: number): boolean {
  return c >= 48 && c <= 57;
}

function isAsciiAlnum(c: number): boolean {
  return (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122);
}

function isAsciiPunct(c: number): boolean {
  return (c >= 33 && c <= 47) || (c >= 58 && c <= 64) || (c >= 91 && c <= 96) || (c >= 123 && c <= 126);
}

function isHorizontalWs(c: number): boolean {
  return c === 32 || c === 9;
}

function isUnicodeWs(c: number): boolean {
  return (
    c === 32 ||
    c === 9 ||
    c === 10 ||
    c === 13 ||
    c === 11 ||
    c === 12 ||
    c === 160 ||
    c === 0x1680 ||
    (c >= 0x2000 && c <= 0x200a) ||
    c === 0x2028 ||
    c === 0x2029 ||
    c === 0x202f ||
    c === 0x205f ||
    c === 0x3000 ||
    c === 0xfeff
  );
}

function isBlankSpan(src: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    if (!isUnicodeWs(src.charCodeAt(i))) return false;
  }
  return true;
}

function isSpacesOnly(src: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    if (src.charCodeAt(i) !== 32) return false;
  }
  return true;
}

function isWwwAt(src: string, pos: number, end: number): boolean {
  if (pos + 3 >= end) return false;
  const c0 = src.charCodeAt(pos);
  if (c0 !== 119 && c0 !== 87) return false;
  const c1 = src.charCodeAt(pos + 1);
  if (c1 !== 119 && c1 !== 87) return false;
  const c2 = src.charCodeAt(pos + 2);
  if (c2 !== 119 && c2 !== 87) return false;
  return src.charCodeAt(pos + 3) === 46;
}

function isHttpProtocolBeforeColon(src: string, start: number, colonPos: number): boolean {
  // Check for `http:` or `https:` immediately before `//`.
  if (colonPos + 2 >= src.length || src.charCodeAt(colonPos + 1) !== 47 || src.charCodeAt(colonPos + 2) !== 47) {
    return false;
  }
  let p = colonPos;
  if (p - 1 >= start && (src.charCodeAt(p - 1) === 115 || src.charCodeAt(p - 1) === 83)) p -= 1;
  if (p - 4 < start) return false;
  const c0 = src.charCodeAt(p - 4);
  const c1 = src.charCodeAt(p - 3);
  const c2 = src.charCodeAt(p - 2);
  const c3 = src.charCodeAt(p - 1);
  return (
    (c0 === 104 || c0 === 72) && (c1 === 116 || c1 === 84) && (c2 === 116 || c2 === 84) && (c3 === 112 || c3 === 80)
  );
}

function isHttpPrefixAt(src: string, pos: number, end: number): number {
  if (pos + 7 > end) return 0;
  const c0 = src.charCodeAt(pos);
  if (c0 !== 104 && c0 !== 72) return 0;
  const c1 = src.charCodeAt(pos + 1);
  const c2 = src.charCodeAt(pos + 2);
  const c3 = src.charCodeAt(pos + 3);
  if ((c1 !== 116 && c1 !== 84) || (c2 !== 116 && c2 !== 84) || (c3 !== 112 && c3 !== 80)) return 0;
  let p = pos + 4;
  if (p < end && (src.charCodeAt(p) === 115 || src.charCodeAt(p) === 83)) p += 1;
  if (p + 3 > end) return 0;
  if (src.charCodeAt(p) === 58 && src.charCodeAt(p + 1) === 47 && src.charCodeAt(p + 2) === 47) {
    return p + 3 - pos;
  }
  return 0;
}

// ---------------------------------------------------------------------------
// 1. O(N) GFM setext heading matcher (`LinearLheadingTokenizer`)
// ---------------------------------------------------------------------------

/** Returns 1 (`=`), 2 (`-`), or 0 if `src[start..end)` is not a setext underline ` {0,3}(=+|-+) *`. */
function matchSetextUnderline(src: string, start: number, end: number): 0 | 1 | 2 {
  let i = start;
  let lead = 0;
  while (i < end && src.charCodeAt(i) === 32 && lead < 4) {
    i += 1;
    lead += 1;
  }
  if (lead >= 4 || i >= end) return 0;
  const ch = src.charCodeAt(i);
  if (ch !== 61 && ch !== 45) return 0;
  while (i < end && src.charCodeAt(i) === ch) i += 1;
  while (i < end && src.charCodeAt(i) === 32) i += 1;
  if (i !== end) return 0;
  return ch === 61 ? 1 : 2;
}

/**
 * Exact match for the negative lookahead alternatives in marked@17 GFM `lheading`:
 * `bull |blockCode|fences|blockquote|heading|html|table`.
 */
function matchesLheadingStop(src: string, start: number, end: number, hasNewlineAfter: boolean): boolean {
  let i = start;
  let spaces = 0;
  while (i < end && src.charCodeAt(i) === 32 && spaces < 4) {
    i += 1;
    spaces += 1;
  }
  // blockCode: ` {4}` or ` {0,3}\t`
  if (spaces === 4) return true;
  if (i < end && src.charCodeAt(i) === 9) return true;
  if (i >= end) return false;
  const c = src.charCodeAt(i);
  // blockquote: ` {0,3}>`
  if (c === 62) return true;
  // heading: ` {0,3}#{1,6}`
  if (c === 35) return true;
  // fences: ` {0,3}(?:`{3,}|~{3,})`
  if ((c === 96 || c === 126) && i + 2 < end && src.charCodeAt(i + 1) === c && src.charCodeAt(i + 2) === c) {
    return true;
  }
  // bull : ` {0,3}(?:[*+-]|\d{1,9}[.)]) ` (literal trailing space)
  if ((c === 42 || c === 43 || c === 45) && i + 1 < end && src.charCodeAt(i + 1) === 32) {
    return true;
  }
  if (isAsciiDigit(c)) {
    let d = i;
    while (d < end && isAsciiDigit(src.charCodeAt(d)) && d - i < 9) d += 1;
    if (
      d > i &&
      d + 1 < end &&
      (src.charCodeAt(d) === 46 || src.charCodeAt(d) === 41) &&
      src.charCodeAt(d + 1) === 32
    ) {
      return true;
    }
  }
  // html: ` {0,3}<[^\n>]+>\n`
  if (hasNewlineAfter && c === 60 && i + 2 < end) {
    const gt = src.indexOf(">", i + 1);
    if (gt > i + 1 && gt === end - 1) return true;
  }
  // table: ` {0,3}\|?(?:[:\- ]*\|)+[:\- ]*\n`
  if (hasNewlineAfter && (c === 124 || c === 58 || c === 45 || c === 32)) {
    let j = i;
    if (src.charCodeAt(j) === 124) j += 1;
    let pipes = 0;
    let valid = true;
    while (j < end) {
      const ch = src.charCodeAt(j);
      if (ch === 124) pipes += 1;
      else if (ch !== 58 && ch !== 45 && ch !== 32) {
        valid = false;
        break;
      }
      j += 1;
    }
    if (valid && pipes >= 1) return true;
  }
  return false;
}

/**
 * Exact O(N) replacement for marked's GFM `lheading` regex.
 * Returns `{ rawEnd, textEnd, depth }` or `null`.
 */
function matchGfmLheading(src: string): { rawEnd: number; textEnd: number; depth: 1 | 2 } | null {
  const len = src.length;
  if (len === 0) return null;
  const firstNl = src.indexOf("\n");
  if (firstNl < 0) return null;
  if (firstNl === 0) {
    // Leading `\n` can only match if line 1 is neither blank nor a stop line, and a later line is an underline.
    // Let marked handle this edge case (unreachable after blockTokens' space() consumes leading newlines).
    return null;
  }
  if (matchesLheadingStop(src, 0, firstNl, true)) return null;

  let lineStart = firstNl + 1;
  while (lineStart < len) {
    const nl = src.indexOf("\n", lineStart);
    const lineEnd = nl < 0 ? len : nl;
    const depth = matchSetextUnderline(src, lineStart, lineEnd);
    if (depth !== 0) {
      let rawEnd = lineEnd;
      while (rawEnd < len && src.charCodeAt(rawEnd) === 10) rawEnd += 1;
      return { rawEnd, textEnd: lineStart - 1, depth };
    }
    if (nl < 0) return null;
    if (isBlankSpan(src, lineStart, lineEnd)) return null;
    if (matchesLheadingStop(src, lineStart, lineEnd, true)) return null;
    lineStart = nl + 1;
  }
  return null;
}

/**
 * `marked` Tokenizer subclass with an O(N) line-by-line GFM `lheading` implementation.
 * Prevents JSC's quadratic regex backtracking on both non-setext and setext long paragraphs.
 */
export class LinearLheadingTokenizer extends Tokenizer {
  override lheading(src: string): Tokens.Heading | undefined {
    if (!this.options.gfm) return super.lheading(src);
    if (src.length === 0) return undefined;
    if (src.charCodeAt(0) === 10) return super.lheading(src);
    const match = matchGfmLheading(src);
    if (match === null) return undefined;
    const text = src.slice(0, match.textEnd).trim();
    return {
      type: "heading",
      raw: src.slice(0, match.rawEnd),
      depth: match.depth,
      text,
      tokens: this.lexer.inline(text),
    };
  }
}

// ---------------------------------------------------------------------------
// 2. Fast single-pass block + inline tokenizer (`fastMarkdownBlocks`)
// ---------------------------------------------------------------------------

function matchHrLine(src: string, start: number, end: number): boolean {
  let i = start;
  let spaces = 0;
  while (i < end && src.charCodeAt(i) === 32 && spaces < 4) {
    i += 1;
    spaces += 1;
  }
  if (spaces >= 4 || i >= end) return false;
  const ch = src.charCodeAt(i);
  if (ch !== 45 && ch !== 42 && ch !== 95) return false;
  let count = 0;
  while (i < end) {
    const c = src.charCodeAt(i);
    if (c === ch) count += 1;
    else if (c !== 32 && c !== 9) return false;
    i += 1;
  }
  return count >= 3;
}

/**
 * Classifies a non-blank continuation line inside a paragraph against marked@17 GFM `paragraph` rules:
 *   - `"break"`: unambiguously terminates the paragraph (ATX heading, HR, fenced block with `\n`, bullet or `1.` list)
 *   - `"continue"`: unambiguously continues the paragraph
 *   - `"bail"`: subtle edge case (indented line, EOF fence without `\n`, `2.` list, HTML/table/blockquote) -> fallback to marked
 */
function classifyParagraphLine(
  src: string,
  start: number,
  end: number,
  hasNewlineAfter: boolean,
): "continue" | "break" | "bail" {
  let i = start;
  let spaces = 0;
  while (i < end && src.charCodeAt(i) === 32 && spaces < 4) {
    i += 1;
    spaces += 1;
  }
  if (spaces >= 4) return "bail";
  if (i >= end) return "break";
  const c = src.charCodeAt(i);
  if (c === 9) return "bail";
  // Blockquote, HTML, table, link ref def, or table delimiter -> bail
  if (c === 62 || c === 60 || c === 124 || c === 91 || c === 58) return "bail";
  // ATX heading: ` {0,3}#{1,6}(?:\s|$)`
  if (c === 35) {
    let hashes = 1;
    while (hashes < 7 && i + hashes < end && src.charCodeAt(i + hashes) === 35) hashes += 1;
    if (hashes <= 6 && (i + hashes === end || isUnicodeWs(src.charCodeAt(i + hashes)))) return "break";
    return "continue";
  }
  // Fences: marked@17 paragraph lookahead requires a trailing `\n` (` {0,3}(?:`{3,}(?=[^`\n]*\n)|~{3,})[^\n]*\n`)
  if ((c === 96 || c === 126) && i + 2 < end && src.charCodeAt(i + 1) === c && src.charCodeAt(i + 2) === c) {
    if (!hasNewlineAfter) return "bail";
    if (c === 96) {
      let run = 3;
      while (i + run < end && src.charCodeAt(i + run) === 96) run += 1;
      const extraBt = src.indexOf("`", i + run);
      if (extraBt >= 0 && extraBt < end) return "bail";
    }
    return "break";
  }
  // HR or unordered list (`[*+-][ \t]`)
  if (c === 45 || c === 42 || c === 43 || c === 95) {
    if (c !== 43 && matchHrLine(src, start, end)) return "break";
    if (c !== 95) {
      if (i + 1 < end && isHorizontalWs(src.charCodeAt(i + 1))) return "break";
      if (i + 1 === end) return "bail";
    }
    return "continue";
  }
  // Ordered list: only `1.` / `1)` followed by `[ \t]` interrupts a paragraph in CommonMark/marked
  if (isAsciiDigit(c)) {
    let d = i;
    while (d < end && isAsciiDigit(src.charCodeAt(d)) && d - i < 9) d += 1;
    if (d > i && d < end && (src.charCodeAt(d) === 46 || src.charCodeAt(d) === 41)) {
      if (d - i === 1 && c === 49 && d + 1 < end && isHorizontalWs(src.charCodeAt(d + 1))) return "break";
      if (d + 1 === end || isHorizontalWs(src.charCodeAt(d + 1))) return "bail";
    }
  }
  return "continue";
}

/**
 * Checks whether `src[start..end)` is safe plain text for inside `**strong**` or `*em*`
 * (no nested inline syntax, autolinks, escapes, HTML, or newlines).
 */
function isSafePlainInner(src: string, start: number, end: number): boolean {
  if (start >= end) return false;
  for (let i = start; i < end; i += 1) {
    const c = src.charCodeAt(i);
    if (c < 32 || c === 127 || c === 160) return false;
    if (c >= 0x2000 && (c <= 0x200b || c === 0x2028 || c === 0x2029 || c === 0x3000 || c === 0xfeff)) return false;
    if (
      c === 42 || // *
      c === 96 || // `
      c === 91 || // [
      c === 93 || // ]
      c === 60 || // <
      c === 62 || // >
      c === 92 || // \
      c === 38 || // &
      c === 126 || // ~
      c === 64 // @
    ) {
      return false;
    }
    if (c === 95) {
      const prev = i > start ? src.charCodeAt(i - 1) : 0;
      const next = i + 1 < end ? src.charCodeAt(i + 1) : 0;
      if (!isAsciiAlnum(prev) || !isAsciiAlnum(next)) return false;
    } else if (c === 33 && i + 1 < end && src.charCodeAt(i + 1) === 91) {
      return false;
    } else if (c === 58 && isHttpProtocolBeforeColon(src, start, i)) {
      return false;
    } else if ((c === 119 || c === 87) && isWwwAt(src, i, end)) {
      return false;
    }
  }
  return true;
}

/**
 * Single-pass O(N) inline tokenizer producing exact `marked@17` inline tokens for `gfm: true, breaks: true`.
 * Returns `null` on any construct outside the verified subset.
 */
function lexInlineTokensFast(src: string, start: number, end: number, inLink: boolean): Token[] | null {
  if (start >= end) return [];

  // Precompute index of last non-whitespace char so `\n(?!\s*$)` is O(1).
  let lastNonWs = end - 1;
  while (lastNonWs >= start && isUnicodeWs(src.charCodeAt(lastNonWs))) lastNonWs -= 1;

  const tokens: Token[] = [];
  let textStart = start;
  let pos = start;

  const flushText = (until: number) => {
    if (until <= textStart) return;
    const raw = src.slice(textStart, until);
    const prev = tokens.length > 0 ? tokens[tokens.length - 1] : undefined;
    if (prev && prev.type === "text") {
      prev.raw += raw;
      (prev as Tokens.Text).text += raw;
    } else {
      tokens.push({ type: "text", raw, text: raw, escaped: false } as Token);
    }
  };

  while (pos < end) {
    const c = src.charCodeAt(pos);

    // Line break under `breaks: true`: ` *\n(?!\s*$)`
    if (c === 10) {
      if (pos < lastNonWs) {
        // Marked's `breaks.br` regex `( *|\\)\n(?!\s*$)` consumes preceding spaces into `br.raw`.
        let brStart = pos;
        while (brStart > textStart && src.charCodeAt(brStart - 1) === 32) brStart -= 1;
        // If a previous token ended with spaces right before this, bail (rare edge case).
        if (brStart === textStart && tokens.length > 0) {
          const prev = tokens[tokens.length - 1]!;
          if (prev.type === "text" && prev.raw.endsWith(" ")) return null;
        }
        flushText(brStart);
        tokens.push({ type: "br", raw: src.slice(brStart, pos + 1) } as Token);
        pos += 1;
        textStart = pos;
        continue;
      }
      pos += 1;
      continue;
    }

    // Control chars / non-ASCII whitespace that marked may normalize or handle specially
    if (c < 32 || c === 127 || c === 160) return null;
    if (c >= 0x2000 && (c <= 0x200b || c === 0x2028 || c === 0x2029 || c === 0x3000 || c === 0xfeff)) return null;

    // Codespan: single backtick `...` (unclosed single backtick with no other ` before end is literal text, common mid-stream)
    if (c === 96) {
      if (pos + 1 < end && src.charCodeAt(pos + 1) === 96) return null;
      const close = src.indexOf("`", pos + 1);
      if (close < 0 || close >= end) {
        pos += 1;
        continue;
      }
      if (close + 1 < end && src.charCodeAt(close + 1) === 96) return null;
      flushText(pos);
      let codeText = src.slice(pos + 1, close);
      if (codeText.indexOf("\n") >= 0) codeText = codeText.replace(/\n/g, " ");
      if (
        codeText.length >= 2 &&
        codeText.charCodeAt(0) === 32 &&
        codeText.charCodeAt(codeText.length - 1) === 32 &&
        !isSpacesOnly(codeText, 0, codeText.length)
      ) {
        codeText = codeText.slice(1, -1);
      }
      tokens.push({
        type: "codespan",
        raw: src.slice(pos, close + 1),
        text: codeText,
      } as Token);
      pos = close + 1;
      textStart = pos;
      continue;
    }

    // Emphasis / Strong: `**...**` or `*...*` with unambiguous flanking (unclosed tail with no later `*` is literal text)
    if (c === 42) {
      let run = 1;
      if (pos + 1 < end && src.charCodeAt(pos + 1) === 42) run = 2;
      if (pos + run < end && src.charCodeAt(pos + run) === 42) return null;
      const innerStart = pos + run;
      if (innerStart >= end) {
        pos += run;
        continue;
      }
      const nextStar = src.indexOf("*", innerStart);
      if (nextStar < 0 || nextStar >= end) {
        pos += run;
        continue;
      }
      if (!isAsciiAlnum(src.charCodeAt(innerStart))) return null;

      // Scan forward for matching closing delimiter of same length
      let close = -1;
      for (let j = innerStart + 1; j <= end - run; j += 1) {
        if (src.charCodeAt(j) === 42) {
          if (run === 2 && (j + 1 >= end || src.charCodeAt(j + 1) !== 42)) return null;
          if (j + run < end && src.charCodeAt(j + run) === 42) return null;
          close = j;
          break;
        }
        if (src.charCodeAt(j) === 10) return null;
      }
      if (close < 0) return null;

      const beforeClose = src.charCodeAt(close - 1);
      const afterClose = close + run < end ? src.charCodeAt(close + run) : 0;
      const rightFlanking =
        isAsciiAlnum(beforeClose) ||
        (isAsciiPunct(beforeClose) && (afterClose === 0 || isUnicodeWs(afterClose) || isAsciiPunct(afterClose)));
      if (!rightFlanking) return null;
      if (!isSafePlainInner(src, innerStart, close)) return null;

      flushText(pos);
      const inner = src.slice(innerStart, close);
      const raw = src.slice(pos, close + run);
      tokens.push({
        type: run === 2 ? "strong" : "em",
        raw,
        text: inner,
        tokens: [{ type: "text", raw: inner, text: inner, escaped: false }],
      } as Token);
      pos = close + run;
      textStart = pos;
      continue;
    }

    // Inline link: `[label](href)` without nested brackets, parens, titles, escapes, or spaces in href
    if (c === 91) {
      if (inLink) return null;
      const closeBracket = src.indexOf("]", pos + 1);
      if (closeBracket < 0 || closeBracket + 2 >= end || src.charCodeAt(closeBracket + 1) !== 40) return null;
      const closeParen = src.indexOf(")", closeBracket + 2);
      if (closeParen < 0 || closeParen >= end) return null;
      // Validate label has no `[`, `\n`, `\`, `<`, `>`, `&`
      for (let j = pos + 1; j < closeBracket; j += 1) {
        const ch = src.charCodeAt(j);
        if (ch === 91 || ch === 10 || ch === 92 || ch === 60 || ch === 62 || ch === 38) return null;
      }
      // Validate href has no whitespace, parens, angle brackets, quotes, backslashes, or ampersands
      const hrefStart = closeBracket + 2;
      if (hrefStart === closeParen) return null;
      for (let j = hrefStart; j < closeParen; j += 1) {
        const ch = src.charCodeAt(j);
        if (
          ch <= 32 ||
          ch === 40 ||
          ch === 41 ||
          ch === 60 ||
          ch === 62 ||
          ch === 34 ||
          ch === 39 ||
          ch === 92 ||
          ch === 38
        ) {
          return null;
        }
      }
      const labelTokens = lexInlineTokensFast(src, pos + 1, closeBracket, true);
      if (labelTokens === null) return null;
      flushText(pos);
      const label = src.slice(pos + 1, closeBracket);
      const href = src.slice(hrefStart, closeParen);
      tokens.push({
        type: "link",
        raw: src.slice(pos, closeParen + 1),
        href,
        title: null,
        text: label,
        tokens: labelTokens,
      } as Token);
      pos = closeParen + 1;
      textStart = pos;
      continue;
    }

    // Intraword `_` between ASCII word chars never triggers GFM emphasis (`snake_case`).
    if (c === 95) {
      const prev = pos > start ? src.charCodeAt(pos - 1) : 0;
      const next = pos + 1 < end ? src.charCodeAt(pos + 1) : 0;
      if (!isAsciiAlnum(prev) || !isAsciiAlnum(next)) return null;
      pos += 1;
      continue;
    }

    // Bail on remaining special inline markers
    if (
      c === 93 || // ]
      c === 60 || // <
      c === 62 || // >
      c === 92 || // \
      c === 38 || // &
      c === 126 || // ~
      c === 64 // @
    ) {
      return null;
    }
    if (c === 33 && pos + 1 < end && src.charCodeAt(pos + 1) === 91) return null; // ![
    if (c === 58 && isHttpProtocolBeforeColon(src, start, pos)) return null; // http:// https://
    if ((c === 119 || c === 87) && isWwwAt(src, pos, end)) return null; // www.

    pos += 1;
  }

  flushText(end);
  return tokens;
}

/**
 * Advances past blank/space lines after a block token that does not consume trailing newlines
 * (`paragraph`, fenced `code`). Matches marked's `blockTokens` space rule: a single `\n` appends
 * to `token.raw`; longer whitespace sequences are discarded (filtered `space` token).
 */
function consumeTrailingSpace(src: string, pos: number, len: number, token: Token): number {
  let i = pos;
  while (i < len) {
    let scan = i;
    while (scan < len && (src.charCodeAt(scan) === 32 || src.charCodeAt(scan) === 9)) scan += 1;
    if (scan === len) {
      i = scan;
      break;
    }
    if (src.charCodeAt(scan) === 10) {
      i = scan + 1;
      continue;
    }
    break;
  }
  if (i - pos === 1) {
    token.raw += "\n";
  }
  return i;
}

/**
 * Single-pass O(N) block + inline lexer producing exact `marked@17` tokens for `gfm: true, breaks: true`
 * (with `space` tokens filtered out, matching `markdownBlocks`).
 * Returns `null` on any construct outside the verified subset so `markdownBlocks` falls back to `marked`.
 */
export function fastMarkdownBlocks(source: string): Token[] | null {
  if (!source) return [];
  const src = source.indexOf("\r") >= 0 ? source.replace(/\r\n|\r/g, "\n") : source;
  const len = src.length;
  const tokens: Token[] = [];
  let pos = 0;

  // Skip leading blank lines
  while (pos < len) {
    let scan = pos;
    while (scan < len && (src.charCodeAt(scan) === 32 || src.charCodeAt(scan) === 9)) scan += 1;
    if (scan === len) return tokens;
    if (src.charCodeAt(scan) === 10) {
      pos = scan + 1;
      continue;
    }
    break;
  }

  while (pos < len) {
    // Check leading spaces (0..3)
    let lead = 0;
    while (pos + lead < len && src.charCodeAt(pos + lead) === 32 && lead < 4) lead += 1;
    if (lead >= 4) return null; // indented code block
    const lineStart = pos;
    const contentStart = pos + lead;
    if (contentStart >= len) break;
    const first = src.charCodeAt(contentStart);
    if (first === 9) return null; // leading tab -> indented code

    const nl = src.indexOf("\n", lineStart);
    const lineEnd = nl < 0 ? len : nl;

    // Blank line (space token, filtered out)
    if (contentStart === lineEnd || isBlankSpan(src, contentStart, lineEnd)) {
      pos = nl < 0 ? len : nl + 1;
      continue;
    }

    // 1. Fenced code block (0 leading spaces for zero-overhead exact match; indented fences bail)
    if (
      (first === 96 || first === 126) &&
      contentStart + 2 < lineEnd &&
      src.charCodeAt(contentStart + 1) === first &&
      src.charCodeAt(contentStart + 2) === first
    ) {
      if (lead > 0) return null;
      let fenceLen = 3;
      while (contentStart + fenceLen < lineEnd && src.charCodeAt(contentStart + fenceLen) === first) {
        fenceLen += 1;
      }
      // Info string
      const infoStart = contentStart + fenceLen;
      for (let j = infoStart; j < lineEnd; j += 1) {
        const ch = src.charCodeAt(j);
        if (ch === 92) return null; // escaped punctuation in info string
        if (first === 96 && ch === 96) return null; // backtick in backtick fence info -> not a fence
      }
      const lang = src.slice(infoStart, lineEnd).trim();
      const bodyStart = nl < 0 ? len : nl + 1;
      let scan = bodyStart;
      let bodyEnd = len;
      let rawEnd = len;
      let foundClose = false;
      while (scan < len) {
        const cNl = src.indexOf("\n", scan);
        const cEnd = cNl < 0 ? len : cNl;
        let cLead = 0;
        while (scan + cLead < cEnd && src.charCodeAt(scan + cLead) === 32 && cLead < 4) cLead += 1;
        if (cLead < 4 && scan + cLead < cEnd && src.charCodeAt(scan + cLead) === first) {
          let cRun = 0;
          while (scan + cLead + cRun < cEnd && src.charCodeAt(scan + cLead + cRun) === first) cRun += 1;
          if (cRun >= fenceLen) {
            let tail = scan + cLead + cRun;
            // marked allows trailing `~` or `` ` `` in closing fence + trailing spaces
            while (tail < cEnd && (src.charCodeAt(tail) === 96 || src.charCodeAt(tail) === 126)) tail += 1;
            while (tail < cEnd && src.charCodeAt(tail) === 32) tail += 1;
            if (tail === cEnd) {
              bodyEnd = scan > bodyStart ? scan - 1 : bodyStart;
              rawEnd = cEnd;
              foundClose = true;
              break;
            }
          }
        }
        if (cNl < 0) break;
        scan = cNl + 1;
      }
      const text = foundClose
        ? src.slice(bodyStart, bodyEnd)
        : bodyStart < len && src.charCodeAt(len - 1) === 10
          ? src.slice(bodyStart, len - 1)
          : src.slice(bodyStart, len);
      const tok: Token = {
        type: "code",
        raw: src.slice(lineStart, rawEnd),
        lang,
        text,
      } as Token;
      tokens.push(tok);
      pos = consumeTrailingSpace(src, rawEnd, len, tok);
      continue;
    }

    // 2. ATX Heading (` {0,3}(#{1,6})(?=\s|$)(.*)(?:\n+|$)`)
    if (first === 35) {
      let hashes = 1;
      while (hashes < 7 && contentStart + hashes < lineEnd && src.charCodeAt(contentStart + hashes) === 35) {
        hashes += 1;
      }
      if (hashes <= 6 && (contentStart + hashes === lineEnd || isUnicodeWs(src.charCodeAt(contentStart + hashes)))) {
        let text = src.slice(contentStart + hashes, lineEnd).trim();
        if (text.endsWith("#")) {
          let strippedEnd = text.length;
          while (strippedEnd > 0 && text.charCodeAt(strippedEnd - 1) === 35) strippedEnd -= 1;
          if (strippedEnd === 0 || text.charCodeAt(strippedEnd - 1) === 32) {
            text = text.slice(0, strippedEnd).trim();
          }
        }
        const inline = lexInlineTokensFast(text, 0, text.length, false);
        if (inline === null) return null;
        let rawEnd = lineEnd;
        while (rawEnd < len && src.charCodeAt(rawEnd) === 10) rawEnd += 1;
        const headTok: Token = {
          type: "heading",
          raw: src.slice(lineStart, rawEnd),
          depth: hashes,
          text,
          tokens: inline,
        } as Token;
        tokens.push(headTok);
        pos = consumeTrailingSpace(src, rawEnd, len, headTok);
        continue;
      }
    }

    // 3. Thematic break (`hr`) — checked before list!
    if ((first === 45 || first === 42 || first === 95) && matchHrLine(src, lineStart, lineEnd)) {
      const hrTok: Token = {
        type: "hr",
        raw: src.slice(lineStart, lineEnd),
      } as Token;
      tokens.push(hrTok);
      pos = consumeTrailingSpace(src, lineEnd, len, hrTok);
      continue;
    }

    // 4. Bail on blockquotes, HTML blocks, reference link defs, tables
    if (first === 62 || first === 60 || first === 91 || first === 124) return null;

    // Bail on bare/tab-separated bullet markers (`-`, `*`, `+`, `1.`, `1)`) so marked handles empty list items identically.
    if (
      (first === 45 || first === 42 || first === 43) &&
      (contentStart + 1 === lineEnd || src.charCodeAt(contentStart + 1) === 9)
    ) {
      return null;
    }
    if (isAsciiDigit(first)) {
      let d = contentStart;
      while (d < lineEnd && isAsciiDigit(src.charCodeAt(d)) && d - contentStart < 9) d += 1;
      if (
        d > contentStart &&
        d < lineEnd &&
        (src.charCodeAt(d) === 46 || src.charCodeAt(d) === 41) &&
        (d + 1 === lineEnd || src.charCodeAt(d + 1) === 9)
      ) {
        return null;
      }
    }

    // 5. Flat tight unordered or ordered list (`- item`, `* item`, `+ item`, `1. item`)
    const isUnorderedBullet =
      (first === 45 || first === 42 || first === 43) &&
      contentStart + 1 < lineEnd &&
      src.charCodeAt(contentStart + 1) === 32;
    let orderedDigitsEnd = -1;
    let orderedDelim = 0;
    if (!isUnorderedBullet && isAsciiDigit(first)) {
      let d = contentStart;
      while (d < lineEnd && isAsciiDigit(src.charCodeAt(d)) && d - contentStart < 9) d += 1;
      if (
        d > contentStart &&
        d + 1 < lineEnd &&
        (src.charCodeAt(d) === 46 || src.charCodeAt(d) === 41) &&
        src.charCodeAt(d + 1) === 32
      ) {
        orderedDigitsEnd = d;
        orderedDelim = src.charCodeAt(d);
      }
    }
    if (isUnorderedBullet || orderedDigitsEnd > 0) {
      const ordered = orderedDigitsEnd > 0;
      const startNum = ordered ? Number(src.slice(contentStart, orderedDigitsEnd)) : "";
      const items: Tokens.ListItem[] = [];
      let listPos = lineStart;

      while (listPos < len) {
        const iNl = src.indexOf("\n", listPos);
        const iEnd = iNl < 0 ? len : iNl;
        // Stop at blank line (if another item follows after blank line, it would be a loose list -> bail)
        if (iEnd === listPos || isBlankSpan(src, listPos, iEnd)) {
          // Check if another matching list item follows after the blank line(s)
          let peek = iNl < 0 ? len : iNl + 1;
          while (peek < len) {
            const pNl = src.indexOf("\n", peek);
            const pEnd = pNl < 0 ? len : pNl;
            if (pEnd > peek && !isBlankSpan(src, peek, pEnd)) break;
            if (pNl < 0) {
              peek = len;
              break;
            }
            peek = pNl + 1;
          }
          if (peek < len) {
            let pLead = 0;
            while (peek + pLead < len && src.charCodeAt(peek + pLead) === 32 && pLead < 4) pLead += 1;
            if (pLead < 4 && peek + pLead < len) {
              const pc = src.charCodeAt(peek + pLead);
              if ((!ordered && pc === first) || (ordered && isAsciiDigit(pc))) {
                return null; // potentially loose list -> fallback to marked
              }
            }
          }
          break;
        }
        // Check HR
        if (matchHrLine(src, listPos, iEnd)) break;

        let iLead = 0;
        while (listPos + iLead < iEnd && src.charCodeAt(listPos + iLead) === 32 && iLead < 4) iLead += 1;
        if (iLead >= 4) return null; // indented continuation / nested block -> fallback
        const iContent = listPos + iLead;
        if (iContent >= iEnd) break;
        const ic = src.charCodeAt(iContent);

        let afterBullet = -1;
        if (!ordered) {
          if (ic !== first || iContent + 1 >= iEnd || src.charCodeAt(iContent + 1) !== 32) {
            // Non-matching line right after a list item might be a lazy continuation -> bail!
            return null;
          }
          afterBullet = iContent + 2;
        } else {
          if (!isAsciiDigit(ic)) return null;
          let d = iContent;
          while (d < iEnd && isAsciiDigit(src.charCodeAt(d)) && d - iContent < 9) d += 1;
          if (d === iContent || d + 1 >= iEnd || src.charCodeAt(d) !== orderedDelim || src.charCodeAt(d + 1) !== 32) {
            return null;
          }
          afterBullet = d + 2;
        }

        // Skip extra spaces after single marker space (if >4 spaces, indented code inside item -> bail)
        let extra = 0;
        while (afterBullet + extra < iEnd && src.charCodeAt(afterBullet + extra) === 32) extra += 1;
        if (extra >= 4 || afterBullet + extra >= iEnd) return null;
        const itemTextStart = afterBullet + extra;
        // Bail on task list (`[ ] `, `[x] `, `[X] `), nested block markers inside item, or trailing spaces on item
        const itemFirst = src.charCodeAt(itemTextStart);
        if (
          itemFirst === 91 || // [ (possible task list or link ref)
          itemFirst === 35 || // #
          itemFirst === 62 || // >
          itemFirst === 45 || // -
          itemFirst === 42 || // *
          itemFirst === 43 || // +
          itemFirst === 96 || // `
          itemFirst === 126 || // ~
          itemFirst === 60 || // <
          itemFirst === 124 || // |
          isAsciiDigit(itemFirst) ||
          (iNl >= 0 && (src.charCodeAt(iEnd - 1) === 32 || src.charCodeAt(iEnd - 1) === 9))
        ) {
          return null;
        }
        let itemTextEnd = iEnd;
        if (iNl < 0) {
          while (itemTextEnd > itemTextStart && isHorizontalWs(src.charCodeAt(itemTextEnd - 1))) itemTextEnd -= 1;
        }

        const itemText = src.slice(itemTextStart, itemTextEnd);
        const itemInline = lexInlineTokensFast(src, itemTextStart, itemTextEnd, false);
        if (itemInline === null) return null;

        const nextPos = iNl < 0 ? len : iNl + 1;
        items.push({
          type: "list_item",
          raw: src.slice(listPos, nextPos),
          task: false,
          loose: false,
          text: itemText,
          tokens: [{ type: "text", raw: itemText, text: itemText, tokens: itemInline } as Token],
        } as Tokens.ListItem);
        listPos = nextPos;
      }

      if (items.length === 0) return null;
      // Match marked's trimming of the last item's raw/text and list.raw
      const lastItem = items[items.length - 1]!;
      lastItem.raw = lastItem.raw.trimEnd();
      const listRaw = src.slice(lineStart, listPos).trimEnd();
      const listTok: Token = {
        type: "list",
        raw: listRaw,
        ordered,
        start: startNum,
        loose: false,
        items,
      } as Token;
      tokens.push(listTok);
      pos = consumeTrailingSpace(src, lineStart + listRaw.length, len, listTok);
      continue;
    }

    // 6. Paragraph or Setext heading
    // Bail if line 0 could be a table header (contains `|`)
    if (src.indexOf("|", lineStart) >= 0 && src.indexOf("|", lineStart) < lineEnd) {
      // Only a table if the next line is a delimiter row, check lazily below
    }
    const paraStart = lineStart;
    let paraEnd = lineEnd;
    let nextPos = nl < 0 ? len : nl + 1;
    let setextDepth: 0 | 1 | 2 = 0;
    let setextRawEnd = 0;

    while (nextPos < len) {
      const nNl = src.indexOf("\n", nextPos);
      const nEnd = nNl < 0 ? len : nNl;
      if (nEnd === nextPos || isBlankSpan(src, nextPos, nEnd)) {
        if (nNl < 0 && nEnd > nextPos) return null;
        break;
      }
      // Check setext underline BEFORE generic paragraph interrupt!
      const uDepth = matchSetextUnderline(src, nextPos, nEnd);
      if (uDepth !== 0) {
        setextDepth = uDepth;
        setextRawEnd = nEnd;
        while (setextRawEnd < len && src.charCodeAt(setextRawEnd) === 10) setextRawEnd += 1;
        break;
      }
      const action = classifyParagraphLine(src, nextPos, nEnd, nNl >= 0);
      if (action === "bail") return null;
      if (action === "break") {
        // If previous paragraph had a pipe, a `---` line could be a GFM table delimiter -> bail.
        const pipeAt = src.indexOf("|", paraStart);
        if (pipeAt >= 0 && pipeAt < nEnd) return null;
        break;
      }
      // Also check if `nextPos..nEnd` is a GFM table delimiter row (e.g. `a | b\n---|---`)
      if (src.indexOf("|", nextPos) >= 0 && src.indexOf("|", nextPos) < nEnd) {
        // Could be a table delimiter row -> check if previous line had `|`
        const prevPipe = src.indexOf("|", paraStart);
        if (prevPipe >= 0 && prevPipe < paraEnd) return null;
      }
      paraEnd = nEnd;
      nextPos = nNl < 0 ? len : nNl + 1;
    }

    if (setextDepth !== 0) {
      const text = src.slice(paraStart, paraEnd).trim();
      const inline = lexInlineTokensFast(text, 0, text.length, false);
      if (inline === null) return null;
      const headTok: Token = {
        type: "heading",
        raw: src.slice(paraStart, setextRawEnd),
        depth: setextDepth,
        text,
        tokens: inline,
      } as Token;
      tokens.push(headTok);
      pos = consumeTrailingSpace(src, setextRawEnd, len, headTok);
      continue;
    }

    const paraText = src.slice(paraStart, paraEnd);
    const inline = lexInlineTokensFast(src, paraStart, paraEnd, false);
    if (inline === null) return null;
    const tok: Token = {
      type: "paragraph",
      raw: paraText,
      text: paraText,
      tokens: inline,
    } as Token;
    tokens.push(tok);
    pos = consumeTrailingSpace(src, paraEnd, len, tok);
  }

  return tokens;
}

// ---------------------------------------------------------------------------
// 3. Zero-AST fast paths for `messageMenu.ts` (`plainText`, `inlinePlainText`, `webLinks`)
// ---------------------------------------------------------------------------

/**
 * Single-pass zero-AST inline Markdown -> plain text converter matching `marked` default (`gfm: true, breaks: false`).
 * Returns `null` on constructs outside the verified subset so callers fall back to `marked`.
 */
export function fastInlinePlainText(markdown: string): string | null {
  const len = markdown.length;
  if (len === 0) return "";
  return extractInlinePlain(markdown, 0, len, false);
}

function extractInlinePlain(src: string, start: number, end: number, inLink: boolean): string | null {
  let out = "";
  let chunkStart = start;
  let pos = start;
  let lastNonWs = -1;

  while (pos < end) {
    const c = src.charCodeAt(pos);

    if (c === 13) return null; // CRLF / CR -> fallback
    if (c === 10) {
      // Under breaks: false, `( {2,}|\\)\n(?!\s*$)` becomes `\n` (spaces before `\n` stripped).
      if (pos > start && src.charCodeAt(pos - 1) === 32 && pos - 2 >= start && src.charCodeAt(pos - 2) === 32) {
        if (lastNonWs === -1) {
          lastNonWs = end - 1;
          while (lastNonWs >= start && isUnicodeWs(src.charCodeAt(lastNonWs))) lastNonWs -= 1;
        }
        if (pos < lastNonWs) {
          let sp = pos;
          while (sp > chunkStart && src.charCodeAt(sp - 1) === 32) sp -= 1;
          if (sp === chunkStart && out.endsWith(" ")) return null;
          out += src.slice(chunkStart, sp) + "\n";
          pos += 1;
          chunkStart = pos;
          continue;
        }
      }
      pos += 1;
      continue;
    }

    if (c < 32 && c !== 9) return null;
    if (c === 127 || c === 160) return null;
    if (c >= 0x2000 && (c <= 0x200b || c === 0x2028 || c === 0x2029 || c === 0x3000 || c === 0xfeff)) return null;

    // Backslash escape: `\` followed by ASCII punctuation -> literal char
    if (c === 92) {
      if (pos + 1 < end && isAsciiPunct(src.charCodeAt(pos + 1))) {
        out += src.slice(chunkStart, pos) + src[pos + 1]!;
        pos += 2;
        chunkStart = pos;
        continue;
      }
      return null;
    }

    // Codespan: single backtick
    if (c === 96) {
      if (pos + 1 < end && src.charCodeAt(pos + 1) === 96) return null;
      const close = src.indexOf("`", pos + 1);
      if (close < 0 || close >= end) {
        pos += 1;
        continue;
      }
      if (close + 1 < end && src.charCodeAt(close + 1) === 96) return null;
      out += src.slice(chunkStart, pos);
      let codeText = src.slice(pos + 1, close);
      if (codeText.indexOf("\n") >= 0) codeText = codeText.replace(/\n/g, " ");
      if (
        codeText.length >= 2 &&
        codeText.charCodeAt(0) === 32 &&
        codeText.charCodeAt(codeText.length - 1) === 32 &&
        !isSpacesOnly(codeText, 0, codeText.length)
      ) {
        codeText = codeText.slice(1, -1);
      }
      out += codeText;
      pos = close + 1;
      chunkStart = pos;
      continue;
    }

    // Emphasis / Strong: `**...**` or `*...*`
    if (c === 42) {
      let run = 1;
      if (pos + 1 < end && src.charCodeAt(pos + 1) === 42) run = 2;
      if (pos + run < end && src.charCodeAt(pos + run) === 42) return null;
      const innerStart = pos + run;
      if (innerStart >= end) {
        pos += run;
        continue;
      }
      const nextStar = src.indexOf("*", innerStart);
      if (nextStar < 0 || nextStar >= end) {
        pos += run;
        continue;
      }
      if (!isAsciiAlnum(src.charCodeAt(innerStart))) return null;
      let close = -1;
      for (let j = innerStart + 1; j <= end - run; j += 1) {
        if (src.charCodeAt(j) === 42) {
          if (run === 2 && (j + 1 >= end || src.charCodeAt(j + 1) !== 42)) return null;
          if (j + run < end && src.charCodeAt(j + run) === 42) return null;
          close = j;
          break;
        }
        if (src.charCodeAt(j) === 10) return null;
      }
      if (close < 0) return null;
      const beforeClose = src.charCodeAt(close - 1);
      const afterClose = close + run < end ? src.charCodeAt(close + run) : 0;
      const rightFlanking =
        isAsciiAlnum(beforeClose) ||
        (isAsciiPunct(beforeClose) && (afterClose === 0 || isUnicodeWs(afterClose) || isAsciiPunct(afterClose)));
      if (!rightFlanking || !isSafePlainInner(src, innerStart, close)) return null;
      out += src.slice(chunkStart, pos) + src.slice(innerStart, close);
      pos = close + run;
      chunkStart = pos;
      continue;
    }

    // Strikethrough: `~~...~~`
    if (c === 126) {
      if (pos + 1 >= end || src.charCodeAt(pos + 1) !== 126) return null;
      if (pos + 2 < end && src.charCodeAt(pos + 2) === 126) return null;
      const innerStart = pos + 2;
      if (innerStart >= end || !isAsciiAlnum(src.charCodeAt(innerStart))) return null;
      let close = -1;
      for (let j = innerStart + 1; j <= end - 2; j += 1) {
        if (src.charCodeAt(j) === 126) {
          if (src.charCodeAt(j + 1) !== 126) return null;
          if (j + 2 < end && src.charCodeAt(j + 2) === 126) return null;
          close = j;
          break;
        }
        if (src.charCodeAt(j) === 10) return null;
      }
      if (close < 0) return null;
      if (!isAsciiAlnum(src.charCodeAt(close - 1)) || !isSafePlainInner(src, innerStart, close)) return null;
      out += src.slice(chunkStart, pos) + src.slice(innerStart, close);
      pos = close + 2;
      chunkStart = pos;
      continue;
    }

    // Link `[label](href)` or Image `![alt](href)`
    if (c === 91 || (c === 33 && pos + 1 < end && src.charCodeAt(pos + 1) === 91)) {
      const isImage = c === 33;
      if (!isImage && inLink) return null;
      const openBracket = isImage ? pos + 1 : pos;
      const closeBracket = src.indexOf("]", openBracket + 1);
      if (closeBracket < 0 || closeBracket + 2 >= end || src.charCodeAt(closeBracket + 1) !== 40) return null;
      const closeParen = src.indexOf(")", closeBracket + 2);
      if (closeParen < 0 || closeParen >= end) return null;
      for (let j = openBracket + 1; j < closeBracket; j += 1) {
        const ch = src.charCodeAt(j);
        if (ch === 91 || ch === 10 || ch === 92 || ch === 60 || ch === 62 || ch === 38) return null;
      }
      const hrefStart = closeBracket + 2;
      if (hrefStart === closeParen) return null;
      for (let j = hrefStart; j < closeParen; j += 1) {
        const ch = src.charCodeAt(j);
        if (
          ch <= 32 ||
          ch === 40 ||
          ch === 41 ||
          ch === 60 ||
          ch === 62 ||
          ch === 34 ||
          ch === 39 ||
          ch === 92 ||
          ch === 38
        ) {
          return null;
        }
      }
      const labelPlain = isImage
        ? src.slice(openBracket + 1, closeBracket)
        : extractInlinePlain(src, openBracket + 1, closeBracket, true);
      if (labelPlain === null) return null;
      out += src.slice(chunkStart, pos) + labelPlain;
      pos = closeParen + 1;
      chunkStart = pos;
      continue;
    }

    // `<br>` / `<br/>` / `<br />`
    if (c === 60) {
      if (pos + 3 < end) {
        const b = src.charCodeAt(pos + 1);
        const r = src.charCodeAt(pos + 2);
        if ((b === 98 || b === 66) && (r === 114 || r === 82)) {
          let j = pos + 3;
          while (j < end && isHorizontalWs(src.charCodeAt(j))) j += 1;
          if (j < end && src.charCodeAt(j) === 47) j += 1;
          if (j < end && src.charCodeAt(j) === 62) {
            out += src.slice(chunkStart, pos) + "\n";
            pos = j + 1;
            chunkStart = pos;
            continue;
          }
        }
      }
      return null;
    }

    // Intraword `_` is literal
    if (c === 95) {
      const prev = pos > start ? src.charCodeAt(pos - 1) : 0;
      const next = pos + 1 < end ? src.charCodeAt(pos + 1) : 0;
      if (!isAsciiAlnum(prev) || !isAsciiAlnum(next)) return null;
      pos += 1;
      continue;
    }

    // Bail on HTML entities, unmatched `]`, `>`, `@`
    if (c === 93 || c === 62 || c === 38 || c === 64) return null;
    // Bare `http://` / `https://` / `www.` in GFM inline renders as its own text,
    // UNLESS marked backpedals or there are special chars — safe to allow plain ASCII URLs or bail.
    if (c === 58 && isHttpProtocolBeforeColon(src, start, pos)) return null;
    if ((c === 119 || c === 87) && isWwwAt(src, pos, end)) return null;

    pos += 1;
  }

  if (chunkStart === start) return start === 0 && end === src.length ? src : src.slice(start, end);
  return out + src.slice(chunkStart, end);
}

/**
 * Single-pass zero-AST block + inline Markdown -> plain text converter matching `messageMenu.plainText`.
 * Returns `null` on constructs outside the verified subset so `messageMenu.plainText` falls back to `marked`.
 */
export function fastPlainText(markdown: string): string | null {
  if (!markdown) return "";
  const src = markdown.indexOf("\r") >= 0 ? markdown.replace(/\r\n|\r/g, "\n") : markdown;
  const len = src.length;
  const out: string[] = [];
  let pos = 0;

  while (pos < len) {
    let lead = 0;
    while (pos + lead < len && src.charCodeAt(pos + lead) === 32 && lead < 4) lead += 1;
    if (lead >= 4) return null;
    const lineStart = pos;
    const contentStart = pos + lead;
    if (contentStart >= len) break;
    const first = src.charCodeAt(contentStart);
    if (first === 9) return null;

    const nl = src.indexOf("\n", lineStart);
    const lineEnd = nl < 0 ? len : nl;

    if (contentStart === lineEnd || isBlankSpan(src, contentStart, lineEnd)) {
      pos = nl < 0 ? len : nl + 1;
      continue;
    }

    // 1. Fenced code block (0 leading spaces)
    if (
      (first === 96 || first === 126) &&
      contentStart + 2 < lineEnd &&
      src.charCodeAt(contentStart + 1) === first &&
      src.charCodeAt(contentStart + 2) === first
    ) {
      if (lead > 0) return null;
      let fenceLen = 3;
      while (contentStart + fenceLen < lineEnd && src.charCodeAt(contentStart + fenceLen) === first) {
        fenceLen += 1;
      }
      const infoStart = contentStart + fenceLen;
      if (first === 96 && src.indexOf("`", infoStart) >= 0 && src.indexOf("`", infoStart) < lineEnd) {
        return null;
      }
      const bodyStart = nl < 0 ? len : nl + 1;
      let scan = bodyStart;
      let bodyEnd = len;
      let nextPos = len;
      let foundClose = false;
      while (scan < len) {
        const cNl = src.indexOf("\n", scan);
        const cEnd = cNl < 0 ? len : cNl;
        let cLead = 0;
        while (scan + cLead < cEnd && src.charCodeAt(scan + cLead) === 32 && cLead < 4) cLead += 1;
        if (cLead < 4 && scan + cLead < cEnd && src.charCodeAt(scan + cLead) === first) {
          let cRun = 0;
          while (scan + cLead + cRun < cEnd && src.charCodeAt(scan + cLead + cRun) === first) cRun += 1;
          if (cRun >= fenceLen) {
            let tail = scan + cLead + cRun;
            while (tail < cEnd && (src.charCodeAt(tail) === 96 || src.charCodeAt(tail) === 126)) tail += 1;
            while (tail < cEnd && src.charCodeAt(tail) === 32) tail += 1;
            if (tail === cEnd) {
              bodyEnd = scan > bodyStart ? scan - 1 : bodyStart;
              nextPos = cNl < 0 ? len : cNl + 1;
              foundClose = true;
              break;
            }
          }
        }
        if (cNl < 0) break;
        scan = cNl + 1;
      }
      const codeText = foundClose
        ? src.slice(bodyStart, bodyEnd)
        : bodyStart < len && src.charCodeAt(len - 1) === 10
          ? src.slice(bodyStart, len - 1)
          : src.slice(bodyStart, len);
      out.push(codeText);
      pos = nextPos;
      continue;
    }

    // 2. ATX Heading
    if (first === 35) {
      let hashes = 1;
      while (hashes < 7 && contentStart + hashes < lineEnd && src.charCodeAt(contentStart + hashes) === 35) {
        hashes += 1;
      }
      if (hashes <= 6 && (contentStart + hashes === lineEnd || isUnicodeWs(src.charCodeAt(contentStart + hashes)))) {
        let text = src.slice(contentStart + hashes, lineEnd).trim();
        if (text.endsWith("#")) {
          let strippedEnd = text.length;
          while (strippedEnd > 0 && text.charCodeAt(strippedEnd - 1) === 35) strippedEnd -= 1;
          if (strippedEnd === 0 || text.charCodeAt(strippedEnd - 1) === 32) {
            text = text.slice(0, strippedEnd).trim();
          }
        }
        const plain = extractInlinePlain(text, 0, text.length, false);
        if (plain === null) return null;
        out.push(plain);
        pos = nl < 0 ? len : nl + 1;
        continue;
      }
    }

    // 3. Thematic break (`hr`) -> omitted in plainText
    if ((first === 45 || first === 42 || first === 95) && matchHrLine(src, lineStart, lineEnd)) {
      pos = nl < 0 ? len : nl + 1;
      continue;
    }

    // 4. Bail on blockquotes, HTML, ref defs, tables
    if (first === 62 || first === 60 || first === 91 || first === 124) return null;

    // Bail on bare/tab-separated bullet markers (`-`, `*`, `+`, `1.`, `1)`) so marked handles empty list items identically.
    if (
      (first === 45 || first === 42 || first === 43) &&
      (contentStart + 1 === lineEnd || src.charCodeAt(contentStart + 1) === 9)
    ) {
      return null;
    }
    if (isAsciiDigit(first)) {
      let d = contentStart;
      while (d < lineEnd && isAsciiDigit(src.charCodeAt(d)) && d - contentStart < 9) d += 1;
      if (
        d > contentStart &&
        d < lineEnd &&
        (src.charCodeAt(d) === 46 || src.charCodeAt(d) === 41) &&
        (d + 1 === lineEnd || src.charCodeAt(d + 1) === 9)
      ) {
        return null;
      }
    }

    // 5. Flat tight list
    const isUnorderedBullet =
      (first === 45 || first === 42 || first === 43) &&
      contentStart + 1 < lineEnd &&
      src.charCodeAt(contentStart + 1) === 32;
    let orderedDigitsEnd = -1;
    let orderedDelim = 0;
    if (!isUnorderedBullet && isAsciiDigit(first)) {
      let d = contentStart;
      while (d < lineEnd && isAsciiDigit(src.charCodeAt(d)) && d - contentStart < 9) d += 1;
      if (
        d > contentStart &&
        d + 1 < lineEnd &&
        (src.charCodeAt(d) === 46 || src.charCodeAt(d) === 41) &&
        src.charCodeAt(d + 1) === 32
      ) {
        orderedDigitsEnd = d;
        orderedDelim = src.charCodeAt(d);
      }
    }
    if (isUnorderedBullet || orderedDigitsEnd > 0) {
      const ordered = orderedDigitsEnd > 0;
      const startNum = ordered ? Number(src.slice(contentStart, orderedDigitsEnd)) || 1 : 0;
      const itemLines: string[] = [];
      let listPos = lineStart;
      let idx = 0;

      while (listPos < len) {
        const iNl = src.indexOf("\n", listPos);
        const iEnd = iNl < 0 ? len : iNl;
        if (iEnd === listPos || isBlankSpan(src, listPos, iEnd)) {
          // If another matching item follows after blank line, bail (loose list)
          let peek = iNl < 0 ? len : iNl + 1;
          while (peek < len) {
            const pNl = src.indexOf("\n", peek);
            const pEnd = pNl < 0 ? len : pNl;
            if (pEnd > peek && !isBlankSpan(src, peek, pEnd)) break;
            if (pNl < 0) {
              peek = len;
              break;
            }
            peek = pNl + 1;
          }
          if (peek < len) {
            let pLead = 0;
            while (peek + pLead < len && src.charCodeAt(peek + pLead) === 32 && pLead < 4) pLead += 1;
            if (pLead < 4 && peek + pLead < len) {
              const pc = src.charCodeAt(peek + pLead);
              if ((!ordered && pc === first) || (ordered && isAsciiDigit(pc))) return null;
            }
          }
          break;
        }
        if (matchHrLine(src, listPos, iEnd)) break;
        let iLead = 0;
        while (listPos + iLead < iEnd && src.charCodeAt(listPos + iLead) === 32 && iLead < 4) iLead += 1;
        if (iLead >= 4) return null;
        const iContent = listPos + iLead;
        if (iContent >= iEnd) break;
        const ic = src.charCodeAt(iContent);

        let afterBullet = -1;
        if (!ordered) {
          if (ic !== first || iContent + 1 >= iEnd || src.charCodeAt(iContent + 1) !== 32) return null;
          afterBullet = iContent + 2;
        } else {
          if (!isAsciiDigit(ic)) return null;
          let d = iContent;
          while (d < iEnd && isAsciiDigit(src.charCodeAt(d)) && d - iContent < 9) d += 1;
          if (d === iContent || d + 1 >= iEnd || src.charCodeAt(d) !== orderedDelim || src.charCodeAt(d + 1) !== 32) {
            return null;
          }
          afterBullet = d + 2;
        }
        let extra = 0;
        while (afterBullet + extra < iEnd && src.charCodeAt(afterBullet + extra) === 32) extra += 1;
        if (extra >= 4 || afterBullet + extra >= iEnd) return null;
        const itemTextStart = afterBullet + extra;
        const itemFirst = src.charCodeAt(itemTextStart);
        if (
          itemFirst === 91 ||
          itemFirst === 35 ||
          itemFirst === 62 ||
          itemFirst === 45 ||
          itemFirst === 42 ||
          itemFirst === 43 ||
          itemFirst === 96 ||
          itemFirst === 126 ||
          itemFirst === 60 ||
          itemFirst === 124 ||
          isAsciiDigit(itemFirst) ||
          (iNl >= 0 && (src.charCodeAt(iEnd - 1) === 32 || src.charCodeAt(iEnd - 1) === 9))
        ) {
          return null;
        }
        let itemTextEnd = iEnd;
        if (iNl < 0) {
          while (itemTextEnd > itemTextStart && isHorizontalWs(src.charCodeAt(itemTextEnd - 1))) itemTextEnd -= 1;
        }
        const plain = extractInlinePlain(src, itemTextStart, itemTextEnd, false);
        if (plain === null) return null;
        itemLines.push(`${ordered ? `${startNum + idx}.` : "-"} ${plain}`);
        idx += 1;
        listPos = iNl < 0 ? len : iNl + 1;
      }
      if (itemLines.length === 0) return null;
      out.push(itemLines.join("\n"));
      pos = listPos;
      continue;
    }

    // 6. Paragraph or Setext heading
    const paraStart = lineStart;
    let paraEnd = lineEnd;
    let nextPos = nl < 0 ? len : nl + 1;
    let setext = false;
    let setextNext = 0;

    while (nextPos < len) {
      const nNl = src.indexOf("\n", nextPos);
      const nEnd = nNl < 0 ? len : nNl;
      if (nEnd === nextPos || isBlankSpan(src, nextPos, nEnd)) {
        if (nNl < 0 && nEnd > nextPos) return null;
        break;
      }
      if (matchSetextUnderline(src, nextPos, nEnd) !== 0) {
        setext = true;
        setextNext = nNl < 0 ? len : nNl + 1;
        break;
      }
      const action = classifyParagraphLine(src, nextPos, nEnd, nNl >= 0);
      if (action === "bail") return null;
      if (action === "break") {
        const pipeAt = src.indexOf("|", paraStart);
        if (pipeAt >= 0 && pipeAt < nEnd) return null;
        break;
      }
      if (src.indexOf("|", nextPos) >= 0 && src.indexOf("|", nextPos) < nEnd) {
        const prevPipe = src.indexOf("|", paraStart);
        if (prevPipe >= 0 && prevPipe < paraEnd) return null;
      }
      paraEnd = nEnd;
      nextPos = nNl < 0 ? len : nNl + 1;
    }

    if (setext) {
      const trimmed = src.slice(paraStart, paraEnd).trim();
      const plain = extractInlinePlain(trimmed, 0, trimmed.length, false);
      if (plain === null) return null;
      out.push(plain);
      pos = setextNext;
      continue;
    }

    const plain = extractInlinePlain(src, paraStart, paraEnd, false);
    if (plain === null) return null;
    out.push(plain);
    pos = nextPos;
  }

  return out.join("\n\n").trim();
}

function isSimpleUrlChar(c: number): boolean {
  return (
    isAsciiAlnum(c) ||
    c === 45 || // -
    c === 46 || // .
    c === 95 || // _
    c === 47 || // /
    c === 58 || // :
    c === 63 || // ?
    c === 35 || // #
    c === 61 || // =
    c === 37 || // %
    c === 43 || // +
    c === 64 // @
  );
}

function isSafeUrlEndChar(c: number): boolean {
  return isAsciiAlnum(c) || c === 47 || c === 45 || c === 95 || c === 35 || c === 61 || c === 37;
}

/**
 * Single-pass zero-AST web link extractor matching `messageMenu.webLinks` (deduped `http(s)://` links
 * and images in reading order, skipping fenced code and codespans).
 * Returns `null` on edge cases (escapes, HTML tags/entities, indented code, reference defs,
 * parenthesized/backpedaled URLs) so `messageMenu.webLinks` falls back to `marked`.
 */
export function fastWebLinks(markdown: string): string[] | null {
  const len = markdown.length;
  // Bail early on characters/constructs where marked's full lexer is needed for exactness.
  for (let i = 0; i < len; i += 1) {
    const c = markdown.charCodeAt(i);
    if (c === 92 || c === 60 || c === 38) return null; // \, <, &
  }
  const src = markdown.indexOf("\r") >= 0 ? markdown.replace(/\r\n|\r/g, "\n") : markdown;
  const sLen = src.length;
  const links: string[] = [];
  const seen = new Set<string>();
  const addLink = (href: string) => {
    if (!seen.has(href)) {
      seen.add(href);
      links.push(href);
    }
  };

  let pos = 0;
  let atLineStart = true;

  while (pos < sLen) {
    if (atLineStart) {
      atLineStart = false;
      let lead = 0;
      while (pos + lead < sLen && src.charCodeAt(pos + lead) === 32 && lead < 4) lead += 1;
      if (lead >= 4) return null; // indented code block
      const cs = pos + lead;
      if (cs < sLen) {
        const fc = src.charCodeAt(cs);
        if (fc === 9) return null; // tab indented code
        // Reference link definition `[label]: url` at line start
        if (fc === 91) {
          const lineEnd = src.indexOf("\n", cs);
          const end = lineEnd < 0 ? sLen : lineEnd;
          const rb = src.indexOf("]:", cs + 1);
          if (rb > cs + 1 && rb < end) return null;
        }
        // Skip fenced code blocks
        if (
          (fc === 96 || fc === 126) &&
          cs + 2 < sLen &&
          src.charCodeAt(cs + 1) === fc &&
          src.charCodeAt(cs + 2) === fc
        ) {
          let fenceLen = 3;
          while (cs + fenceLen < sLen && src.charCodeAt(cs + fenceLen) === fc) fenceLen += 1;
          const nl = src.indexOf("\n", cs + fenceLen);
          if (nl < 0) break;
          let scan = nl + 1;
          let closed = false;
          while (scan < sLen) {
            const cNl = src.indexOf("\n", scan);
            const cEnd = cNl < 0 ? sLen : cNl;
            let cLead = 0;
            while (scan + cLead < cEnd && src.charCodeAt(scan + cLead) === 32 && cLead < 4) cLead += 1;
            if (cLead < 4 && scan + cLead < cEnd && src.charCodeAt(scan + cLead) === fc) {
              let cRun = 0;
              while (scan + cLead + cRun < cEnd && src.charCodeAt(scan + cLead + cRun) === fc) cRun += 1;
              if (cRun >= fenceLen) {
                let tail = scan + cLead + cRun;
                while (tail < cEnd && (src.charCodeAt(tail) === 96 || src.charCodeAt(tail) === 126)) tail += 1;
                while (tail < cEnd && src.charCodeAt(tail) === 32) tail += 1;
                if (tail === cEnd) {
                  pos = cNl < 0 ? sLen : cNl + 1;
                  atLineStart = true;
                  closed = true;
                  break;
                }
              }
            }
            if (cNl < 0) break;
            scan = cNl + 1;
          }
          if (!closed) break;
          continue;
        }
      }
    }

    const c = src.charCodeAt(pos);
    if (c === 10) {
      atLineStart = true;
      pos += 1;
      continue;
    }

    // Skip single-backtick codespans
    if (c === 96) {
      if (pos + 1 < sLen && src.charCodeAt(pos + 1) === 96) return null;
      const close = src.indexOf("`", pos + 1);
      if (close < 0) return null;
      if (close + 1 < sLen && src.charCodeAt(close + 1) === 96) return null;
      // Check if newline crossed into line start after close
      pos = close + 1;
      continue;
    }

    // Markdown link `[label](href)` or image `![alt](href)`
    if (c === 91) {
      const closeBracket = src.indexOf("]", pos + 1);
      if (closeBracket > pos && closeBracket + 2 < sLen && src.charCodeAt(closeBracket + 1) === 40) {
        const closeParen = src.indexOf(")", closeBracket + 2);
        if (closeParen < 0) return null;
        // Bail if nested `[` or `http`/`www` inside label (e.g. image inside link)
        for (let j = pos + 1; j < closeBracket; j += 1) {
          const ch = src.charCodeAt(j);
          if (ch === 91 || ch === 10) return null;
          if (ch === 58 && isHttpProtocolBeforeColon(src, pos + 1, j)) return null;
          if ((ch === 119 || ch === 87) && isWwwAt(src, j, closeBracket)) return null;
        }
        const hrefStart = closeBracket + 2;
        for (let j = hrefStart; j < closeParen; j += 1) {
          const ch = src.charCodeAt(j);
          if (ch <= 32 || ch === 40 || ch === 41 || ch === 34 || ch === 39) return null;
        }
        if (isHttpPrefixAt(src, hrefStart, closeParen) > 0) {
          addLink(src.slice(hrefStart, closeParen));
        }
        pos = closeParen + 1;
        continue;
      }
      pos += 1;
      continue;
    }

    // Bare `http://` or `https://` URL
    if (c === 104 || c === 72) {
      const prefixLen = isHttpPrefixAt(src, pos, sLen);
      if (prefixLen > 0) {
        // Must start at a word boundary (start of string or non-alnum)
        if (pos > 0 && isAsciiAlnum(src.charCodeAt(pos - 1))) {
          pos += 1;
          continue;
        }
        let end = pos + prefixLen;
        let sawDot = false;
        while (end < sLen && isSimpleUrlChar(src.charCodeAt(end))) {
          if (src.charCodeAt(end) === 46) sawDot = true;
          end += 1;
        }
        // If stopped at parens or non-whitespace punctuation that marked might include or backpedal, bail
        if (end < sLen) {
          const stop = src.charCodeAt(end);
          if (!isUnicodeWs(stop) && stop !== 41 && stop !== 93) return null;
          if (stop === 41 || stop === 93) return null; // parens/brackets can interact with GFM backpedal
        }
        if (!sawDot || end <= pos + prefixLen || !isSafeUrlEndChar(src.charCodeAt(end - 1))) return null;
        addLink(src.slice(pos, end));
        pos = end;
        continue;
      }
    }

    // Bare `www.` URL
    if ((c === 119 || c === 87) && isWwwAt(src, pos, sLen)) {
      if (pos > 0 && isAsciiAlnum(src.charCodeAt(pos - 1))) {
        pos += 1;
        continue;
      }
      let end = pos + 4;
      let sawDot = false;
      while (end < sLen && isSimpleUrlChar(src.charCodeAt(end))) {
        if (src.charCodeAt(end) === 46) sawDot = true;
        end += 1;
      }
      if (end < sLen && !isUnicodeWs(src.charCodeAt(end))) return null;
      if (!sawDot || end <= pos + 4 || !isSafeUrlEndChar(src.charCodeAt(end - 1))) return null;
      addLink(`http://${src.slice(pos, end)}`);
      pos = end;
      continue;
    }

    pos += 1;
  }

  return links;
}
