// A block by its place in a row's Markdown, as a press (`block:PLACE:copy`) and an ask for its colours name it.
import type { MetalBlock } from "./schema";

/// The block at `place`: its indexes from the top, an item's before its child's.
export function blockAt(md: readonly MetalBlock[] | undefined, place: string): MetalBlock | undefined {
  const indexes = place.split(".").map(Number);
  let blocks = md;
  let block: MetalBlock | undefined;
  while (indexes.length) {
    block = blocks?.[indexes.shift()!];
    if (block?.b === "l" && indexes.length) blocks = block.items[indexes.shift()!]?.c;
    else blocks = block?.b === "q" ? block.c : undefined;
  }
  return block;
}
