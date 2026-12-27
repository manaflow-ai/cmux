// What of a streaming reply's last block may draw now (plans/cmux-next/acp-streaming.md
// "Streaming-safe tail", from hq-48's prototype). Half-written Markdown would draw wrongly and
// then flip when the rest arrives: a fence opener reads `t`, `ty` before `TypeScript`, a table
// header draws as a paragraph of pipes until its separator row, a link or image shows its brackets,
// a bold or code run draws its markers until the closer, and a `-`, `1.` or `##` draws as text
// before it turns out to open a list item, a heading or a rule. So the tail holds back a fence
// opener until its newline, a table header until its separator row and each row until its newline,
// a link until its `)`, a last line that is still only a block marker (a list marker, `#`s, or a
// rule's `-`, `*`, `_`) until the character after it, and a `*`, `_` or backtick typed at the very
// end; an open `**`, `*`, `_` or backtick run is closed for now, so it is styled from its first
// character. Inside an open fence only a closing fence still being typed (or its indent) is held,
// with the newline before it, so the card is the height it closes at. Math draws only once it is whole: a display
// equation (`$$`, `\[`) is held back from its opener until its closer, and an inline `$…$`, `$$…$$`
// or `\(…\)` from its opening delimiter, so half an equation never draws as source and then turns
// into math. A table without edge pipes is not held: its header is a prose line until the next one.

import { fenceStepSpan, isJsWhitespace } from "./fenceRule";

const MAX_RETAINED_MASK = 4096;
let scratchMask = new Uint8Array(256);

function acquireMask(len: number): Uint8Array {
  if (len > MAX_RETAINED_MASK) return new Uint8Array(len);
  if (scratchMask.length < len) {
    let cap = scratchMask.length;
    while (cap < len) cap <<= 1;
    scratchMask = new Uint8Array(Math.min(cap, MAX_RETAINED_MASK));
  }
  scratchMask.fill(0, 0, len);
  return scratchMask;
}

function isDotChar(code: number): boolean {
  return code !== 10 && code !== 13 && code !== 0x2028 && code !== 0x2029;
}

function isWordChar(code: number): boolean {
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code === 95;
}

function endsWithBracketCloseSpan(source: string, start: number, end: number): boolean {
  let i = end;
  while (i > start && isJsWhitespace(source.charCodeAt(i - 1))) i -= 1;
  return i - 2 >= start && source.charCodeAt(i - 2) === 92 && source.charCodeAt(i - 1) === 93;
}

function isPartialFenceClose(line: string, fence: number): boolean {
  const len = line.length;
  let i = 0;
  while (i < len && isJsWhitespace(line.charCodeAt(i))) i += 1;
  if (i === len) return true;
  if (line.charCodeAt(i) !== 96) return false;
  const start = i;
  while (i < len && line.charCodeAt(i) === 96) i += 1;
  if (i - start > fence) return false;
  return line.indexOf("`", i) < 0;
}

/// Exact zero-regex match for `/^\s*`+[^`]*$/`.
function isPartialOpenTicks(line: string): boolean {
  const len = line.length;
  let i = 0;
  while (i < len && isJsWhitespace(line.charCodeAt(i))) i += 1;
  if (i === len || line.charCodeAt(i) !== 96) return false;
  while (i < len && line.charCodeAt(i) === 96) i += 1;
  return line.indexOf("`", i) < 0;
}

/// Exact zero-regex match for `/^\s*\|/` on `source[start..end)`.
function isPipeRowSpan(source: string, start: number, end: number): boolean {
  let i = start;
  while (i < end && isJsWhitespace(source.charCodeAt(i))) i += 1;
  return i < end && source.charCodeAt(i) === 124;
}

/// Exact zero-regex match for `/^\s*\|?\s*:?-/` on `source[start..end)`.
function isSepRowSpan(source: string, start: number, end: number): boolean {
  let i = start;
  while (i < end && isJsWhitespace(source.charCodeAt(i))) i += 1;
  if (i < end && source.charCodeAt(i) === 124) {
    i += 1;
    while (i < end && isJsWhitespace(source.charCodeAt(i))) i += 1;
  }
  if (i < end && source.charCodeAt(i) === 58) i += 1;
  return i < end && source.charCodeAt(i) === 45;
}

/// Exact zero-regex match for `/-\s*\|/` on `source[start..end)`.
function hasSepDashPipeSpan(source: string, start: number, end: number): boolean {
  let pos = start;
  while (pos < end) {
    const dash = source.indexOf("-", pos);
    if (dash < 0 || dash >= end) return false;
    let i = dash + 1;
    while (i < end && isJsWhitespace(source.charCodeAt(i))) i += 1;
    if (i < end && source.charCodeAt(i) === 124) return true;
    pos = dash + 1;
  }
  return false;
}

/// Exact zero-regex match for `MARKER_LINE = /^\s*(?:[-*+]|\d{1,9}[.)]?|#{1,6})\s*$|^\s*[-*_][-*_\s]*$/`.
function isMarkerLine(line: string): boolean {
  const len = line.length;
  let i = 0;
  while (i < len && isJsWhitespace(line.charCodeAt(i))) i += 1;
  if (i === len) return false;
  const c = line.charCodeAt(i);
  if (c === 45 || c === 42 || c === 95) {
    for (let k = i + 1; k < len; k += 1) {
      const ch = line.charCodeAt(k);
      if (ch !== 45 && ch !== 42 && ch !== 95 && !isJsWhitespace(ch)) return false;
    }
    return true;
  }
  if (c === 43) {
    for (let k = i + 1; k < len; k += 1) {
      if (!isJsWhitespace(line.charCodeAt(k))) return false;
    }
    return true;
  }
  if (c === 35) {
    let count = 0;
    while (i < len && line.charCodeAt(i) === 35) {
      count += 1;
      i += 1;
    }
    if (count > 6) return false;
    while (i < len) {
      if (!isJsWhitespace(line.charCodeAt(i))) return false;
      i += 1;
    }
    return true;
  }
  if (c >= 48 && c <= 57) {
    let digits = 0;
    while (i < len && line.charCodeAt(i) >= 48 && line.charCodeAt(i) <= 57) {
      digits += 1;
      i += 1;
    }
    if (digits > 9) return false;
    if (i < len && (line.charCodeAt(i) === 46 || line.charCodeAt(i) === 41)) i += 1;
    while (i < len) {
      if (!isJsWhitespace(line.charCodeAt(i))) return false;
      i += 1;
    }
    return true;
  }
  return false;
}

/// Exact zero-regex match for `OPEN_LINK_RE = /^\[[^\]]*(?:\](?:\([^)]*)?)?$/` starting at `open`.
function isOpenLinkAt(line: string, open: number): boolean {
  const close = line.indexOf("]", open + 1);
  if (close < 0) return true;
  const len = line.length;
  if (close === len - 1) return true;
  if (line.charCodeAt(close + 1) !== 40) return false;
  return line.indexOf(")", close + 2) < 0;
}

/// Whether `source[start..end)` is a star thematic break (`/^\s*\*(\s*\*){2,}\s*$/`), whose stars
/// are removed by `RULE_LINE` before counting `**` parity in the current paragraph.
function isStarRuleLineSpan(source: string, start: number, end: number): boolean {
  let stars = 0;
  for (let i = start; i < end; i += 1) {
    const c = source.charCodeAt(i);
    if (c === 42) stars += 1;
    else if (!isJsWhitespace(c)) return false;
  }
  return stars >= 3;
}

/// Exact equivalent of `hasOddDoubleStars(paragraph(text))` using SIMD `indexOf("**")` jumps.
/// Checks `isStarRuleLineSpan` only when the characters adjacent to `**` could belong to a `*` rule line,
/// avoiding `lastIndexOf("\n")` / `indexOf("\n")` on normal `**bold**` text.
function hasOddDoubleStarsInParagraph(text: string, paraStart: number, end: number): boolean {
  let at = text.indexOf("**", paraStart);
  if (at < 0 || at + 1 >= end) return false;
  let count = 0;
  let checkedLineEnd = -1;
  let checkedLineIsRule = false;
  while (at >= 0 && at + 1 < end) {
    if (at < checkedLineEnd && checkedLineIsRule) {
      at = text.indexOf("**", checkedLineEnd + 1);
      continue;
    }
    // A `*` rule line contains only `*` and whitespace, so both neighbors of `**` must be `*` or ws (or line edge).
    const before = at > paraStart ? text.charCodeAt(at - 1) : 10;
    const after = at + 2 < end ? text.charCodeAt(at + 2) : 10;
    const maybeRule = (before === 42 || before <= 32 || before >= 160) && (after === 42 || after <= 32 || after >= 160);
    if (maybeRule && at >= checkedLineEnd) {
      const prevNl = at > paraStart ? text.lastIndexOf("\n", at - 1) : -1;
      const lineStart = prevNl < paraStart ? paraStart : prevNl + 1;
      const nextNl = text.indexOf("\n", at + 2);
      const lineEnd = nextNl < 0 || nextNl > end ? end : nextNl;
      checkedLineEnd = lineEnd;
      checkedLineIsRule = isStarRuleLineSpan(text, lineStart, lineEnd);
      if (checkedLineIsRule) {
        at = text.indexOf("**", lineEnd + 1);
        continue;
      }
    }
    count += 1;
    at = text.indexOf("**", at + 2);
  }
  return (count & 1) === 1;
}

/// Exact equivalent of `hasOddBackticks(paragraph(text))` using SIMD `indexOf("`")` jumps.
function hasOddBackticksInParagraph(text: string, paraStart: number, end: number): boolean {
  let count = 0;
  let at = text.indexOf("`", paraStart);
  while (at >= 0 && at < end) {
    count += 1;
    at = text.indexOf("`", at + 1);
  }
  return (count & 1) === 1;
}

/// Strip length for `TRAILING_BOLD_RE = /\*{1,2}\s*$/`: returns new end index.
function stripTrailingBoldEnd(text: string): number {
  let i = text.length;
  while (i > 0 && isJsWhitespace(text.charCodeAt(i - 1))) i -= 1;
  let stars = 0;
  while (i > 0 && stars < 2 && text.charCodeAt(i - 1) === 42) {
    i -= 1;
    stars += 1;
  }
  return stars > 0 ? i : text.length;
}

/// Strip length for `TRAILING_TICK_RE = /`\s*$/`: returns new end index.
function stripTrailingTickEnd(text: string): number {
  let i = text.length;
  while (i > 0 && isJsWhitespace(text.charCodeAt(i - 1))) i -= 1;
  return i > 0 && text.charCodeAt(i - 1) === 96 ? i - 1 : text.length;
}

/// The byte offset of the line that opens a display equation not yet closed (-1 when none), and
/// whether the last line closes one (it is the equation's, not inline math).
function openDisplaySpan(tail: string): { openStart: number; closesLast: boolean } {
  const len = tail.length;
  let fence = 0;
  let openStart = -1;
  let closerKind: 1 | 2 = 1; // 1: $$, 2: \]\s*$
  let start = 0;
  while (true) {
    const nl = tail.indexOf("\n", start);
    const lineEnd = nl < 0 ? len : nl;
    if (openStart >= 0) {
      let closed = false;
      if (closerKind === 1) {
        const idx = tail.indexOf("$$", start);
        closed = idx >= 0 && idx + 1 < lineEnd;
      } else {
        closed = endsWithBracketCloseSpan(tail, start, lineEnd);
      }
      if (closed) {
        openStart = -1;
        if (nl < 0) return { openStart: -1, closesLast: true };
      }
    } else if (start < lineEnd) {
      const c0 = tail.charCodeAt(start);
      // Fast-skip lines that start with ordinary non-whitespace, non-backtick, non-`$`, non-`\` characters.
      if (c0 <= 32 || c0 >= 160 || c0 === 96 || c0 === 36 || c0 === 92) {
        fence = fenceStepSpan(fence, tail, start, lineEnd);
        if (fence === 0) {
          let p = start;
          while (p < lineEnd && isJsWhitespace(tail.charCodeAt(p))) p += 1;
          if (p + 1 < lineEnd) {
            const first = tail.charCodeAt(p);
            const second = tail.charCodeAt(p + 1);
            if (first === 36 && second === 36) {
              const closeIdx = tail.indexOf("$$", p + 2);
              if (closeIdx < 0 || closeIdx + 1 >= lineEnd) {
                openStart = start;
                closerKind = 1;
              }
            } else if (first === 92 && second === 91) {
              if (!endsWithBracketCloseSpan(tail, start, lineEnd)) {
                openStart = start;
                closerKind = 2;
              }
            }
          }
        }
      }
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return { openStart, closesLast: false };
}

/// Suffix (`""`, `"*"`, or `"_"`) to append to `text.slice(start)` when an italic run is still open
/// (`*maybe` -> `*maybe*`), so `2*3`, `snake_case` and `file_name` never are.
function closedItalicSuffix(text: string, start: number): "" | "*" | "_" {
  const hasStar = text.indexOf("*", start) >= 0;
  const hasUnder = text.indexOf("_", start) >= 0;
  if (!hasStar && !hasUnder) return "";
  const len = text.length - start;
  const mask = acquireMask(len);

  // Pass 1: mask `` `[^`]*` | \\. | \*\* ``
  if (text.indexOf("`", start) >= 0 || text.indexOf("\\", start) >= 0 || (hasStar && text.indexOf("**", start) >= 0)) {
    let i = 0;
    while (i < len) {
      const c = text.charCodeAt(start + i);
      if (c === 96) {
        const close = text.indexOf("`", start + i + 1);
        if (close >= 0) {
          const endRel = close - start + 1;
          mask.fill(1, i, endRel);
          i = endRel;
          continue;
        }
      } else if (c === 92) {
        if (i + 1 < len && isDotChar(text.charCodeAt(start + i + 1))) {
          mask[i] = 1;
          mask[i + 1] = 1;
          i += 2;
          continue;
        }
      } else if (c === 42 && i + 1 < len && text.charCodeAt(start + i + 1) === 42) {
        mask[i] = 1;
        mask[i + 1] = 1;
        i += 2;
        continue;
      }
      i += 1;
    }
  }

  // Pass 2: mask `\[[^\]]*\]\([^)]*\)` on masked view
  if (text.indexOf("[", start) >= 0 && text.indexOf("](", start) >= 0) {
    let i = 0;
    while (i < len) {
      if (mask[i] === 0 && text.charCodeAt(start + i) === 91) {
        let j = i + 1;
        while (j < len && !(mask[j] === 0 && text.charCodeAt(start + j) === 93)) j += 1;
        if (j + 1 < len && mask[j + 1] === 0 && text.charCodeAt(start + j + 1) === 40) {
          let k = j + 2;
          while (k < len && !(mask[k] === 0 && text.charCodeAt(start + k) === 41)) k += 1;
          if (k < len) {
            mask.fill(1, i, k + 1);
            i = k + 1;
            continue;
          }
        }
      }
      i += 1;
    }
  }

  const checkDelim = (delim: number): boolean => {
    let lastSurviving = -1;
    let i = 0;
    while (i < len) {
      if (mask[i] === 0 && text.charCodeAt(start + i) === delim) {
        const prev = i > 0 ? (mask[i - 1] ? 32 : text.charCodeAt(start + i - 1)) : -1;
        const next = i + 1 < len ? (mask[i + 1] ? 32 : text.charCodeAt(start + i + 1)) : -1;
        const prevOk = prev === -1 || (!isWordChar(prev) && prev !== delim);
        const nextOk = next !== -1 && next !== delim && !isJsWhitespace(next);
        if (prevOk && nextOk) {
          let q = i + 2;
          while (q < len && !(mask[q] === 0 && text.charCodeAt(start + q) === delim)) q += 1;
          if (q < len) {
            const afterQ = q + 1 < len ? (mask[q + 1] ? 32 : text.charCodeAt(start + q + 1)) : -1;
            if (afterQ === -1 || (!isWordChar(afterQ) && afterQ !== delim)) {
              i = q + 1;
              continue;
            }
            lastSurviving = i;
            i = q;
            continue;
          }
          lastSurviving = i;
          break;
        }
        lastSurviving = i;
      }
      i += 1;
    }
    if (lastSurviving < 0) return false;
    const prev = lastSurviving > 0 ? (mask[lastSurviving - 1] ? 32 : text.charCodeAt(start + lastSurviving - 1)) : -1;
    const prevOk = prev === -1 || isJsWhitespace(prev) || prev === 40 || prev === 91 || prev === 34 || prev === 39;
    if (!prevOk) return false;
    const next =
      lastSurviving + 1 < len ? (mask[lastSurviving + 1] ? 32 : text.charCodeAt(start + lastSurviving + 1)) : -1;
    return next !== -1 && next !== delim && !isJsWhitespace(next);
  };

  if (hasStar && checkDelim(42)) return "*";
  if (hasUnder && checkDelim(95)) return "_";
  return "";
}

/// `line` up to an inline equation that has not closed yet.
function closedMath(line: string): string {
  if (line.indexOf("$") < 0 && line.indexOf("\\") < 0) return line;
  const len = line.length;
  const mask = acquireMask(len);

  // Mask INLINE_MATH left-to-right:
  // `` `[^`]*` | \\[\\$] | \$\$[^$\n]+?\$\$ | (?<![\\$])\$(?=[^\s$])(?:\\.|[^$\\\n`])*?[^\s\\`]\$(?!\d) | \\\(.+?\\\) ``
  let i = 0;
  while (i < len) {
    const c = line.charCodeAt(i);
    if (c === 96) {
      const close = line.indexOf("`", i + 1);
      if (close >= 0) {
        mask.fill(1, i, close + 1);
        i = close + 1;
        continue;
      }
    } else if (c === 92 && i + 1 < len) {
      const next = line.charCodeAt(i + 1);
      if (next === 92 || next === 36) {
        mask[i] = 1;
        mask[i + 1] = 1;
        i += 2;
        continue;
      }
      if (next === 40 && i + 2 < len && isDotChar(line.charCodeAt(i + 2))) {
        let j = i + 3;
        let matched = false;
        while (j + 1 < len) {
          if (line.charCodeAt(j) === 92 && line.charCodeAt(j + 1) === 41) {
            mask.fill(1, i, j + 2);
            i = j + 2;
            matched = true;
            break;
          }
          if (!isDotChar(line.charCodeAt(j))) break;
          j += 1;
        }
        if (matched) continue;
      }
    } else if (c === 36) {
      if (i + 1 < len && line.charCodeAt(i + 1) === 36) {
        if (i + 2 < len && line.charCodeAt(i + 2) !== 36) {
          const nextDollar = line.indexOf("$", i + 3);
          if (nextDollar >= 0 && nextDollar + 1 < len && line.charCodeAt(nextDollar + 1) === 36) {
            mask.fill(1, i, nextDollar + 2);
            i = nextDollar + 2;
            continue;
          }
        }
      } else if ((i === 0 || (line.charCodeAt(i - 1) !== 92 && line.charCodeAt(i - 1) !== 36)) && i + 1 < len) {
        const c1 = line.charCodeAt(i + 1);
        if (c1 !== 36 && !isJsWhitespace(c1)) {
          let j = i + 1;
          let matched = false;
          while (j < len) {
            const ch = line.charCodeAt(j);
            if (
              ch !== 92 &&
              ch !== 96 &&
              !isJsWhitespace(ch) &&
              j + 1 < len &&
              line.charCodeAt(j + 1) === 36 &&
              (j + 2 >= len || line.charCodeAt(j + 2) < 48 || line.charCodeAt(j + 2) > 57)
            ) {
              mask.fill(1, i, j + 2);
              i = j + 2;
              matched = true;
              break;
            }
            if (ch === 92) {
              if (j + 1 < len && isDotChar(line.charCodeAt(j + 1))) {
                j += 2;
                continue;
              }
              break;
            }
            if (ch === 36 || ch === 96 || ch === 10) break;
            j += 1;
          }
          if (matched) continue;
        }
      }
    }
    i += 1;
  }

  // Search OPEN_MATH = /\$\$|\\\(|(?<!\\)\$(?![({])(?=[^\s\d$]|$)|\\$/
  for (let p = 0; p < len; p += 1) {
    if (mask[p] !== 0) continue;
    const c = line.charCodeAt(p);
    if (c === 36) {
      const next = p + 1 < len ? (mask[p + 1] ? 32 : line.charCodeAt(p + 1)) : -1;
      if (next === 36) return line.slice(0, p);
      const prev = p > 0 ? (mask[p - 1] ? 32 : line.charCodeAt(p - 1)) : -1;
      if (prev !== 92 && next !== 40 && next !== 123) {
        if (next === -1 || (!isJsWhitespace(next) && (next < 48 || next > 57) && next !== 36)) {
          return line.slice(0, p);
        }
      }
    } else if (c === 92) {
      if (p + 1 === len) return line.slice(0, p);
      if (mask[p + 1] === 0 && line.charCodeAt(p + 1) === 40) return line.slice(0, p);
    }
  }
  return line;
}

/// Holds back a half-typed `<br>` / `<br/>` / `<br />` tag at the end of a streaming line
/// (outside backtick code spans and escapes) so `<br` never flashes before turning into a break.
function holdPartialBreak(line: string): string {
  if (line.indexOf("<") < 0) return line;
  const len = line.length;
  const hasTick = line.indexOf("`") >= 0;
  const hasSlash = line.indexOf("\\") >= 0;
  let mask: Uint8Array | null = null;
  if (hasTick || hasSlash) {
    mask = acquireMask(len);
    let i = 0;
    while (i < len) {
      const c = line.charCodeAt(i);
      if (c === 96) {
        const close = line.indexOf("`", i + 1);
        if (close < 0) return line;
        mask.fill(1, i, close + 1);
        i = close + 1;
        continue;
      }
      if (c === 92 && i + 1 < len && isDotChar(line.charCodeAt(i + 1))) {
        mask[i] = 1;
        mask[i + 1] = 1;
        i += 2;
        continue;
      }
      i += 1;
    }
  }
  const at = (idx: number) => (mask !== null && mask[idx] !== 0 ? 32 : line.charCodeAt(idx));
  let i = len;
  if (i > 0 && at(i - 1) === 47) i -= 1;
  const beforeSlash = i;
  while (i > 0 && isJsWhitespace(at(i - 1))) i -= 1;
  const hadWsOrSlash = i < len;
  if (i > 0) {
    const r = at(i - 1);
    if (r === 114 || r === 82) {
      const bIdx = i - 2;
      if (bIdx > 0) {
        const b = at(bIdx);
        if ((b === 98 || b === 66) && at(bIdx - 1) === 60) return line.slice(0, bIdx - 1);
      }
    } else if (!hadWsOrSlash && (r === 98 || r === 66)) {
      if (beforeSlash === len && i - 2 >= 0 && at(i - 2) === 60) return line.slice(0, i - 2);
    }
  }
  return line;
}

export function safeTail(tail: string): string {
  const hasDisplayMarker = tail.indexOf("$$") >= 0 || tail.indexOf("\\[") >= 0;
  const display = hasDisplayMarker ? openDisplaySpan(tail) : { openStart: -1, closesLast: false };
  const lastLineStart = display.openStart >= 0 ? display.openStart : tail.lastIndexOf("\n") + 1;
  const originalLast = display.openStart >= 0 ? "" : lastLineStart === 0 ? tail : tail.slice(lastLineStart);

  let fence = 0;
  if (lastLineStart > 0) {
    const limit = lastLineStart - 1;
    let tickPos = tail.indexOf("```");
    if (tickPos >= 0 && tickPos < limit) {
      // Jump straight to lines containing ```` ``` ```` via SIMD `indexOf`!
      while (tickPos >= 0 && tickPos < limit) {
        const prevNl = tickPos > 0 ? tail.lastIndexOf("\n", tickPos - 1) : -1;
        const lineStart = prevNl + 1;
        const nextNl = tail.indexOf("\n", tickPos + 3);
        const lineEnd = nextNl < 0 || nextNl >= limit ? limit : nextNl;
        fence = fenceStepSpan(fence, tail, lineStart, lineEnd);
        if (nextNl < 0 || nextNl >= limit) break;
        tickPos = tail.indexOf("```", nextNl + 1);
      }
    }
  }

  let last = originalLast;
  let blankedCount: 0 | 1 | 2 = 0;
  let blankStart = lastLineStart;

  if (fence > 0 && isPartialFenceClose(last, fence)) {
    // In a fence, a closer still being typed (or the indent before one) is held with the newline
    // before it: the open card draws the lines the closed one will, so it never shrinks a line.
    // A code line that starts with a backtick (a shell or Markdown sample) and has no second one
    // yet holds the same way until its line ends.
    return tail.slice(0, lastLineStart - 1);
  }
  if (fence > 0) {
    if (last.indexOf("`") >= 0 && isPartialOpenTicks(last)) {
      return tail.slice(0, lastLineStart);
    }
    return display.openStart >= 0 ? tail.slice(0, display.openStart) : tail;
  }

  if (last.indexOf("`") >= 0 && isPartialOpenTicks(last)) {
    last = "";
  } else {
    if (!display.closesLast) last = closedMath(last);
    if (last && isMarkerLine(last)) last = "";
    if (last.indexOf("|") >= 0 && isPipeRowSpan(last, 0, last.length)) last = "";
    if (lastLineStart > 0) {
      const headerEnd = lastLineStart - 1;
      const prev1Nl = headerEnd > 0 ? tail.lastIndexOf("\n", headerEnd - 1) : -1;
      const headerStart = prev1Nl + 1;
      const hasPrev2 = prev1Nl >= 0;
      let headerPrevStart = 0;
      let headerPrevIsRow = false;
      if (hasPrev2) {
        const prev2Nl = prev1Nl > 0 ? tail.lastIndexOf("\n", prev1Nl - 1) : -1;
        headerPrevStart = prev2Nl + 1;
        headerPrevIsRow = isPipeRowSpan(tail, headerPrevStart, prev1Nl);
      }
      if (isPipeRowSpan(tail, headerStart, headerEnd) && !headerPrevIsRow) {
        blankedCount = 1;
        blankStart = headerStart;
      } else if (hasPrev2 && isSepRowSpan(tail, headerStart, headerEnd) && headerPrevIsRow) {
        // A separator row still being typed holds its header back too.
        if (!hasSepDashPipeSpan(tail, headerStart, headerEnd)) {
          blankedCount = 2;
          blankStart = headerPrevStart;
        }
      }
    }
    // A `[` is held only while it can still become a link (or an image): `[text`, `[text]` at
    // the end, `[text](url` before its `)`. `[^1] more` and `[x] text` can no longer.
    const open = last.lastIndexOf("[");
    if (open >= 0 && isOpenLinkAt(last, open)) {
      last = last.slice(0, open > 0 && last.charCodeAt(open - 1) === 33 ? open - 1 : open);
    }
    last = holdPartialBreak(last);
  }

  let text: string;
  if (blankedCount === 0) {
    if (display.openStart < 0 && last === originalLast) text = tail;
    else text = lastLineStart === 0 ? last : `${tail.slice(0, lastLineStart)}${last}`;
  } else if (blankedCount === 1) {
    text = `${tail.slice(0, blankStart)}\n${last}`;
  } else {
    text = `${tail.slice(0, blankStart)}\n\n${last}`;
  }

  let paraStart = -1;
  if (text.indexOf("**") >= 0) {
    paraStart = text.lastIndexOf("\n\n") + 1;
    if (hasOddDoubleStarsInParagraph(text, paraStart, text.length)) {
      const strippedEnd = stripTrailingBoldEnd(text);
      if (strippedEnd === text.length) {
        // Nothing stripped, so parity is already known odd without re-scanning the paragraph.
        text = `${text}**`;
      } else {
        const stripped = text.slice(0, strippedEnd);
        const strippedParaStart = stripped.lastIndexOf("\n\n") + 1;
        text = hasOddDoubleStarsInParagraph(stripped, strippedParaStart, stripped.length) ? `${stripped}**` : stripped;
        paraStart = -1;
      }
    }
  }
  if (text.indexOf("`") >= 0) {
    if (paraStart < 0) paraStart = text.lastIndexOf("\n\n") + 1;
    if (hasOddBackticksInParagraph(text, paraStart, text.length)) {
      const strippedEnd = stripTrailingTickEnd(text);
      if (strippedEnd === text.length) {
        // Nothing stripped, so parity is already known odd without re-scanning the paragraph.
        text = `${text}\``;
      } else {
        const stripped = text.slice(0, strippedEnd);
        const strippedParaStart = stripped.lastIndexOf("\n\n") + 1;
        text = hasOddBackticksInParagraph(stripped, strippedParaStart, stripped.length) ? `${stripped}\`` : stripped;
      }
    }
  }
  // A lone `*` or `_` at the very end opens bold, italic or a word (`2*3`, `snake_case`): its next
  // character tells which.
  const textLen = text.length;
  if (textLen > 0) {
    const lastChar = text.charCodeAt(textLen - 1);
    if (lastChar === 42 || lastChar === 95) {
      const prevChar = textLen > 1 ? text.charCodeAt(textLen - 2) : -1;
      if (prevChar !== 42 && prevChar !== 95 && prevChar !== 92) {
        text = text.slice(0, textLen - 1);
      }
    }
  }
  const end = text.lastIndexOf("\n") + 1;
  const suffix = closedItalicSuffix(text, end);
  return suffix ? `${text}${suffix}` : text;
}
