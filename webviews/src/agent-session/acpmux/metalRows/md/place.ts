// A block by its place in a row's Markdown, as a press (`block:PLACE:copy`) and an ask for its colours name it.
import type { MetalBlock, MetalListItem } from "./schema";

/// The block at `place`: its indexes from the top, an item's before its child's.
export function blockAt(md: readonly MetalBlock[] | undefined, place: string): MetalBlock | undefined {
  let blocks = md;
  let items: readonly MetalListItem[] | undefined;
  let block: MetalBlock | undefined;
  for (const index of place.split(".").map(Number)) {
    if (items) {
      blocks = items[index]?.c;
      items = undefined;
      continue;
    }
    block = blocks?.[index];
    items = block?.b === "l" ? block.items : undefined;
    blocks = block?.b === "q" ? block.c : undefined;
  }
  return block;
}
