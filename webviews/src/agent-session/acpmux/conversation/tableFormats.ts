// A reply's Markdown table as the clipboard carries it (TableBlock.tsx Copy): the Markdown for a
// chat or an editor, TSV and an HTML table so Sheets, Numbers, Notes and Docs paste real cells.
import type { Align } from "./markdownModel";
import { inlinePlainText } from "./messageMenu";

export type Table = { align: Align[]; header: string[]; rows: string[][] };

/// The table's columns: its header's, or a longer row's.
const WS_RUN_RE = /\s+/g;
const PIPE_RE = /\|/g;
const HTML_ESCAPE_RE = /[&<>"]/g;
const INLINE_WS_RE = /[ \t\r\f\v]+/g;

function columnCount(table: Table): number {
  let max = table.header.length;
  for (let i = 0; i < table.rows.length; i += 1) {
    const len = table.rows[i]!.length;
    if (len > max) max = len;
  }
  return max;
}

/// Whether the header has words; an all-blank one draws as no header row and pastes as none.
export function hasHeader(table: Table): boolean {
  for (let i = 0; i < table.header.length; i += 1) {
    if (table.header[i]!.trim()) return true;
  }
  return false;
}

/// A cell's words without its inline syntax, on one line.
function cellText(cell: string): string {
  return inlinePlainText(cell).replace(WS_RUN_RE, " ").trim();
}

function markdownLine(cells: string[], count: number): string {
  let out = "| ";
  for (let i = 0; i < count; i += 1) {
    if (i > 0) out += " | ";
    // A pipe in a cell is written escaped again, or the copied table would grow a column.
    out += (cells[i] ?? "").replace(PIPE_RE, "\\|");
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
  for (let i = 0; i < table.rows.length; i += 1) {
    out += `\n${markdownLine(table.rows[i]!, count)}`;
  }
  return out;
}

function tsvRow(cells: string[], count: number): string {
  let out = "";
  for (let i = 0; i < count; i += 1) {
    if (i > 0) out += "\t";
    out += cellText(cells[i] ?? "");
  }
  return out;
}

export function tableTsv(table: Table): string {
  const count = columnCount(table);
  let out = "";
  let wrote = false;
  if (hasHeader(table)) {
    out = tsvRow(table.header, count);
    wrote = true;
  }
  for (let i = 0; i < table.rows.length; i += 1) {
    if (wrote) out += "\n";
    out += tsvRow(table.rows[i]!, count);
    wrote = true;
  }
  return out;
}

const ESCAPES: Record<string, string> = { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;" };
const escape = (text: string) => text.replace(HTML_ESCAPE_RE, (c) => ESCAPES[c]!);

/// A cell's plain text with `<br>` line breaks preserved as HTML `<br>` elements.
function cellHtml(cell: string): string {
  const plain = inlinePlainText(cell);
  const firstBreak = plain.indexOf("\n");
  if (firstBreak === -1) return escape(plain.replace(INLINE_WS_RE, " ").trim());
  let out = escape(plain.slice(0, firstBreak).replace(INLINE_WS_RE, " ").trim());
  let start = firstBreak + 1;
  while (true) {
    const nextBreak = plain.indexOf("\n", start);
    const segment = nextBreak === -1 ? plain.slice(start) : plain.slice(start, nextBreak);
    out += `<br>${escape(segment.replace(INLINE_WS_RE, " ").trim())}`;
    if (nextBreak === -1) break;
    start = nextBreak + 1;
  }
  return out;
}

function htmlCells(row: string[], alignList: Align[], count: number, tag: "th" | "td"): string {
  let out = "";
  for (let i = 0; i < count; i += 1) {
    const align = alignList[i];
    out += `<${tag}${align ? ` style="text-align:${align}"` : ""}>${cellHtml(row[i] ?? "")}</${tag}>`;
  }
  return out;
}

export function tableHtml(table: Table): string {
  const count = columnCount(table);
  let body = "";
  for (let i = 0; i < table.rows.length; i += 1) {
    body += `<tr>${htmlCells(table.rows[i]!, table.align, count, "td")}</tr>`;
  }
  const head = hasHeader(table) ? `<thead><tr>${htmlCells(table.header, table.align, count, "th")}</tr></thead>` : "";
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
      if (Object.hasOwn(entry, type)) blobs[type] = new Blob([entry[type]!], { type });
    }
    await navigator.clipboard.write([new ClipboardItem(blobs)]);
    return true;
  } catch {
    return copyText(tableMarkdown(table));
  }
}
