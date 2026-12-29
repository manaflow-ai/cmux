// A virtualized list over TanStack Virtual. Only the rows near the viewport are in the DOM, plus
// the active row (`activeIndex`), so `aria-activedescendant` never names a missing element, and the
// list scrolls to the active row (only if it is out of view) when it changes. Each row gets
// `aria-posinset`/`aria-setsize` from the caller's renderRow (it receives the index and the count).
import { flushSync } from "react-dom";
import { observeElementsResize } from "./sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";
import {
  isValidElement,
  useCallback,
  useLayoutEffect,
  useRef,
  useState,
  type CSSProperties,
  type ReactNode,
  type KeyboardEventHandler,
} from "react";
import { defaultRangeExtractor, useVirtualizer, type Range } from "@tanstack/react-virtual";
import { cx } from "./cx";
import { useScrollEdges } from "./scrollEdges";

export interface VirtualListProps {
  count: number;
  /** Row height in pixels (rows may differ; this is the estimate before measuring). */
  estimateSize(index: number): number;
  /** The highlighted row: always rendered, scrolled into view when its index or its row's React key
   * (the count, for a row without a key) changes, so a filter that keeps the highlight at 0 still
   * shows its first result. */
  activeIndex?: number;
  /** Changes when the same index names a different result set or active item (for rows without keys). */
  activeScrollKey?: string;
  /** `measure` is set when `measureRows` is on: the row passes it as its `ref`, with `data-index={index}`. */
  renderRow(index: number, style: CSSProperties, measure?: (element: Element | null) => void): ReactNode;
  /** Rows size to their content: each is measured once rendered, and `estimateSize` is only the first guess. */
  measureRows?: boolean;
  /** The row's own identity (a task id). Measured heights are kept by it, so a row keeps its height when rows
   * before it leave or move. Without it they are kept by index, and the rows after a change are placed with
   * their old neighbors' heights until measured again (TanStack Virtual `getItemKey`). */
  itemKey?(index: number): string | number;
  className?: string;
  id?: string;
  /** The list's ARIA role and name (listbox, grid, ...); rows set theirs in renderRow. */
  role?: "listbox" | "grid" | "list";
  label?: string;
  /** With `role="grid"`: the whole list's row count (aria-rowcount), since only some rows are
   * mounted; rows then carry their own aria-rowindex. */
  rowCount?: number;
  overscan?: number;
  /** Use the closest matching ancestor as the viewport instead of creating a nested scroller. */
  scrollParent?: string;
  /** Fade overflowing rows on this list's own viewport. */
  fade?: boolean;
  /** A list that takes the keyboard itself (DrillList under a key style): -1, and its keys. */
  tabIndex?: number;
  onKeyDown?: KeyboardEventHandler<HTMLDivElement>;
}

/** Scrolls to the active row when its index or `key` changes: never on the user's own scrolling. The
 * active result can change without changing its numeric index (a filter keeps the highlight at 0). */
const STYLE_OVERFLOW_VISIBLE: CSSProperties = Object.freeze({ overflow: "visible" });
const STYLE_OVERFLOW_AUTO: CSSProperties = Object.freeze({ overflow: "auto" });

function insertSortedIndex(indexes: number[], value: number): number[] {
  const len = indexes.length;
  if (len === 0) {
    indexes.push(value);
    return indexes;
  }
  const lo = indexes[0]!;
  if (value < lo) {
    indexes.unshift(value);
    return indexes;
  }
  const hi = indexes[len - 1]!;
  if (value > hi) {
    indexes.push(value);
    return indexes;
  }
  if (hi - lo + 1 === len) return indexes;
  for (let i = 0; i < len; i += 1) {
    const cur = indexes[i]!;
    if (cur === value) return indexes;
    if (cur > value) {
      indexes.splice(i, 0, value);
      return indexes;
    }
  }
  return indexes;
}

function useScrollToIndex(index: number | undefined, key: string, scrollTo: (index: number) => void) {
  const last = useRef<{ index: number; key: string } | null>(null);
  useLayoutEffect(() => {
    if (index === undefined || index < 0) {
      last.current = null;
      return;
    }
    if (last.current?.index === index && last.current.key === key) return;
    last.current = { index, key };
    scrollTo(index);
  });
}

export function VirtualList(props: VirtualListProps) {
  const {
    count,
    estimateSize,
    activeIndex,
    activeScrollKey,
    renderRow,
    className,
    id,
    role = "listbox",
    label,
    overscan = 6,
    scrollParent,
    fade = false,
    measureRows = false,
    rowCount,
    tabIndex,
    onKeyDown,
    itemKey,
  } = props;
  const scroller = useRef<HTMLDivElement | null>(null);
  const scrollEdges = useScrollEdges();
  const mounted = useCallback(
    (node: HTMLDivElement | null) => {
      scroller.current = node;
      scrollEdges(fade && !scrollParent ? node : null);
    },
    [fade, scrollParent, scrollEdges],
  );
  const space = useRef<HTMLDivElement | null>(null);
  const [measuredMargin, setMeasuredMargin] = useState<number | null>(null);
  const marginReady = !scrollParent || measuredMargin !== null;
  const scrollMargin = scrollParent ? (measuredMargin ?? 0) : 0;
  const parent = useCallback(
    () => (scrollParent ? (scroller.current?.closest<HTMLElement>(scrollParent) ?? null) : scroller.current),
    [scrollParent],
  );
  // The list may follow a growing composer or cards. Observe each ancestor and preceding sibling
  // whose size can move its origin, and measure after parent renders too (skipping scroll-only
  // re-renders from useVirtualizer so scrolling never forces synchronous layout). No animation
  // loop; all observers disconnect.
  const lastMarginRef = useRef<number | null>(null);
  const readMargin = useCallback((): number | undefined => {
    if (!scrollParent || !space.current) return undefined;
    const viewport = parent();
    if (!viewport) return 0;
    if (viewport.clientHeight <= 0) return undefined;
    return (
      space.current.getBoundingClientRect().top -
      viewport.getBoundingClientRect().top +
      viewport.scrollTop -
      viewport.clientTop
    );
  }, [parent, scrollParent]);
  const measureMargin = useCallback(() => {
    const next = readMargin();
    if (next === undefined) return;
    lastMarginRef.current = next;
    setMeasuredMargin((previous) => (previous === next ? previous : next));
  }, [readMargin]);
  const prevProps = useRef<VirtualListProps | null>(null);
  useLayoutEffect(() => {
    const sameProps = prevProps.current === props;
    prevProps.current = props;
    if (!scrollParent) {
      lastMarginRef.current = null;
      return;
    }
    if (sameProps && measuredMargin !== null) return;
    measureMargin();
  });
  useLayoutEffect(() => {
    if (!scrollParent) return;
    const viewport = parent();
    const targets: Element[] = [];
    const pushSibling = (el: Element) => {
      const style = el.ownerDocument?.defaultView?.getComputedStyle?.(el);
      if (el.firstElementChild && style?.display === "contents") {
        for (let child: Element | null = el.firstElementChild; child; child = child.nextElementSibling)
          pushSibling(child);
      } else {
        targets.push(el);
      }
    };
    for (let node: HTMLElement | null = scroller.current; node; node = node.parentElement) {
      targets.push(node);
      if (node === viewport) break;
      for (let prev = node.previousElementSibling; prev; prev = prev.previousElementSibling) {
        pushSibling(prev);
      }
    }
    const doc = viewport?.ownerDocument ?? scroller.current?.ownerDocument;
    let pending = false;
    let observing = false;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        measureMargin();
      }
    }, doc);
    const stopResize = observeElementsResize(targets, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const next = readMargin();
      if (next === undefined || next === lastMarginRef.current) return;
      const commit = () => {
        lastMarginRef.current = next;
        setMeasuredMargin((previous) => (previous === next ? previous : next));
      };
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    return () => {
      stopVisibility();
      stopResize();
    };
  }, [measureMargin, parent, readMargin, scrollParent]);
  const virtualizer = useVirtualizer({
    count,
    getScrollElement: parent,
    scrollMargin,
    estimateSize,
    ...(itemKey ? { getItemKey: itemKey } : {}),
    overscan,
    rangeExtractor: (range: Range) => {
      const indexes = defaultRangeExtractor(range);
      if (activeIndex !== undefined && activeIndex >= 0 && activeIndex < count) {
        return insertSortedIndex(indexes, activeIndex);
      }
      return indexes;
    },
  });
  // The range extractor adds the active row to a measured range; before the first measure (no
  // viewport yet) there is no range, so the active row is added here from its estimated place.
  // When `scrollParent` is set, wait for the synchronous layout measure of `scrollMargin` before
  // mounting rows and skip mounting rows while the entire list is more than a viewport away from
  // the scroll viewport (TanStack Virtual otherwise clamps startIndex/endIndex to 0 and mounts
  // `overscan + 1` offscreen rows).
  const scrollOffset = virtualizer.scrollOffset;
  const viewportHeight = virtualizer.scrollRect?.height ?? 0;
  const totalSize = virtualizer.getTotalSize();
  const offscreenBuffer = Math.max(viewportHeight, overscan * (count > 0 ? estimateSize(0) : 0));
  const offscreen =
    Boolean(scrollParent) &&
    marginReady &&
    scrollOffset !== null &&
    viewportHeight > 0 &&
    count > 0 &&
    (scrollOffset + viewportHeight + offscreenBuffer < scrollMargin ||
      scrollOffset - offscreenBuffer > scrollMargin + totalSize);
  const measureEl = measureRows ? virtualizer.measureElement : undefined;
  const rows: ReactNode[] = [];
  let activeRow: ReactNode;
  let sawActive = false;
  if (marginReady && !offscreen) {
    const virtualItems = virtualizer.getVirtualItems();
    for (let i = 0; i < virtualItems.length; i += 1) {
      const item = virtualItems[i]!;
      const rendered = renderRow(
        item.index,
        virtualRowStyle(item.start - scrollMargin, measureRows ? undefined : item.size),
        measureEl,
      );
      rows.push(rendered);
      if (item.index === activeIndex) {
        sawActive = true;
        activeRow = rendered;
      }
    }
  }
  if (!sawActive && activeIndex !== undefined && activeIndex >= 0 && activeIndex < count) {
    const measured = virtualizer.measurementsCache[activeIndex];
    const start = measured?.start ?? 0;
    const size = measured?.size ?? estimateSize(activeIndex);
    activeRow = renderRow(
      activeIndex,
      virtualRowStyle(start - scrollMargin, measureRows ? undefined : size),
      measureEl,
    );
    rows.push(activeRow);
  }
  // The active row's identity: its React key (a filter's new first result at the same index), or the
  // count for a row without one. Not the count beside a key: a live list growing past the active
  // row (a feed) does not pull a list the user scrolled back to it.
  const activeRowKey = isValidElement(activeRow) && activeRow.key !== null ? `key:${activeRow.key}` : `count:${count}`;
  useScrollToIndex(activeIndex, `${activeRowKey}\0${activeScrollKey ?? ""}`, (index) =>
    virtualizer.scrollToIndex(index, { align: "auto" }),
  );
  return (
    // The layout the absolute rows need is inline, not only in ui.css: a page that does not load
    // ui.css (the agent pane) otherwise places the rows against the page and draws them over it.
    // oxlint-disable-next-line jsx-a11y/no-static-element-interactions -- `role` is the caller's (a listbox)
    <div
      ref={mounted}
      id={id}
      className={cx("ui-virtual", fade && !scrollParent && "ui-scroll-edge-fade", className)}
      style={scrollParent ? STYLE_OVERFLOW_VISIBLE : STYLE_OVERFLOW_AUTO}
      role={role}
      aria-label={label}
      aria-rowcount={role === "grid" ? rowCount : undefined}
      tabIndex={tabIndex}
      onKeyDown={onKeyDown}
    >
      <div ref={space} className="ui-virtual-space" style={{ position: "relative", width: "100%", height: totalSize }}>
        {rows}
      </div>
    </div>
  );
}

const ROW_STYLES_KEPT = 4096;
const rowStyles = new Map<string, CSSProperties>();

/** A row's style is the same object for the same place and size, so a memoized row (one that takes
 * `style` as a prop) does not re-render when the list scrolls, a sibling is hovered or the caller
 * re-renders. A pure function of the geometry (no ref read at render, so the compiler keeps the
 * component); the oldest entries go past ROW_STYLES_KEPT. The objects are frozen: shared by lists. */
export function virtualRowStyle(offset: number, height: number | undefined): CSSProperties {
  const key = `${offset}|${height ?? ""}`;
  const kept = rowStyles.get(key);
  if (kept) {
    rowStyles.delete(key);
    rowStyles.set(key, kept);
    return kept;
  }
  const style: CSSProperties = Object.freeze({
    position: "absolute",
    top: 0,
    insetInlineStart: 0,
    width: "100%",
    transform: `translateY(${offset}px)`,
    ...(height === undefined ? {} : { height }),
  });
  if (rowStyles.size >= ROW_STYLES_KEPT) rowStyles.delete(rowStyles.keys().next().value!);
  rowStyles.set(key, style);
  return style;
}
