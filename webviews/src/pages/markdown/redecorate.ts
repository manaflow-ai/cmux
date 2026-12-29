// The decoration plugins redraw only the top-level blocks a change touched. A reload of a file
// appended to replaces its last blocks; redrawing every block of a 1 MB file on each took 250 ms
// (bench/markdown-viewer-stress.bench.ts, reload-1m), most of it building the decoration set again.
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import type { Transaction } from "@milkdown/kit/prose/state";
import { type Decoration, DecorationSet } from "@milkdown/kit/prose/view";

/** A range of whole top-level blocks of a document: from the start of one to the end of another. */
export type BlockRange = { from: number; to: number };

/**
 * The most top-level blocks one set is built over. prosemirror-view's `DecorationSet.create` and
 * `add` check each decoration given against each top-level node of the document they are given
 * (`takeSpansForNode`), so one call over a 1 MB file was quadratic; a call per chunk, over only
 * the chunk's blocks (`chunkOf`), is linear.
 */
const CHUNK_BLOCKS = 64;

/** The top-level block of `doc` containing or starting at `pos` (walks from the end when past midpoint). */
export function topBlockAt(doc: ProseNode, pos: number): { index: number; start: number; end: number } | null {
  const count = doc.childCount;
  if (count === 0) return null;
  const size = doc.content.size;
  const clamped = Math.max(0, Math.min(pos, size));
  if (clamped >= size) return { index: count, start: size, end: size };
  if (clamped > size >> 1) {
    let end = size;
    for (let index = count - 1; index >= 0; index--) {
      const start = end - doc.child(index).nodeSize;
      if (clamped >= start) return { index, start, end };
      end = start;
    }
  }
  let start = 0;
  for (let index = 0; index < count; index++) {
    const end = start + doc.child(index).nodeSize;
    if (clamped < end) return { index, start, end };
    start = end;
  }
  return { index: count, start: size, end: size };
}

/** The whole top-level blocks of `doc` that `from`..`to` touches. */
export function blocksAround(doc: ProseNode, from: number, to: number): BlockRange {
  const size = doc.content.size;
  const startPos = Math.max(0, Math.min(from, size));
  const endPos = Math.max(0, Math.min(to, size));
  const startBlock = topBlockAt(doc, startPos);
  const endBlock = endPos === startPos ? startBlock : topBlockAt(doc, endPos);
  return {
    from: startBlock ? startBlock.start : startPos,
    to: endBlock ? (endPos > endBlock.start ? endBlock.end : endBlock.start) : endPos,
  };
}

/**
 * The meta of a transaction that puts one slice of a long file in (MarkdownEditor.loadInSlices):
 * "part" for each before the last, which draws nothing, and "last", which draws the whole document.
 * prosemirror-view finds a top-level node's decorations with a scan from the first decorated node
 * (`forChild`), so each slice's view update costs the square of the decorated blocks: a 1 MB file
 * drawn slice by slice loaded in 7.8 s, drawn once at the end in 5.5 s.
 */
export const SLICE_META = "cmuxMarkdownSlice";

/** The top-level blocks of `tr.doc` that `tr`'s steps changed, in order and merged. */
export function changedBlocks(tr: Transaction): BlockRange[] {
  const slice = tr.getMeta(SLICE_META) as "part" | "last" | undefined;
  if (slice === "part") return [];
  if (slice === "last") return [{ from: 0, to: tr.doc.content.size }];
  const maps = tr.mapping.maps;
  if (maps.length === 0) return [];
  const ranges: BlockRange[] = [];
  for (let index = 0; index < maps.length; index += 1) {
    const map = maps[index]!;
    const rest = index + 1 < maps.length ? tr.mapping.slice(index + 1) : undefined;
    map.forEach((_oldFrom, _oldTo, from, to) => {
      const mappedFrom = rest ? rest.map(from, -1) : from;
      const mappedTo = rest ? rest.map(to, 1) : to;
      ranges.push(blocksAround(tr.doc, mappedFrom, mappedTo));
    });
  }
  return mergeRanges(ranges);
}

/** `ranges` sorted, with the ones that overlap or touch made one. */
export function mergeRanges(ranges: readonly BlockRange[]): BlockRange[] {
  const len = ranges.length;
  if (len === 0) return [];
  if (len === 1) return [{ from: ranges[0]!.from, to: ranges[0]!.to }];
  const sorted = ranges.slice().sort((a, b) => a.from - b.from);
  const merged: BlockRange[] = [{ from: sorted[0]!.from, to: sorted[0]!.to }];
  for (let i = 1; i < len; i += 1) {
    const range = sorted[i]!;
    const last = merged[merged.length - 1]!;
    if (range.from <= last.to) {
      if (range.to > last.to) last.to = range.to;
    } else {
      merged.push({ from: range.from, to: range.to });
    }
  }
  return merged;
}

/**
 * `doc` as `DecorationSet.create` and `add` see it: only its top-level blocks `first` to before
 * `end`, the first at `offset`. Every other property is the document's own, so a set built over it
 * is a set of `doc`, given decorations only in those blocks.
 */
function chunkOf(doc: ProseNode, first: number, end: number, offset: number): ProseNode {
  const chunk = Object.create(doc) as ProseNode;
  chunk.forEach = (visit) => {
    let at = offset;
    for (let index = first; index < end; index++) {
      const child = doc.child(index);
      visit(child, at, index);
      at += child.nodeSize;
    }
  };
  chunk.nodesBetween = (from, to, visit, startPos = 0) => {
    let pos = offset;
    for (let index = first; index < end && pos < to; index++) {
      const child = doc.child(index);
      const childEnd = pos + child.nodeSize;
      if (childEnd > from && visit(child, startPos + pos, doc, index) !== false && child.content.size) {
        const innerStart = pos + 1;
        child.nodesBetween(
          Math.max(0, from - innerStart),
          Math.min(child.content.size, to - innerStart),
          visit,
          startPos + innerStart,
        );
      }
      pos = childEnd;
    }
  };
  return chunk;
}

/** `set` with the decorations `decorate` draws for the whole blocks `from`..`to` of `doc` added, a chunk at a time (a few blocks a change). */
function addDrawn(
  set: DecorationSet,
  doc: ProseNode,
  from: number,
  to: number,
  decorate: (from: number, to: number, scope: ProseNode) => Decoration[],
): DecorationSet {
  const firstAt = topBlockAt(doc, from);
  let index = firstAt ? firstAt.index : doc.childCount;
  let start = from;
  while (start < to && index < doc.childCount) {
    const first = index;
    let end = start;
    while (end < to && index < doc.childCount && index - first < CHUNK_BLOCKS) end += doc.child(index++).nodeSize;
    const chunk = chunkOf(doc, first, index, start);
    const drawn = decorate(start, end, chunk);
    if (drawn.length) set = set.add(chunk, drawn);
    start = end;
  }
  return set;
}

/** A set's own decorations and its children (start, end, set; three entries each): prosemirror-view's own fields. */
type SetParts = { local: readonly Decoration[]; children: readonly unknown[] };
/** prosemirror-view's constructor (internal): a set from its own decorations and its children. */
const SetOf = DecorationSet as unknown as new (local: Decoration[], children: unknown[]) => DecorationSet;

/**
 * Replaces the linear scan in prosemirror-view's `DecorationSet.forChild` with a monotonic cursor +
 * binary search over `children` triples `[start, end, childSet]` when a set holds many decorated
 * top-level blocks and no top-level inline decorations that span child boundaries.
 */
function indexForChild(set: DecorationSet): DecorationSet {
  if (set === DecorationSet.empty || Object.hasOwn(set, "forChild")) return set;
  const parts = set as unknown as SetParts;
  const children = parts.children;
  if (children.length <= 24) return set;
  const local = parts.local;
  for (let i = 0; i < local.length; i++) {
    if ((local[i] as unknown as { inline?: boolean }).inline) return set;
  }
  let cursor = 0;
  (set as unknown as { forChild(offset: number, node: ProseNode): DecorationSet }).forChild = (
    offset: number,
    node: ProseNode,
  ): DecorationSet => {
    if (node.isLeaf) return DecorationSet.empty;
    const len = children.length;
    if (cursor < len) {
      const cur = children[cursor] as number;
      if (cur === offset) {
        const found = children[cursor + 2] as DecorationSet;
        cursor += 3;
        return found;
      }
      if (cur > offset && (cursor === 0 || (children[cursor - 3] as number) < offset)) {
        return DecorationSet.empty;
      }
    }
    let lo = 0;
    let hi = (len / 3) | 0;
    while (lo < hi) {
      const mid = (lo + hi) >>> 1;
      if ((children[mid * 3] as number) < offset) lo = mid + 1;
      else hi = mid;
    }
    cursor = lo * 3;
    if (cursor < len && (children[cursor] as number) === offset) {
      const found = children[cursor + 2] as DecorationSet;
      cursor += 3;
      return found;
    }
    return DecorationSet.empty;
  };
  return set;
}

/** Highest top-level block end and local decoration end in `set` (-1 when absent). */
function decorationBounds(set: DecorationSet): { childEnd: number; localEnd: number } {
  const parts = set as unknown as SetParts;
  const children = parts.children;
  const childEnd = children.length >= 3 ? (children[children.length - 2] as number) : -1;
  let localEnd = -1;
  const local = parts.local;
  for (let i = 0; i < local.length; i++) {
    const to = local[i]!.to;
    if (to > localEnd) localEnd = to;
  }
  return { childEnd, localEnd };
}

/**
 * True when every changed range in `tr` leaves `set` untouched: at or after the last decorated
 * child block (`oldStart >= childEnd`) and strictly after every top-level local decoration
 * (`oldStart > localEnd`).
 */
function changesAfterSet(tr: Transaction, set: DecorationSet): boolean {
  const { childEnd, localEnd } = decorationBounds(set);
  if (childEnd < 0 && localEnd < 0) return true;
  const maps = tr.mapping.maps;
  let ok = true;
  for (let i = 0; i < maps.length && ok; i++) {
    maps[i]!.forEach((oldStart) => {
      if (oldStart < childEnd || oldStart <= localEnd) ok = false;
    });
  }
  return ok;
}

/**
 * The decorations `decorate` draws for all of `doc`. Each chunk's set is built over only its
 * blocks, and the chunks' parts are joined into one set: `add` copies the set's children each
 * time, so adding chunk by chunk to a 10 MB file's set was quadratic too (a 5.5 s task).
 */
export function decorateAll(
  doc: ProseNode,
  decorate: (from: number, to: number, scope: ProseNode) => Decoration[],
): DecorationSet {
  const local: Decoration[] = [];
  const children: unknown[] = [];
  let start = 0;
  for (let index = 0; index < doc.childCount;) {
    const first = index;
    let end = start;
    while (index < doc.childCount && index - first < CHUNK_BLOCKS) end += doc.child(index++).nodeSize;
    const chunk = chunkOf(doc, first, index, start);
    const drawn = decorate(start, end, chunk);
    if (drawn.length) {
      // Built over the chunk, a set's positions are the document's: its parts join in order.
      const parts = DecorationSet.create(chunk, drawn) as unknown as SetParts;
      for (let i = 0; i < parts.local.length; i += 1) local.push(parts.local[i]!);
      for (let i = 0; i < parts.children.length; i += 1) children.push(parts.children[i]!);
    }
    start = end;
  }
  return local.length || children.length ? indexForChild(new SetOf(local, children)) : DecorationSet.empty;
}

/**
 * `previous` mapped through `tr`, with the decorations of the blocks in `ranges` drawn again by
 * `decorate` (which draws the blocks between two positions). When the ranges are most of the
 * document, all of it is drawn again: `remove` also checks each decoration against each block.
 */
export function redecorate(
  previous: DecorationSet,
  tr: Transaction,
  ranges: readonly BlockRange[],
  decorate: (from: number, to: number, scope: ProseNode) => Decoration[],
): DecorationSet {
  const doc = tr.doc;
  let covered = 0;
  for (const range of ranges) covered += range.to - range.from;
  if (covered * 2 > doc.content.size) return decorateAll(doc, decorate);
  let set = changesAfterSet(tr, previous) ? previous : previous.map(tr.mapping, doc);
  for (const { from, to } of ranges) {
    // A block's decorations start in it; the next block's may start where this one ends.
    const bounds = decorationBounds(set);
    if (from < bounds.childEnd || from <= bounds.localEnd) {
      const found = set.find(from, to);
      let stale: Decoration[] | undefined;
      for (let i = 0; i < found.length; i += 1) {
        const decoration = found[i]!;
        if (decoration.from >= from && decoration.from < to) {
          if (!stale) stale = [];
          stale.push(decoration);
        }
      }
      if (stale) set = set.remove(stale);
    }
    set = addDrawn(set, doc, from, to, decorate);
  }
  return indexForChild(set);
}
