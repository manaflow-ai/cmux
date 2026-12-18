// The inline Markdown an agent writes in a question, its options' labels and their descriptions:
// `code`, **bold**, *italic* or _italic_, ~~struck~~, and a backslash escape. Claude Code's own card
// draws these as marks; drawn as plain text they showed their backticks and asterisks. Only marks:
// an option row is a button, so a link draws as its label (a link or chip inside the row would
// take the click that answers it), and nothing here loads, runs or opens anything.
import { Fragment, type ReactNode } from "react";
import { parseSimpleInline, type InlineNode } from "../conversation/inlineParser";

const MAY_HAVE_MARK = /[`*_~[\\]/;

function isPlain(nodes: readonly InlineNode[], text: string): boolean {
  return nodes.length === 0 || (nodes.length === 1 && nodes[0]!.type === "text" && nodes[0]!.text === text);
}

/// True when `text` holds a mark this reads (so plain text keeps its exact string).
export const hasMarks = (text: string): boolean => {
  if (!MAY_HAVE_MARK.test(text)) return false;
  return !isPlain(parseSimpleInline(text), text);
};

/// `text` with its inline marks drawn; plain text comes back as the same string.
export function inlineText(text: string): ReactNode {
  if (!MAY_HAVE_MARK.test(text)) return text;
  const nodes = parseSimpleInline(text);
  if (isPlain(nodes, text)) return text;
  return renderNodes(nodes, "m");
}

/// `text` as it reads with its marks drawn, as a string: for a caption or a name built from it.
export function plainText(text: string): string {
  if (!MAY_HAVE_MARK.test(text)) return text;
  const nodes = parseSimpleInline(text);
  if (isPlain(nodes, text)) return text;
  return nodesToText(nodes);
}

function nodesToText(nodes: readonly InlineNode[]): string {
  let out = "";
  for (const node of nodes) {
    switch (node.type) {
      case "text":
        out += node.text;
        break;
      case "code":
        out += node.raw;
        break;
      case "strong":
      case "em":
      case "del":
        out += nodesToText(node.children);
        break;
      case "link":
        out += plainText(node.label);
        break;
      case "escape":
        out += node.char;
        break;
      default:
        break;
    }
  }
  return out;
}

function renderNodes(nodes: readonly InlineNode[], key: string): ReactNode[] {
  const out: ReactNode[] = [];
  let index = 0;
  for (const node of nodes) {
    const k = `${key}.${index++}`;
    switch (node.type) {
      case "text":
        out.push(node.text);
        break;
      case "code":
        out.push(
          <code key={k} className="acpmux-question-code">
            {node.raw}
          </code>,
        );
        break;
      case "strong":
        out.push(<strong key={k}>{renderNodes(node.children, k)}</strong>);
        break;
      case "del":
        out.push(<del key={k}>{renderNodes(node.children, k)}</del>);
        break;
      case "em":
        out.push(<em key={k}>{renderNodes(node.children, k)}</em>);
        break;
      case "link":
        out.push(<Fragment key={k}>{renderNodes(parseSimpleInline(node.label), k)}</Fragment>);
        break;
      case "escape":
        out.push(node.char);
        break;
      default:
        break;
    }
  }
  return out;
}
