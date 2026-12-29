// The source lines of a selection in the Markdown page (viewer-comments-DESIGN.md "Line ranges"):
// the page's source map says which source block holds the selection's first and last top-level
// node; inside each block the selection's first and last line text narrows the range to its lines.

/** A source map as `MarkdownEditor.snapshot()` returns it: blocks in document order. */
export interface QuoteSourceMap {
  text: string;
  blocks: readonly { start: number; end: number; nodes: readonly unknown[] }[];
}

/** A 1-based, inclusive line range. */
export interface QuoteLines {
  startLine: number;
  endLine: number;
}

function isAsciiSpace(code: number): boolean {
  return code === 32 || (code >= 9 && code <= 13);
}

function trimSpan(text: string, start: number, end: number): string {
  while (start < end) {
    const c = text.charCodeAt(start);
    if (c >= 128) return text.slice(start, end).trim();
    if (!isAsciiSpace(c)) break;
    start += 1;
  }
  while (end > start) {
    const c = text.charCodeAt(end - 1);
    if (c >= 128) return text.slice(start, end).trim();
    if (!isAsciiSpace(c)) break;
    end -= 1;
  }
  return start < end ? text.slice(start, end) : "";
}

function clampSliceIndex(index: number, len: number): number {
  if (index < 0) return Math.max(len + index, 0);
  return index > len ? len : index;
}

function indexOfInSlice(text: string, start: number, end: number, needle: string): number {
  const len = text.length;
  const s = clampSliceIndex(start, len);
  const e = clampSliceIndex(end, len);
  if (e - s < needle.length) return -1;
  const at = text.indexOf(needle, s);
  return at >= 0 && at + needle.length <= e ? at - s : -1;
}

function lastIndexOfInSlice(text: string, start: number, end: number, needle: string): number {
  const len = text.length;
  const s = clampSliceIndex(start, len);
  const e = clampSliceIndex(end, len);
  if (e - s < needle.length) return -1;
  const at = text.lastIndexOf(needle, e - needle.length);
  return at >= s ? at - s : -1;
}

/** The 1-based line of `offset` in `text`. */
function countNewlines(text: string, from: number, to: number): number {
  let count = 0;
  let pos = from;
  while (pos < to) {
    const nl = text.indexOf("\n", pos);
    if (nl === -1 || nl >= to) break;
    count += 1;
    pos = nl + 1;
  }
  return count;
}

/**
 * The lines of `map.text` that hold the selection: `firstTop` and `lastTop` are the indexes of the
 * top-level nodes at the selection's ends, `quoted` its text. Null when an index is out of range.
 */
export function quoteLines(map: QuoteSourceMap, firstTop: number, lastTop: number, quoted: string): QuoteLines | null {
  /** The block holding top-level node `index`: blocks cover the document's nodes in order. */
  if (firstTop < 0 || lastTop < 0) return null;
  let first: QuoteSourceMap["blocks"][number] | undefined;
  let last: QuoteSourceMap["blocks"][number] | undefined;
  let seen = 0;
  const blocks = map.blocks;
  for (let i = 0; i < blocks.length; i += 1) {
    const block = blocks[i]!;
    seen += block.nodes.length;
    if (!first && firstTop < seen) first = block;
    if (!last && lastTop < seen) last = block;
    if (first && last) break;
  }
  if (!first || !last) return null;

  const qLen = quoted.length;
  let headText = "";
  let headLineEnd = qLen;
  let pos = 0;
  while (pos < qLen) {
    const nl = quoted.indexOf("\n", pos);
    const lineEnd = nl === -1 ? qLen : nl;
    const trimmed = trimSpan(quoted, pos, lineEnd);
    if (trimmed) {
      headText = trimmed;
      headLineEnd = lineEnd;
      break;
    }
    if (nl === -1) break;
    pos = nl + 1;
  }

  let tailText = "";
  if (headText) {
    if (headLineEnd >= qLen) {
      tailText = headText;
    } else {
      let end = qLen;
      while (end > headLineEnd) {
        const nl = quoted.lastIndexOf("\n", end - 1);
        const lineStart = nl === -1 ? 0 : nl + 1;
        const trimmed = trimSpan(quoted, lineStart, end);
        if (trimmed) {
          tailText = trimmed;
          break;
        }
        if (nl === -1) break;
        end = nl;
      }
      if (!tailText) tailText = headText;
    }
  }

  // The first line's text inside the first block, the last line's inside the last block; text the
  // source writes differently (emphasis marks, an escaped character) keeps the block's own edge.
  const head = headText ? indexOfInSlice(map.text, first.start, first.end, headText) : -1;
  const tail = tailText ? lastIndexOfInSlice(map.text, last.start, last.end, tailText) : -1;
  const startOffset = head >= 0 ? first.start + head : first.start;
  const endOffset = tail >= 0 ? last.start + tail : Math.max(last.start, last.end - 1);
  const textLen = map.text.length;
  const clampedStart = startOffset < 0 ? 0 : startOffset > textLen ? textLen : startOffset;
  const clampedEnd = endOffset < 0 ? 0 : endOffset > textLen ? textLen : endOffset;
  const startLine = 1 + countNewlines(map.text, 0, clampedStart);
  const endLine =
    clampedEnd <= clampedStart ? startLine : startLine + countNewlines(map.text, clampedStart, clampedEnd);
  return { startLine, endLine };
}
