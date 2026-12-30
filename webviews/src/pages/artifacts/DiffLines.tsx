// A revision's change as unified lines, mounting only the lines near the viewport (the visible-only
// rule): a first revision of a long file is every line added, and each one used to be a mounted row.
// The lines window (TanStack Virtual) against the history pane that scrolls them, from where they
// start in it (scrollMargin); about one viewport each side mounts, in the flow between two blocks
// standing in for the rest. Rows are memoized on their line, so a scroll draws only the lines it
// brings in. Lines are one height each (the hunk's dashed rule is drawn over its first line, not
// added to it), so the first one measured sizes all the others.
//
// Copy: the browser copies only mounted text, so a selection across lines that are not mounted copies
// what the model says instead, as the browser would have (sign, text, the no-newline note, one line
// each); select-all, whose end lands in the block standing in for the lines below the window, copies
// the whole change. The lines a selection starts and ends on stay mounted, however it was made (a
// drag, Shift-click, Shift and the arrows), so a scroll keeps both of its ends; no other line a
// press once touched stays mounted.
import { observeElementsResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useRef,
  useState,
  type PointerEvent,
  type ReactNode,
} from "react";
import { defaultRangeExtractor, useVirtualizer, type Range as VirtualRange } from "@tanstack/react-virtual";
import { insertSortedUnique } from "../../ui/virtualRange";
import type { DiffHunk, DiffLine } from "./lineDiff";
import { flushSync } from "react-dom";
import { watchPress } from "../../ui/pressRelease";
import { registerVirtualCopy } from "./virtualCopy";

/** A line's height before the first one is measured (caption text, 14 px lines). */
const LINE_ESTIMATE = 14;
/** At least this many lines above and below the visible ones; else one viewport each side. */
const MIN_OVERSCAN = 10;

/** One diff's lines, flattened once: which ones open a hunk, and the widest line in characters. */
export interface DiffModel {
  lines: DiffLine[];
  /** 1 where a line opens a hunk after the first. */
  hunkStarts: Uint8Array;
  /** The widest line's characters (a tab counts as 8), so the box scrolls sideways the same at any scroll. */
  widest: number;
}

export function diffModel(hunks: readonly DiffHunk[]): DiffModel {
  const lines: DiffLine[] = [];
  const starts: number[] = [];
  let widest = 0;
  for (const hunk of hunks) {
    if (lines.length) starts.push(lines.length);
    for (const line of hunk) {
      lines.push(line);
      let width = line.text.length;
      for (let at = line.text.indexOf("\t"); at >= 0; at = line.text.indexOf("\t", at + 1)) width += 7;
      if (width > widest) widest = width;
    }
  }
  const hunkStarts = new Uint8Array(lines.length);
  for (const start of starts) hunkStarts[start] = 1;
  return { lines, hunkStarts, widest };
}

const signOf = (line: DiffLine) => (line.type === "add" ? "+" : line.type === "del" ? "-" : " ");

/** What a line copies as: what the browser copies from its row. */
const copiedLine = (line: DiffLine, noNewline: string) => signOf(line) + line.text + (line.noNewline ? noNewline : "");

/** A place in the lines: a line's index and a character in what it copies as. */
export interface DiffPoint {
  line: number;
  char: number;
}

/** The text of `lines` from `start` to `end` (its char may pass the line's end), as the browser copies rows. */
export function copiedText(lines: readonly DiffLine[], noNewline: string, start: DiffPoint, end: DiffPoint): string {
  const out: string[] = [];
  for (let at = start.line; at <= end.line && at < lines.length; at++) {
    const text = copiedLine(lines[at]!, noNewline);
    out.push(text.slice(at === start.line ? start.char : 0, at === end.line ? end.char : undefined));
  }
  return out.join("\n");
}

const NONE: readonly number[] = [];
/** The key of the block below the lines: one element, mounted however far the lines scroll. */
const END = "gap:end";
const sameLines = (a: readonly number[], b: readonly number[]) =>
  a.length === b.length && a.every((at, index) => at === b[index]);

/** The index of the line under `root` that holds `node`, or -1. */
function lineOf(root: HTMLElement | null, node: Node | null): number {
  if (!root || !node || !root.contains(node)) return -1;
  const row = (node.nodeType === 1 ? (node as Element) : node.parentElement)?.closest<HTMLElement>("[data-line]");
  return row && root.contains(row) ? Number(row.dataset.index) : -1;
}

/** The closest element above `node` that scrolls vertically (the box itself scrolls only sideways). */
function scrollParentOf(node: HTMLElement): HTMLElement {
  for (let at = node.parentElement; at; at = at.parentElement) {
    const overflow = at.ownerDocument.defaultView?.getComputedStyle(at).overflowY;
    if (overflow === "auto" || overflow === "scroll" || overflow === "overlay") return at;
  }
  return node;
}

export function DiffLines({ model, noNewline }: { model: DiffModel; noNewline: string }) {
  const { lines, hunkStarts } = model;
  const box = useRef<HTMLDivElement>(null);
  const body = useRef<HTMLDivElement>(null);
  const viewport = useRef<HTMLElement | null>(null);
  const findViewport = useCallback(() => {
    if (!viewport.current && box.current) viewport.current = scrollParentOf(box.current);
    return viewport.current;
  }, []);

  // Where the lines start in the pane's content, and one viewport of lines. They move only when a
  // box between the lines and the pane resizes, never on a scroll.
  const [scrollMargin, setScrollMargin] = useState(0);
  const [viewportHeight, setViewportHeight] = useState(0);
  const readMetrics = useCallback(() => {
    const scroller = findViewport();
    const start = body.current;
    if (!scroller || !start) return undefined;
    const margin =
      start.getBoundingClientRect().top -
      scroller.getBoundingClientRect().top +
      scroller.scrollTop -
      scroller.clientTop;
    return { margin, height: scroller.clientHeight };
  }, [findViewport]);
  useLayoutEffect(() => {
    const initial = readMetrics();
    let lastMargin = initial?.margin ?? 0;
    let lastHeight = initial?.height ?? 0;
    if (initial) {
      setScrollMargin((previous) => (previous === initial.margin ? previous : initial.margin));
      if (initial.height > 0)
        setViewportHeight((previous) => (previous === initial.height ? previous : initial.height));
    }
    const scroller = findViewport();
    if (!scroller) return;
    const targets: Element[] = [];
    for (let node: HTMLElement | null = box.current; node; node = node.parentElement) {
      targets.push(node);
      if (node === scroller) break;
    }
    const doc = scroller.ownerDocument;
    let active = true;
    let pending = isPageHidden(doc);
    let observing = false;
    const stopResize = observeElementsResize(targets, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const next = readMetrics();
      if (!next || next.height <= 0) return;
      if (next.margin === lastMargin && next.height === lastHeight) return;
      lastMargin = next.margin;
      lastHeight = next.height;
      const apply = () => {
        if (!active) return;
        setScrollMargin((previous) => (previous === next.margin ? previous : next.margin));
        setViewportHeight((previous) => (previous === next.height ? previous : next.height));
      };
      return observing ? () => flushSync(apply) : apply;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending || !active) return;
      pending = false;
      const next = readMetrics();
      if (!next || next.height <= 0) return;
      if (next.margin === lastMargin && next.height === lastHeight) return;
      lastMargin = next.margin;
      lastHeight = next.height;
      flushSync(() => {
        setScrollMargin((previous) => (previous === next.margin ? previous : next.margin));
        setViewportHeight((previous) => (previous === next.height ? previous : next.height));
      });
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, [findViewport, readMetrics]);

  // The lines a selection starts and ends on stay mounted: removing one would move that end of the
  // selection. A caret is a selection too (a Shift-click extends from it), so a click that puts one
  // keeps its line. A press also keeps its own line until it is released, before the selection says
  // where it now is. Each selection change, press and release sets the pins again from those (at most
  // three lines), never adding to the last ones: a press that selects nothing (the page unselectable,
  // a press of another button) leaves no line mounted once released.
  const [pinned, setPinned] = useState<readonly number[]>(NONE);
  const pressed = useRef(-1);
  const repin = useCallback(() => {
    const root = body.current;
    const selection = root?.ownerDocument.getSelection();
    const next: number[] = [];
    insertSortedUnique(next, pressed.current);
    if (selection && selection.rangeCount > 0) {
      insertSortedUnique(next, lineOf(root!, selection.anchorNode));
      insertSortedUnique(next, lineOf(root!, selection.focusNode));
    }
    setPinned((previous) => (sameLines(previous, next) ? previous : next));
  }, []);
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
  }, [repin]);

  // The first measured line sizes every line not yet mounted: they are all one height.
  const lineHeight = useRef(0);
  // react-doctor-disable-next-line react-hooks-js/incompatible-library -- TanStack Virtual returns a mutable instance, so the React Compiler skips this component, as in ui/VirtualList.
  const virtualizer = useVirtualizer({
    count: lines.length,
    getScrollElement: findViewport,
    scrollMargin,
    estimateSize: () => lineHeight.current || LINE_ESTIMATE,
    overscan: Math.max(MIN_OVERSCAN, Math.ceil(viewportHeight / (lineHeight.current || LINE_ESTIMATE))),
    rangeExtractor: (range: VirtualRange) => {
      const indexes = defaultRangeExtractor(range);
      const max = lines.length - 1;
      for (let i = 0; i < pinned.length; i += 1) insertSortedUnique(indexes, pinned[i]!, max);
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

  const items = virtualizer.getVirtualItems();

  // A copy whose selection crosses lines that are not mounted reads them from the model,
  // coordinated with TextPreview when a selection spans both virtualized blocks.
  useEffect(() => {
    const document = box.current?.ownerDocument;
    if (!document) return;
    return registerVirtualCopy(document, {
      getRoot: () => body.current,
      lineSelector: "[data-line]",
      lineCount: () => lines.length,
      mountedCount: (startLine, endLine) => {
        let shown = 0;
        for (const { index } of virtualizer.getVirtualItems()) if (index >= startLine && index <= endLine) shown++;
        return shown;
      },
      sliceText: (start, end) => copiedText(lines, noNewline, start, end),
    });
  }, [lines, noNewline, virtualizer]);

  // A block of the lines' height stands in for each run of lines not mounted: `data-gap` is its first
  // line. Each is keyed by the line before it, so the top one stays the same element as lines scroll;
  // the bottom one is keyed as the end and stays mounted, at no height once the last line is, so a
  // select-all ending in it keeps its end there through any scroll (a new element, or none, would
  // move that end out, to the last line mounted then).
  const children: ReactNode[] = [];
  let reached = scrollMargin;
  let previous = -1;
  const gap = (height: number, key = `gap:${previous}`) => {
    if (height > 0 || key === END)
      children.push(<div key={key} aria-hidden="true" data-gap={previous + 1} style={{ height }} />);
  };
  for (const { index, start, end } of items) {
    gap(start - reached);
    reached = end;
    previous = index;
    children.push(
      <DiffRow
        key={index}
        index={index}
        line={lines[index]!}
        hunkStart={hunkStarts[index] === 1}
        count={lines.length}
        noNewline={noNewline}
        measure={measure}
      />,
    );
  }
  gap(Math.max(0, virtualizer.getTotalSize() + scrollMargin - reached), END);

  return (
    <div ref={box} className="artifacts-diff selectable" onPointerDown={onPointerDown}>
      {/* Not an ol: the blocks standing in for unmounted lines sit between the rows, and an li's copy
          text differs by engine. */}
      <div
        ref={body}
        className="artifacts-diff-lines"
        // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
        role="list"
        style={{ minWidth: `calc(${model.widest + 2}ch + 2 * var(--ds-space-2))` }}
      >
        {children}
      </div>
    </div>
  );
}

interface RowProps {
  index: number;
  line: DiffLine;
  hunkStart: boolean;
  /** Every line's count: a screen reader says where in the change a line is, mounted or not. */
  count: number;
  noNewline: string;
  measure: (node: HTMLElement | null) => void;
}

const DiffRow = memo(function DiffRow({ index, line, hunkStart, count, noNewline, measure }: RowProps) {
  return (
    <div
      ref={measure}
      data-index={index}
      data-line=""
      // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role
      role="listitem"
      aria-posinset={index + 1}
      aria-setsize={count}
      className={`artifacts-line is-${line.type}${hunkStart ? " is-hunk-start" : ""}`}
    >
      <span className="artifacts-sign" aria-hidden="true">
        {signOf(line)}
      </span>
      {line.text}
      {line.noNewline ? <span className="artifacts-no-newline">{noNewline}</span> : null}
    </div>
  );
});
