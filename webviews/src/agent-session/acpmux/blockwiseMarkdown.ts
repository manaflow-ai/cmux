import { Fragment, type Node as ProseNode } from "@milkdown/kit/prose/model";
import { withTextMarksEscaped } from "./composer/inlineNode";

/// The top-level blocks a prompt's markdown is written block by block from: each writes the same
/// markdown alone as it does in the document, and the document joins them with one blank line.
/// A list does not (two lists in a row are written apart), so a document with one is written whole.
const BLOCKWISE = new Set(["paragraph", "heading", "code_block"]);
const EMPTY_PARAGRAPH = "<br />";
/// Each block's markdown, kept by node, apart for a field with placed attachments (their text is
/// escaped): ProseMirror keeps every block an edit did not touch, so a key writes its own block.
const blockMarkdown = { plain: new WeakMap<ProseNode, string>(), inline: new WeakMap<ProseNode, string>() };

/// A pasted prompt is one paragraph whose lines are hard breaks, so its lines are kept too: each run
/// between breaks, kept by its first node with the nodes it was written from.
const lineMarkdown = { plain: new WeakMap<ProseNode, LineKept>(), inline: new WeakMap<ProseNode, LineKept>() };
type LineKept = { nodes: ProseNode[]; before?: ProseNode; after?: ProseNode; markdown: string };
/// What each kind of hard break writes between two lines, by its attributes.
/// Fast WeakMap lookup by attrs object identity avoids per-break JSON.stringify on every keystroke.
const breakMarkdown = { plain: new Map<string, string>(), inline: new Map<string, string>() };
const breakMarkdownByAttrs = { plain: new WeakMap<object, string>(), inline: new WeakMap<object, string>() };
/// Stands in for the text beyond a line's breaks while the line is written alone. Escaping reads
/// only the characters next to the break, which the break itself writes, so the line writes the same.
const OUTSIDE = "\uE000";
const TRAILING_NEWLINES_RE = /\n+$/;

function sameNodes(a: readonly ProseNode[], b: readonly ProseNode[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/** The document's markdown as Milkdown's serializer writes it, from each block's kept markdown
 * when every block allows it, and in a paragraph from each line's. A key into a 200,000-character
 * prompt then writes one line, not the whole prompt (Leo, 2026-11-04: interaction cost stays
 * constant as sessions grow). */
// perf-hot: 2ms composer-draft-typing
export function blockwiseMarkdown(doc: ProseNode, serialize: (doc: ProseNode) => string, inline: boolean): string {
  const write = (node: ProseNode) => serialize(inline ? withTextMarksEscaped(node) : node);
  // The serializer drops an empty paragraph at the end, which alone would write as `<br />`.
  const childCount = doc.childCount;
  const last = doc.lastChild;
  if (childCount === 0 || (last?.type.name === "paragraph" && !last.content.size)) return write(doc);
  for (let i = 0; i < childCount; i += 1) {
    const block = doc.child(i);
    // A paragraph that ends in a hard break writes its last newline as the break's own.
    if (!BLOCKWISE.has(block.type.name) || block.lastChild?.type.name === "hardbreak") return write(doc);
  }
  if (childCount === 1) {
    const first = doc.child(0);
    const plain = plainLine(first);
    if (plain !== undefined) return `${plain}\n`;
    const lines = linewiseMarkdown(doc, first, write, inline);
    return lines === undefined ? write(doc) : `${lines}\n`;
  }
  const kept = inline ? blockMarkdown.inline : blockMarkdown.plain;
  const parts: string[] = [];
  for (let i = 0; i < childCount; i += 1) {
    const block = doc.child(i);
    let markdown = kept.get(block);
    if (markdown === undefined) {
      // Alone, an empty paragraph writes nothing; in a document, Milkdown writes it as `<br />`.
      markdown =
        !block.content.size && block.type.name === "paragraph"
          ? EMPTY_PARAGRAPH
          : (plainLine(block) ??
            linewiseMarkdown(doc, block, write, inline) ??
            write(doc.copy(Fragment.from(block))).replace(TRAILING_NEWLINES_RE, ""));
      kept.set(block, markdown);
    }
    parts.push(markdown);
  }
  return `${parts.join("\n\n")}\n`;
}

/// Text the serializer writes unchanged in a paragraph: letters, digits, space, and common coding
/// punctuation that CommonMark + GFM never escape mid-line. Starts with a character that cannot
/// open a block construct at a line break (never space, `-`, `+`, `=`, `#`, `>`, etc.). It may end
/// in spaces at the paragraph's end, which the serializer keeps verbatim.
const PLAIN_LINE = /^[A-Za-z0-9,'"?!:;/%$({}@][A-Za-z0-9 ,'"?!.:;/%$=()\-+{}@#]*$/;
/// Patterns within `PLAIN_LINE` that mdast-util-to-markdown / GFM escape:
/// ordered list markers (`1.`, `1)`), GFM table delimiter (`:-` at start), and GFM autolink
/// literals (`www.`, `http:/` / `https:/`, and `user@host`).
const ESCAPED_IN_PLAIN = /^\d+[.)]|^:-|[Ww]\.[\w.-]|[ps]:\/|[+\-.\w]@[-.\w]/;

function plainText(text: string, allowTrailingSpace: boolean): string | undefined {
  if (!allowTrailingSpace && text.endsWith(" ")) return undefined;
  return PLAIN_LINE.test(text) && !ESCAPED_IN_PLAIN.test(text) ? text : undefined;
}

/** One paragraph of plain prose, unmarked, as its text: what the serializer writes for it, without
 * running the serializer, which every key into such a prompt ran (Milkdown's whole remark pipeline
 * for one line; composer-typing bench --profile). Undefined for anything else. */
function plainLine(paragraph: ProseNode): string | undefined {
  if (paragraph.type.name !== "paragraph" || !paragraph.childCount) return undefined;
  let text = "";
  for (let at = 0; at < paragraph.childCount; at += 1) {
    const child = paragraph.child(at);
    if (!child.isText || child.marks.length) return undefined;
    text += child.text!;
  }
  return plainText(text, true);
}

/** One line between hard breaks, when unmarked plain prose safe around its surrounding breaks. */
function plainHardbreakLine(nodes: readonly ProseNode[], allowTrailingSpace: boolean): string | undefined {
  if (!nodes.length) return undefined;
  let text = "";
  for (let at = 0; at < nodes.length; at += 1) {
    const child = nodes[at]!;
    if (!child.isText || child.marks.length) return undefined;
    text += child.text!;
  }
  return plainText(text, allowTrailingSpace);
}

/** A paragraph with hard breaks, written line by line from each line's kept markdown, or undefined
 * when it has none or a break carries marks (a mark across a break is written around both lines). */
function linewiseMarkdown(
  doc: ProseNode,
  paragraph: ProseNode,
  write: (node: ProseNode) => string,
  inline: boolean,
): string | undefined {
  if (paragraph.type.name !== "paragraph") return undefined;
  let currentLine: ProseNode[] = [];
  const lines: ProseNode[][] = [currentLine];
  const breaks: ProseNode[] = [];
  for (let i = 0; i < paragraph.childCount; i += 1) {
    const child = paragraph.child(i);
    if (child.type.name !== "hardbreak") {
      currentLine.push(child);
      continue;
    }
    if (child.marks.length) return undefined;
    breaks.push(child);
    currentLine = [];
    lines.push(currentLine);
  }
  // A break that ends the paragraph is written apart from its lines, so that paragraph is written whole.
  if (breaks.length === 0 || currentLine.length === 0) return undefined;
  const kept = inline ? lineMarkdown.inline : lineMarkdown.plain;
  const outside = paragraph.type.schema.text(OUTSIDE);
  const writeParagraph = (nodes: ProseNode[]) =>
    write(doc.copy(Fragment.from(paragraph.copy(Fragment.fromArray(nodes)))));
  const separators = inline ? breakMarkdown.inline : breakMarkdown.plain;
  const separatorsByAttrs = inline ? breakMarkdownByAttrs.inline : breakMarkdownByAttrs.plain;
  const separator = (hardbreak: ProseNode) => {
    const attrs = hardbreak.attrs;
    const fast = separatorsByAttrs.get(attrs);
    if (fast !== undefined) return fast;
    let empty = true;
    for (const _ in attrs) {
      empty = false;
      break;
    }
    const key = empty ? "{}" : JSON.stringify(attrs);
    let written = separators.get(key);
    if (written === undefined) {
      written = writeParagraph([outside, hardbreak, outside]);
      written =
        written.startsWith(OUTSIDE) && written.endsWith(`${OUTSIDE}\n`)
          ? written.slice(OUTSIDE.length, -OUTSIDE.length - 1)
          : "";
      separators.set(key, written);
    }
    separatorsByAttrs.set(attrs, written);
    return written;
  };
  let markdown = "";
  for (let at = 0; at < lines.length; at += 1) {
    const nodes = lines[at]!;
    // The breaks around a line are part of what it was written from: a paragraph's edges escape apart.
    const before = at > 0 ? breaks[at - 1]! : undefined;
    const after = at < breaks.length ? breaks[at]! : undefined;
    // An empty line (two breaks in a row) is kept by the break after it, which no other line keys.
    const key = nodes[0] ?? after;
    const known = key && kept.get(key);
    let line: string;
    if (known && known.before === before && known.after === after && sameNodes(known.nodes, nodes))
      line = known.markdown;
    else {
      const plainFast =
        (!before || separator(before) !== "") && (!after || separator(after) !== "")
          ? plainHardbreakLine(nodes, after === undefined)
          : undefined;
      if (plainFast !== undefined) {
        line = plainFast;
        if (key) kept.set(key, { nodes, before, after, markdown: line });
      } else {
        const prefix = before ? `${OUTSIDE}${separator(before)}` : "";
        const suffix = `${after ? `${separator(after)}${OUTSIDE}` : ""}\n`;
        const wrapped: ProseNode[] = [];
        if (before) wrapped.push(outside, before);
        for (let i = 0; i < nodes.length; i += 1) wrapped.push(nodes[i]!);
        if (after) wrapped.push(after, outside);
        const written = writeParagraph(wrapped);
        // Anything but the breaks written around the line means it did not write apart.
        if (
          (before && !separator(before)) ||
          (after && !separator(after)) ||
          !written.startsWith(prefix) ||
          !written.endsWith(suffix) ||
          written.length < prefix.length + suffix.length
        )
          return undefined;
        line = written.slice(prefix.length, written.length - suffix.length);
        if (key) kept.set(key, { nodes, before, after, markdown: line });
      }
    }
    markdown += at > 0 ? `${separator(breaks[at - 1]!)}${line}` : line;
  }
  return markdown;
}
