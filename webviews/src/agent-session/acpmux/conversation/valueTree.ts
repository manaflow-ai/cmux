// A JSON value as an opened cmux script's result reads (CmuxExecDetails.tsx): a key/value tree,
// one `key: value` a line and nested values indented under their key, list items marked `- `, as
// YAML reads, never escaped JSON. Text shows as itself, its line breaks real ones and indented
// under its key; text that holds JSON is read as the value it holds; a host's injected context
// (`<system-reminder>`, mcpCalls.ts cleanText) is dropped. Keys, text and numbers take the code
// colors of their roles. Bounded: at most MAX_LINES lines and MAX_DEPTH levels, the rest one `…`.
import { losesNumbers } from "./toolResult";
import type { CodeToken } from "./jsHighlight";

export type TreeLine = CodeToken[];

const MAX_LINES = 2_000;
const MAX_DEPTH = 16;
const MORE = "…";

const PAD_TOKENS: readonly CodeToken[] = Array.from({ length: MAX_DEPTH + 4 }, (_, depth) => ({
  text: "  ".repeat(depth),
}));
const LIST_PAD_TOKENS: readonly CodeToken[] = Array.from({ length: MAX_DEPTH + 4 }, (_, depth) => ({
  text: `${"  ".repeat(depth)}- `,
}));
const JSON_START_RE = /^\s*[[{]/;
const NULL_TOKEN: CodeToken = { text: "null", role: "constant" };
const TRUE_TOKEN: CodeToken = { text: "true", role: "constant" };
const FALSE_TOKEN: CodeToken = { text: "false", role: "constant" };
const UNDEF_TOKEN: CodeToken = { text: "undefined", role: "constant" };
const EMPTY_STRING_TOKEN: CodeToken = { text: '""', role: "string" };
const EMPTY_ARRAY_TOKEN: CodeToken = { text: "[]" };
const EMPTY_OBJECT_TOKEN: CodeToken = { text: "{}" };
const MORE_TOKEN: CodeToken = { text: MORE };
const COLON_TOKEN: CodeToken = { text: ": " };
const MORE_LINE: TreeLine = [MORE_TOKEN];

function padTokenOf(depth: number): CodeToken {
  return depth < PAD_TOKENS.length ? PAD_TOKENS[depth]! : { text: "  ".repeat(depth) };
}

function listPadTokenOf(depth: number): CodeToken {
  return depth < LIST_PAD_TOKENS.length ? LIST_PAD_TOKENS[depth]! : { text: `${"  ".repeat(depth)}- ` };
}

function scalarToken(entry: unknown): CodeToken | undefined {
  if (entry === null) return NULL_TOKEN;
  if (entry === true) return TRUE_TOKEN;
  if (entry === false) return FALSE_TOKEN;
  if (typeof entry === "number") return { text: String(entry), role: "constant" };
  if (typeof entry === "string" && !entry.includes("\n"))
    return entry ? { text: entry, role: "string" } : EMPTY_STRING_TOKEN;
  if (Array.isArray(entry) && entry.length === 0) return EMPTY_ARRAY_TOKEN;
  if (isRecord(entry) && isEmptyRecord(entry)) return EMPTY_OBJECT_TOKEN;
  if (entry === undefined) return UNDEF_TOKEN;
  return undefined;
}

function isEmptyRecord(entry: Record<string, unknown>): boolean {
  for (const key in entry) {
    if (Object.hasOwn(entry, key)) return false;
  }
  return true;
}

const IDENTITY_CLEAN = (text: string) => text;

/** The value's lines. `clean` drops a host's injected context from text. */
export function valueTree(value: unknown, clean: (text: string) => string = IDENTITY_CLEAN): TreeLine[] {
  const lines: TreeLine[] = [];
  let full = false;
  const add = (line: TreeLine) => {
    if (full) return;
    if (lines.length >= MAX_LINES) {
      lines.push(MORE_LINE);
      full = true;
      return;
    }
    lines.push(line);
  };
  const text = (raw: string): unknown => {
    if (JSON_START_RE.test(raw) && !losesNumbers(raw)) {
      try {
        return JSON.parse(raw);
      } catch {
        // Not JSON after all: the text as itself.
      }
    }
    const cleaned = clean === IDENTITY_CLEAN ? raw : clean(raw);
    return cleaned.length > 0 && cleaned.charCodeAt(cleaned.length - 1) === 10 ? cleaned.slice(0, -1) : cleaned;
  };
  /// `head` is what leads the value's first line (`key: ` or `- `), at `depth`. A list item that
  /// is an object starts its first key on the item's own line (`- id: ws_1`), as YAML reads.
  const walk = (entry: unknown, depth: number, head: CodeToken[], item = false) => {
    if (full) return;
    const value = typeof entry === "string" ? text(entry) : entry;
    const one = scalarToken(value);
    if (one) {
      head.push(one);
      add(head);
      return;
    }
    if (depth > MAX_DEPTH) {
      head.push(MORE_TOKEN);
      add(head);
      return;
    }
    if (typeof value === "string") {
      // Text on several lines: each under its key, one level in.
      const indentToken = padTokenOf(head.length ? depth + 1 : depth);
      if (head.length) add(trimEnd(head));
      const len = value.length;
      let start = 0;
      while (!full) {
        const nl = value.indexOf("\n", start);
        const end = nl < 0 ? len : nl;
        add([indentToken, { text: value.slice(start, end), role: "string" }]);
        if (nl < 0) break;
        start = nl + 1;
      }
      return;
    }
    if (item && isRecord(value)) {
      const indentToken = padTokenOf(depth + 1);
      let first = true;
      for (const key in value) {
        if (!Object.hasOwn(value, key)) continue;
        walk(value[key], depth + 1, [first ? head[0]! : indentToken, { text: key, role: "attribute" }, COLON_TOKEN]);
        first = false;
        if (full) return;
      }
      return;
    }
    if (head.length) add(trimEnd(head));
    if (full) return;
    const inner = head.length ? depth + 1 : depth;
    if (Array.isArray(value)) {
      const prefixToken = listPadTokenOf(inner);
      for (let i = 0; i < value.length; i += 1) {
        walk(value[i], inner, [prefixToken], true);
        if (full) return;
      }
      return;
    }
    const record = value as Record<string, unknown>;
    const indentToken = padTokenOf(inner);
    for (const key in record) {
      if (!Object.hasOwn(record, key)) continue;
      walk(record[key], inner, [indentToken, { text: key, role: "attribute" }, COLON_TOKEN]);
      if (full) return;
    }
  };
  walk(value, 0, []);
  return lines;
}

/// A head without its trailing space, for a key whose value goes on the lines under it (`key:`).
function trimEnd(head: CodeToken[]): CodeToken[] {
  const lastIdx = head.length - 1;
  const last = head[lastIdx]!;
  const trimmedText = last.text.endsWith(" ") ? last.text.slice(0, -1) : last.text;
  const out: CodeToken[] = [];
  for (let i = 0; i < lastIdx; i += 1) {
    const token = head[i]!;
    if (token.text) out.push(token);
  }
  if (trimmedText) out.push(last.role !== undefined ? { text: trimmedText, role: last.role } : { text: trimmedText });
  return out;
}

/** The tree's text, as it draws: its lines joined by line breaks. */
export function treeText(lines: readonly TreeLine[]): string {
  const out: string[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i]!;
    let row = "";
    for (let j = 0; j < line.length; j += 1) row += line[j]!.text;
    out.push(row);
  }
  return out.join("\n");
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value) && typeof value === "object" && !Array.isArray(value);
}
