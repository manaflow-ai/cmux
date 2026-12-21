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

import { fenceStep } from "./fenceRule";

/// Complete dollar candidates and explicit math on one line. This mask deliberately includes
/// candidates the renderer rejects (such as `$x$word`): rejected math must remain literal while
/// streaming rather than be mistaken for an unfinished equation.
const INLINE_MATH =
  /`[^`]*`|\\[\\$]|\$\$[^$\n]+?\$\$|(?<![\\$])\$(?=[^\s$])(?:\\.|[^$\\\n`])*?[^\s\\`]\$(?!\d)|\\\(.+?\\\)/g;
/// An opener with no closer yet: `$$`, `\(`, `$` before something that is not a digit or
/// space (`$5` is a price), or a backslash at the very end (`\(`, `\[` or `\$` arriving).
const OPEN_MATH = /\$\$|\\\(|(?<!\\)\$(?![({])(?=[^\s\d$]|$)|\\$/;

/// The index of the line that opens a display equation not yet closed (-1 when none), and
/// whether the last line closes one (it is the equation's, not inline math).
const DISPLAY_DOLLARS_OPEN = /^\s*\$\$(.*)$/;
const DISPLAY_DOLLARS_CLOSE = /\$\$/;
const DISPLAY_BRACKET_OPEN = /^\s*\\\[/;
const DISPLAY_BRACKET_CLOSE = /\\\]\s*$/;
const ITALIC_MASK_RE = /`[^`]*`|\\.|\*\*/g;
const ITALIC_LINK_RE = /\[[^\]]*\]\([^)]*\)/g;
const PARTIAL_BR_MASK_RE = /`[^`]*`|\\./g;
const PARTIAL_OPEN_TICKS_RE = /^\s*`+[^`]*$/;
const PIPE_ROW_RE = /^\s*\|/;
const SEP_ROW_RE = /^\s*\|?\s*:?-/;
const SEP_DASH_PIPE_RE = /-\s*\|/;
const OPEN_LINK_RE = /^\[[^\]]*(?:\](?:\([^)]*)?)?$/;
const TRAILING_BOLD_RE = /\*{1,2}\s*$/;
const TRAILING_TICK_RE = /`\s*$/;
const TRAILING_EMPHASIS_RE = /(?<![*_\\])[*_]$/;
const NON_WS_RE = /\S/;

function isPartialFenceClose(line: string, fence: number): boolean {
  let i = 0;
  const len = line.length;
  while (i < len) {
    const c = line.charCodeAt(i);
    if (c === 32 || c === 9 || c === 11 || c === 12 || c === 13 || c === 10) {
      i += 1;
      continue;
    }
    if (c >= 160) {
      const m = NON_WS_RE.exec(line.slice(i));
      if (!m) return true;
      i += m.index;
      break;
    }
    break;
  }
  if (i === len) return true;
  if (line.charCodeAt(i) !== 96) return false;
  const start = i;
  while (i < len && line.charCodeAt(i) === 96) i += 1;
  if (i - start > fence) return false;
  return line.indexOf("`", i) < 0;
}

function hasOddDoubleStars(value: string): boolean {
  let count = 0;
  let from = 0;
  while (true) {
    const at = value.indexOf("**", from);
    if (at < 0) return (count & 1) === 1;
    count += 1;
    from = at + 2;
  }
}

function hasOddBackticks(value: string): boolean {
  let count = 0;
  for (let i = 0; i < value.length; i += 1) {
    if (value.charCodeAt(i) === 96) count += 1;
  }
  return (count & 1) === 1;
}

function openDisplay(lines: string[]): { open: number; closesLast: boolean } {
  let fence = 0;
  let open = -1;
  let closer: RegExp = DISPLAY_DOLLARS_CLOSE;
  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index]!;
    if (open >= 0) {
      if (closer.test(line)) {
        open = -1;
        if (index === lines.length - 1) return { open, closesLast: true };
      }
      continue;
    }
    fence = fenceStep(fence, line);
    if (fence) continue;
    if (line.indexOf("$$") >= 0) {
      const dollars = DISPLAY_DOLLARS_OPEN.exec(line);
      if (dollars && !dollars[1]!.includes("$$")) {
        open = index;
        closer = DISPLAY_DOLLARS_CLOSE;
        continue;
      }
    }
    if (line.indexOf("\\[") >= 0 && DISPLAY_BRACKET_OPEN.test(line) && !DISPLAY_BRACKET_CLOSE.test(line)) {
      open = index;
      closer = DISPLAY_BRACKET_CLOSE;
    }
  }
  return { open, closesLast: false };
}

/// A last line that is still only a block marker: a list marker (`-`, `*`, `+`, `1.`, or digits
/// that may become one), a heading's `#`s, or a rule's `-`, `*`, `_` (also `- **` opening an item).
/// What it opens is known only from the next character that is not one of them.
const MARKER_LINE = /^\s*(?:[-*+]|\d{1,9}[.)]?|#{1,6})\s*$|^\s*[-*_][-*_\s]*$/;
/// A thematic break (Markdown.tsx), whose stars are not a bold or italic run.
const RULE_LINE = /^\s*([-*_])(\s*\1){2,}\s*$/gm;
/// Complete emphasis on a line, as Markdown.tsx's INLINE_RE matches it, and an opener with no
/// closer yet. An opener is closed for now only after a space, `(` or a quote, stricter than
/// INLINE_RE's "not after a word": `src/*.ts` and `/_next` open nothing that will close.
const ITALIC = {
  "*": { whole: /(?<![\w*])\*[^*\s][^*]*\*(?![\w*])/g, open: /(?<=^|[\s(["'])\*(?=[^*\s])[^*]*$/ },
  _: { whole: /(?<![\w_])_[^_\s][^_]*_(?![\w_])/g, open: /(?<=^|[\s(["'])_(?=[^_\s])[^_]*$/ },
} as const;

/// `line` with an italic run still open closed for now (`*maybe` -> `*maybe*`), so `2*3`,
/// `snake_case` and `file_name` never are.
function closedItalic(line: string): string {
  if (line.indexOf("*") < 0 && line.indexOf("_") < 0) return line;
  let masked = line;
  if (masked.indexOf("`") >= 0 || masked.indexOf("\\") >= 0 || masked.indexOf("**") >= 0) {
    masked = masked.replace(ITALIC_MASK_RE, (match) => " ".repeat(match.length));
  }
  if (masked.indexOf("[") >= 0 && masked.indexOf("](") >= 0) {
    masked = masked.replace(ITALIC_LINK_RE, (match) => " ".repeat(match.length));
  }
  if (masked.indexOf("*") >= 0) {
    const rest = masked.replace(ITALIC["*"].whole, (match) => " ".repeat(match.length));
    if (ITALIC["*"].open.test(rest)) return `${line}*`;
  }
  if (masked.indexOf("_") >= 0) {
    const rest = masked.replace(ITALIC["_"].whole, (match) => " ".repeat(match.length));
    if (ITALIC["_"].open.test(rest)) return `${line}_`;
  }
  return line;
}

/// `line` up to an inline equation that has not closed yet.
function closedMath(line: string): string {
  if (line.indexOf("$") < 0 && line.indexOf("\\") < 0) return line;
  const masked = line.replace(INLINE_MATH, (match) => " ".repeat(match.length));
  const open = masked.search(OPEN_MATH);
  return open < 0 ? line : line.slice(0, open);
}

/// Holds back a half-typed `<br>` / `<br/>` / `<br />` tag at the end of a streaming line
/// (outside backtick code spans and escapes) so `<br` never flashes before turning into a break.
const PARTIAL_BR = /<[bB](?:[rR](?:\s*\/?)?)?$/;
function holdPartialBreak(line: string): string {
  if (line.indexOf("<") < 0) return line;
  const masked =
    line.indexOf("`") >= 0 || line.indexOf("\\") >= 0
      ? line.replace(PARTIAL_BR_MASK_RE, (match) => " ".repeat(match.length))
      : line;
  if (masked.indexOf("`") >= 0) return line;
  const match = PARTIAL_BR.exec(masked);
  return match ? line.slice(0, match.index) : line;
}

export function safeTail(tail: string): string {
  const rawLines = tail.split("\n");
  const hasDisplayMarker = tail.indexOf("$$") >= 0 || tail.indexOf("\\[") >= 0;
  const display = hasDisplayMarker ? openDisplay(rawLines) : { open: -1, closesLast: false };
  const lines = display.open >= 0 ? rawLines.slice(0, display.open).concat("") : rawLines;
  let fence = 0;
  if (tail.indexOf("```") >= 0) {
    for (let index = 0; index < lines.length - 1; index += 1) fence = fenceStep(fence, lines[index]!);
  }
  let last = lines[lines.length - 1] ?? "";
  if (fence > 0 && isPartialFenceClose(last, fence)) {
    // In a fence, a closer still being typed (or the indent before one) is held with the newline
    // before it: the open card draws the lines the closed one will, so it never shrinks a line.
    // A code line that starts with a backtick (a shell or Markdown sample) and has no second one
    // yet holds the same way until its line ends.
    lines.pop();
    last = lines[lines.length - 1]!;
  } else if (last.indexOf("`") >= 0 && PARTIAL_OPEN_TICKS_RE.test(last)) {
    last = "";
  } else if (fence === 0) {
    if (!display.closesLast) last = closedMath(last);
    if (last && MARKER_LINE.test(last)) last = "";
    if (last.indexOf("|") >= 0 && PIPE_ROW_RE.test(last)) last = "";
    const header = lines.length - 2;
    const isRow = (line: string | undefined) => line !== undefined && line.indexOf("|") >= 0 && PIPE_ROW_RE.test(line);
    if (header >= 0 && isRow(lines[header]) && !isRow(lines[header - 1])) lines[header] = "";
    else if (header > 0 && SEP_ROW_RE.test(lines[header]!) && isRow(lines[header - 1])) {
      // A separator row still being typed holds its header back too.
      if (!SEP_DASH_PIPE_RE.test(lines[header]!)) lines[header] = lines[header - 1] = "";
    }
    // A `[` is held only while it can still become a link (or an image): `[text`, `[text]` at
    // the end, `[text](url` before its `)`. `[^1] more` and `[x] text` can no longer.
    const open = last.lastIndexOf("[");
    if (open >= 0 && OPEN_LINK_RE.test(last.slice(open)))
      last = last.slice(0, open > 0 && last.charCodeAt(open - 1) === 33 ? open - 1 : open);
    last = holdPartialBreak(last);
  }
  lines[lines.length - 1] = last;
  let text = lines.length === 1 ? last : lines.join("\n");
  if (fence > 0) return text;
  const paragraph = (value: string) => {
    const seg = value.slice(value.lastIndexOf("\n\n") + 1);
    return seg.indexOf("-") >= 0 || seg.indexOf("*") >= 0 || seg.indexOf("_") >= 0 ? seg.replace(RULE_LINE, "") : seg;
  };
  let para: string | undefined;
  if (text.indexOf("**") >= 0) {
    para = paragraph(text);
    if (hasOddDoubleStars(para)) {
      const stripped = text.replace(TRAILING_BOLD_RE, "");
      text = hasOddDoubleStars(paragraph(stripped)) ? `${stripped}**` : stripped;
      para = undefined;
    }
  }
  if (text.indexOf("`") >= 0) {
    const p = para ?? paragraph(text);
    if (hasOddBackticks(p)) {
      const stripped = text.replace(TRAILING_TICK_RE, "");
      text = hasOddBackticks(paragraph(stripped)) ? `${stripped}\`` : stripped;
    }
  }
  // A lone `*` or `_` at the very end opens bold, italic or a word (`2*3`, `snake_case`): its next
  // character tells which.
  const lastChar = text.charCodeAt(text.length - 1);
  if (lastChar === 42 || lastChar === 95) text = text.replace(TRAILING_EMPHASIS_RE, "");
  const end = text.lastIndexOf("\n") + 1;
  return text.slice(0, end) + closedItalic(text.slice(end));
}
