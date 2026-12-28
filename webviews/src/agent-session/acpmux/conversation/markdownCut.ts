// Where a card may stop a Markdown text it has only part of (Leo, 2026-11-09, on a "Subagent
// finished" card that printed `**24 clean, f…` and stopped: "whoa this isn't rendering the full
// message nor having a show more as it shuold"). A text acpmux capped (a subagent's `lastMessage`,
// a notification's summary, a reply's tail) is cut at a character count, often inside a bold span,
// a link or a code fence, and Markdown then draws the span's marks as text. A card that has only
// such a text shows its whole blocks (paragraphs, list items, fenced code) and nothing of the block
// the cut went through, with Show more for the rest; it never draws a cut span.

import { isJsWhitespace } from "./fenceRule";

/// The mark acpmux ends a capped text with (subagents.rs `truncate_last_message`, inbox.rs).
const ELLIPSIS = "…";
const PLAIN_MARKS_RE = /(\*\*|__|`+|~~|[*_](?=\S)|(?<=\S)[*_])/g;
const PLAIN_WS_RE = /\s+/g;

function countCodePoints(text: string, end: number): number {
  let count = 0;
  for (let i = 0; i < end; i += 1) {
    const code = text.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < end) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) i += 1;
    }
    count += 1;
  }
  return count;
}

function isBlankSpan(text: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    const c = text.charCodeAt(i);
    if (c > 32 && c < 160) return false;
    if (!isJsWhitespace(c)) return false;
  }
  return true;
}

/// Zero-alloc match for `ITEM = /^\s{0,3}(?:[-*+]|\d{1,9}[.)])\s/` on `text[start..end)`.
function isListItemSpan(text: string, start: number, end: number): boolean {
  let i = start;
  const maxIndent = Math.min(start + 3, end);
  while (i < maxIndent && isJsWhitespace(text.charCodeAt(i))) i += 1;
  if (i >= end) return false;
  const c = text.charCodeAt(i);
  if (c === 45 || c === 42 || c === 43) {
    return i + 1 < end && isJsWhitespace(text.charCodeAt(i + 1));
  }
  if (c >= 48 && c <= 57) {
    const digitStart = i;
    while (i < end && text.charCodeAt(i) >= 48 && text.charCodeAt(i) <= 57) i += 1;
    if (i - digitStart <= 9 && i + 1 < end) {
      const p = text.charCodeAt(i);
      if (p === 46 || p === 41) return isJsWhitespace(text.charCodeAt(i + 1));
    }
  }
  return false;
}

/// Zero-alloc match for `FENCE = /^\s{0,3}(`{3,}|~{3,})/` on `text[start..end)`.
function fenceMarkerSpan(text: string, start: number, end: number): { ch: number; len: number; bare: boolean } | null {
  let i = start;
  const maxIndent = Math.min(start + 3, end);
  while (i < maxIndent && isJsWhitespace(text.charCodeAt(i))) i += 1;
  if (i + 2 >= end) return null;
  const ch = text.charCodeAt(i);
  if (ch !== 96 && ch !== 126) return null;
  const tickStart = i;
  while (i < end && text.charCodeAt(i) === ch) i += 1;
  const len = i - tickStart;
  if (len < 3) return null;
  let bare = true;
  for (let k = i; k < end; k += 1) {
    if (!isJsWhitespace(text.charCodeAt(k))) {
      bare = false;
      break;
    }
  }
  return { ch, len, bare };
}

/// Whether `text` is a capped preview: `chars` characters (acpmux's cap) or fewer once trimmed,
/// ending in its ellipsis. A whole message that happens to end in "…" is shorter than a cap.
export function isCappedPreview(text: string, chars: number): boolean {
  let end = text.length;
  while (end > 0 && isJsWhitespace(text.charCodeAt(end - 1))) end -= 1;
  if (end === 0 || text.charCodeAt(end - 1) !== 0x2026) return false;
  if (end < chars - 8 || end > chars * 2) return false;
  // Code points, as acpmux counts its cap (Rust `chars`).
  const length = countCodePoints(text, end);
  return length <= chars && length >= chars - 8;
}

/// The whole blocks of a text cut at its end: every block before the one the cut went through and,
/// when that one is a list, its whole items before the cut one. Empty when the cut went through
/// the first block.
export function wholeBlocksBefore(text: string): string {
  let end = text.length;
  while (end > 0 && isJsWhitespace(text.charCodeAt(end - 1))) end -= 1;
  if (end > 0 && text.charCodeAt(end - 1) === 0x2026) end -= 1;
  const src = end === text.length ? text : text.slice(0, end);
  const len = src.length;
  if (!src.includes("```") && !src.includes("~~~")) {
    // Last blank line starts the final block; find it scanning backwards.
    let blockStart = 0;
    let curEnd = len;
    while (true) {
      const nl = curEnd > 0 ? src.lastIndexOf("\n", curEnd - 1) : -1;
      const lineStart = nl + 1;
      if (isBlankSpan(src, lineStart, curEnd)) {
        blockStart = nl < 0 ? (curEnd === len ? len : curEnd + 1) : curEnd < len ? curEnd + 1 : len;
        break;
      }
      if (nl < 0) break;
      curEnd = nl;
    }
    if (blockStart >= len) return src.trimEnd();
    const firstNl = src.indexOf("\n", blockStart);
    const firstLineEnd = firstNl < 0 ? len : firstNl;
    let keepUntil = blockStart;
    if (isListItemSpan(src, blockStart, firstLineEnd)) {
      // Scan backwards from the end to find the last list item in the final block in O(last item).
      let lineEnd = len;
      while (lineEnd > blockStart) {
        const nl = src.lastIndexOf("\n", lineEnd - 1);
        const pos = nl < blockStart ? blockStart : nl + 1;
        if (isListItemSpan(src, pos, lineEnd)) {
          keepUntil = pos;
          break;
        }
        if (pos <= blockStart) break;
        lineEnd = nl;
      }
    }
    return keepUntil === 0 ? "" : src.slice(0, keepUntil - 1).trimEnd();
  }

  // Zero-split single-pass fence & blank-line scan.
  let fenceCh = 0;
  let fenceLen = 0;
  let openStart = -1;
  let lastBlockStart = 0;
  let pos = 0;
  while (true) {
    const nl = src.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const c0 = pos < lineEnd ? src.charCodeAt(pos) : 0;
    let inside = fenceCh !== 0;
    if (pos < lineEnd && (c0 === 96 || c0 === 126 || c0 <= 32 || c0 >= 160)) {
      const marker = fenceMarkerSpan(src, pos, lineEnd);
      if (fenceCh !== 0) {
        if (marker !== null && marker.ch === fenceCh && marker.len >= fenceLen && marker.bare) {
          fenceCh = 0;
          fenceLen = 0;
          openStart = -1;
        }
      } else if (marker !== null) {
        inside = true;
        fenceCh = marker.ch;
        fenceLen = marker.len;
        openStart = pos;
      }
    }
    if (!inside && (pos === lineEnd || ((c0 <= 32 || c0 >= 160) && isBlankSpan(src, pos, lineEnd)))) {
      lastBlockStart = nl < 0 ? len : nl + 1;
    }
    if (nl < 0) break;
    pos = nl + 1;
  }

  // A fence the cut left open is the cut block; else it starts after the last blank line outside
  // a fence.
  const start = openStart >= 0 ? openStart : lastBlockStart;
  if (start >= len) return src.trimEnd();
  let keep = start;
  // A list block keeps its items before the one the cut went through.
  if (openStart < 0) {
    const firstNl = src.indexOf("\n", start);
    const firstLineEnd = firstNl < 0 ? len : firstNl;
    if (isListItemSpan(src, start, firstLineEnd)) {
      let p = start;
      let listFenceCh = 0;
      let listFenceLen = 0;
      while (true) {
        const nl = src.indexOf("\n", p);
        const lineEnd = nl < 0 ? len : nl;
        const c0 = p < lineEnd ? src.charCodeAt(p) : 0;
        let inside = listFenceCh !== 0;
        if (p < lineEnd && (c0 === 96 || c0 === 126 || c0 <= 32 || c0 >= 160)) {
          const marker = fenceMarkerSpan(src, p, lineEnd);
          if (listFenceCh !== 0) {
            if (marker !== null && marker.ch === listFenceCh && marker.len >= listFenceLen && marker.bare) {
              listFenceCh = 0;
              listFenceLen = 0;
            }
          } else if (marker !== null) {
            inside = true;
            listFenceCh = marker.ch;
            listFenceLen = marker.len;
          }
        }
        if (!inside && isListItemSpan(src, p, lineEnd)) keep = p;
        if (nl < 0) break;
        p = nl + 1;
      }
    }
  }
  return keep === 0 ? "" : src.slice(0, keep - 1).trimEnd();
}

/// The whole blocks of a text cut at its start (a tail acpmux kept, "…the rest"): every block after
/// the one the cut went through.
export function wholeBlocksAfter(text: string): string {
  let start = 0;
  const textLen = text.length;
  while (start < textLen && isJsWhitespace(text.charCodeAt(start))) start += 1;
  if (start < textLen && text.charCodeAt(start) === 0x2026) start += 1;
  const src = start === 0 ? text : text.slice(start);
  const len = src.length;
  if (!src.includes("```") && !src.includes("~~~")) {
    let pos = 0;
    while (true) {
      const nl = src.indexOf("\n", pos);
      const end = nl < 0 ? len : nl;
      if (isBlankSpan(src, pos, end)) {
        return nl < 0 ? "" : src.slice(nl + 1).trim();
      }
      if (nl < 0) break;
      pos = nl + 1;
    }
    return "";
  }

  // Zero-split single-pass fence & blank-line scan.
  let fenceCh = 0;
  let fenceLen = 0;
  let firstBareAfter = -1;
  let firstBlankAfter = -1;
  let pos = 0;
  while (true) {
    const nl = src.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const c0 = pos < lineEnd ? src.charCodeAt(pos) : 0;
    let inside = fenceCh !== 0;
    if (pos < lineEnd && (c0 === 96 || c0 === 126 || c0 <= 32 || c0 >= 160)) {
      const marker = fenceMarkerSpan(src, pos, lineEnd);
      if (firstBareAfter < 0 && marker !== null && marker.bare) {
        firstBareAfter = nl < 0 ? len : nl + 1;
      }
      if (fenceCh !== 0) {
        if (marker !== null && marker.ch === fenceCh && marker.len >= fenceLen && marker.bare) {
          fenceCh = 0;
          fenceLen = 0;
        }
      } else if (marker !== null) {
        inside = true;
        fenceCh = marker.ch;
        fenceLen = marker.len;
      }
    }
    if (
      !inside &&
      firstBlankAfter < 0 &&
      (pos === lineEnd || ((c0 <= 32 || c0 >= 160) && isBlankSpan(src, pos, lineEnd)))
    ) {
      firstBlankAfter = nl < 0 ? len : nl + 1;
    }
    if (nl < 0) break;
    pos = nl + 1;
  }

  // A tail that starts in code leaves a fence open when read from its top (a whole one never
  // does): its first bare fence line closes that code and ends the cut block, so what follows is
  // whole. A longer fence holding a shorter one's literal reads as closed and is kept.
  if (fenceCh !== 0) {
    return firstBareAfter < 0 || firstBareAfter >= len ? "" : src.slice(firstBareAfter).trim();
  }
  // The first blank line outside a fence ends the cut block.
  return firstBlankAfter < 0 || firstBlankAfter >= len ? "" : src.slice(firstBlankAfter).trim();
}

/// Strips line-start Markdown prefixes matching
/// `/^\s*(?:#{1,6}\s+|>\s*|[-*+]\s+(?:\[[ xX]\]\s+)?|\d{1,9}[.)]\s+)/gm`,
/// jumping line-to-line via SIMD `indexOf("\n")` instead of inspecting interior characters.
function stripLinePrefixes(src: string): string {
  const len = src.length;
  const hasOtherBreaks = src.includes("\r") || src.includes("\u2028") || src.includes("\u2029");
  let out = "";
  let copied = 0;
  let i = 0;

  while (i < len) {
    let p = i;
    const c0 = src.charCodeAt(p);
    if (c0 <= 32 || c0 >= 160) {
      while (p < len && isJsWhitespace(src.charCodeAt(p))) p += 1;
    }
    let matchEnd = -1;
    if (p < len) {
      const c = src.charCodeAt(p);
      if (c === 35) {
        let h = p;
        while (h < len && h - p < 6 && src.charCodeAt(h) === 35) h += 1;
        let ws = h;
        while (ws < len && isJsWhitespace(src.charCodeAt(ws))) ws += 1;
        if (ws > h) matchEnd = ws;
      } else if (c === 62) {
        let ws = p + 1;
        while (ws < len && isJsWhitespace(src.charCodeAt(ws))) ws += 1;
        matchEnd = ws;
      } else if (c === 45 || c === 42 || c === 43) {
        let ws = p + 1;
        while (ws < len && isJsWhitespace(src.charCodeAt(ws))) ws += 1;
        if (ws > p + 1) {
          matchEnd = ws;
          if (ws + 3 < len && src.charCodeAt(ws) === 91 && src.charCodeAt(ws + 2) === 93) {
            const box = src.charCodeAt(ws + 1);
            if (box === 32 || box === 120 || box === 88) {
              let ws2 = ws + 3;
              while (ws2 < len && isJsWhitespace(src.charCodeAt(ws2))) ws2 += 1;
              if (ws2 > ws + 3) matchEnd = ws2;
            }
          }
        }
      } else if (c >= 48 && c <= 57) {
        let d = p;
        while (d < len && d - p < 9 && src.charCodeAt(d) >= 48 && src.charCodeAt(d) <= 57) d += 1;
        if (d < len) {
          const punct = src.charCodeAt(d);
          if (punct === 46 || punct === 41) {
            let ws = d + 1;
            while (ws < len && isJsWhitespace(src.charCodeAt(ws))) ws += 1;
            if (ws > d + 1) matchEnd = ws;
          }
        }
      }
    }
    if (matchEnd >= 0) {
      if (i > copied) out += src.slice(copied, i);
      copied = matchEnd;
      i = matchEnd;
      const prev = src.charCodeAt(i - 1);
      if (prev === 10 || prev === 13 || prev === 0x2028 || prev === 0x2029) continue;
    }
    if (!hasOtherBreaks) {
      const nl = src.indexOf("\n", i);
      if (nl < 0) break;
      i = nl + 1;
    } else {
      let next = i;
      while (next < len) {
        const ch = src.charCodeAt(next);
        if (ch === 10 || ch === 13 || ch === 0x2028 || ch === 0x2029) break;
        next += 1;
      }
      if (next >= len) break;
      i = next + 1;
    }
  }

  if (copied === 0) return src;
  if (copied < len) out += src.slice(copied);
  return out;
}

/// Unwraps `!?\[([^\]]*)\]\([^)]*\)?` to `$1` using SIMD `indexOf("[")` jumps.
function unwrapLinks(src: string): string {
  const len = src.length;
  let out = "";
  let copied = 0;
  let i = 0;
  while (i < len) {
    const bracket = src.indexOf("[", i);
    if (bracket < 0) break;
    const close = src.indexOf("]", bracket + 1);
    if (close < 0) break;
    if (close + 1 < len && src.charCodeAt(close + 1) === 40) {
      const start = bracket > copied && src.charCodeAt(bracket - 1) === 33 ? bracket - 1 : bracket;
      const closeParen = src.indexOf(")", close + 2);
      const matchEnd = closeParen < 0 ? len : closeParen + 1;
      if (start > copied) out += src.slice(copied, start);
      if (close > bracket + 1) out += src.slice(bracket + 1, close);
      copied = matchEnd;
      i = matchEnd;
      continue;
    }
    i = bracket + 1;
  }
  if (copied === 0) return src;
  if (copied < len) out += src.slice(copied);
  return out;
}

/// The plain words of a block, its Markdown marks dropped, for a cut that leaves no whole block:
/// the card still says something, and draws no mark as text.
export function plainWords(text: string): string {
  let src = text.endsWith(ELLIPSIS) ? text.slice(0, -1) : text;
  src = stripLinePrefixes(src);
  if (src.includes("](") && src.includes("[")) {
    src = unwrapLinks(src);
  }
  if (src.includes("*") || src.includes("_") || src.includes("`") || src.includes("~~")) {
    src = src.replace(PLAIN_MARKS_RE, "");
  }
  return src.replace(PLAIN_WS_RE, " ").trim();
}

const ESCAPE_SHOWN_RE = /([\\`*_[\]<>#])/g;

/// What a card shows of a text cut at its end: its whole blocks, else the first block's plain
/// words with the ellipsis (never a cut span's marks).
export function shownOfCut(text: string): string {
  const whole = wholeBlocksBefore(text);
  if (whole) return whole;
  const words = plainWords(text);
  return words ? `${words.replace(ESCAPE_SHOWN_RE, "\\$1")}${ELLIPSIS}` : "";
}
