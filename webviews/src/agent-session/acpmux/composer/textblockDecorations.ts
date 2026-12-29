import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import type { StateField } from "@milkdown/kit/prose/state";
import { DecorationSet } from "@milkdown/kit/prose/view";

/// A plugin that recomputes whole textblocks can share the same edit tracking. Code blocks
/// stay plain. Each plugin keeps its own decoration set and decides how to read inline code.
export function textblockDecorations(
  redecorate: (set: DecorationSet, doc: ProseNode, block: ProseNode, pos: number) => DecorationSet,
): StateField<DecorationSet> {
  function refresh(set: DecorationSet, doc: ProseNode, from: number, to: number): DecorationSet {
    const size = doc.content.size;
    doc.nodesBetween(Math.max(0, Math.min(from, size)), Math.max(0, Math.min(to, size)), (node, pos) => {
      if (!node.isTextblock) return true;
      if (!node.type.spec.code) set = redecorate(set, doc, node, pos);
      return false;
    });
    return set;
  }

  return {
    init: (_config, { doc }) => refresh(DecorationSet.empty, doc, 0, doc.content.size),
    apply: (tr, value, _old, { doc }) => {
      if (!tr.docChanged) return value;
      let set = value.map(tr.mapping, doc);
      tr.mapping.maps.forEach((map, index) => {
        // Each step's new positions still need the subsequent steps to reach the final document.
        const later = tr.mapping.slice(index + 1);
        map.forEach((_oldFrom, _oldTo, newFrom, newTo) => {
          set = refresh(set, doc, later.map(newFrom, -1), later.map(newTo, 1));
        });
      });
      return set;
    },
  };
}
