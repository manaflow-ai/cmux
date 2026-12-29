// A reply's Markdown table as the clipboard carries it (TableBlock.tsx Copy): the Markdown for a
// chat or an editor, TSV and an HTML table so Sheets, Numbers, Notes and Docs paste real cells.
import type { Align } from "./markdownModel";
import { inlinePlainText } from "./messageMenu";

export type Table = { align: Align[]; header: string[]; rows: string[][] };

/// The table's columns: its header's, or a longer row's.
const WS_RUN_RE = /\s+/g;
const PIPE_RE = /\|/g;
const INLINE_WS_RE = /[ \t\r\f\v]+/g;

function columnCount(table: Table): number {
  let max = table.header.length;
  for (let i = 0; i < table.rows.length; i += 1) {
    const len = table.rows[i]!.length;
    if (len > max) max = len;
  }
  return max;
}

function hasNonWhitespace(text: string): boolean {
  const len = text.length;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    if (c > 32 && c < 127) return true;
    if (c >= 128) return text.trim().length > 0;
  }
  return false;
}

/// Whether the header has words; an all-blank one draws as no header row and pastes as none.
export function hasHeader(table: Table): boolean {
  const header = table.header;
  for (let i = 0; i < header.length; i += 1) {
    if (hasNonWhitespace(header[i]!)) return true;
  }
  return false;
}

function isCleanSingleSpacedAscii(text: string): boolean {
  const len = text.length;
  if (len === 0) return true;
  const first = text.charCodeAt(0);
  if (first <= 32 || first >= 128) return false;
  const last = text.charCodeAt(len - 1);
  if (last <= 32 || last >= 128) return false;
  let prevSpace = false;
  for (let i = 1; i < len - 1; i += 1) {
    const c = text.charCodeAt(i);
    if (c === 32) {
      if (prevSpace) return false;
      prevSpace = true;
    } else if (c < 32 || c >= 128) {
      return false;
    } else {
      prevSpace = false;
    }
  }
  return true;
}

/// A cell's words without its inline syntax, on one line.
function cellText(cell: string): string {
  if (cell.length === 0) return "";
  const plain = inlinePlainText(cell);
  if (isCleanSingleSpacedAscii(plain)) return plain;
  return plain.replace(WS_RUN_RE, " ").trim();
}

function markdownLine(cells: string[], count: number): string {
  if (count === 0) return "|  |";
  // A pipe in a cell is written escaped again, or the copied table would grow a column.
  let out = "| ";
  const len = cells.length;
  for (let i = 0; i < count; i += 1) {
    if (i > 0) out += " | ";
    const cell = i < len ? cells[i]! : "";
    if (cell.length > 0) {
      out += cell.indexOf("|") === -1 ? cell : cell.replace(PIPE_RE, "\\|");
    }
  }
  return `${out} |`;
}

export function tableMarkdown(table: Table): string {
  const count = columnCount(table);
  let rule = "| ";
  for (let i = 0; i < count; i += 1) {
    if (i > 0) rule += " | ";
    const align = table.align[i];
    rule += align === "center" ? ":---:" : align === "right" ? "---:" : align === "left" ? ":---" : "---";
  }
  rule += " |";
  let out = `${markdownLine(table.header, count)}\n${rule}`;
  const rows = table.rows;
  for (let i = 0; i < rows.length; i += 1) {
    out += `\n${markdownLine(rows[i]!, count)}`;
  }
  return out;
}

function tsvLine(cells: string[], count: number): string {
  if (count === 0) return "";
  const len = cells.length;
  let out = cellText(0 < len ? cells[0]! : "");
  for (let i = 1; i < count; i += 1) {
    out += `\t${cellText(i < len ? cells[i]! : "")}`;
  }
  return out;
}

export function tableTsv(table: Table): string {
  const count = columnCount(table);
  const withHeader = hasHeader(table);
  const rows = table.rows;
  let out = "";
  let first = true;
  if (withHeader) {
    out = tsvLine(table.header, count);
    first = false;
  }
  for (let i = 0; i < rows.length; i += 1) {
    const line = tsvLine(rows[i]!, count);
    if (first) {
      out = line;
      first = false;
    } else {
      out += `\n${line}`;
    }
  }
  return out;
}

function escapeHtml(text: string): string {
  const len = text.length;
  let out = "";
  let last = 0;
  for (let i = 0; i < len; i += 1) {
    const c = text.charCodeAt(i);
    let rep: string;
    if (c === 38) rep = "&amp;";
    else if (c === 60) rep = "&lt;";
    else if (c === 62) rep = "&gt;";
    else if (c === 34) rep = "&quot;";
    else continue;
    if (last < i) out += text.slice(last, i);
    out += rep;
    last = i + 1;
  }
  if (last === 0) return text;
  if (last < len) out += text.slice(last);
  return out;
}

function cleanHtmlLine(line: string): string {
  if (isCleanSingleSpacedAscii(line)) return escapeHtml(line);
  return escapeHtml(line.replace(INLINE_WS_RE, " ").trim());
}

/// A cell's plain text with `<br>` line breaks preserved as HTML `<br>` elements.
function cellHtml(cell: string): string {
  if (cell.length === 0) return "";
  const plain = inlinePlainText(cell);
  const firstNl = plain.indexOf("\n");
  if (firstNl === -1) return cleanHtmlLine(plain);
  let out = cleanHtmlLine(plain.slice(0, firstNl));
  let start = firstNl + 1;
  while (true) {
    const nextNl = plain.indexOf("\n", start);
    if (nextNl === -1) {
      out += `<br>${cleanHtmlLine(plain.slice(start))}`;
      return out;
    }
    out += `<br>${cleanHtmlLine(plain.slice(start, nextNl))}`;
    start = nextNl + 1;
  }
}

export function tableHtml(table: Table): string {
  const count = columnCount(table);
  const align = table.align;
  let head = "";
  if (hasHeader(table)) {
    const header = table.header;
    const hLen = header.length;
    head = "<thead><tr>";
    for (let i = 0; i < count; i += 1) {
      const a = align[i];
      head += a ? `<th style="text-align:${a}">` : "<th>";
      head += `${cellHtml(i < hLen ? header[i]! : "")}</th>`;
    }
    head += "</tr></thead>";
  }
  const rows = table.rows;
  let body = "";
  if (rows.length > 0) {
    const tdOpen: string[] = [];
    for (let i = 0; i < count; i += 1) {
      const a = align[i];
      tdOpen.push(a ? `<td style="text-align:${a}">` : "<td>");
    }
    for (let r = 0; r < rows.length; r += 1) {
      const row = rows[r]!;
      const rLen = row.length;
      body += "<tr>";
      for (let i = 0; i < count; i += 1) {
        body += `${tdOpen[i]!}${cellHtml(i < rLen ? row[i]! : "")}</td>`;
      }
      body += "</tr>";
    }
  }
  return `<table>${head}<tbody>${body}</tbody></table>`;
}

/// The clipboard's entry for a table: Markdown as its text, the HTML table, and TSV where the
/// clipboard takes that type.
export function tableClipboard(table: Table): Record<string, string> {
  const entry: Record<string, string> = { "text/plain": tableMarkdown(table), "text/html": tableHtml(table) };
  const supports = (globalThis.ClipboardItem as { supports?: (type: string) => boolean } | undefined)?.supports;
  if (supports?.("text/tab-separated-values")) entry["text/tab-separated-values"] = tableTsv(table);
  return entry;
}

/// Puts the table on the clipboard in every format; where the page may only copy text, its Markdown.
export async function copyTable(table: Table, copyText: (text: string) => Promise<boolean>): Promise<boolean> {
  try {
    const entry = tableClipboard(table);
    const blobs: Record<string, Blob> = {};
    for (const type in entry) {
      if (Object.hasOwn(entry, type)) {
        blobs[type] = new Blob([entry[type]!], { type });
      }
    }
    await navigator.clipboard.write([new ClipboardItem(blobs)]);
    return true;
  } catch {
    return copyText(tableMarkdown(table));
  }
}
