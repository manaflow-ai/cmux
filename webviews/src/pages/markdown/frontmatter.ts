// Front matter as a table (the rich view's metadata block): the YAML between the `---` fences read
// into key and value rows. Only a view: the raw block keeps the text verbatim (sourceMap.ts), so a
// save writes it back byte for byte. A small reader, not a YAML parser: top-level `key: value`
// lines, with a nested map, a list or a block scalar under a key shown compactly on one row.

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
    let folded = "";
    for (let i = 0; i < nested.length; i += 1) {
      if (i > 0) folded += " ";
      folded += nested[i]!.trim();
    }
    return folded;
  }
  if (value.startsWith("[") && value.endsWith("]")) {
    const items = splitFlow(value.slice(1, -1));
    for (let i = 0; i < items.length; i += 1) items[i] = unquote(items[i]!);
    return items;
  }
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
  let pairs = "";
  for (let i = 0; i < nested.length; i += 1) {
    const pair = stripComment(nested[i]!.trim());
    if (pair) pairs = pairs ? `${pairs}; ${pair}` : pair;
  }
  return pairs;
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
      const part = inside.slice(start, index).trim();
      if (part) items.push(part);
      start = index + 1;
    }
  }
  const tail = inside.slice(start).trim();
  if (tail) items.push(tail);
  return items;
}

function stripComment(value: string): string {
  if (!value || value.startsWith('"') || value.startsWith("'")) return value;
  return value.includes("#") ? value.replace(INLINE_COMMENT_RE, "").trim() : value.trim();
}

function unquote(value: string): string {
  const text = value.trim();
  if (text.length >= 2 && (text[0] === '"' || text[0] === "'") && text.at(-1) === text[0]) return text.slice(1, -1);
  return text;
}

function indentOf(line: string): number {
  let i = 0;
  while (i < line.length) {
    const c = line.charCodeAt(i);
    if (c !== 32 && c !== 9) break;
    i += 1;
  }
  return i;
}

/** The table for `rows`: a key column and a value column; a list's items as small chips. */
export function frontmatterTable(rows: readonly FrontmatterRow[]): HTMLTableElement {
  const table = document.createElement("table");
  table.className = "md-frontmatter-table";
  const body = table.createTBody();
  for (const row of rows) {
    const tr = body.insertRow();
    const key = document.createElement("th");
    key.scope = "row";
    key.textContent = row.key;
    const value = tr.insertCell();
    tr.prepend(key);
    if (Array.isArray(row.value)) {
      for (const item of row.value) {
        const chip = document.createElement("span");
        chip.className = "md-frontmatter-item";
        chip.textContent = item;
        value.append(chip);
      }
    } else value.textContent = row.value;
  }
  return table;
}
