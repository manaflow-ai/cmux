// Shared virtual-text copy coordinator for the Artifacts page (TextPreview and DiffLines): when a
// selection crosses unmounted lines in one or more virtualized text blocks, reads the unmounted
// runs from each block's model and the selectable DOM around/between them through the selection
// (omitting user-select: none controls), restoring the person's selection and direction afterward.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

const LEADING_NL_RE = /^\n/;
const TRAILING_NL_RE = /\n$/;

/** A place in a virtualized line list: a line's index and a character offset in its copied text. */
export interface VirtualLinePoint {
  line: number;
  char: number;
}

/** Threshold above which a file's text preview mounts only lines near the viewport. */
export const TEXT_WINDOW_LINES = 200;

/** Splits raw file text into logical lines, tracking a single trailing newline terminator. */
export function splitTextLines(text: string): { lines: string[]; trailingNewline: boolean } {
  if (text.length === 0) return { lines: [], trailingNewline: false };
  const trailingNewline = text.charCodeAt(text.length - 1) === 10;
  const parts = text.split("\n");
  if (trailingNewline) parts.pop();
  return { lines: parts, trailingNewline };
}

/** The text of `lines` from `start` to `end` (its char may pass the line's end), as the browser copies rows. */
export function copiedTextLines(lines: readonly string[], start: VirtualLinePoint, end: VirtualLinePoint): string {
  const out: string[] = [];
  for (let at = start.line; at <= end.line && at < lines.length; at++) {
    const text = lines[at]!;
    out.push(text.slice(at === start.line ? start.char : 0, at === end.line ? end.char : undefined));
  }
  return out.join("\n");
}

/** Where a selection's boundary falls in a virtualized line container; undefined when it cannot say. */
export function pointOf(
  root: HTMLElement,
  node: Node,
  offset: number,
  edge: "start" | "end",
  count: number,
  lineSelector = "[data-line]",
): VirtualLinePoint | undefined {
  if (count === 0) return undefined;
  const lastLine = () => ({ line: count - 1, char: Number.POSITIVE_INFINITY });
  // Outside the lines: the selection starts above them or ends below them.
  if (node !== root && !root.contains(node)) return edge === "start" ? { line: 0, char: 0 } : lastLine();
  const element = node.nodeType === 1 ? (node as Element) : node.parentElement;
  const row = element?.closest<HTMLElement>(lineSelector);
  if (row && root.contains(row)) {
    const before = row.ownerDocument.createRange();
    before.setStart(row, 0);
    before.setEnd(node, offset);
    return { line: Number(row.dataset.index), char: before.toString().length };
  }
  // Between rows: at the child `offset` points to (a row, or a block standing in for lines).
  const container = node === root ? root : (element?.closest<HTMLElement>("[data-gap]") ?? undefined);
  if (!container) return undefined;
  if (container !== root) {
    // Inside a block standing in for lines: the selection holds them all. Select-all ends here, in
    // the block below the window, in Chromium and WebKit.
    if (edge === "start") return { line: Number(container.dataset.gap), char: 0 };
    const next = (container.nextElementSibling as HTMLElement | null)?.dataset.index;
    return next === undefined ? lastLine() : { line: Number(next) - 1, char: Number.POSITIVE_INFINITY };
  }
  const next = root.childNodes[offset] as HTMLElement | undefined;
  const at = next?.dataset?.index ?? next?.dataset?.gap;
  if (at === undefined) return edge === "start" ? { line: count, char: 0 } : lastLine();
  const line = Number(at);
  return edge === "start" ? { line, char: 0 } : { line: line - 1, char: Number.POSITIVE_INFINITY };
}

export interface VirtualTextBlock {
  getRoot: () => HTMLElement | null;
  lineSelector: string;
  lineCount: () => number;
  mountedCount: (startLine: number, endLine: number) => number;
  sliceText: (start: VirtualLinePoint, end: VirtualLinePoint) => string;
  trailingNewline?: boolean;
}

interface DocumentRegistry {
  blocks: Set<VirtualTextBlock>;
  dispose: () => void;
}

const registries = new WeakMap<Document, DocumentRegistry>();

/** Reads a non-virtual DOM range through `selection` so unselectable chrome is excluded and block breaks are kept. */
function readRangeThroughSelection(selection: Selection, part: Range): string {
  selection.setBaseAndExtent(part.startContainer, part.startOffset, part.endContainer, part.endOffset);
  return selection.toString();
}

function handleDocumentCopy(doc: Document, blocks: Set<VirtualTextBlock>, event: ClipboardEvent): void {
  const selection = doc.getSelection();
  if (!selection || selection.rangeCount === 0 || selection.isCollapsed) return;
  const range = selection.getRangeAt(0).cloneRange();

  const intersecting: { block: VirtualTextBlock; root: HTMLElement }[] = [];
  for (const block of blocks) {
    const root = block.getRoot();
    if (root && root.isConnected && range.intersectsNode(root)) intersecting.push({ block, root });
  }
  if (intersecting.length === 0) return;

  if (intersecting.length > 1) {
    intersecting.sort((a, b) => {
      if (a.root === b.root) return 0;
      const pos = a.root.compareDocumentPosition(b.root);
      return pos & Node.DOCUMENT_POSITION_FOLLOWING ? -1 : 1;
    });
  }

  const resolved: {
    block: VirtualTextBlock;
    root: HTMLElement;
    start: VirtualLinePoint;
    end: VirtualLinePoint;
  }[] = [];
  let anyUnmounted = false;
  for (const { block, root } of intersecting) {
    const count = block.lineCount();
    const start = pointOf(root, range.startContainer, range.startOffset, "start", count, block.lineSelector);
    const end = pointOf(root, range.endContainer, range.endOffset, "end", count, block.lineSelector);
    if (!start || !end || end.line < start.line) continue;
    const allMounted = block.mountedCount(start.line, end.line) === end.line - start.line + 1;
    if (!allMounted) anyUnmounted = true;
    resolved.push({ block, root, start, end });
  }
  // Every line crossed in every intersecting block is mounted: let the browser copy natively.
  if (resolved.length === 0 || !anyUnmounted) return;

  const first = resolved[0]!;
  const last = resolved[resolved.length - 1]!;
  const canReadSelection = Boolean(selection.anchorNode && selection.focusNode);
  const anchorNode = selection.anchorNode;
  const anchorOffset = selection.anchorOffset;
  const focusNode = selection.focusNode;
  const focusOffset = selection.focusOffset;
  const kept = selection.getRangeAt(0);
  const forward = kept.startContainer === anchorNode && kept.startOffset === anchorOffset;

  const readSegment = (part: Range, trimStart: boolean, trimEnd: boolean): string => {
    let text = canReadSelection ? readRangeThroughSelection(selection, part) : part.toString();
    if (trimStart) text = text.replace(LEADING_NL_RE, "");
    if (trimEnd) text = text.replace(TRAILING_NL_RE, "");
    return text;
  };

  const parts: string[] = [];
  let hasAfter = false;
  try {
    if (!first.root.contains(range.startContainer)) {
      const before = doc.createRange();
      before.setStart(range.startContainer, range.startOffset);
      before.setEndBefore(first.root);
      const text = readSegment(before, false, true);
      if (text) parts.push(text);
    }

    for (let i = 0; i < resolved.length; i++) {
      const entry = resolved[i]!;
      parts.push(entry.block.sliceText(entry.start, entry.end));
      if (i + 1 < resolved.length) {
        const between = doc.createRange();
        between.setStartAfter(entry.root);
        between.setEndBefore(resolved[i + 1]!.root);
        const text = readSegment(between, true, true);
        if (text) parts.push(text);
      }
    }

    if (!last.root.contains(range.endContainer)) {
      const after = doc.createRange();
      after.setStartAfter(last.root);
      after.setEnd(range.endContainer, range.endOffset);
      const text = readSegment(after, true, false);
      if (text) {
        parts.push(text);
        hasAfter = true;
      }
    }
  } finally {
    if (canReadSelection && anchorNode && focusNode) {
      // A forward selection gets its own range back (whoever holds it still holds the selection's);
      // a backward one, its anchor and focus.
      if (forward) {
        selection.removeAllRanges();
        selection.addRange(kept);
      } else {
        selection.setBaseAndExtent(anchorNode, anchorOffset, focusNode, focusOffset);
      }
    }
  }

  let output = parts.join("\n");
  if (!hasAfter && last.block.trailingNewline && last.end.char === Number.POSITIVE_INFINITY) {
    output += "\n";
  }
  event.clipboardData?.setData("text/plain", output);
  event.preventDefault();
}

/** Registers a virtualized text block for coordinated copy across unmounted lines. */
export function registerVirtualCopy(doc: Document, block: VirtualTextBlock): () => void {
  let registry = registries.get(doc);
  if (!registry) {
    const blocks = new Set<VirtualTextBlock>();
    const listener = (event: ClipboardEvent) => handleDocumentCopy(doc, blocks, event);
    let attached = false;
    const attach = () => {
      if (attached) return;
      doc.addEventListener("copy", listener);
      attached = true;
    };
    const detach = () => {
      if (!attached) return;
      doc.removeEventListener("copy", listener);
      attached = false;
    };
    if (!isPageHidden(doc)) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    }, doc);
    registry = {
      blocks,
      dispose: () => {
        stopVisibility();
        detach();
      },
    };
    registries.set(doc, registry);
  }
  registry.blocks.add(block);
  return () => {
    const current = registries.get(doc);
    if (!current) return;
    current.blocks.delete(block);
    if (current.blocks.size === 0) {
      current.dispose();
      registries.delete(doc);
    }
  };
}
