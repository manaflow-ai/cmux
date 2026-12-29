import type { AcpmuxRow } from "../model";
import { dataUrlsOverBudget, footnoteOrder, inlineImages, parseMarkdown, type MdBlock } from "./markdownModel";

/// An image a reply drew inline (a data URL, as Markdown.tsx draws one), for the image viewer;
/// `path` is the file it was read from, when a reply named one (chips/ReplyImage.tsx).
export type ChatImage = { src: string; alt: string; path?: string };

const DATA_IMAGE_RE = /\]\(data:image\//i;

/// Every inline image of the chat's replies, oldest first, each source once: exactly the images
/// Markdown.tsx draws, read with its own block parser and inline pattern, so code is never an image.
export function chatImages(rows: readonly AcpmuxRow[]): ChatImage[] {
  const images: ChatImage[] = [];
  const seen = new Set<string>();
  for (const row of rows) {
    if (row.kind !== "assistant" || !row.text || !DATA_IMAGE_RE.test(row.text)) continue;
    // Notes draw under the reply, by their first reference (Markdown.tsx noteRank).
    const blocks = parseMarkdown(row.text);
    const body: MdBlock[] = [];
    const notes: Extract<MdBlock, { type: "footnote" }>[] = [];
    for (let i = 0; i < blocks.length; i += 1) {
      const block = blocks[i]!;
      if (block.type === "footnote") notes.push(block);
      else body.push(block);
    }
    if (notes.length > 1) {
      const order = footnoteOrder(row.text);
      const orderRank = new Map<string, number>();
      for (let i = 0; i < order.length; i += 1) {
        const id = order[i]!;
        if (!orderRank.has(id)) orderRank.set(id, i);
      }
      notes.sort(
        (a, b) => (orderRank.get(a.id) ?? Number.MAX_SAFE_INTEGER) - (orderRank.get(b.id) ?? Number.MAX_SAFE_INTEGER),
      );
    }
    // Images past the reply's data URL budget draw as their name (Markdown.tsx dataUrlsOverBudget).
    const overBudget = dataUrlsOverBudget(row.text);
    for (const group of notes.length > 0 ? [body, notes] : [body]) {
      for (const text of blockTexts(group)) {
        for (const image of inlineImages(text, overBudget)) {
          if (seen.has(image.src)) continue;
          seen.add(image.src);
          images.push(image);
        }
      }
    }
  }
  return images;
}

/// The inline text of `blocks` in reading order, as Markdown.tsx draws it (code and math have none).
function* blockTexts(blocks: readonly MdBlock[]): Generator<string> {
  for (const block of blocks)
    switch (block.type) {
      case "heading":
      case "paragraph":
      case "footnote":
        yield block.text;
        break;
      case "blockquote":
        yield* blockTexts(block.children);
        break;
      case "list":
        for (const item of block.items) {
          yield item.text;
          yield* blockTexts(item.children);
        }
        break;
      case "table":
        yield* block.header;
        for (const row of block.rows) yield* row;
        break;
    }
}
