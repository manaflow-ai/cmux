// Single-pass GFM Markdown -> ReactNode fast path for GitHubMarkdown.
// Handles the common GitHub PR/issue/comment subset (ATX headings, fenced code blocks, thematic
// breaks, tight bullet/ordered/task lists, GFM tables, simple blockquotes, paragraphs, and standard
// inline formatting) without allocating marked's regex-heavy AST or per-token <Fragment> wrappers.
// Any construct outside this verified subset returns `null` so the caller falls back seamlessly to
// marked.lexer + blocks(), guaranteeing identical output across all Markdown inputs.
import { createElement, type ComponentType, type CSSProperties, type ReactNode } from "react";
import { TaskCheckMark } from "../../ui/TaskCheckbox";
import { Link, type Open } from "./githubLink";

export const ALIGN_STYLE: Record<"left" | "center" | "right", CSSProperties> = {
  left: { textAlign: "left" },
  center: { textAlign: "center" },
  right: { textAlign: "right" },
};

export const TASK_CHECK_DONE = createElement(TaskCheckMark, { checked: true, className: "gh-md-task" });
export const TASK_CHECK_OPEN = createElement(TaskCheckMark, { checked: false, className: "gh-md-task" });

const HEADING_TAGS = ["h3", "h4", "h5", "h6"] as const;
const TABLE_WRAP_PROPS = { className: "gh-md-table" } as const;
const LinkEl = Link as ComponentType<{ href: string; open: Open; children?: ReactNode }>;
const BAIL = Symbol("fast-md-bail");

type InlineResult = ReactNode | typeof BAIL;

function isSpace(code: number): boolean {
  return code === 32 || code === 9;
}

function isWordChar(code: number): boolean {
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122);
}

function isAsciiDigit(code: number): boolean {
  return code >= 48 && code <= 57;
}

function trimSpaces(src: string, start: number, end: number): [number, number] {
  let s = start;
  let e = end;
  while (s < e && src.charCodeAt(s) === 32) s += 1;
  while (e > s && src.charCodeAt(e - 1) === 32) e -= 1;
  return [s, e];
}

function isBlank(src: string, start: number, end: number): boolean {
  for (let i = start; i < end; i += 1) {
    if (!isSpace(src.charCodeAt(i))) return false;
  }
  return true;
}

function countLeadingSpaces(src: string, start: number, end: number): number {
  let n = 0;
  while (start + n < end && src.charCodeAt(start + n) === 32) n += 1;
  return n;
}

/** True when the trimmed line is a CommonMark thematic break (`---`, `***`, `___`). */
function isThematicBreak(src: string, s: number, end: number): boolean {
  if (s >= end) return false;
  const ch = src.charCodeAt(s);
  if (ch !== 45 && ch !== 42 && ch !== 95) return false;
  let count = 0;
  for (let i = s; i < end; i += 1) {
    const c = src.charCodeAt(i);
    if (c === ch) count += 1;
    else if (c !== 32 && c !== 9) return false;
  }
  return count >= 3;
}

/** True when a line could start a Setext heading underline (`===` or `---`). */
function isSetextUnderline(src: string, s: number, end: number): boolean {
  if (s >= end) return false;
  const ch = src.charCodeAt(s);
  if (ch !== 61 && ch !== 45) return false;
  let i = s;
  while (i < end && src.charCodeAt(i) === ch) i += 1;
  while (i < end && isSpace(src.charCodeAt(i))) i += 1;
  return i === end;
}

/** Returns fence length if line starts a backtick/tilde fence (>= 3 chars), else 0. */
function fenceLength(src: string, s: number, end: number): number {
  if (s + 2 >= end) return 0;
  const ch = src.charCodeAt(s);
  if (ch !== 96 && ch !== 126) return 0;
  let n = 0;
  while (s + n < end && src.charCodeAt(s + n) === ch) n += 1;
  return n >= 3 ? n : 0;
}

function isClosingFence(src: string, start: number, end: number, ch: number, minLen: number): boolean {
  let lead = 0;
  while (start + lead < end && src.charCodeAt(start + lead) === 32 && lead < 4) lead += 1;
  if (lead >= 4) return false;
  let i = start + lead;
  let n = 0;
  while (i < end && src.charCodeAt(i) === ch) {
    n += 1;
    i += 1;
  }
  if (n < minLen) return false;
  while (i < end) {
    if (!isSpace(src.charCodeAt(i))) return false;
    i += 1;
  }
  return true;
}

/** Returns ordered-list marker info `{ start, contentStart }` if line begins `1. `, else null. */
function matchOrderedItem(src: string, s: number, end: number): { start: number; contentStart: number } | null {
  let i = s;
  while (i < end && isAsciiDigit(src.charCodeAt(i)) && i - s < 9) i += 1;
  if (i === s || i + 1 >= end) return null;
  if (src.charCodeAt(i) !== 46 || src.charCodeAt(i + 1) !== 32) return null;
  if (i + 2 < end && isSpace(src.charCodeAt(i + 2))) return null;
  return { start: Number(src.slice(s, i)), contentStart: i + 2 };
}

function matchUnorderedItem(src: string, s: number, end: number): { marker: number; contentStart: number } | null {
  if (s + 1 >= end) return null;
  const ch = src.charCodeAt(s);
  if (ch !== 45 && ch !== 42 && ch !== 43) return null;
  if (src.charCodeAt(s + 1) !== 32) return null;
  if (s + 2 < end && isSpace(src.charCodeAt(s + 2))) return null;
  return { marker: ch, contentStart: s + 2 };
}

function isBlockStart(src: string, s: number, end: number): boolean {
  if (s >= end) return false;
  const ch = src.charCodeAt(s);
  if (ch === 35 || ch === 62 || ch === 60) return true;
  if (fenceLength(src, s, end) > 0) return true;
  if (isThematicBreak(src, s, end)) return true;
  if (matchUnorderedItem(src, s, end) !== null) return true;
  if (matchOrderedItem(src, s, end) !== null) return true;
  return false;
}

/**
 * Splits a GFM table row into trimmed cell `[start, end]` spans.
 * Returns `null` if the line has no `|` (not a table row), or `BAIL` if the line contains `\` or a
 * pipe/multi-backtick inside a codespan so the caller bails cleanly to `marked`.
 */
function splitTableRow(src: string, start: number, end: number): [number, number][] | null | typeof BAIL {
  let s = start;
  let e = end;
  while (s < e && src.charCodeAt(s) === 32) s += 1;
  while (e > s && src.charCodeAt(e - 1) === 32) e -= 1;
  if (s >= e) return null;
  let hasPipe = false;
  let inCode = false;
  for (let i = s; i < e; i += 1) {
    const c = src.charCodeAt(i);
    if (c === 92) return BAIL;
    if (c === 96) {
      if (i + 1 < e && src.charCodeAt(i + 1) === 96) return BAIL;
      inCode = !inCode;
      continue;
    }
    if (c === 124) {
      if (inCode) return BAIL;
      hasPipe = true;
    }
  }
  if (inCode) return BAIL;
  if (!hasPipe) return null;
  if (src.charCodeAt(s) === 124) s += 1;
  if (e > s && src.charCodeAt(e - 1) === 124) e -= 1;
  const cells: [number, number][] = [];
  let cellStart = s;
  for (let i = s; i <= e; i += 1) {
    if (i === e || src.charCodeAt(i) === 124) {
      cells.push(trimSpaces(src, cellStart, i));
      cellStart = i + 1;
    }
  }
  return cells;
}

function parseDelimiterRow(src: string, start: number, end: number): ("left" | "center" | "right" | null)[] | null {
  const cells = splitTableRow(src, start, end);
  if (!cells || cells === BAIL || cells.length === 0) return null;
  const aligns: ("left" | "center" | "right" | null)[] = [];
  for (let idx = 0; idx < cells.length; idx += 1) {
    const [cs, ce] = cells[idx]!;
    if (cs >= ce) return null;
    let i = cs;
    const left = src.charCodeAt(i) === 58;
    if (left) i += 1;
    const right = ce > i && src.charCodeAt(ce - 1) === 58;
    const dashEnd = right ? ce - 1 : ce;
    if (dashEnd <= i) return null;
    for (let k = i; k < dashEnd; k += 1) {
      if (src.charCodeAt(k) !== 45) return null;
    }
    aligns.push(left && right ? "center" : left ? "left" : right ? "right" : null);
  }
  return aligns;
}

/**
 * Single-pass inline parser producing plain strings or compact keyed ReactNode arrays (no
 * `<Fragment>` wrappers). Returns `BAIL` on any construct outside the verified subset.
 */
function parseInline(
  src: string,
  start: number,
  end: number,
  open: Open,
  allowLinks: boolean,
  blockedDelim: number,
): InlineResult {
  if (start >= end) return "";
  let parts: ReactNode[] | null = null;
  let textStart = start;
  let key = 0;

  const pushText = (from: number, to: number) => {
    if (to <= from) return;
    const chunk = src.slice(from, to);
    if (!parts) parts = [chunk];
    else parts.push(chunk);
  };

  const pushNode = (node: ReactNode) => {
    if (!parts) parts = [node];
    else parts.push(node);
  };

  let i = start;
  while (i < end) {
    const ch = src.charCodeAt(i);
    if (ch === 92 || ch === 60 || ch === 38) return BAIL;
    if (ch === 64) return BAIL;
    if (ch === 58 && i + 2 < end && src.charCodeAt(i + 1) === 47 && src.charCodeAt(i + 2) === 47) return BAIL;
    if (
      (ch === 119 || ch === 87) &&
      i + 3 < end &&
      (i === start || !isWordChar(src.charCodeAt(i - 1))) &&
      (src.charCodeAt(i + 1) === 119 || src.charCodeAt(i + 1) === 87) &&
      (src.charCodeAt(i + 2) === 119 || src.charCodeAt(i + 2) === 87) &&
      src.charCodeAt(i + 3) === 46
    ) {
      return BAIL;
    }

    // Inline codespan: `code`
    if (ch === 96) {
      if (i + 1 < end && src.charCodeAt(i + 1) === 96) return BAIL;
      const close = src.indexOf("`", i + 1);
      if (close < 0 || close >= end) return BAIL;
      if (close + 1 < end && src.charCodeAt(close + 1) === 96) return BAIL;
      let cs = i + 1;
      let ce = close;
      let allSpaces = true;
      for (let k = cs; k < ce; k += 1) {
        const c = src.charCodeAt(k);
        if (c === 60 || c === 62 || c === 38 || c === 34 || c === 39 || c === 10) return BAIL;
        if (c !== 32) allSpaces = false;
      }
      if (!allSpaces && ce - cs >= 2 && src.charCodeAt(cs) === 32 && src.charCodeAt(ce - 1) === 32) {
        cs += 1;
        ce -= 1;
      }
      pushText(textStart, i);
      pushNode(createElement("code", { key: key++ }, src.slice(cs, ce)));
      i = close + 1;
      textStart = i;
      continue;
    }

    // Emphasis / Strong: *em*, **strong**, _em_, __strong__
    if (ch === 42 || ch === 95) {
      if (ch === blockedDelim) return BAIL;
      if (ch === 95 && i > start && isWordChar(src.charCodeAt(i - 1))) {
        const nextU = src.indexOf("_", i + 1);
        if (nextU >= 0 && nextU < end) return BAIL;
        i += 1;
        continue;
      }
      const isDouble = i + 1 < end && src.charCodeAt(i + 1) === ch;
      if (isDouble && i + 2 < end && src.charCodeAt(i + 2) === ch) return BAIL;
      const delimLen = isDouble ? 2 : 1;
      const contentStart = i + delimLen;
      if (contentStart >= end || isSpace(src.charCodeAt(contentStart)) || src.charCodeAt(contentStart) === 10) {
        const more = src.indexOf(ch === 42 ? "*" : "_", contentStart);
        if (more >= 0 && more < end) return BAIL;
        i = contentStart;
        continue;
      }
      const needle = isDouble ? (ch === 42 ? "**" : "__") : ch === 42 ? "*" : "_";
      const close = src.indexOf(needle, contentStart);
      if (close < 0 || close >= end) return BAIL;
      if (isDouble) {
        const singlePos = src.indexOf(ch === 42 ? "*" : "_", contentStart);
        if (singlePos < close) return BAIL;
      }
      if (close + delimLen < end && src.charCodeAt(close + delimLen) === ch) return BAIL;
      if (close === contentStart || isSpace(src.charCodeAt(close - 1)) || src.charCodeAt(close - 1) === 10) {
        return BAIL;
      }
      if (ch === 95 && close + delimLen < end && isWordChar(src.charCodeAt(close + delimLen))) return BAIL;
      const inner = parseInline(src, contentStart, close, open, allowLinks, ch);
      if (inner === BAIL) return BAIL;
      pushText(textStart, i);
      pushNode(createElement(isDouble ? "strong" : "em", { key: key++ }, inner));
      i = close + delimLen;
      textStart = i;
      continue;
    }

    // Strikethrough: ~~del~~
    if (ch === 126) {
      if (ch === blockedDelim) return BAIL;
      if (i + 1 >= end || src.charCodeAt(i + 1) !== 126) {
        const more = src.indexOf("~", i + 1);
        if (more >= 0 && more < end) return BAIL;
        i += 1;
        continue;
      }
      if (i + 2 < end && src.charCodeAt(i + 2) === 126) return BAIL;
      const contentStart = i + 2;
      if (contentStart >= end || isSpace(src.charCodeAt(contentStart)) || src.charCodeAt(contentStart) === 10) {
        return BAIL;
      }
      const close = src.indexOf("~~", contentStart);
      if (close < 0 || close >= end) return BAIL;
      if (src.indexOf("~", contentStart) < close) return BAIL;
      if (close + 2 < end && src.charCodeAt(close + 2) === 126) return BAIL;
      if (close === contentStart || isSpace(src.charCodeAt(close - 1)) || src.charCodeAt(close - 1) === 10) {
        return BAIL;
      }
      const inner = parseInline(src, contentStart, close, open, allowLinks, 126);
      if (inner === BAIL) return BAIL;
      pushText(textStart, i);
      pushNode(createElement("del", { key: key++ }, inner));
      i = close + 2;
      textStart = i;
      continue;
    }

    // Image: ![alt](href)
    if (ch === 33 && i + 1 < end && src.charCodeAt(i + 1) === 91) {
      if (!allowLinks) return BAIL;
      const closeBracket = src.indexOf("]", i + 2);
      if (closeBracket < 0 || closeBracket >= end) return BAIL;
      if (closeBracket + 1 >= end || src.charCodeAt(closeBracket + 1) !== 40) return BAIL;
      for (let k = i + 2; k < closeBracket; k += 1) {
        const c = src.charCodeAt(k);
        if (c === 91 || c === 92 || c === 60 || c === 38 || c === 42 || c === 95 || c === 96 || c === 126) return BAIL;
      }
      const closeParen = src.indexOf(")", closeBracket + 2);
      if (closeParen < 0 || closeParen >= end || closeParen === closeBracket + 2) return BAIL;
      for (let k = closeBracket + 2; k < closeParen; k += 1) {
        const c = src.charCodeAt(k);
        if (c <= 32 || c === 40 || c === 60 || c === 62 || c === 34 || c === 39 || c === 92 || c === 38) return BAIL;
      }
      const alt = src.slice(i + 2, closeBracket);
      const href = src.slice(closeBracket + 2, closeParen);
      pushText(textStart, i);
      pushNode(createElement(LinkEl, { key: key++, href, open }, alt || href));
      i = closeParen + 1;
      textStart = i;
      continue;
    }

    // Link: [label](href)
    if (ch === 91) {
      if (!allowLinks) return BAIL;
      const closeBracket = src.indexOf("]", i + 1);
      if (closeBracket < 0 || closeBracket >= end) return BAIL;
      if (closeBracket + 1 >= end || src.charCodeAt(closeBracket + 1) !== 40) return BAIL;
      const nested = src.indexOf("[", i + 1);
      if (nested >= 0 && nested < closeBracket) return BAIL;
      const closeParen = src.indexOf(")", closeBracket + 2);
      if (closeParen < 0 || closeParen >= end || closeParen === closeBracket + 2) return BAIL;
      for (let k = closeBracket + 2; k < closeParen; k += 1) {
        const c = src.charCodeAt(k);
        if (c <= 32 || c === 40 || c === 60 || c === 62 || c === 34 || c === 39 || c === 92 || c === 38) return BAIL;
      }
      const label = parseInline(src, i + 1, closeBracket, open, false, blockedDelim);
      if (label === BAIL) return BAIL;
      const href = src.slice(closeBracket + 2, closeParen);
      pushText(textStart, i);
      pushNode(createElement(LinkEl, { key: key++, href, open }, label));
      i = closeParen + 1;
      textStart = i;
      continue;
    }

    if (ch === 93) return BAIL;

    i += 1;
  }

  const list = parts as ReactNode[] | null;
  if (!list) return src.slice(start, end);
  if (end > textStart) list.push(src.slice(textStart, end));
  return list.length === 1 ? list[0] : list;
}

/**
 * Attempts to render GFM Markdown directly into a compact ReactNode tree.
 * Returns `null` when any construct falls outside the fast subset so the caller can fall back to
 * `marked.lexer`.
 */
export function tryFastMarkdown(source: string, open: Open): ReactNode | null {
  const len = source.length;
  if (len === 0) return [];
  const out: ReactNode[] = [];
  let blockKey = 0;
  let pos = 0;

  const readLineEnd = (from: number): [number, number] | null => {
    const nl = source.indexOf("\n", from);
    const rawEnd = nl < 0 ? len : nl;
    const nextPos = nl < 0 ? len : nl + 1;
    let lineEnd = rawEnd;
    if (lineEnd > from && source.charCodeAt(lineEnd - 1) === 13) lineEnd -= 1;
    const cr = source.indexOf("\r", from);
    if (cr >= 0 && cr < lineEnd) return null;
    return [lineEnd, nextPos];
  };

  while (pos < len) {
    const line = readLineEnd(pos);
    if (!line) return null;
    const [lineEnd, nextPos] = line;
    if (isBlank(source, pos, lineEnd)) {
      pos = nextPos;
      continue;
    }
    if (source.charCodeAt(pos) === 9) return null;
    const lead = countLeadingSpaces(source, pos, lineEnd);
    if (lead >= 4) return null;
    const s = pos + lead;
    const ch = source.charCodeAt(s);

    // 1. ATX Heading: `#{1,6} text`
    if (ch === 35) {
      let depth = 0;
      while (s + depth < lineEnd && source.charCodeAt(s + depth) === 35) depth += 1;
      if (depth <= 6 && (s + depth === lineEnd || source.charCodeAt(s + depth) === 32)) {
        const [cs, ce] = trimSpaces(source, s + depth, lineEnd);
        if (ce > cs && source.charCodeAt(ce - 1) === 35) return null;
        const inner = parseInline(source, cs, ce, open, true, 0);
        if (inner === BAIL) return null;
        const tag = HEADING_TAGS[Math.min(6, Math.max(3, depth + 2)) - 3]!;
        out.push(createElement(tag, { key: blockKey++ }, inner));
        pos = nextPos;
        continue;
      }
    }

    // 2. Fenced Code Block: ``` or ~~~
    const fLen = fenceLength(source, s, lineEnd);
    if (fLen > 0) {
      if (lead > 0) return null;
      if (ch === 96) {
        const extraTick = source.indexOf("`", s + fLen);
        if (extraTick >= 0 && extraTick < lineEnd) return null;
      }
      const codeLines: string[] = [];
      let cur = nextPos;
      let closed = false;
      while (cur < len) {
        const nextLine = readLineEnd(cur);
        if (!nextLine) return null;
        const [nEnd, nNext] = nextLine;
        if (isClosingFence(source, cur, nEnd, ch, fLen)) {
          cur = nNext;
          closed = true;
          break;
        }
        codeLines.push(source.slice(cur, nEnd));
        cur = nNext;
      }
      if (!closed) return null;
      out.push(createElement("pre", { key: blockKey++ }, createElement("code", null, codeLines.join("\n"))));
      pos = cur;
      continue;
    }

    // 3. Thematic Break: ---, ***, ___
    if (isThematicBreak(source, s, lineEnd)) {
      out.push(createElement("hr", { key: blockKey++ }));
      pos = nextPos;
      continue;
    }

    // 4. Simple Blockquote: `> text`
    if (ch === 62) {
      if (lead > 0) return null;
      const quoteLines: string[] = [];
      let cur = pos;
      while (cur < len) {
        const qLine = readLineEnd(cur);
        if (!qLine) return null;
        const [qEnd, qNext] = qLine;
        if (cur >= qEnd || source.charCodeAt(cur) !== 62) break;
        let qs = cur + 1;
        if (qs < qEnd && source.charCodeAt(qs) === 32) qs += 1;
        if (qs < qEnd && source.charCodeAt(qs) === 9) return null;
        const qLead = countLeadingSpaces(source, qs, qEnd);
        if (qLead >= 4) return null;
        const qContentStart = qs + qLead;
        if (qContentStart >= qEnd) return null;
        if (isBlockStart(source, qContentStart, qEnd)) return null;
        if (qEnd - qContentStart >= 2 && source.charCodeAt(qEnd - 1) === 32 && source.charCodeAt(qEnd - 2) === 32) {
          return null;
        }
        quoteLines.push(source.slice(qContentStart, qEnd));
        cur = qNext;
      }
      if (cur < len) {
        const after = readLineEnd(cur);
        if (!after) return null;
        if (!isBlank(source, cur, after[0])) return null;
      }
      // Match marked's blockquote paragraph text verbatim (marked preserves a single trailing space).
      const joined = quoteLines.length === 1 ? quoteLines[0]! : quoteLines.join("\n");
      const inner = parseInline(joined, 0, joined.length, open, true, 0);
      if (inner === BAIL) return null;
      out.push(createElement("blockquote", { key: blockKey++ }, createElement("p", { key: 0 }, inner)));
      pos = cur;
      continue;
    }

    // 5. Tight Unordered / Ordered / Task List
    const uItem = lead === 0 ? matchUnorderedItem(source, s, lineEnd) : null;
    const oItem = !uItem && lead === 0 ? matchOrderedItem(source, s, lineEnd) : null;
    if (uItem || oItem) {
      const ordered = oItem !== null;
      const orderedStart = oItem ? oItem.start : undefined;
      const marker = uItem ? uItem.marker : 0;
      const items: ReactNode[] = [];
      let cur = pos;
      let itemIndex = 0;

      while (cur < len) {
        const iLine = readLineEnd(cur);
        if (!iLine) return null;
        const [iEnd, iNext] = iLine;
        if (isBlank(source, cur, iEnd)) {
          let peek = iNext;
          while (peek < len) {
            const pLine = readLineEnd(peek);
            if (!pLine) return null;
            if (!isBlank(source, peek, pLine[0])) {
              const pLead = countLeadingSpaces(source, peek, pLine[0]);
              if (pLead >= 2 || source.charCodeAt(peek) === 9) return null;
              if (ordered) {
                if (matchOrderedItem(source, peek + pLead, pLine[0]) !== null) return null;
              } else {
                const nextU = matchUnorderedItem(source, peek + pLead, pLine[0]);
                if (nextU && nextU.marker === marker) return null;
              }
              break;
            }
            peek = pLine[1];
          }
          break;
        }
        if (isThematicBreak(source, cur, iEnd)) return null;
        let contentStart: number;
        if (ordered) {
          const m = matchOrderedItem(source, cur, iEnd);
          if (!m) return null;
          contentStart = m.contentStart;
        } else {
          const m = matchUnorderedItem(source, cur, iEnd);
          if (!m || m.marker !== marker) return null;
          contentStart = m.contentStart;
        }
        let isTask = false;
        let checked = false;
        if (
          contentStart + 3 < iEnd &&
          source.charCodeAt(contentStart) === 91 &&
          source.charCodeAt(contentStart + 2) === 93 &&
          source.charCodeAt(contentStart + 3) === 32
        ) {
          const stateChar = source.charCodeAt(contentStart + 1);
          if (stateChar === 32 || stateChar === 120 || stateChar === 88) {
            isTask = true;
            checked = stateChar !== 32;
            contentStart += 4;
          }
        }
        const [cs, ce] = trimSpaces(source, contentStart, iEnd);
        if (cs >= ce || isBlockStart(source, cs, ce)) return null;
        const inner = parseInline(source, cs, ce, open, true, 0);
        if (inner === BAIL) return null;
        const p = createElement("p", { key: 0 }, inner);
        items.push(
          isTask
            ? createElement(
                "li",
                { key: itemIndex++, "data-task": checked ? "done" : "open" },
                checked ? TASK_CHECK_DONE : TASK_CHECK_OPEN,
                p,
              )
            : createElement("li", { key: itemIndex++ }, p),
        );
        cur = iNext;
      }

      out.push(
        ordered
          ? createElement("ol", { key: blockKey++, start: orderedStart }, items)
          : createElement("ul", { key: blockKey++ }, items),
      );
      pos = cur;
      continue;
    }

    // 6. HTML block -> bail to marked
    if (ch === 60) return null;

    // 7. GFM Table
    if (nextPos < len) {
      const pipePos = source.indexOf("|", s);
      if (pipePos >= 0 && pipePos < lineEnd) {
        const delimLine = readLineEnd(nextPos);
        if (!delimLine) return null;
        const [dEnd, dNext] = delimLine;
        const aligns = parseDelimiterRow(source, nextPos, dEnd);
        if (aligns) {
          const headerCells = splitTableRow(source, s, lineEnd);
          if (!headerCells || headerCells === BAIL || headerCells.length !== aligns.length) return null;
          const ths: ReactNode[] = [];
          for (let at = 0; at < headerCells.length; at += 1) {
            const [cs, ce] = headerCells[at]!;
            const inner = parseInline(source, cs, ce, open, true, 0);
            if (inner === BAIL) return null;
            const align = aligns[at];
            ths.push(createElement("th", align ? { key: at, style: ALIGN_STYLE[align] } : { key: at }, inner));
          }
          const trs: ReactNode[] = [];
          let cur = dNext;
          let rowAt = 0;
          while (cur < len) {
            const rLine = readLineEnd(cur);
            if (!rLine) return null;
            const [rEnd, rNext] = rLine;
            if (isBlank(source, cur, rEnd)) break;
            const rLead = countLeadingSpaces(source, cur, rEnd);
            if (rLead >= 4 || source.charCodeAt(cur) === 9) return null;
            const rs = cur + rLead;
            if (isBlockStart(source, rs, rEnd)) break;
            const rowCells = splitTableRow(source, rs, rEnd);
            if (rowCells === BAIL) return null;
            if (!rowCells) break;
            if (rowCells.length !== aligns.length) return null;
            const tds: ReactNode[] = [];
            for (let at = 0; at < rowCells.length; at += 1) {
              const [cs, ce] = rowCells[at]!;
              const inner = parseInline(source, cs, ce, open, true, 0);
              if (inner === BAIL) return null;
              const align = aligns[at];
              tds.push(createElement("td", align ? { key: at, style: ALIGN_STYLE[align] } : { key: at }, inner));
            }
            trs.push(createElement("tr", { key: rowAt++ }, tds));
            cur = rNext;
          }
          out.push(
            createElement(
              "div",
              { key: blockKey++, className: TABLE_WRAP_PROPS.className },
              createElement(
                "table",
                null,
                createElement("thead", null, createElement("tr", null, ths)),
                createElement("tbody", null, trs),
              ),
            ),
          );
          pos = cur;
          continue;
        }
      }
    }

    // 8. Reference link definition `[label]: url` -> bail to marked.
    if (ch === 91) {
      const colonPos = source.indexOf("]:", s);
      if (colonPos >= 0 && colonPos < lineEnd) return null;
    }

    // 9. Paragraph
    const paraLines: string[] = [];
    let cur = pos;
    while (cur < len) {
      const pLine = readLineEnd(cur);
      if (!pLine) return null;
      const [pEnd, pNext] = pLine;
      if (isBlank(source, cur, pEnd)) break;
      if (source.charCodeAt(cur) === 9) return null;
      const pLead = countLeadingSpaces(source, cur, pEnd);
      if (pLead >= 4) return null;
      const ps = cur + pLead;
      if (paraLines.length > 0) {
        if (isSetextUnderline(source, ps, pEnd)) return null;
        if (isBlockStart(source, ps, pEnd)) break;
        if (pLead > 0) return null;
        const pPipe = source.indexOf("|", ps);
        if (pPipe >= 0 && pPipe < pEnd && pNext < len) {
          const maybeDelim = readLineEnd(pNext);
          if (maybeDelim && parseDelimiterRow(source, pNext, maybeDelim[0])) return null;
        }
      }
      if (pEnd - ps >= 2 && source.charCodeAt(pEnd - 1) === 32 && source.charCodeAt(pEnd - 2) === 32) {
        return null;
      }
      paraLines.push(source.slice(ps, pEnd));
      cur = pNext;
    }
    const paraText = paraLines.length === 1 ? paraLines[0]!.trimEnd() : paraLines.join("\n").trimEnd();
    const inner = parseInline(paraText, 0, paraText.length, open, true, 0);
    if (inner === BAIL) return null;
    out.push(createElement("p", { key: blockKey++ }, inner));
    pos = cur;
  }

  return out;
}
