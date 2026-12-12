import { useCallback, useEffect, useLayoutEffect, useRef, useState, type PointerEvent, type RefObject } from "react";
import { defaultRangeExtractor, useVirtualizer, type Range as VirtualRange } from "@tanstack/react-virtual";
import { watchPress } from "./pressRelease";

/** A selection boundary in a diff's displayed lines. */
export interface DiffLinePoint {
  line: number;
  char: number;
}

/** A line's height before the first one is measured (caption text, 14 px lines). */
const LINE_ESTIMATE = 14;
/** At least this many lines above and below the visible ones; else one viewport each side. */
const MIN_OVERSCAN = 10;

const NONE: readonly number[] = [];
const sameLines = (a: readonly number[], b: readonly number[]) =>
  a.length === b.length && a.every((at, index) => at === b[index]);

/** The index of the line under `root` that holds `node`, or -1. */
function lineOf(root: HTMLElement | null, node: Node | null): number {
  if (!root || !node || !root.contains(node)) return -1;
  const row = (node.nodeType === 1 ? (node as Element) : node.parentElement)?.closest<HTMLElement>("[data-line]");
  return row && root.contains(row) ? Number(row.dataset.index) : -1;
}

/** The closest element above `node` that scrolls vertically. */
function scrollParentOf(node: HTMLElement): HTMLElement {
  for (let at = node.parentElement; at; at = at.parentElement) {
    const overflow = at.ownerDocument.defaultView?.getComputedStyle(at).overflowY;
    if (overflow === "auto" || overflow === "scroll" || overflow === "overlay") return at;
  }
  return node;
}

interface VirtualDiffLinesOptions {
  body: RefObject<HTMLDivElement | null>;
  count: number;
  readCopy: (start: DiffLinePoint, end: DiffLinePoint) => string;
  /** The horizontal wrapper, when one sits between the lines and their vertical scroller. */
  scrollFrom?: RefObject<HTMLDivElement | null>;
  cloneCopyRange?: boolean;
}

export function useVirtualDiffLines({ body, count, readCopy, scrollFrom, cloneCopyRange }: VirtualDiffLinesOptions) {
  const anchor = scrollFrom ?? body;
  const viewport = useRef<HTMLElement | null>(null);
  const findViewport = useCallback(() => {
    if (!viewport.current && anchor.current) viewport.current = scrollParentOf(anchor.current);
    return viewport.current;
  }, [anchor]);

  // Where the lines start in the pane's content, and one viewport of lines. They move only when a
  // box between the lines and the pane resizes, never on a scroll.
  const [scrollMargin, setScrollMargin] = useState(0);
  const [viewportHeight, setViewportHeight] = useState(0);
  const measureMargin = useCallback(() => {
    const scroller = findViewport();
    const start = body.current;
    if (!scroller || !start || (!scrollFrom && scroller === start)) return;
    let next =
      start.getBoundingClientRect().top -
      scroller.getBoundingClientRect().top +
      scroller.scrollTop -
      scroller.clientTop;
    if (!scrollFrom) {
      // The lines in a single box start inside its border and padding.
      const padding = parseFloat(start.ownerDocument.defaultView?.getComputedStyle(start).paddingTop ?? "") || 0;
      next = next + start.clientTop + padding;
    }
    setScrollMargin((previous) => (previous === next ? previous : next));
    setViewportHeight(scroller.clientHeight);
  }, [body, findViewport, scrollFrom]);
  useLayoutEffect(() => {
    measureMargin();
    const scroller = findViewport();
    if (!scroller || typeof ResizeObserver === "undefined") return;
    const observer = new ResizeObserver(measureMargin);
    for (let node: HTMLElement | null = anchor.current; node; node = node.parentElement) {
      observer.observe(node);
      if (node === scroller) break;
    }
    return () => observer.disconnect();
  }, [anchor, findViewport, measureMargin]);

  // The lines a selection starts and ends on stay mounted: removing one would move that end of the
  // selection. A caret is a selection too (a Shift-click extends from it), so a click that puts one
  // keeps its line. A press also keeps its own line until it is released, before the selection says
  // where it now is. Each selection change, press and release sets the pins again from those (at most
  // three lines), never adding to the last ones: a press that leaves no selection end in the lines
  // leaves no line mounted once released.
  const [pinned, setPinned] = useState<readonly number[]>(NONE);
  const pressed = useRef(-1);
  const repin = useCallback(() => {
    const root = body.current;
    const selection = root?.ownerDocument.getSelection();
    const ends = [pressed.current];
    if (selection && selection.rangeCount > 0)
      ends.push(lineOf(root!, selection.anchorNode), lineOf(root!, selection.focusNode));
    const next = ends.filter((at, index) => at >= 0 && ends.indexOf(at) === index).sort((a, b) => a - b);
    setPinned((previous) => (sameLines(previous, next) ? previous : next));
  }, [body]);
  // A press may end outside the lines (a drag out of them), or where the document never hears its
  // pointerup: released outside the window, or after the window lost focus mid-press. watchPress
  // ends it on each of those too.
  const stopPress = useRef<() => void>(undefined);
  const onPointerDown = (event: PointerEvent) => {
    stopPress.current?.();
    stopPress.current = undefined;
    const root = body.current;
    pressed.current = lineOf(root, event.target as Node);
    if (root && pressed.current >= 0)
      stopPress.current = watchPress(root.ownerDocument, {
        end: () => {
          stopPress.current = undefined;
          pressed.current = -1;
          repin();
        },
      });
    repin();
  };
  useEffect(() => {
    const document = body.current?.ownerDocument;
    if (!document) return;
    document.addEventListener("selectionchange", repin);
    return () => {
      document.removeEventListener("selectionchange", repin);
      stopPress.current?.();
    };
  }, [body, repin]);

  // The first measured line sizes every line not yet mounted: they are all one height.
  const lineHeight = useRef(0);
  // react-doctor-disable-next-line react-hooks-js/incompatible-library -- TanStack Virtual returns a mutable instance, so the React Compiler skips this hook, as in ui/VirtualList.
  const virtualizer = useVirtualizer({
    count,
    getScrollElement: findViewport,
    scrollMargin,
    estimateSize: () => lineHeight.current || LINE_ESTIMATE,
    overscan: Math.max(MIN_OVERSCAN, Math.ceil(viewportHeight / (lineHeight.current || LINE_ESTIMATE))),
    rangeExtractor: (range: VirtualRange) => {
      const indexes = defaultRangeExtractor(range);
      for (const at of pinned)
        if (at < count && !indexes.includes(at)) {
          indexes.push(at);
          indexes.sort((a, b) => a - b);
        }
      return indexes;
    },
  });
  const measure = useCallback(
    (node: HTMLElement | null) => {
      if (node && !lineHeight.current && node.offsetHeight > 0) lineHeight.current = node.offsetHeight;
      virtualizer.measureElement(node);
    },
    [virtualizer],
  );

  // A copy whose selection crosses lines that are not mounted reads them from the diff.
  useEffect(() => {
    const document = anchor.current?.ownerDocument;
    if (!document) return;
    const onCopy = (event: ClipboardEvent) => {
      const root = body.current;
      const selection = document.getSelection();
      if (!root || !selection || selection.rangeCount === 0 || selection.isCollapsed) return;
      // Reading text beside the lines changes the selection. Artifacts keeps a snapshot of its range.
      const selected = selection.getRangeAt(0);
      const range = cloneCopyRange ? selected.cloneRange() : selected;
      if (!range.intersectsNode(root)) return;
      const start = pointOf(root, range.startContainer, range.startOffset, "start", count);
      const end = pointOf(root, range.endContainer, range.endOffset, "end", count);
      if (!start || !end || end.line < start.line) return;
      let shown = 0;
      for (const { index } of virtualizer.getVirtualItems()) if (index >= start.line && index <= end.line) shown++;
      // Every line it crosses is mounted: the browser copies them as it always has.
      if (shown === end.line - start.line + 1) return;
      const parts: string[] = [];
      if (!root.contains(range.startContainer)) parts.push(outside(range, root, "before"));
      parts.push(readCopy(start, end));
      if (!root.contains(range.endContainer)) parts.push(outside(range, root, "after"));
      event.clipboardData?.setData("text/plain", parts.filter(Boolean).join("\n"));
      event.preventDefault();
    };
    document.addEventListener("copy", onCopy);
    return () => document.removeEventListener("copy", onCopy);
  }, [anchor, body, cloneCopyRange, count, readCopy, virtualizer]);

  return {
    items: virtualizer.getVirtualItems(),
    totalSize: virtualizer.getTotalSize(),
    scrollMargin,
    measure,
    onPointerDown,
  };
}

/** Where a selection's boundary falls in the lines; undefined when it cannot say. */
function pointOf(root: HTMLElement, node: Node, offset: number, edge: "start" | "end", count: number) {
  if (count === 0) return undefined;
  const lastLine = (): DiffLinePoint => ({ line: count - 1, char: Number.POSITIVE_INFINITY });
  // Outside the lines: the selection starts above them or ends below them.
  if (node !== root && !root.contains(node)) return edge === "start" ? { line: 0, char: 0 } : lastLine();
  const element = node.nodeType === 1 ? (node as Element) : node.parentElement;
  const row = element?.closest<HTMLElement>("[data-line]");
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

/** The selected text before or after the lines, as the browser copies it: read through the
 *  selection (as the chat's copy reads a chip's text, conversation/chipCopy.ts), so text a person
 *  cannot select (a button's label, labels beside the diff) is left out and a block
 *  keeps its line end, where the range's own text would run them together. Untrimmed, so a selection
 *  that starts or ends on a space copies it. The person's selection is put back as it was. */
function outside(range: Range, root: HTMLElement, side: "before" | "after"): string {
  const document = root.ownerDocument;
  const part = document.createRange();
  if (side === "before") {
    part.setStart(range.startContainer, range.startOffset);
    part.setEndBefore(root);
  } else {
    part.setStartAfter(root);
    part.setEnd(range.endContainer, range.endOffset);
  }
  const selection = document.getSelection();
  if (!selection || selection.rangeCount === 0 || !selection.anchorNode || !selection.focusNode) return part.toString();
  const { anchorNode, anchorOffset, focusNode, focusOffset } = selection;
  const kept = selection.getRangeAt(0);
  const forward = kept.startContainer === anchorNode && kept.startOffset === anchorOffset;
  try {
    selection.setBaseAndExtent(part.startContainer, part.startOffset, part.endContainer, part.endOffset);
    // Less the line end where it meets the lines (the block it leaves, or the one the lines start):
    // the copy puts one there. WebKit reads a selection that ends just above the lines as that alone.
    const text = selection.toString();
    return side === "before" ? text.replace(/\n$/, "") : text.replace(/^\n/, "");
  } finally {
    // A forward selection gets its own range back (whoever holds it still holds the selection's);
    // a backward one, its anchor and focus.
    if (forward) {
      selection.removeAllRanges();
      selection.addRange(kept);
    } else selection.setBaseAndExtent(anchorNode, anchorOffset, focusNode, focusOffset);
  }
}
