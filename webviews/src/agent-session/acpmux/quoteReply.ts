// Quote in Reply inserts one undoable block edit after the draft; typing resumes in a paragraph
// outside the quote.
import { parserCtx, remarkCtx, type Editor } from "@milkdown/kit/core";
import { Fragment } from "@milkdown/kit/prose/model";
import { closeHistory } from "@milkdown/kit/prose/history";
import { TextSelection } from "@milkdown/kit/prose/state";
import type { EditorView } from "@milkdown/kit/prose/view";

type ParsedNode = {
  type: string;
  children?: ParsedNode[];
  position?: { start?: { offset?: number } };
};

function collectDefinitionOffsets(current: ParsedNode, markdown: string, offsets: number[]): void {
  if (current.type === "definition") {
    const offset = current.position?.start?.offset;
    if (typeof offset === "number" && markdown[offset] === "[") offsets.push(offset);
  }
  const children = current.children;
  if (children !== undefined) {
    for (let i = 0; i < children.length; i += 1) collectDefinitionOffsets(children[i]!, markdown, offsets);
  }
}

// A selected code/escaped line can look like a reference definition. Milkdown's inline-links
// plugin removes definitions, so escape only each definition opener before the normal parser runs.
// The source positions keep every surrounding heading, list, code block and paragraph intact.
export function escapeDefinitions(markdown: string, node: ParsedNode): string {
  const offsets: number[] = [];
  collectDefinitionOffsets(node, markdown, offsets);
  const len = offsets.length;
  if (len === 0) return markdown;
  if (len === 1) {
    const offset = offsets[0]!;
    return `${markdown.slice(0, offset)}\\${markdown.slice(offset)}`;
  }
  let sorted = true;
  for (let i = 1; i < len; i += 1) {
    if (offsets[i]! < offsets[i - 1]!) {
      sorted = false;
      break;
    }
  }
  if (!sorted) offsets.sort((left, right) => left - right);
  let out = "";
  let prev = 0;
  for (let i = 0; i < len; i += 1) {
    const offset = offsets[i]!;
    out += `${markdown.slice(prev, offset)}\\`;
    prev = offset;
  }
  return out + markdown.slice(prev);
}

export function insertReplyQuote(made: Editor, current: EditorView, markdown: string) {
  made.action((ctx) => {
    const raw = ctx.get(remarkCtx).parse(markdown) as unknown as ParsedNode;
    const quoted = ctx.get(parserCtx)(escapeDefinitions(markdown, raw));
    if (!quoted) return;
    let content = quoted.type === current.state.schema.nodes.blockquote ? Fragment.from(quoted) : quoted.content;
    const { doc, schema } = current.state;
    // Always leave an empty paragraph after the quote. The native menu normally sends a trailing
    // blank line, but the composer API also guarantees a safe typing target for direct callers.
    const lastQuoted = content.lastChild;
    if (lastQuoted?.type !== schema.nodes.paragraph || lastQuoted.content.size)
      content = content.append(Fragment.from(schema.nodes.paragraph.create()));
    const tr = closeHistory(current.state.tr);
    // Append outside a final quote/list, reusing an empty reply paragraph. A selection in the
    // existing draft never replaces it: Quote in Reply always lands at the bottom.
    const last = doc.lastChild;
    const from =
      last?.type === schema.nodes.paragraph && !last.content.size ? doc.content.size - last.nodeSize : doc.content.size;
    tr.replaceWith(from, doc.content.size, content);
    tr.setSelection(TextSelection.near(tr.doc.resolve(from + content.size), -1));
    current.dispatch(tr.scrollIntoView());
    current.focus();
  });
}
