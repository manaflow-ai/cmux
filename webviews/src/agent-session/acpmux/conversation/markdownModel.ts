import { fenceStep } from "./fenceRule";
import { closesFence, fenceOpening } from "../slashCommands";
import { normalizeMath } from "./mathDelimiters";
import { decorateTimes, mayHaveTime } from "./timeHoverModel";

export type Align = "left" | "center" | "right" | null;

export type MdBlock =
  | { type: "heading"; level: 1 | 2 | 3 | 4 | 5 | 6; text: string }
  | { type: "paragraph"; text: string }
  | { type: "hr" }
  | { type: "blockquote"; children: MdBlock[] }
  | { type: "list"; ordered: boolean; start: number; items: MdListItem[] }
  | { type: "table"; align: Align[]; header: string[]; rows: string[][] }
  /** `open`: the fence has no closing line yet (a streaming or cut reply). */
  | { type: "code"; lang: string; code: string; open?: true }
  | { type: "math"; tex: string }
  /** `[^id]: text`, drawn in the notes under the reply (`Markdown`), not where it is written. */
  | { type: "footnote"; id: string; text: string };

export type MdListItem = { text: string; task?: boolean; checked?: boolean; children: MdBlock[] };

const LIST_RE = /^(\s*)([-*+]|\d+[.)])\s+(.*)$/;
const FENCE_OPEN_RE = /^\s*(`{3,})([^\s`]*)[^`]*$/;
const HEADING_RE = /^(#{1,6})\s+(.*)$/;
const HEADING_START_RE = /^(#{1,6})\s/;
const HR_RE = /^\s*([-*_])(\s*\1){2,}\s*$/;
const QUOTE_STRIP_RE = /^\s*>\s?/;
const FOOTNOTE_CONT_RE = /^\s{2,}\S/;
const DISPLAY_MATH_OPEN_RE = /^\s*\$\$(.*)$/;
const TASK_RE = /^\[( |x|X)\]\s+(.*)$/;
const LEADING_WS = /^\s*/;
const ONLY_WS = /^\s*$/;
const NON_WS = /\S/;
const TRAILING_REF_HASH = /(?:^|[^\s#])#$/;
const NOTE_REF_RE = /\[\^([\w-]+)\](?!:)/g;
const REGEX_CLASS_ID_RE = /^\w-\w$/;
const IMG_EXACT_RE = /^!\[([^\]]*)\]\((.+)\)$/;
const LINK_TEXT_RE = /^\[([^\]]+)\]/;

function firstNonWsIndex(line: string): number {
  const len = line.length;
  if (len === 0) return -1;
  const c0 = line.charCodeAt(0);
  if (c0 > 32 && c0 < 160) return 0;
  for (let i = 0; i < len; i++) {
    const code = line.charCodeAt(i);
    if (code === 32 || code === 9 || code === 11 || code === 12 || code === 13 || code === 10) continue;
    if (code >= 160) return NON_WS.exec(line)?.index ?? -1;
    return i;
  }
  return -1;
}

function trimFast(line: string): string {
  const len = line.length;
  if (len === 0) return line;
  const first = line.charCodeAt(0);
  const last = line.charCodeAt(len - 1);
  if (first > 32 && first < 160 && last > 32 && last < 160) return line;
  return line.trim();
}

function isBacktickFenceCloser(line: string, minTicks: number): boolean {
  const start = firstNonWsIndex(line);
  if (start < 0 || line.charCodeAt(start) !== 96) return false;
  let i = start;
  while (i < line.length && line.charCodeAt(i) === 96) i++;
  if (i - start < minTicks) return false;
  for (; i < line.length; i++) {
    const code = line.charCodeAt(i);
    if (code === 32 || code === 9 || code === 11 || code === 12 || code === 13 || code === 10) continue;
    if (code >= 160) return ONLY_WS.test(line.slice(i));
    return false;
  }
  return true;
}

/// A paragraph's lines, each break kept, except one inside a reference: a line that ends with
/// `repo#` and one that starts with its number are one `repo#N`, so it links and wraps whole.
function joinParagraph(lines: string[]): string {
  if (lines.length === 1) return lines[0]!;
  let text = lines[0]!;
  for (let i = 1; i < lines.length; i++) {
    const line = lines[i]!;
    const first = line.charCodeAt(0);
    if (first >= 48 && first <= 57 && text.charCodeAt(text.length - 1) === 35 && TRAILING_REF_HASH.test(text)) {
      text += line;
    } else {
      text += `\n${line}`;
    }
  }
  return text;
}

type ParsedListLine = { indent: number; ordered: boolean; startNum: number; text: string };

function isAsciiWs(code: number): boolean {
  return code === 32 || (code >= 9 && code <= 13);
}

function parseListLine(line: string): ParsedListLine | null {
  const len = line.length;
  let i = 0;
  let indent = 0;
  while (i < len) {
    const code = line.charCodeAt(i);
    if (code === 32) indent += 1;
    else if (code === 9) indent += 4;
    else if (code >= 10 && code <= 13) indent += 1;
    else if (code >= 160) {
      const m = LIST_RE.exec(line);
      if (!m) return null;
      const marker = m[2]!;
      const ordered = marker.charCodeAt(0) >= 48 && marker.charCodeAt(0) <= 57;
      return { indent: indentOf(line), ordered, startNum: ordered ? parseInt(marker, 10) : 1, text: m[3]! };
    } else break;
    i += 1;
  }
  if (i >= len) return null;
  const ch = line.charCodeAt(i);
  let ordered = false;
  let startNum = 1;
  if (ch === 45 || ch === 42 || ch === 43) {
    i += 1;
  } else if (ch >= 48 && ch <= 57) {
    ordered = true;
    const digitStart = i;
    let value = 0;
    while (i < len) {
      const d = line.charCodeAt(i);
      if (d < 48 || d > 57) break;
      value = value * 10 + (d - 48);
      i += 1;
    }
    if (i === digitStart || i >= len) return null;
    const punct = line.charCodeAt(i);
    if (punct !== 46 && punct !== 41) return null;
    startNum = value;
    i += 1;
  } else {
    return null;
  }
  if (i >= len) return null;
  const wsStart = i;
  while (i < len) {
    const code = line.charCodeAt(i);
    if (isAsciiWs(code)) i += 1;
    else if (code >= 160) {
      const m = LIST_RE.exec(line);
      if (!m) return null;
      const marker = m[2]!;
      const ord = marker.charCodeAt(0) >= 48 && marker.charCodeAt(0) <= 57;
      return { indent: indentOf(line), ordered: ord, startNum: ord ? parseInt(marker, 10) : 1, text: m[3]! };
    } else break;
  }
  if (i === wsStart) return null;
  return { indent, ordered, startNum, text: line.slice(i) };
}

function parseHeadingLine(line: string): { level: 1 | 2 | 3 | 4 | 5 | 6; text: string } | null {
  const len = line.length;
  let level = 0;
  while (level < len && level < 6 && line.charCodeAt(level) === 35) level += 1;
  if (level === 0 || level >= len || line.charCodeAt(level) === 35) return null;
  let pos = level;
  while (pos < len) {
    const code = line.charCodeAt(pos);
    if (isAsciiWs(code)) pos += 1;
    else if (code >= 160) {
      const m = HEADING_RE.exec(line);
      return m ? { level: m[1]!.length as 1 | 2 | 3 | 4 | 5 | 6, text: m[2]! } : null;
    } else break;
  }
  if (pos === level) return null;
  return { level: level as 1 | 2 | 3 | 4 | 5 | 6, text: line.slice(pos) };
}

function isHeadingStart(line: string): boolean {
  const len = line.length;
  let level = 0;
  while (level < len && level < 6 && line.charCodeAt(level) === 35) level += 1;
  if (level === 0 || level >= len) return false;
  const code = line.charCodeAt(level);
  if (isAsciiWs(code)) return true;
  if (code >= 160) return HEADING_START_RE.test(line);
  return false;
}

/// Whether a line starts a list inside a paragraph. A numbered line does so only from 1, as
/// CommonMark and GitHub read it: a reply wrapped as "the cards (cmux#\n29613) and the fix" kept
/// its text, where reading "29613)" as a list's number drew it bold over "and" (Leo 2026-10-31:
/// "What happened with this" / "TEXT????").
function interruptsParagraph(line: string): boolean {
  const parsed = parseListLine(line);
  return parsed !== null && (!parsed.ordered || parsed.startNum === 1);
}

/// A table's delimiter row (`|---|---|`, `| :-- | --: |`, `---|---`).
const TABLE_DELIMITER = /^\s*\|?\s*:?-{2,}:?\s*(\|\s*:?-{2,}:?\s*)*\|?\s*$/;

/// A table row's cells. An escaped pipe (`\|`) is a literal one inside its cell, not a column break.
function tableCells(line: string): string[] {
  if (!line.includes("\\")) {
    let trimmed = line.trim();
    if (trimmed.charCodeAt(0) === 124) trimmed = trimmed.slice(1);
    if (trimmed.length > 0 && trimmed.charCodeAt(trimmed.length - 1) === 124) trimmed = trimmed.slice(0, -1);
    const parts = trimmed.split("|");
    for (let i = 0; i < parts.length; i++) parts[i] = parts[i]!.trim();
    return parts;
  }
  const trimmed = line.trim();
  const startTrim = trimmed.charCodeAt(0) === 124 ? trimmed.slice(1) : trimmed;
  const cells = startTrim.replace(TABLE_TRAIL_PIPE_RE, "").split(TABLE_SPLIT_PIPE_RE);
  for (let i = 0; i < cells.length; i += 1) {
    cells[i] = cells[i]!.replace(TABLE_ESCAPED_PIPE_RE, "|").trim();
  }
  return cells;
}

/// Whether a table starts at `lines[i]`, as GFM reads one: a row holding a `|`, then a delimiter
/// row with as many cells. Such a table also interrupts a paragraph (the paragraph loop below
/// asks the delimiter row for a `|` too, so `a | b` over a lone `---` stays text), so a table
/// written right under a bold line draws as a table, as the height estimate's GFM lexer
/// (model.ts markdownBlocks) already measured it (Leo 2026-11-08: "whoa table broke rendering
/// here?"). A header whose cell count differs from its delimiter row's is text.
function tableStarts(lines: string[], i: number): boolean {
  const delimiter = lines[i + 1];
  return (
    lines[i]!.includes("|") &&
    delimiter !== undefined &&
    TABLE_DELIMITER.test(delimiter) &&
    tableCells(lines[i]!).length === tableCells(delimiter).length
  );
}

/// The deepest nesting of quotes and lists the parser builds. A reply is untrusted, and each level
/// costs stack while it draws (800 list levels overflowed it), so content below this depth draws
/// as the plain text of one paragraph.
export const MAX_NESTING = 32;
const FOOTNOTE_DEF = /^\[\^([\w-]+)\]:\s*(.*)$/;

/** Parse the supported Markdown subset into blocks. */
/// `commonmark`: fences read as CommonMark reads them (slashCommands.ts fenceOpening and closesFence:
/// tildes too, at most three spaces of indent, no backtick in a backtick fence's info string), as a
/// sent prompt's are, so its code is what send reads as code.
const TABLE_TRAIL_PIPE_RE = /(?<!\\)\|$/;
const TABLE_SPLIT_PIPE_RE = /(?<!\\)\|/;
const TABLE_ESCAPED_PIPE_RE = /\\\|/g;
const MD_CRLF_RE = /\r\n?/g;
const MD_WS_CHAR_RE = /\s/;
const MD_TAB_RE = /\t/g;

export function parseMarkdown(src: string, options: { messageAt?: number; commonmark?: boolean } = {}): MdBlock[] {
  const normalized = src.includes("\r") ? src.replace(MD_CRLF_RE, "\n") : src;
  const rawLines = normalized.split("\n");
  const lines = normalized.includes("\\[") ? normalizeMath(rawLines) : rawLines;
  const blocks = parseLines(lines, 0, options.commonmark === true);
  if (options.messageAt !== undefined && mayHaveTime(normalized)) {
    decorateBlocksInPlace(blocks, options.messageAt);
  }
  return blocks;
}

function decorateBlocksInPlace(blocks: MdBlock[], messageAt: number): void {
  for (let i = 0; i < blocks.length; i += 1) {
    const block = blocks[i]!;
    switch (block.type) {
      case "heading":
      case "paragraph":
      case "footnote":
        block.text = decorateTimes(block.text, messageAt);
        break;
      case "blockquote":
        decorateBlocksInPlace(block.children, messageAt);
        break;
      case "list":
        for (let j = 0; j < block.items.length; j += 1) {
          const item = block.items[j]!;
          item.text = decorateTimes(item.text, messageAt);
          if (item.children.length) decorateBlocksInPlace(item.children, messageAt);
        }
        break;
      case "table":
        for (let j = 0; j < block.header.length; j += 1) {
          block.header[j] = decorateTimes(block.header[j]!, messageAt);
        }
        for (let r = 0; r < block.rows.length; r += 1) {
          const row = block.rows[r]!;
          for (let c = 0; c < row.length; c += 1) {
            row[c] = decorateTimes(row[c]!, messageAt);
          }
        }
        break;
      case "code":
      case "math":
      case "hr":
        break;
    }
  }
}

/// `depth`: how many quotes and lists hold these lines (MAX_NESTING).
function parseLines(lines: string[], depth = 0, commonmark = false): MdBlock[] {
  const out: MdBlock[] = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i]!;
    const first = firstNonWsIndex(line);
    if (first < 0) {
      i++;
      continue;
    }
    const ch = line.charCodeAt(first);
    const opening = commonmark && (ch === 96 || ch === 126) ? fenceOpening(line) : undefined;
    if (opening) {
      const body: string[] = [];
      i++;
      while (i < lines.length && !closesFence(lines[i]!, opening.mark)) body.push(lines[i++]!);
      const open = i >= lines.length;
      i++;
      const trimmedInfo = opening.info.trim();
      const ws = trimmedInfo.search(MD_WS_CHAR_RE);
      out.push({
        type: "code",
        lang: (ws < 0 ? trimmedInfo : trimmedInfo.slice(0, ws)) || "text",
        code: body.join("\n"),
        ...(open ? { open: true as const } : {}),
      });
      continue;
    }
    // A fence is three or more backticks and closes on a line of at least as many (a reply that
    // quotes Markdown opens with four to show its own three).
    const fence = !commonmark && ch === 96 ? FENCE_OPEN_RE.exec(line) : null;
    if (fence) {
      const body: string[] = [];
      const minTicks = fence[1]!.length;
      i++;
      while (i < lines.length && !isBacktickFenceCloser(lines[i]!, minTicks)) body.push(lines[i++]!);
      const open = i >= lines.length;
      i++;
      out.push({
        type: "code",
        lang: fence[2] || "text",
        code: body.join("\n"),
        ...(open ? { open: true as const } : {}),
      });
      continue;
    }
    const display = ch === 36 && line.charCodeAt(first + 1) === 36 ? displayMath(lines, i) : null;
    if (display) {
      out.push({ type: "math", tex: display.tex });
      i = display.next;
      continue;
    }
    const note = first === 0 && ch === 91 && line.charCodeAt(1) === 94 ? FOOTNOTE_DEF.exec(line) : null;
    if (note) {
      // Lines indented under the definition continue it.
      const text = [note[2]!];
      i++;
      while (i < lines.length && FOOTNOTE_CONT_RE.test(lines[i]!)) text.push(lines[i++]!.trim());
      out.push({ type: "footnote", id: note[1]!, text: text.join(" ").trim() });
      continue;
    }
    const h = first === 0 && ch === 35 ? parseHeadingLine(line) : null;
    if (h) {
      out.push({ type: "heading", level: h.level, text: h.text });
      i++;
      continue;
    }
    if ((ch === 45 || ch === 42 || ch === 95) && HR_RE.test(line)) {
      out.push({ type: "hr" });
      i++;
      continue;
    }
    if (ch === 62) {
      const body: string[] = [];
      while (i < lines.length) {
        const quoteLine = lines[i]!;
        const qFirst = firstNonWsIndex(quoteLine);
        if (qFirst < 0 || quoteLine.charCodeAt(qFirst) !== 62) break;
        body.push(quoteLine.replace(QUOTE_STRIP_RE, ""));
        i++;
      }
      out.push({ type: "blockquote", children: nested(body, depth + 1, commonmark) });
      continue;
    }
    if (tableStarts(lines, i)) {
      const header = tableCells(line);
      const align = tableCells(lines[i + 1]!).map<Align>((c) =>
        c.startsWith(":") && c.endsWith(":") ? "center" : c.endsWith(":") ? "right" : c.startsWith(":") ? "left" : null,
      );
      i += 2;
      const rows: string[][] = [];
      while (i < lines.length && lines[i]!.includes("|") && firstNonWsIndex(lines[i]!) >= 0) {
        rows.push(tableCells(lines[i++]!));
      }
      out.push({ type: "table", align, header, rows });
      continue;
    }
    if (ch === 45 || ch === 42 || ch === 43 || (ch >= 48 && ch <= 57)) {
      const firstList = parseListLine(line);
      if (firstList) {
        const [block, next] = parseList(lines, i, depth, commonmark, firstList);
        out.push(block);
        i = next;
        continue;
      }
    }
    // The first line is the paragraph's even when it opens like a block that did not parse
    // (a lone `$$`, a half-streamed fence), so the parser always advances.
    const firstPara = trimFast(lines[i++]!);
    let para: string[] | null = null;
    while (i < lines.length) {
      const nextLine = lines[i]!;
      const nFirst = firstNonWsIndex(nextLine);
      if (nFirst < 0) break;
      const nch = nextLine.charCodeAt(nFirst);
      if (nFirst === 0 && nch === 35 && isHeadingStart(nextLine)) break;
      if (nFirst === 0 && nch === 91 && nextLine.charCodeAt(1) === 94 && FOOTNOTE_DEF.test(nextLine)) break;
      if (
        commonmark
          ? (nch === 96 || nch === 126) && Boolean(fenceOpening(nextLine))
          : nch === 96 && fenceStep(0, nextLine) !== 0
      )
        break;
      if (nch === 36 && nextLine.charCodeAt(nFirst + 1) === 36) break;
      if (nch === 62) break;
      if ((nch === 45 || nch === 42 || nch === 43 || (nch >= 48 && nch <= 57)) && interruptsParagraph(nextLine)) break;
      if (lines[i + 1]?.includes("|") && tableStarts(lines, i)) break;
      if (para === null) para = [firstPara];
      para.push(trimFast(nextLine));
      i++;
    }
    out.push({ type: "paragraph", text: para === null ? firstPara : joinParagraph(para) });
  }
  return out;
}

/// A display equation starting at `lines[start]`: `$$…$$` on one line, or `$$` opening a block
/// whose last line ends with `$$` (`\[ … \]` was rewritten to these by normalizeMath). A line
/// with more text after its closing `$$` is a paragraph (the equation draws inline), and an
/// opener that never closes is too.
function displayMath(lines: string[], start: number): { tex: string; next: number } | null {
  const open = DISPLAY_MATH_OPEN_RE.exec(lines[start]!);
  if (!open) return null;
  const rest = open[1]!;
  const closeIndex = rest.indexOf("$$");
  if (closeIndex >= 0) {
    if (rest.slice(closeIndex + 2).trim() || !rest.slice(0, closeIndex).trim()) return null;
    return { tex: rest.slice(0, closeIndex).trim(), next: start + 1 };
  }
  const body = [rest];
  for (let j = start + 1; j < lines.length; j++) {
    const line = lines[j]!;
    const close = line.indexOf("$$");
    if (close < 0) {
      body.push(line);
      continue;
    }
    if (line.slice(close + 2).trim()) return null;
    body.push(line.slice(0, close));
    const tex = body.join("\n").trim();
    return tex ? { tex, next: j + 1 } : null;
  }
  return null;
}

function indentOf(l: string): number {
  if (l.length === 0) return 0;
  const c0 = l.charCodeAt(0);
  if (c0 > 32 && c0 < 160) return 0;
  let indent = 0;
  for (let i = 0; i < l.length; i++) {
    const code = l.charCodeAt(i);
    if (code === 32) indent += 1;
    else if (code === 9) indent += 4;
    else if (code === 11 || code === 12 || code === 13 || code === 10) indent += 1;
    else if (code >= 160) return l.match(LEADING_WS)![0].replace(MD_TAB_RE, "    ").length;
    else break;
  }
  return indent;
}

/// The blocks of lines nested `depth` levels down, or their text as one paragraph at the cap.
function nested(lines: string[], depth: number, commonmark = false): MdBlock[] {
  if (depth < MAX_NESTING) return parseLines(lines, depth, commonmark);
  const text = lines
    .map((line) => line.trim())
    .filter(Boolean)
    .join("\n");
  return text ? [{ type: "paragraph", text }] : [];
}

function parseList(
  lines: string[],
  start: number,
  depth: number,
  commonmark = false,
  firstParsed?: ParsedListLine,
): [MdBlock, number] {
  const first = firstParsed ?? parseListLine(lines[start]!)!;
  const base = first.indent;
  const ordered = first.ordered;
  const items: MdListItem[] = [];
  let i = start;
  let pending: ParsedListLine | null = first;
  while (i < lines.length) {
    let m = pending;
    pending = null;
    if (!m) {
      const l = lines[i]!;
      if (firstNonWsIndex(l) < 0) {
        // A blank line ends the list unless the next line continues it.
        const n = lines[i + 1];
        if (n) {
          const nextParsed = parseListLine(n);
          if (nextParsed && nextParsed.indent >= base) {
            i++;
            pending = nextParsed;
            continue;
          }
        }
        break;
      }
      m = parseListLine(l);
    }
    if (m && m.indent === base && m.ordered === ordered) {
      const text = m.text;
      const task = text.charCodeAt(0) === 91 ? TASK_RE.exec(text) : null;
      const item: MdListItem = task
        ? { text: task[2]!, task: true, checked: task[1] !== " ", children: [] }
        : { text, children: [] };
      i++;
      // Nested content: lines indented deeper than the marker, keeping blank lines when the next
      // non-blank line is still indented under this item (e.g. spaced sub-bullets or fenced code).
      let inner: string[] | null = null;
      while (i < lines.length) {
        const cur = lines[i]!;
        if (base === 0 && cur.length > 0) {
          const c0 = cur.charCodeAt(0);
          if (c0 > 32 && c0 < 160) break;
        }
        if (firstNonWsIndex(cur) >= 0) {
          if (indentOf(cur) > base) {
            (inner ??= []).push(cur);
            i++;
            continue;
          }
          break;
        }
        let next = i + 1;
        while (next < lines.length && firstNonWsIndex(lines[next]!) < 0) next++;
        if (next < lines.length && indentOf(lines[next]!) > base) {
          inner ??= [];
          while (i < next) inner.push(lines[i++]!);
          continue;
        }
        break;
      }
      if (inner !== null) {
        let strip = Infinity;
        for (let k = 0; k < inner.length; k += 1) {
          if (firstNonWsIndex(inner[k]!) >= 0) {
            const ind = indentOf(inner[k]!);
            if (ind < strip) strip = ind;
          }
        }
        const stripped: string[] = [];
        for (let k = 0; k < inner.length; k += 1) {
          const row = inner[k]!;
          stripped.push(firstNonWsIndex(row) >= 0 ? row.slice(strip) : "");
        }
        item.children = nested(stripped, depth + 1, commonmark);
      }
      items.push(item);
      continue;
    }
    break;
  }
  return [{ type: "list", ordered, start: first.startNum, items }, i];
}

/// Footnotes are numbered in the order the reply first refers to them, so a number never
/// changes as the reply streams (a note's definition usually arrives last). Code is skipped, and
/// so is a label shaped like a regex class (`[^a-z]`), which prose writes outside code too.
export function footnoteOrder(source: string): string[] {
  // A reference needs "[" and "^"; the scan below only deletes text, so without both there is none.
  // A streaming reply runs this on every reveal frame, and most replies have no footnote.
  if (!source.includes("^") || !source.includes("[")) return [];
  return noteIds(source.replace(FENCED, "").replace(CODE_SPANS, ""), []);
}

const FENCED = /^\s*```[\s\S]*?(?:^\s*```|(?![\s\S]))/gm;
const CODE_SPANS = /(`+)[^`]*?\1/g;
const FENCE_LINE = /^\s*```/gm;

function noteIds(prose: string, ids: string[]): string[] {
  const seen = ids.length > 0 ? new Set(ids) : new Set<string>();
  NOTE_REF_RE.lastIndex = 0;
  for (let match = NOTE_REF_RE.exec(prose); match; match = NOTE_REF_RE.exec(prose)) {
    const id = match[1]!;
    if (!REGEX_CLASS_ID_RE.test(id) && !seen.has(id)) {
      seen.add(id);
      ids.push(id);
    }
  }
  return ids;
}

/// `footnoteOrder` of a piece of a reply that ends at a line start, and whether the piece is sealed:
/// every fence and code span it opens closes inside it, so `footnoteOrder(piece + rest)` is its ids
/// followed by those of `rest` (replyScan.ts reads a streaming reply's closed blocks once this way).
/// A piece that is not sealed reads again with the text after it.
export function footnotePiece(piece: string): { ids: string[]; sealed: boolean } {
  if (!piece.includes("`")) return { ids: footnoteOrder(piece), sealed: true };
  // An even count of fence lines pairs each opener with a closer inside the piece; then only a
  // backtick left over after the code spans could pair with one after it.
  FENCE_LINE.lastIndex = 0;
  let oddFences = false;
  while (FENCE_LINE.exec(piece) !== null) oddFences = !oddFences;
  if (oddFences) return { ids: [], sealed: false };
  const prose = piece.replace(FENCED, "").replace(CODE_SPANS, "");
  if (prose.includes("`")) return { ids: [], sealed: false };
  return { ids: piece.includes("^") && piece.includes("[") ? noteIds(prose, []) : [], sealed: true };
}

/// An image's source the pane can show: a data URL of a raster or SVG image. The pane's CSP
/// loads no other image, so a web image draws as a link to it.
export const INLINE_IMAGE = /^data:image\/(?:png|jpe?g|gif|webp|svg\+xml);/i;
/// The longest data URL an image draws from (2 MB of text); a longer one draws as its name only,
/// so a reply cannot make the pane decode and hold an arbitrarily large image.
export const MAX_DATA_URL_LENGTH = 2_000_000;
/// What an over-long data URL is replaced with before the inline parser sees it (`capDataUrls`).
export const OVERSIZED_DATA_URL = "data:image/x-cmux-oversized;";
/// A long data URL's short stand-in for the inline parser, `<prefix><index in dataRefs>`: the
/// inline pattern does not match a target of megabytes, so such an image drew as its source.
export const DATA_REF = "data:image/x-cmux-ref;";
const DATA_REF_FROM = 4096;
/// The data URL text one reply may draw in all (8 MB); images after it draw as their name.
export const MAX_REPLY_DATA_URLS = 8_000_000;

/// The data URL image targets of `source` past the reply's budget, in reading order. Each image
/// over MAX_DATA_URL_LENGTH draws as its name anyway and does not count.
export function dataUrlsOverBudget(source: string): Set<string> {
  const over = new Set<string>();
  if (source.length <= MAX_REPLY_DATA_URLS) return over;
  let total = 0;
  for (let at = source.indexOf("](data:image/"); at >= 0; at = source.indexOf("](data:image/", at + 2)) {
    URL_END.lastIndex = at + 2;
    const end = URL_END.exec(source)?.index ?? source.length;
    const url = source.slice(at + 2, end);
    if (url.length > MAX_DATA_URL_LENGTH) continue;
    total += url.length;
    if (total > MAX_REPLY_DATA_URLS) over.add(url);
  }
  return over;
}
const URL_END = /[\s()]/g;

/// `text` with every link or image target that is a data URL over MAX_DATA_URL_LENGTH replaced by
/// OVERSIZED_DATA_URL, in one linear scan. The inline pattern does not match such a long target
/// (it would draw the whole URL as text), and the pane never decodes it.
export function capDataUrls(text: string, refs: string[]): string {
  if (text.length <= DATA_REF_FROM) return text;
  let out = "";
  let from = 0;
  for (let at = text.indexOf("](data:"); at >= 0; at = text.indexOf("](data:", from)) {
    const start = at + 2;
    URL_END.lastIndex = start;
    const end = URL_END.exec(text)?.index ?? text.length;
    const url = text.slice(start, end);
    const short =
      url.length > MAX_DATA_URL_LENGTH
        ? OVERSIZED_DATA_URL
        : url.length > DATA_REF_FROM
          ? `${DATA_REF}${refs.push(url) - 1}`
          : url;
    out += text.slice(from, start) + short;
    from = end;
  }
  return out + text.slice(from);
}

/**
 * A link is marked with its site: GitHub mark, the arXiv favicon (a citation), a file
 * glyph for a local path (`/Users/…/README.md`, `file://…`), or a globe.
 */
export function linkKind(href: string): "github" | "citation" | "file" | "web" {
  if ((href.startsWith("/") && !href.startsWith("//")) || href.startsWith("file:")) return "file";
  if (/github\.com/.test(href)) return "github";
  if (/arxiv\.org/.test(href)) return "citation";
  return "web";
}

// Groups: code, bold, strikethrough, italic, image or link, line break, `$$…$$` inside a
// paragraph (not prose, words and punctuation, beside a space, so the shell's "echo $$ and $$"
// and "echo $$ prints the shell's PID, and echo $$" stay text while
// "$$ E = mc^2 $$" typesets), `$…$` (Pandoc's rule: no space, `(` or `{` after the opener, no
// space before or letter/digit after the closer, so "$PATH and $HOME" and
// `$(cmd)` stay text; no backtick inside, so "$5 or `$PATH`" does too), explicit `\(…\)`, a backslash escape (`\$`, `\*`) that
// draws its character, and a footnote reference (`[^id]`).
export const INLINE_RE =
  /(`[^`]+`)|(\*\*(?!\s)(?:[^*\\]|\\.|\*(?!\*))+?(?:\*(?=\*\*))?\*\*)|(~~(?!\s)(?:[^~\\]|\\.|~(?!~))+?(?<!\s)~~)|((?<![\w*])\*(?![*\s])(?:[^*\\]|\\.|\*\*(?!\s)(?:[^*\\]|\\.)+?\*\*)+?(?<!\s)\*(?![\w*])|(?<![\w_])_(?![_\s])(?:[^_\\]|\\.)+?(?<!\s)_(?![\w_]))|(!\[[^\]]*\]\((?:[^()\s]|\([^()\s]*\))+\)|\[[^\]]+\]\((?:[^()\s]|\([^()\s]*\))+\))|(\n|<[bB][rR]\s*\/?>)|(\$\$(?!\s[A-Za-z\s'’,.;:!?"()-]*\$\$|[A-Za-z\s'’,.;:!?"()-]*\s\$\$)[^$\n]+?\$\$)|(?<![\\$])(\$(?![({])(?=[^\s$])(?:\\.|[^$\\\n`])*?[^\s\\`$]\$(?![A-Za-z0-9])|\\\(.+?\\\))|(\\[\\`*_{}[\]()#+\-.!$|~<>])|(\[\^[\w-]+\](?!:))/g;

/// The data URL images `renderInline(source)` draws, in order: the same pattern, the same
/// recursion into bold, italic, strikethrough and link text (so code never counts), the same
/// stand-ins for long data URLs, and none of the reply's images past its budget (`overBudget`).
export function inlineImages(
  source: string,
  overBudget: ReadonlySet<string> = new Set(),
  outerRefs: string[] = [],
): { src: string; alt: string }[] {
  if (!source.includes("![")) return [];
  const found: string[] = [];
  const text = capDataUrls(source, found);
  const refs = found.length ? found : outerRefs;
  const out: { src: string; alt: string }[] = [];
  const inner = (part: string) => inlineImages(part, overBudget, refs);
  for (const m of text.matchAll(INLINE_RE)) {
    const t = m[0];
    if (m[2] || m[3]) out.push(...inner(t.slice(2, -2)));
    else if (m[4]) out.push(...inner(t.slice(1, -1)));
    else if (m[5]?.startsWith("!")) {
      const [, alt = "", written = ""] = IMG_EXACT_RE.exec(t) ?? [];
      const src = written.startsWith(DATA_REF) ? (refs[Number(written.slice(DATA_REF.length))] ?? "") : written;
      if (INLINE_IMAGE.test(src) && src.length <= MAX_DATA_URL_LENGTH && !overBudget.has(src)) out.push({ src, alt });
    } else if (m[5]) out.push(...inner(LINK_TEXT_RE.exec(t)?.[1] ?? ""));
  }
  return out;
}
