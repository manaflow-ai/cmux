// Minimal-change save path. A WYSIWYG editor that serializes its whole document rewrites the user's
// file (Milkdown's serializer left only 33 of 35 real repo markdown files unchanged with no edit:
// escaping, list spacing, table padding, front matter, reference definitions). So the editor keeps
// each top-level block's exact source text, and a save writes it back for every unchanged block.
// Only edited or new blocks are serialized; gaps between kept blocks stay as they were.
//
// Parsing: remark positions (the same remark Milkdown uses, before its transforms) split the source
// into top-level blocks, each transformed and parsed alone so the block -> node map is exact. Text no
// block covers (front matter, reference definitions, anything without a node) becomes a `cmux_raw`
// block holding it verbatim, so nothing is invisible or lost on save.
import type { Node as ProseNode, Schema } from "@milkdown/kit/prose/model";

/** A remark processor as Milkdown's `remarkCtx` holds it. */
export interface RemarkLike {
  parse(text: string): MdastRoot;
  runSync(tree: MdastRoot, file?: string): MdastRoot;
}

export interface MdastNode {
  type: string;
  children?: MdastNode[];
  value?: string;
  position?: { start: { offset?: number }; end: { offset?: number } };
  [key: string]: unknown;
}

export interface MdastRoot extends MdastNode {
  type: "root";
  children: MdastNode[];
}

/** Builds ProseMirror nodes from a transformed mdast root (Milkdown's ParserState). */
export type BuildNodes = (root: MdastRoot) => readonly ProseNode[];

/** Serializes top-level nodes to markdown (Milkdown's serializer). */
export type SerializeNodes = (nodes: readonly ProseNode[]) => string;

export type RawKind = "frontmatter" | "definition" | "html" | "source";

export const RAW_NODE = "cmux_raw";

/** One top-level source block: its text range and parsed nodes. */
export interface SourceBlock {
  start: number;
  end: number;
  nodes: readonly ProseNode[];
}

/** A parsed source: blocks in order plus the text around them. */
export interface SourceMap {
  text: string;
  blocks: readonly SourceBlock[];
}

const FRONT_MATTER = /^(---|\+\+\+)[ \t]*\r?\n([\s\S]*?\r?\n)?\1[ \t]*(?:\r?\n|$)/;

/** Full source length of the front matter (YAML `---` or TOML `+++`) at the start of `text`. */
export function frontMatterLength(text: string): number {
  const match = FRONT_MATTER.exec(text.startsWith("﻿") ? text.slice(1) : text);
  if (!match) return 0;
  return match[0].length + (text.startsWith("﻿") ? 1 : 0);
}

/** Splits a front matter block into its fence and editable body. */
export function splitFrontMatter(source: string): { fence: string; body: string } {
  const text = source.replace(/^﻿/, "");
  const fence = text.startsWith("+++") ? "+++" : "---";
  const firstBreak = text.indexOf("\n");
  const close = text.lastIndexOf(fence);
  const body = firstBreak >= 0 && close > firstBreak ? text.slice(firstBreak + 1, close) : "";
  return { fence, body: body.replace(/\r?\n$/, "") };
}

function offsetOf(node: MdastNode, which: "start" | "end"): number | undefined {
  const offset = node.position?.[which]?.offset;
  return typeof offset === "number" ? offset : undefined;
}

function rawKindOf(source: string): RawKind {
  if (/^\[[^\]]+\]:\s/.test(source.trim())) return "definition";
  if (source.trim().startsWith("<")) return "html";
  return "source";
}

/**
 * List items indented this far. List parsing grows about cubically with nesting
 * (bench/markdown-viewer-stress.bench.ts: 300 levels 1.1 s, 1,000 levels 45 s, then a stack
 * overflow drawing it), so such a list shows as source.
 */
const DEEP_LIST_LINE = /^[ \t]{128,}(?:[-*+]|\d{1,9}[.)])(?:[ \t]|$)/m;

/**
 * The run around the first too-deep list item, bounded by top-level block starts (column 0 after a
 * blank line, or the text's ends). A later deep item is the next run (parseSourceMap handles the
 * rest). Null when none is that deep.
 */
function deepListRegion(text: string): { start: number; end: number } | null {
  const first = DEEP_LIST_LINE.exec(text);
  if (!first) return null;
  const TOP = /\n[ \t]*\r?\n(?=[^ \t\r\n])/g;
  let start = 0;
  let end = text.length;
  for (let match = TOP.exec(text); match; match = TOP.exec(text)) {
    const at = match.index + match[0].length;
    if (at <= first.index) start = at;
    else {
      end = at;
      break;
    }
  }
  return { start, end };
}

/** `blocks` of a slice starting at `by`, moved to offsets in the full text. */
function shiftBlocks(blocks: readonly SourceBlock[], by: number): SourceBlock[] {
  return by === 0 ? [...blocks] : blocks.map((block) => ({ ...block, start: block.start + by, end: block.end + by }));
}

/**
 * A reference or footnote definition line. Such a text is parsed whole: a definition resolves
 * links in earlier blocks, which `reparseTail` would keep.
 */
export const DEFINITION_LINE = /^ {0,3}\[[^\]\n]+\]:/m;

/**
 * Re-parses `text` from the first block a change can reach. `previous` holds blocks of an earlier
 * text sharing its first `same` characters (an appended file, or the next slice of a long one).
 * Blocks ending before `same` are final except the last, re-parsed because the change may continue
 * it (setext underline, indented paragraph joining a list item, unclosed fence). Returns how many
 * of `previous` stay and the new blocks at offsets in `text`. Texts with definitions
 * (DEFINITION_LINE) must be parsed whole instead.
 */
export function reparseTail(
  previous: readonly SourceBlock[],
  text: string,
  same: number,
  remark: RemarkLike,
  build: BuildNodes,
  raw: (kind: RawKind, value: string) => ProseNode,
): { kept: number; tail: SourceBlock[] } {
  // Blocks are ordered, so those ending before `same` are a prefix: binary search its length.
  let lo = 0;
  let hi = previous.length;
  while (lo < hi) {
    const mid = (lo + hi) >> 1;
    if (previous[mid]!.end < same) lo = mid + 1;
    else hi = mid;
  }
  const kept = Math.max(0, lo - 1);
  // Front matter is only the first block, so with nothing kept, parse everything again.
  if (kept === 0) return { kept: 0, tail: [...parseSourceMap(text, remark, build, raw).blocks] };
  const from = previous[kept - 1]!.end;
  const tail = parseSourceMap(text.slice(from), remark, build, raw, { frontMatter: false });
  return { kept, tail: shiftBlocks(tail.blocks, from) };
}

/**
 * Splits `text` into blocks: front matter, remark's top-level nodes, and uncovered non-whitespace
 * text as raw blocks. HTML blocks and definitions are raw too (Milkdown has no block node for
 * either).
 */
export function parseSourceMap(
  text: string,
  remark: RemarkLike,
  build: BuildNodes,
  raw: (kind: RawKind, value: string) => ProseNode,
  { frontMatter = true }: { frontMatter?: boolean } = {},
): SourceMap {
  const deep = deepListRegion(text);
  if (deep) {
    // Source for the deep list; the rest (which may hold another) is parsed after it.
    const before = parseSourceMap(text.slice(0, deep.start), remark, build, raw, { frontMatter });
    const source = text.slice(deep.start, deep.end).trimEnd();
    const after = parseSourceMap(text.slice(deep.end), remark, build, raw, { frontMatter: false });
    const blocks: SourceBlock[] = [...before.blocks];
    if (source.trim()) {
      const start = deep.start + (source.length - source.trimStart().length);
      blocks.push({ start, end: deep.start + source.length, nodes: [raw("source", source.trim())] });
    }
    blocks.push(...shiftBlocks(after.blocks, deep.end));
    return { text, blocks };
  }
  const blocks: SourceBlock[] = [];
  const fmLength = frontMatter ? frontMatterLength(text) : 0;
  if (fmLength > 0) {
    const source = text.slice(0, fmLength).replace(/\r?\n$/, "");
    blocks.push({ start: 0, end: source.length, nodes: [raw("frontmatter", splitFrontMatter(source).body)] });
  }
  // Blank the front matter (same length and line breaks) so positions stay absolute.
  const body = fmLength > 0 ? text.slice(0, fmLength).replace(/[^\r\n]/g, " ") + text.slice(fmLength) : text;
  const tree = remark.parse(body);
  const definitionsById = new Map<string, MdastNode>();
  for (let i = 0; i < tree.children.length; i += 1) {
    const child = tree.children[i]!;
    if (child.type !== "definition") continue;
    const id = String(child.identifier ?? "");
    if (id && !definitionsById.has(id)) definitionsById.set(id, child);
  }
  let cursor = fmLength > 0 ? blocks[0].end : 0;

  const pushRawGap = (from: number, to: number) => {
    const gap = text.slice(from, to);
    const lead = gap.length - gap.trimStart().length;
    const trimmed = gap.trim();
    if (!trimmed) return;
    const start = from + lead;
    const end = start + trimmed.length;
    blocks.push({ start, end, nodes: [raw(rawKindOf(trimmed), trimmed)] });
  };

  for (const child of tree.children) {
    const start = offsetOf(child, "start");
    const end = offsetOf(child, "end");
    if (start === undefined || end === undefined || start < cursor) continue;
    pushRawGap(cursor, start);
    const source = text.slice(start, end);
    let nodes: readonly ProseNode[];
    if (child.type === "definition") {
      nodes = [raw("definition", source)];
    } else if (child.type === "html") {
      nodes = [raw("html", source)];
    } else {
      // Transformed alone. Reference links keep their reference, so an edited paragraph writes
      // `[text][ref]` again.
      const root: MdastRoot = { type: "root", children: [resolveReferencesWithMap(child, definitionsById, body)] };
      let built: readonly ProseNode[] = [];
      try {
        built = build(remark.runSync(root, body));
      } catch {
        built = [];
      }
      nodes = built.length > 0 ? built : [raw("source", source)];
    }
    blocks.push({ start, end, nodes });
    cursor = end;
  }
  pushRawGap(cursor, text.length);
  return { text, blocks };
}

/** What a resolved reference link or image keeps, on `data.cmuxReference`. */
export interface ReferenceInfo {
  identifier: string;
  label: string;
  referenceType: string;
}

/**
 * Turns every `linkReference`/`imageReference` with a definition into a link or image, keeping the
 * reference on `data.cmuxReference` so the serializer can write it back. With `source` (the text the
 * positions point into), an autolink keeps its spelling on `data.cmuxAutolink`: "literal" for a
 * bare URL, "angle" for `<url>`.
 */
function resolveReferencesWithMap(node: MdastNode, byId: ReadonlyMap<string, MdastNode>, source?: string): MdastNode {
  if (byId.size === 0 && source === undefined) return node;
  const visitChildren = (children: readonly MdastNode[] | undefined): MdastNode[] | undefined => {
    if (!children) return undefined;
    let changed = false;
    let next: MdastNode[] | undefined;
    for (let i = 0; i < children.length; i += 1) {
      const child = children[i]!;
      const visited = visit(child);
      if (visited !== child) {
        if (!changed) {
          changed = true;
          next = children.slice(0, i);
        }
      }
      if (changed) next!.push(visited);
    }
    return changed ? next : (children as MdastNode[]);
  };
  const visit = (current: MdastNode): MdastNode => {
    if (byId.size > 0 && (current.type === "linkReference" || current.type === "imageReference")) {
      const id = String(current.identifier ?? "");
      const definition = byId.get(id);
      if (definition) {
        const reference: ReferenceInfo = {
          identifier: id,
          label: String(current.label ?? current.identifier ?? ""),
          referenceType: String(current.referenceType ?? "full"),
        };
        const base = {
          url: definition.url,
          title: definition.title ?? null,
          position: current.position,
          data: { cmuxReference: reference },
        };
        if (current.type === "imageReference") return { type: "image", alt: current.alt, ...base };
        const kids = current.children;
        return { type: "link", ...base, children: kids ? kids.map(visit) : [] };
      }
    }
    if (current.type === "link" && source !== undefined) {
      const start = offsetOf(current, "start");
      const first = start === undefined ? "" : source[start];
      const autolink = first === "<" ? "angle" : first && first !== "[" ? "literal" : undefined;
      if (autolink) {
        const data = { ...(current.data as Record<string, unknown> | undefined), cmuxAutolink: autolink };
        const kids = current.children;
        return { ...current, data, children: kids ? kids.map(visit) : [] };
      }
    }
    const kids = current.children;
    if (!kids) return current;
    const nextKids = visitChildren(kids);
    return nextKids === kids ? current : { ...current, children: nextKids };
  };
  return visit(node);
}

export function resolveReferences(node: MdastNode, definitions: readonly MdastNode[], source?: string): MdastNode {
  const byId = new Map<string, MdastNode>();
  for (let i = 0; i < definitions.length; i += 1) {
    const definition = definitions[i]!;
    const id = String(definition.identifier ?? "");
    if (id && !byId.has(id)) byId.set(id, definition);
  }
  return resolveReferencesWithMap(node, byId, source);
}

/** All nodes of a source map, in order. */
export function sourceMapNodes(map: SourceMap): ProseNode[] {
  const out: ProseNode[] = [];
  for (let i = 0; i < map.blocks.length; i += 1) {
    const nodes = map.blocks[i]!.nodes;
    for (let j = 0; j < nodes.length; j += 1) out.push(nodes[j]!);
  }
  return out;
}

/** Attributes recomputed from content (heading anchors); never a user edit. */
const DERIVED_ATTRS = new Set(["id"]);

/** Same block: equal type, marks, attrs (ignoring derived ones) and content. */
export function sameBlock(a: ProseNode, b: ProseNode): boolean {
  if (a === b) return true;
  if (a.type !== b.type || a.isText !== b.isText) return false;
  if (a.isText) return a.text === b.text && sameMarks(a, b);
  if (a.childCount !== b.childCount) return false;
  if (!sameMarks(a, b)) return false;
  const attrsA = a.attrs;
  const attrsB = b.attrs;
  if (attrsA !== attrsB) {
    for (const key in attrsA) {
      if (!Object.hasOwn(attrsA, key) || DERIVED_ATTRS.has(key)) continue;
      if (!sameJsonValue(attrsA[key], attrsB[key])) return false;
    }
    for (const key in attrsB) {
      if (!Object.hasOwn(attrsB, key) || Object.hasOwn(attrsA, key) || DERIVED_ATTRS.has(key)) continue;
      if (!sameJsonValue(attrsA[key], attrsB[key])) return false;
    }
  }
  for (let index = 0; index < a.childCount; index += 1) {
    if (!sameBlock(a.child(index), b.child(index))) return false;
  }
  return true;
}

function sameMarks(a: ProseNode, b: ProseNode): boolean {
  const ma = a.marks;
  const mb = b.marks;
  if (ma.length !== mb.length) return false;
  for (let i = 0; i < ma.length; i += 1) {
    if (!ma[i]!.eq(mb[i]!)) return false;
  }
  return true;
}

/** Largest LCS table alignNodes builds (4 MB of cells). */
const LCS_MAX_CELLS = 1 << 20;

/**
 * Matches baseline nodes to current nodes in order (LCS by `sameBlock` after the common prefix and
 * suffix; by node identity when the table would pass LCS_MAX_CELLS). Returns, per current node, its
 * baseline index or -1.
 */
export function alignNodes(baseline: readonly ProseNode[], current: readonly ProseNode[]): number[] {
  const match = Array.from({ length: current.length }, () => -1);
  let prefix = 0;
  while (prefix < baseline.length && prefix < current.length && sameBlock(baseline[prefix], current[prefix])) {
    match[prefix] = prefix;
    prefix++;
  }
  let suffix = 0;
  while (
    suffix < baseline.length - prefix &&
    suffix < current.length - prefix &&
    sameBlock(baseline[baseline.length - 1 - suffix], current[current.length - 1 - suffix])
  ) {
    match[current.length - 1 - suffix] = baseline.length - 1 - suffix;
    suffix++;
  }
  const b = baseline.slice(prefix, baseline.length - suffix);
  const c = current.slice(prefix, current.length - suffix);
  if (b.length === 0 || c.length === 0) return match;
  // Edits at both ends of a long file make the middle the whole file: the table is blocks x blocks,
  // 10 GB for 50,000 blocks. Past LCS_MAX_CELLS, match the middle by node identity in one pass (the
  // editor keeps the node object of every untouched block), then keep the longest increasing run
  // (n log n), which drops only moved blocks.
  if (b.length * c.length > LCS_MAX_CELLS) {
    const baseAt = new Map<ProseNode, number>();
    b.forEach((node, i) => baseAt.set(node, i));
    const pairs: { i: number; j: number }[] = [];
    c.forEach((node, j) => {
      const i = baseAt.get(node);
      if (i !== undefined) pairs.push({ i, j });
    });
    // Patience: tails[k] ends the best run of length k + 1; back links rebuild it.
    const tails: number[] = [];
    const back = new Int32Array(pairs.length).fill(-1);
    pairs.forEach(({ i }, p) => {
      let lo = 0;
      let hi = tails.length;
      while (lo < hi) {
        const mid = (lo + hi) >> 1;
        if (pairs[tails[mid]].i < i) lo = mid + 1;
        else hi = mid;
      }
      if (lo > 0) back[p] = tails[lo - 1];
      tails[lo] = p;
    });
    for (let p = tails.length ? tails[tails.length - 1] : -1; p >= 0; p = back[p])
      match[prefix + pairs[p].j] = prefix + pairs[p].i;
    return match;
  }
  // LCS table over the middle, which is small (edits since the last save).
  const rows = b.length + 1;
  const cols = c.length + 1;
  const table = new Uint32Array(rows * cols);
  for (let i = b.length - 1; i >= 0; i--) {
    for (let j = c.length - 1; j >= 0; j--) {
      table[i * cols + j] = sameBlock(b[i], c[j])
        ? table[(i + 1) * cols + j + 1] + 1
        : Math.max(table[(i + 1) * cols + j], table[i * cols + j + 1]);
    }
  }
  let i = 0;
  let j = 0;
  while (i < b.length && j < c.length) {
    if (sameBlock(b[i], c[j]) && table[i * cols + j] === table[(i + 1) * cols + j + 1] + 1) {
      match[prefix + j] = prefix + i;
      i++;
      j++;
    } else if (table[(i + 1) * cols + j] >= table[i * cols + j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  return match;
}

const hasBlankLine = (gap: string) => /\n[ \t]*\r?\n/.test(gap);
/** Separator beside a re-serialized block: the original gap if it has a blank line, else one. */
const blockGap = (gap: string | undefined) => (gap !== undefined && hasBlankLine(gap) ? gap : "\n\n");

/**
 * Markdown for `current`: original source for unchanged blocks, `serialize` for the rest. With no
 * edit the text is `map.text` exactly. The result is also the source map of that text, the
 * baseline for the next save.
 */
export function serializeWithSourceMap(
  map: SourceMap,
  current: readonly ProseNode[],
  serialize: SerializeNodes,
): SourceMap {
  const baseline: ProseNode[] = [];
  const blockOf: number[] = [];
  map.blocks.forEach((block, index) => {
    for (const node of block.nodes) {
      baseline.push(node);
      blockOf.push(index);
    }
  });
  const match = alignNodes(baseline, current);
  // A block is intact when all its nodes appear, in order and adjacent, in the current document.
  const firstNode: number[] = [];
  let offset = 0;
  for (const block of map.blocks) {
    firstNode.push(offset);
    offset += block.nodes.length;
  }
  // Position of each baseline node in one pass; `indexOf` per block was quadratic (seconds per save
  // of a 1 MB file).
  const currentAt = new Int32Array(baseline.length).fill(-1);
  match.forEach((base, at) => {
    if (base >= 0) currentAt[base] = at;
  });
  const intactAt = new Map<number, number>();
  map.blocks.forEach((block, index) => {
    const first = firstNode[index];
    if (block.nodes.length === 0) return;
    const at = currentAt[first];
    if (at < 0) return;
    for (let k = 1; k < block.nodes.length; k++) if (match[at + k] !== first + k) return;
    intactAt.set(at, index);
  });

  const gapBefore = (index: number) =>
    map.text.slice(index === 0 ? 0 : map.blocks[index - 1].end, map.blocks[index]?.start ?? map.text.length);
  const tail = map.blocks.length ? map.text.slice(map.blocks[map.blocks.length - 1].end) : map.text;

  type Piece = { kind: "block"; index: number } | { kind: "run"; text: string; after: number; nodes: ProseNode[] };
  const pieces: Piece[] = [];
  let lastBlock = -1;
  for (let j = 0; j < current.length;) {
    const index = intactAt.get(j);
    if (index !== undefined) {
      pieces.push({ kind: "block", index });
      lastBlock = index;
      j += map.blocks[index].nodes.length;
      continue;
    }
    const run: ProseNode[] = [];
    while (j < current.length && !intactAt.has(j)) run.push(current[j++]);
    const text = serialize(run).replace(/\s+$/, "");
    if (text) pieces.push({ kind: "run", text, after: lastBlock, nodes: run });
  }

  if (pieces.length === 0) return { text: map.blocks.length === 0 ? map.text : "", blocks: [] };
  // The next baseline: kept blocks keep their nodes; a serialized run is one block.
  const blocks: SourceBlock[] = [];
  // Text before the first block (whitespace or BOM) and after the last (whitespace; other text is a
  // raw block) is kept as it was.
  let out = map.blocks.length ? map.text.slice(0, map.blocks[0].start) : "";
  pieces.forEach((piece, position) => {
    const previous = pieces[position - 1];
    if (piece.kind === "block") {
      const gap = gapBefore(piece.index);
      if (previous?.kind === "block" && previous.index === piece.index - 1) out += gap;
      else if (previous) out += blockGap(gap);
      const block = map.blocks[piece.index];
      const start = out.length;
      out += map.text.slice(block.start, block.end);
      blocks.push({ start, end: out.length, nodes: block.nodes });
    } else {
      if (previous) out += blockGap(map.blocks[piece.after + 1] ? gapBefore(piece.after + 1) : undefined);
      const start = out.length;
      out += piece.text;
      blocks.push({ start, end: out.length, nodes: piece.nodes });
    }
  });
  return { text: out + tail, blocks };
}

/** The `cmux_raw` node for `schema`, holding `value` verbatim. */
export function rawNode(schema: Schema, kind: RawKind, value: string): ProseNode {
  const type = schema.nodes[RAW_NODE];
  return type.create({ kind }, value ? schema.text(value) : null);
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const t = typeof value;
  if (t !== "object" && t !== "bigint") return value;
  let current = value;
  const toJSON = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJSON === "function") current = toJSON.call(current, key);
  if (typeof current === "object" && current !== null) {
    if (current instanceof Number) return Number(current);
    if (current instanceof String) return String(current);
    if (current instanceof Boolean) return current.valueOf();
  }
  return current;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray && (isOmittedJsonProp(a) || isOmittedJsonProp(b))) {
    return isOmittedJsonProp(a) && isOmittedJsonProp(b);
  }
  const aNullish = a === null || (typeof a === "number" && !Number.isFinite(a)) || (inArray && isOmittedJsonProp(a));
  const bNullish = b === null || (typeof b === "number" && !Number.isFinite(b)) || (inArray && isOmittedJsonProp(b));
  if (aNullish || bNullish) return aNullish && bNullish;
  if (typeof a !== "object" || typeof b !== "object") return false;
  const aIsArr = Array.isArray(a);
  if (aIsArr !== Array.isArray(b)) return false;
  if (aIsArr) {
    const arrA = a as readonly unknown[];
    const arrB = b as readonly unknown[];
    if (arrA.length !== arrB.length) return false;
    for (let i = 0; i < arrA.length; i += 1) {
      const rawA = arrA[i];
      const rawB = arrB[i];
      if (rawA === rawB && (rawA === null || (typeof rawA !== "object" && typeof rawA !== "bigint"))) continue;
      if (!sameNormalizedJsonValue(normalizeJsonValue(rawA, String(i)), normalizeJsonValue(rawB, String(i)), true)) {
        return false;
      }
    }
    return true;
  }
  const objA = a as Record<string, unknown>;
  const objB = b as Record<string, unknown>;
  let aCount = 0;
  for (const key in objA) {
    if (!Object.hasOwn(objA, key)) continue;
    const rawA = objA[key];
    const tA = typeof rawA;
    if (rawA === null || tA === "string" || tA === "number" || tA === "boolean") {
      aCount += 1;
      if (!Object.hasOwn(objB, key)) return false;
      const rawB = objB[key];
      if (rawA === rawB) continue;
      const vb = normalizeJsonValue(rawB, key);
      if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(rawA, vb, false)) return false;
      continue;
    }
    const va = normalizeJsonValue(rawA, key);
    if (isOmittedJsonProp(va)) continue;
    aCount += 1;
    if (!Object.hasOwn(objB, key)) return false;
    const vb = normalizeJsonValue(objB[key], key);
    if (isOmittedJsonProp(vb) || !sameNormalizedJsonValue(va, vb, false)) return false;
  }
  let bCount = 0;
  for (const key in objB) {
    if (!Object.hasOwn(objB, key)) continue;
    const rawB = objB[key];
    const tB = typeof rawB;
    if (rawB === null || tB === "string" || tB === "number" || tB === "boolean") {
      bCount += 1;
    } else {
      const vb = normalizeJsonValue(rawB, key);
      if (typeof vb === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (!isOmittedJsonProp(vb)) bCount += 1;
    }
  }
  return aCount === bCount;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
