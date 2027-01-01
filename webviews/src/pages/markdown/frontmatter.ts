// Front matter as a compact key and value table (the rich view's metadata block): the YAML between
// the `---` fences read into rows, one per key, in file order. Only a view: the raw block keeps the
// text verbatim (sourceMap.ts), so a save writes it back byte for byte. A small reader, not a YAML
// parser: top-level `key: value` lines, with a nested map, a list or a block scalar under a key shown
// compactly on one row.

export interface FrontmatterRow {
  key: string;
  /** A scalar's text, or a list's items (an inline `[a, b]` or `- a` lines). */
  value: string | string[];
}

const KEY_LINE = /^([^\s#:][^:]*?)\s*:(?:\s+(.*))?$/;
const LINE_SPLIT_RE = /\r?\n/;
const COMMENT_LINE_RE = /^\s*#/;
const NON_WS_START_RE = /^\S/;
const BLOCK_SCALAR_RE = /^[|>][+-]?\d*$/;
const LIST_ITEM_RE = /^\s*-(\s|$)/;
const INLINE_COMMENT_RE = /\s+#.*$/;

/** The rows of front matter `text` (without its fences); null when it holds no `key: value` line. */
export function frontmatterRows(text: string): FrontmatterRow[] | null {
  const rows: FrontmatterRow[] = [];
  let current: { key: string; inline: string; nested: string[] } | null = null;
  const finish = () => {
    if (current) rows.push({ key: current.key, value: rowValue(current.inline, current.nested) });
    current = null;
  };
  for (const line of text.split(LINE_SPLIT_RE)) {
    if (!line.trim() || COMMENT_LINE_RE.test(line)) continue;
    const top = NON_WS_START_RE.test(line) ? KEY_LINE.exec(line) : null;
    if (top) {
      finish();
      current = { key: unquote(top[1]!), inline: (top[2] ?? "").trim(), nested: [] };
    } else if (current) current.nested.push(line);
  }
  finish();
  return rows.length ? rows : null;
}

function rowValue(inline: string, nested: string[]): string | string[] {
  const value = stripComment(inline);
  // A block scalar (`|`, `>`): its lines, folded to one.
  if (BLOCK_SCALAR_RE.test(value)) {
    const folded: string[] = [];
    for (const line of nested) folded.push(line.trim());
    return folded.join(" ");
  }
  if (value.startsWith("[") && value.endsWith("]")) return splitFlow(value.slice(1, -1)).map(unquote);
  if (value.startsWith("{") && value.endsWith("}")) return splitFlow(value.slice(1, -1)).join(", ");
  if (value) return unquote(value);
  if (!nested.length) return "";
  const firstTrimmed = nested[0]!.trim();
  // A block list: one item per `- ` line at the list's indent (deeper lines join their item).
  if (firstTrimmed.startsWith("- ") || firstTrimmed === "-") {
    const indent = indentOf(nested[0]!);
    const items: string[] = [];
    for (let index = 0; index < nested.length; index++) {
      const line = nested[index]!;
      const trimmed = line.trim();
      if (indentOf(line) === indent && LIST_ITEM_RE.test(line))
        items.push(unquote(stripComment(trimmed.slice(1).trim())));
      else if (items.length) items[items.length - 1] = `${items[items.length - 1]} ${trimmed}`.trim();
    }
    return items;
  }
  // A nested map: `key: value` pairs on one row.
  const pairs: string[] = [];
  for (const line of nested) {
    const pair = stripComment(line.trim());
    if (pair) pairs.push(pair);
  }
  return pairs.join("; ");
}

/** The items of a flow collection's inside, split at top-level commas. */
function splitFlow(inside: string): string[] {
  const items: string[] = [];
  let depth = 0;
  let quote = "";
  let start = 0;
  for (let index = 0; index < inside.length; index++) {
    const char = inside[index]!;
    if (quote) {
      if (char === quote) quote = "";
    } else if (char === '"' || char === "'") quote = char;
    else if (char === "[" || char === "{") depth++;
    else if (char === "]" || char === "}") depth--;
    else if (char === "," && depth === 0) {
      items.push(inside.slice(start, index).trim());
      start = index + 1;
    }
  }
  items.push(inside.slice(start).trim());
  return items.filter(Boolean);
}

function stripComment(value: string): string {
  if (value.startsWith('"') || value.startsWith("'")) return value;
  return value.replace(INLINE_COMMENT_RE, "").trim();
}

function unquote(value: string): string {
  const text = value.trim();
  if (text.length >= 2 && (text[0] === '"' || text[0] === "'") && text.at(-1) === text[0]) return text.slice(1, -1);
  return text;
}

function indentOf(line: string): number {
  return line.length - line.trimStart().length;
}

/** Keys whose value names the document: their row is the bold lead row (`title` before `name`). */
const LEAD_KEYS = ["title", "name"];
/** YAML 1.1 booleans, any case. */
const TRUE_WORDS = new Set(["true", "yes", "on"]);
const FALSE_WORDS = new Set(["false", "no", "off"]);

export type FrontmatterValueKind = "text" | "number" | "bool" | "date" | "url" | "list" | "empty";

/** How a value reads: the style sets numbers, dates, booleans and links in mono, lists as chips. */
export function frontmatterValueKind(value: string | string[]): FrontmatterValueKind {
  if (Array.isArray(value)) return value.length ? "list" : "empty";
  if (!value) return "empty";
  const word = value.toLowerCase();
  if (TRUE_WORDS.has(word) || FALSE_WORDS.has(word)) return "bool";
  if (/^\d{4}-\d{2}-\d{2}([T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}:?\d{2})?)?$/.test(value)) return "date";
  if (/^-?\d+(\.\d+)*$/.test(value)) return "number";
  if (/^https?:\/\/\S+$/.test(value)) return "url";
  return "text";
}

function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  className: string,
  text?: string,
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  node.className = className;
  if (text !== undefined) node.textContent = text;
  return node;
}

/**
 * The table for `rows`: one row per key, in file order, each value as written; the title or name row
 * is the bold lead row, and a key with no value shows a dash. A grid of rows, not a `<table>`: a
 * collapsed-border table does not clip its rounded corners. Null when every value is empty: the
 * folded source and its label stay, so the block is never a table of dashes.
 */
export function frontmatterTable(rows: readonly FrontmatterRow[]): HTMLElement | null {
  if (rows.every((row) => frontmatterValueKind(row.value) === "empty")) return null;
  const lead = LEAD_KEYS.map((key) =>
    rows.find((row) => row.key.toLowerCase() === key && typeof row.value === "string" && row.value),
  ).find(Boolean);
  const root = el("dl", "md-frontmatter");
  for (const row of rows) {
    const kind = frontmatterValueKind(row.value);
    const item = el("div", "md-frontmatter-row");
    item.dataset.key = row.key;
    item.dataset.kind = kind;
    if (row === lead) item.dataset.lead = "";
    const key = el("dt", "md-frontmatter-key", row.key);
    key.title = row.key;
    const value = el("dd", "md-frontmatter-value");
    if (Array.isArray(row.value)) for (const part of row.value) value.append(el("span", "md-frontmatter-item", part));
    else value.textContent = kind === "empty" ? "—" : row.value;
    item.append(key, value);
    root.append(item);
  }
  return root;
}
