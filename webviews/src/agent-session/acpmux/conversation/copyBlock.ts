// What a right-click can copy when it is not on a prompt or reply's text, a code card, a command or
// a path (Leo, 2026-12-07: "i noticed right clicking on certain chief responses eg these errors +
// tables and maybe more... the right click menu has no copy ... i think this is moreso logic about
// what is copyable from the chief area"). The message menu (messageMenu.ts) only knew prompts and
// replies (`messageMenuTarget`) and the registered parts (menuParts.ts): an error row, a notice, a
// tool line, a status row or a table in any of them reported nothing to copy, and with no selection
// WebKit offers no Copy, so the menu had none. Every transcript block now reports its text:
//
// - a table: Copy Table (tab-separated, as a spreadsheet pastes it) and Copy Table as Markdown, even
//   inside a reply (Copy Message copies the whole reply);
// - an error (`.cv-turn-error`, a tool failure, `role="alert"`, `data-failure-kind`): Copy Error, its
//   words without its buttons (Retry, Sign In);
// - anything else in a transcript row that is not a prompt or reply: Copy Text, the row as it reads,
//   without its buttons unless it is one.
//
// An element can name its own kind with `data-copy-block="error" | "text"`, and leave a part out of
// the copy with `data-copy-skip`.

/// The copy rows a block adds to the right-click menu, as the host reads them (AgentPaneMenuPart.swift).
export type CopyBlock = {
  /// A table, tab-separated: one line per row, a tab between cells.
  table?: string;
  /// The same table as a Markdown table.
  tableMarkdown?: string;
  /// An error's words.
  error?: string;
  /// A transcript row's text as it reads, when the row is not a message (that has Copy Message).
  text?: string;
};

const ERROR_BLOCK =
  '[data-copy-block="error"], .cv-turn-error, .cv-tool-error, .cv-tool-error-card, .cv-tool-error__inline, [role="alert"], [data-failure-kind]';
const TEXT_BLOCK = '[data-copy-block="text"]';
const ROW = "[data-row-id]";
const EDITABLE = '[contenteditable]:not([contenteditable="false"]), textarea, input';
/// Never part of a copy: drawings, hidden parts, styles and what a block opts out.
const NEVER_COPIED = new Set(["SCRIPT", "STYLE", "TEMPLATE", "SVG", "svg", "NOSCRIPT"]);
/// Controls an error's copy leaves out: its words are the error, its buttons are actions.
const CONTROL = 'button, [role="button"], [role="menuitem"]';
const BLOCK_TAGS = new Set([
  "ADDRESS",
  "ARTICLE",
  "ASIDE",
  "BLOCKQUOTE",
  "DD",
  "DETAILS",
  "DIV",
  "DL",
  "DT",
  "FIELDSET",
  "FIGCAPTION",
  "FIGURE",
  "FOOTER",
  "FORM",
  "H1",
  "H2",
  "H3",
  "H4",
  "H5",
  "H6",
  "HEADER",
  "HR",
  "LI",
  "MAIN",
  "NAV",
  "OL",
  "OUTPUT",
  "P",
  "PRE",
  "SECTION",
  "SUMMARY",
  "TABLE",
  "TBODY",
  "TFOOT",
  "THEAD",
  "TR",
  "UL",
]);

/// The block around `target` and what it copies; undefined outside a transcript row, in an editable
/// field (it keeps its own Cut, Copy, Paste) or on a row with no text. `message`: the row is a prompt
/// or reply, whose Copy Message stands for the row's text.
export function copyBlockAt(target: Element | null, message = false): CopyBlock | undefined {
  if (!target?.closest || target.closest(EDITABLE)) return undefined;
  const row = target.closest(ROW);
  const block: CopyBlock = {};
  const table = target.closest("table");
  if (table && (!row || row.contains(table))) {
    const cells = tableCells(table);
    if (cells.length > 0) {
      block.table = cells.map((line) => line.join("\t")).join("\n");
      block.tableMarkdown = markdownTable(cells);
    }
  }
  const error = target.closest(ERROR_BLOCK);
  if (error && (!row || row.contains(error))) {
    const words = readableText(error, true);
    if (words) block.error = words;
  }
  if (!message && !block.table && !block.error) {
    const own = target.closest(TEXT_BLOCK);
    const source = own && (!row || row.contains(own)) ? own : row;
    // A row's buttons are its actions, left out, unless the row is all button (a "Worked for 15s" line).
    const words = source ? readableText(source, true) || readableText(source, false) : "";
    if (words) block.text = words;
  }
  return Object.keys(block).length > 0 ? block : undefined;
}

/// A table's cells as read, row by row; a header row first when it has one.
export function tableCells(table: Element): string[][] {
  const lines: string[][] = [];
  for (const tr of Array.from(table.querySelectorAll("tr"))) {
    if (tr.closest("table") !== table) continue;
    const cells = Array.from(tr.children)
      .filter((cell) => cell.tagName === "TD" || cell.tagName === "TH")
      .map((cell) =>
        readableText(cell, false)
          .replace(/\s*\n\s*/g, " ")
          .replace(/\t/g, " "),
      );
    if (cells.length > 0) lines.push(cells);
  }
  return lines;
}

/// `cells` as a Markdown table: the first row is its header, every row padded to the widest.
export function markdownTable(cells: readonly (readonly string[])[]): string {
  const width = Math.max(0, ...cells.map((line) => line.length));
  if (width === 0) return "";
  const line = (values: readonly string[]) =>
    `| ${Array.from({ length: width }, (_, index) => (values[index] ?? "").replace(/\|/g, "\\|")).join(" | ")} |`;
  const [header = [], ...rows] = cells;
  return [line(header), `| ${Array.from({ length: width }, () => "---").join(" | ")} |`, ...rows.map(line)].join("\n");
}

/// `root`'s text as a person reads it: a line per block (paragraph, list item, table row), a tab
/// between table cells, spaces collapsed outside preformatted text. Drawings, `aria-hidden` parts and
/// `data-copy-skip` parts are left out; `dropControls` leaves out buttons inside `root` as well.
export function readableText(root: Element, dropControls: boolean): string {
  let out = "";
  const breakLine = () => {
    if (out && !out.endsWith("\n")) out += "\n";
  };
  const walk = (node: Node, pre: boolean) => {
    if (node.nodeType === 3) {
      const text = node.nodeValue ?? "";
      if (pre) out += text;
      else {
        const words = text.replace(/\s+/g, " ");
        out += !out || out.endsWith("\n") || out.endsWith("\t") ? words.trimStart() : words;
      }
      return;
    }
    if (node.nodeType !== 1) return;
    const element = node as Element;
    if (element !== root) {
      if (NEVER_COPIED.has(element.tagName)) return;
      if (element.getAttribute("aria-hidden") === "true" || element.hasAttribute("data-copy-skip")) return;
      if (element.hasAttribute("hidden")) return;
      if (dropControls && element.matches(CONTROL)) return;
    }
    if (element.tagName === "BR") {
      out += "\n";
      return;
    }
    const isPre = pre || element.tagName === "PRE";
    const isBlock = BLOCK_TAGS.has(element.tagName);
    const isCell = element.tagName === "TD" || element.tagName === "TH";
    if (isBlock) breakLine();
    if (isCell && out && !out.endsWith("\n")) out += "\t";
    for (const child of Array.from(element.childNodes)) walk(child, isPre);
    if (isBlock) breakLine();
  };
  walk(root, false);
  return out
    .split("\n")
    .map((line) => line.replace(/[ \u00a0]+$/, ""))
    .join("\n")
    .replace(/\n{3,}/g, "\n\n")
    .replace(/^\n+|\n+$/g, "");
}
