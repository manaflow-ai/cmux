// A large text artifact preview, mounting only the lines near the viewport (the visible-only
// rule): an unvirtualized `<pre>` with `white-space: pre-wrap` forces Blink/WebKit to wrap and
// lay out every line of a 10,000-line file on mount and on every resize frame. Lines are rendered
// in flow between spacer blocks (as in DiffLines.tsx), with selection pinning and coordinated copy
// across unmounted lines (virtualCopy.ts).
import { defaultRangeExtractor, useVirtualizer, type Range as VirtualRange } from "@tanstack/react-virtual";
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
import { watchPress } from "../../ui/pressRelease";
import { flushSync } from "react-dom";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { copiedTextLines, registerVirtualCopy } from "./virtualCopy";

/** A line's height before the first one is measured (detail text, ~18 px lines). */
const LINE_ESTIMATE = 18;
/** At least this many lines above and below the visible ones; else one viewport each side. */
const MIN_OVERSCAN = 12;

const NONE: readonly number[] = [];
/** The key of the block below the lines: one element, mounted however far the lines scroll. */
const END = "gap:end";
const sameLines = (a: readonly number[], b: readonly number[]) => {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) if (a[i] !== b[i]) return false;
  return true;
};

function sortedUniqueLines(a: number, b: number, c: number): readonly number[] {
  let x = a >= 0 ? a : -1;
  let y = b >= 0 && b !== x ? b : -1;
  let z = c >= 0 && c !== x && c !== y ? c : -1;
  if (x < 0) {
    x = y;
    y = z;
    z = -1;
  }
  if (x < 0) {
    x = y;
    y = -1;
  }
  if (x < 0) return NONE;
  if (y < 0) return z < 0 ? [x] : x < z ? [x, z] : [z, x];
  if (z < 0) return x < y ? [x, y] : [y, x];
  if (x > y) [x, y] = [y, x];
  if (y > z) {
    [y, z] = [z, y];
    if (x > y) [x, y] = [y, x];
  }
  return [x, y, z];
}

/** The index of the line under `root` that holds `node`, or -1. */
function lineOf(root: HTMLElement | null, node: Node | null): number {
  if (!root || !node || !root.contains(node)) return -1;
  const row = (node.nodeType === 1 ? (node as Element) : node.parentElement)?.closest<HTMLElement>("[data-text-line]");
  return row && root.contains(row) ? Number(row.dataset.index) : -1;
}

export function TextPreview({ lines, trailingNewline }: { lines: readonly string[]; trailingNewline: boolean }) {
  const scroller = useRef<HTMLDivElement>(null);
  const body = useRef<HTMLDivElement>(null);

  const [viewportHeight, setViewportHeight] = useState(0);
  useLayoutEffect(() => {
    const node = scroller.current;
    if (!node) return;
    const doc = node.ownerDocument;
    let active = true;
    let pending = false;
    let lastHeight = 0;
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      const initial = Math.round(node.clientHeight);
      if (initial > 0) {
        lastHeight = initial;
        setViewportHeight((previous) => (previous === initial ? previous : initial));
      }
    }
    let observing = false;
    const stopResize = observeElementResize(node, (entry) => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const raw = entry?.contentRect?.height;
      const next = Math.round(raw && raw > 0 ? raw : node.clientHeight);
      if (next <= 0 || next === lastHeight) return;
      lastHeight = next;
      const apply = () => {
        if (active) setViewportHeight((previous) => (previous === next ? previous : next));
      };
      return observing ? () => flushSync(apply) : apply;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending || !active) return;
      pending = false;
      const next = Math.round(node.clientHeight);
      if (next <= 0 || next === lastHeight) return;
      lastHeight = next;
      flushSync(() => setViewportHeight((previous) => (previous === next ? previous : next)));
    }, doc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, []);

  const [pinned, setPinned] = useState<readonly number[]>(NONE);
  const pressed = useRef(-1);
  const repin = useCallback(() => {
    const root = body.current;
    const selection = root?.ownerDocument.getSelection();
    const anchor = selection && selection.rangeCount > 0 ? lineOf(root, selection.anchorNode) : -1;
    const focus = selection && selection.rangeCount > 0 ? lineOf(root, selection.focusNode) : -1;
    const next = sortedUniqueLines(pressed.current, anchor, focus);
    setPinned((current) => (sameLines(current, next) ? current : next));
  }, []);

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
    const doc = body.current?.ownerDocument;
    if (!doc) return;
    let pendingRepin = false;
    const onSelectionChange = () => {
      if (isPageHidden(doc)) {
        pendingRepin = true;
        return;
      }
      repin();
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pendingRepin) return;
      pendingRepin = false;
      repin();
    }, doc);
    doc.addEventListener("selectionchange", onSelectionChange);
    return () => {
      stopVisibility();
      doc.removeEventListener("selectionchange", onSelectionChange);
      stopPress.current?.();
    };
  }, [repin]);

  const lineHeight = useRef(0);
  // react-doctor-disable-next-line react-hooks-js/incompatible-library -- TanStack Virtual returns a mutable instance, so the React Compiler skips this component, as in ui/VirtualList and DiffLines.
  const virtualizer = useVirtualizer({
    count: lines.length,
    getScrollElement: () => scroller.current,
    estimateSize: () => lineHeight.current || LINE_ESTIMATE,
    overscan: Math.max(MIN_OVERSCAN, Math.ceil(viewportHeight / (lineHeight.current || LINE_ESTIMATE))),
    rangeExtractor: (range: VirtualRange) => {
      const indexes = defaultRangeExtractor(range);
      if (pinned.length === 0) return indexes;
      let added = false;
      for (let i = 0; i < pinned.length; i += 1) {
        const at = pinned[i]!;
        if (at < lines.length && !indexes.includes(at)) {
          indexes.push(at);
          added = true;
        }
      }
      if (added) indexes.sort((a, b) => a - b);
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

  useEffect(() => {
    const doc = scroller.current?.ownerDocument;
    if (!doc) return;
    return registerVirtualCopy(doc, {
      getRoot: () => body.current,
      lineSelector: "[data-text-line]",
      lineCount: () => lines.length,
      trailingNewline,
      mountedCount: (startLine, endLine) => {
        let shown = 0;
        for (const { index } of virtualizer.getVirtualItems()) if (index >= startLine && index <= endLine) shown++;
        return shown;
      },
      sliceText: (start, end) => copiedTextLines(lines, start, end),
    });
  }, [lines, trailingNewline, virtualizer]);

  const children: ReactNode[] = [];
  let reached = 0;
  let previous = -1;
  const gap = (height: number, key = `gap:${previous}`) => {
    if (height > 0 || key === END)
      children.push(<div key={key} aria-hidden="true" data-gap={previous + 1} style={{ height }} />);
  };
  for (const { index, start, end } of items) {
    gap(start - reached);
    reached = end;
    previous = index;
    children.push(<TextRow key={index} index={index} text={lines[index]!} measure={measure} />);
  }
  gap(Math.max(0, virtualizer.getTotalSize() - reached), END);

  return (
    <div ref={scroller} className="artifacts-preview artifacts-text selectable" onPointerDown={onPointerDown}>
      <div ref={body} className="artifacts-text-lines">
        {children}
      </div>
    </div>
  );
}

interface TextRowProps {
  index: number;
  text: string;
  measure: (node: HTMLElement | null) => void;
}

const TextRow = memo(function TextRow({ index, text, measure }: TextRowProps) {
  return (
    <div ref={measure} data-index={index} data-text-line="" className="artifacts-text-line">
      {text === "" ? <br /> : text}
    </div>
  );
});
