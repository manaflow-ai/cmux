// Front matter as a quiet header (the rich view's metadata block): the YAML between the `---` fences
// read into key and value rows, then shown as the name or title, the description under it, short
// values as chips and anything longer as key and value rows. Only a view: the raw block keeps the
// text verbatim (sourceMap.ts), so a save writes it back byte for byte. A small reader, not a YAML
// parser: top-level `key: value` lines, with a nested map, a list or a block scalar under a key shown
// compactly on one row.

export interface FrontmatterRow {
  key: string;
  /** A scalar's text, or a list's items (an inline `[a, b]` or `- a` lines). */
  value: string | string[];
}

const KEY_LINE = /^([^\s#:][^:]*?)\s*:(?:\s+(.*))?$/;

/** The rows of front matter `text` (without its fences); null when it holds no `key: value` line. */
export function frontmatterRows(text: string): FrontmatterRow[] | null {
  const rows: FrontmatterRow[] = [];
  let current: { key: string; inline: string; nested: string[] } | null = null;
  const finish = () => {
    if (current) rows.push({ key: current.key, value: rowValue(current.inline, current.nested) });
    current = null;
  };
  for (const line of text.split(/\r?\n/)) {
    if (!line.trim() || /^\s*#/.test(line)) continue;
    const top = /^\S/.test(line) ? KEY_LINE.exec(line) : null;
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
  if (/^[|>][+-]?\d*$/.test(value)) return nested.map((line) => line.trim()).join(" ");
  if (value.startsWith("[") && value.endsWith("]")) return splitFlow(value.slice(1, -1)).map(unquote);
  if (value.startsWith("{") && value.endsWith("}")) return splitFlow(value.slice(1, -1)).join(", ");
  if (value) return unquote(value);
  if (!nested.length) return "";
  const lines = nested.map((line) => line.trim());
  // A block list: one item per `- ` line at the list's indent (deeper lines join their item).
  if (lines[0]!.startsWith("- ") || lines[0] === "-") {
    const indent = indentOf(nested[0]!);
    const items: string[] = [];
    for (const [index, line] of nested.entries()) {
      if (indentOf(line) === indent && /^\s*-(\s|$)/.test(line))
        items.push(unquote(stripComment(lines[index]!.slice(1).trim())));
      else if (items.length) items[items.length - 1] = `${items[items.length - 1]} ${lines[index]}`.trim();
    }
    return items;
  }
  // A nested map: `key: value` pairs on one row.
  return lines.map(stripComment).filter(Boolean).join("; ");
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
  return value.replace(/\s+#.*$/, "").trim();
}

function unquote(value: string): string {
  const text = value.trim();
  if (text.length >= 2 && (text[0] === '"' || text[0] === "'") && text.at(-1) === text[0]) return text.slice(1, -1);
  return text;
}

function indentOf(line: string): number {
  return line.length - line.trimStart().length;
}

/** Keys whose value names the document: the header's title. */
const TITLE_KEYS = ["title", "name"];
/** Keys whose value says what the document is: the line under the title. */
const DESCRIPTION_KEYS = ["description", "summary", "subtitle", "excerpt"];
/** A key and value this short together (a list's items joined) read as a chip, not a row: a chip
 * never truncates, so whatever fits here is shown in full. */
const CHIP_TEXT = 36;
/** YAML 1.1 booleans, any case; a chip shows them as the key alone (true) or struck through (false). */
const TRUE_WORDS = new Set(["true", "yes", "on"]);
const FALSE_WORDS = new Set(["false", "no", "off"]);

/** Front matter sorted for a header: a title, a description, chips for short values, rows for the rest. */
export interface FrontmatterParts {
  title?: FrontmatterRow & { value: string };
  description?: FrontmatterRow & { value: string };
  /** Booleans, numbers, short words and small lists, in file order. */
  chips: FrontmatterRow[];
  /** Long scalars, nested maps and long lists, in file order. */
  rows: FrontmatterRow[];
}

/** Sorts `rows` into the header's parts. Empty values are dropped; nothing else is. */
export function frontmatterParts(rows: readonly FrontmatterRow[]): FrontmatterParts {
  const parts: FrontmatterParts = { chips: [], rows: [] };
  // The first key in priority order (`title` before `name`), not the first in the file.
  const pick = (keys: string[]) => {
    for (const key of keys) {
      const row = rows.find((row) => row.key.toLowerCase() === key && typeof row.value === "string" && row.value);
      if (row) return row as FrontmatterRow & { value: string };
    }
    return undefined;
  };
  parts.title = pick(TITLE_KEYS);
  parts.description = pick(DESCRIPTION_KEYS);
  for (const row of rows) {
    if (row === parts.title || row === parts.description) continue;
    if (Array.isArray(row.value) ? !row.value.length : !row.value) continue;
    const text = Array.isArray(row.value) ? row.value.join(", ") : row.value;
    const short = row.key.length + text.length <= CHIP_TEXT;
    (short ? parts.chips : parts.rows).push(row);
  }
  return parts;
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

/** A row's value: text, or a list's items as small chips. */
function valueNode(value: string | string[], className: string): HTMLElement {
  const node = el("span", className);
  if (Array.isArray(value)) for (const item of value) node.append(el("span", "md-frontmatter-item", item));
  else node.textContent = value;
  return node;
}

/** One chip: a true boolean shows the key alone, a false one the key struck through; other values
 * after the key. */
function chip(row: FrontmatterRow): HTMLElement {
  const node = el("span", "md-frontmatter-chip");
  node.title = `${row.key}: ${Array.isArray(row.value) ? `[${row.value.join(", ")}]` : row.value}`;
  const word = Array.isArray(row.value) ? "" : row.value.toLowerCase();
  if (TRUE_WORDS.has(word) || FALSE_WORDS.has(word)) {
    node.classList.add(TRUE_WORDS.has(word) ? "md-frontmatter-on" : "md-frontmatter-off");
    node.append(el("span", "md-frontmatter-chip-key", row.key));
    return node;
  }
  const value = Array.isArray(row.value) ? row.value.join(", ") : row.value;
  node.append(el("span", "md-frontmatter-chip-key", row.key), el("span", "md-frontmatter-chip-value", value));
  return node;
}

/** Key and value rows as a definition list: the values too long for a chip. */
function list(rows: readonly FrontmatterRow[]): HTMLDListElement {
  const dl = el("dl", "md-frontmatter-rows");
  for (const row of rows) {
    const item = el("div", "md-frontmatter-row");
    item.append(el("dt", "md-frontmatter-key", row.key));
    const dd = el("dd", "md-frontmatter-value");
    dd.append(valueNode(row.value, "md-frontmatter-text"));
    item.append(dd);
    dl.append(item);
  }
  return dl;
}

/**
 * The header for `rows`: title and chips on one line, the description under it, then the long rows.
 * Null when every value is empty: the folded source and its label stay, so the block is never blank.
 */
export function frontmatterHeader(rows: readonly FrontmatterRow[]): HTMLElement | null {
  const parts = frontmatterParts(rows);
  if (!parts.title && !parts.description && !parts.chips.length && !parts.rows.length) return null;
  const root = el("div", "md-frontmatter");
  if (parts.title || parts.chips.length) {
    const head = el("div", "md-frontmatter-head");
    if (parts.title) head.append(el("span", "md-frontmatter-title", parts.title.value));
    if (parts.chips.length) {
      const chips = el("span", "md-frontmatter-chips");
      for (const row of parts.chips) chips.append(chip(row));
      head.append(chips);
    }
    root.append(head);
  }
  if (parts.description) root.append(el("p", "md-frontmatter-description", parts.description.value));
  if (parts.rows.length) root.append(list(parts.rows));
  return root;
}
