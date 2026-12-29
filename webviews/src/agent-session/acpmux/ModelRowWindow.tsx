// The model menu's models column (QuickModelColumns) draws only the rows near its view: a search for
// "o" matched 773 rows, and each keystroke restyled and laid out every one of them, started 782
// animations and measured every row (p95 117 ms a key, 2026-12-06). Here the column's rows and group
// headings are items of one list; only the items around the scroll position, the highlighted row and
// its heading are in the DOM, with an empty block for each run of items left out, so the scroll height
// stays the whole list's and per-key work stays the same whatever the match count.
//
// Rows stay in the list's normal flow (no absolute rows): the FLIP glide's keyframe owns the rows'
// transform, and the tests and styles that read rows as the list's children keep working. Names wrap,
// so rows differ in height: each drawn row is measured, and a row never drawn takes the smallest
// height measured for its kind.
import { flushSync } from "react-dom";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useLayoutEffect, useRef, useState, type ReactNode } from "react";

/** One item of the column: a model row or a group heading. `key` is the row's `data-flip`. */
export type WindowItem = { key: string; group?: boolean };

const ROW_GUESS = 28;
const GROUP_GUESS = 24;
/// The smallest measured row height and the largest heading height (the first heading has less room
/// above it), under keys no item has.
const ROW_TYPICAL = "\u0001row";
const GROUP_TYPICAL = "\u0001group";
/// Rows drawn past each edge of the view, at least (scroll and a glide never show an empty slot).
const OVERSCAN_ROWS = 12;
/// What draws before the list has a size: the first items.
const FIRST_DRAW = 40;

type View = { top: number; height: number; margin: number; width: number };
type Sizes = ReadonlyMap<string, number>;

const EMPTY: Sizes = new Map();

/// Each item's start from the list's first item, and (last) their whole height.
function offsetsOf(items: readonly WindowItem[], sizes: Sizes): number[] {
  const row = sizes.get(ROW_TYPICAL) ?? ROW_GUESS;
  const group = sizes.get(GROUP_TYPICAL) ?? GROUP_GUESS;
  const offsets: number[] = [0];
  let acc = 0;
  for (let at = 0; at < items.length; at += 1) {
    const item = items[at]!;
    acc += sizes.get(item.key) ?? (item.group ? group : row);
    offsets.push(acc);
  }
  return offsets;
}

/// The first item whose end is past `y`.
function itemAt(offsets: readonly number[], y: number): number {
  let low = 0;
  let high = offsets.length - 2;
  while (low < high) {
    const mid = (low + high) >> 1;
    if (offsets[mid + 1]! > y) high = mid;
    else low = mid + 1;
  }
  return Math.max(0, low);
}

/// Scroll positions move the drawn items in steps of half a view, so scrolling re-renders the column
/// every half view, not every pixel.
const stepOf = (height: number) => Math.max(ROW_GUESS, height / 2);
const quantized = (scrollTop: number, height: number) =>
  Math.floor(Math.max(0, scrollTop) / stepOf(height)) * stepOf(height);

/// The heading of the group `index` is in (itself when it is one), or -1.
function headingOf(items: readonly WindowItem[], index: number): number {
  let at = index;
  while (at >= 0 && !items[at]!.group) at -= 1;
  return at;
}

/// The items drawn: those from one overscan above the view to one below (the view being anywhere in
/// its step), the heading of the first one's group (a row always reads under its harness), and the
/// focused row with its heading, in list order.
function shownOf(items: readonly WindowItem[], offsets: readonly number[], view: View | undefined, focus: number) {
  if (items.length === 0) return [];
  let first = 0;
  let last = Math.min(items.length, FIRST_DRAW) - 1;
  if (view) {
    const row = offsets[items.length]! / items.length || ROW_GUESS;
    const over = Math.max(view.height / 2, OVERSCAN_ROWS * row);
    first = itemAt(offsets, view.top - view.margin - over);
    last = itemAt(offsets, view.top - view.margin + stepOf(view.height) + view.height + over);
  }
  const shown: number[] = [];
  const firstHead = headingOf(items, first);
  const focusOut = focus >= 0 && focus < items.length && (focus < first || focus > last);
  const focusHead = focusOut ? headingOf(items, focus) : -1;
  // At most 3 distinct indices before `first`: collect & sort inline without Set/filter/sort/concat.
  let b0 = -1;
  let b1 = -1;
  let b2 = -1;
  const addBefore = (idx: number) => {
    if (idx < 0 || idx >= first || idx === b0 || idx === b1 || idx === b2) return;
    if (b0 < 0) b0 = idx;
    else if (b1 < 0) b1 = idx;
    else b2 = idx;
  };
  addBefore(firstHead);
  if (focusOut) {
    addBefore(focusHead);
    addBefore(focus);
  }
  if (b1 >= 0 && b0 > b1) {
    const tmp = b0;
    b0 = b1;
    b1 = tmp;
  }
  if (b2 >= 0) {
    if (b1 > b2) {
      const tmp = b1;
      b1 = b2;
      b2 = tmp;
    }
    if (b0 > b1) {
      const tmp = b0;
      b0 = b1;
      b1 = tmp;
    }
  }
  if (b0 >= 0) shown.push(b0);
  if (b1 >= 0) shown.push(b1);
  if (b2 >= 0) shown.push(b2);
  for (let index = first; index <= last; index += 1) shown.push(index);
  // `focusHead <= focus` always holds, so appending both preserves strict ascending order.
  if (focusOut) {
    if (focusHead > last) shown.push(focusHead);
    if (focus > last && focus !== focusHead) shown.push(focus);
  }
  return shown;
}

/// The drawn items' heights merged into `sizes` (none: measured afresh), and the first drawn item. `next`
/// is undefined when nothing changed.
function measureDrawn(list: HTMLElement, sizes: Sizes | undefined) {
  const base = sizes ?? EMPTY;
  let next: Map<string, number> | undefined = sizes ? undefined : new Map();
  let first: HTMLElement | undefined;
  const set = (key: string, height: number) => {
    if (!next) next = new Map(base);
    next.set(key, height);
  };
  for (const child of list.children) {
    const element = child as HTMLElement;
    const key = element.dataset?.flip;
    if (key === undefined) continue;
    if (!first) first = element;
    const height = element.offsetHeight;
    if (!(height > 0)) continue;
    const typical = element.classList.contains("acpmux-cols-group") ? GROUP_TYPICAL : ROW_TYPICAL;
    if ((next ?? base).get(key) !== height) set(key, height);
    const kept = (next ?? base).get(typical);
    if (kept === undefined || (typical === GROUP_TYPICAL ? height > kept : height < kept)) set(typical, height);
  }
  return { next, first };
}

/// Scrolls the column (a plain function: the compiler keeps the component, which may not write its props).
function scrollListTo(list: HTMLElement, top: number) {
  list.scrollTop = top;
}

const sameView = (a: View, b: View) =>
  a.top === b.top && a.height === b.height && Math.abs(a.margin - b.margin) < 0.5 && a.width === b.width;

/**
 * The drawn items of the models column, as direct children of `list` (its scroller), with an empty
 * block for each run left out. `focus`: the highlighted item, always drawn; when `followKey` changes
 * the list scrolls the least that shows it (from the items' heights, not the row's drawn place, so a
 * gliding row never pulls the list). A new `resetKey` (the query) starts at the top. `onShown` runs
 * after the drawn rows or `marksKey` change (the star and check marks measure the drawn rows).
 */
export function ModelRowWindow({
  list,
  items,
  focus,
  followKey,
  resetKey,
  marksKey,
  renderItem,
  onShown,
  onOwnCommit,
}: {
  list: HTMLElement | null;
  items: readonly WindowItem[];
  focus: number;
  followKey: string;
  resetKey: string;
  marksKey: string;
  renderItem(index: number): ReactNode;
  onShown(list: HTMLElement): void;
  /** After a commit only the window caused (a scroll, rows measured), never a parent's. */
  onOwnCommit(list: HTMLElement): void;
}) {
  const [sizes, setSizes] = useState<Sizes>(EMPTY);
  const [view, setView] = useState<View>();
  // A new search draws from the top in the same render, before the effect scrolls there.
  const [seenReset, setSeenReset] = useState(resetKey);
  if (seenReset !== resetKey) {
    setSeenReset(resetKey);
    if (view && view.top !== 0) setView({ ...view, top: 0 });
  }
  const offsets = offsetsOf(items, sizes);
  const shown = shownOf(items, offsets, view, focus);
  const shownKey = shown.join(",");

  // The view as last set, for the listeners below; and whether the next commit is the window's own.
  const viewRef = useRef<View | undefined>(undefined);
  const ownCommit = useRef(false);
  // Scrolling moves the drawn items a step at a time; a resize measures again.
  useLayoutEffect(() => {
    if (!list) return;
    const doc = list.ownerDocument;
    let pendingScroll = false;
    let pendingResize = false;
    const scrolled = () => {
      if (isPageHidden(doc)) {
        pendingScroll = true;
        return;
      }
      pendingScroll = false;
      const previous = viewRef.current;
      const top = previous ? quantized(list.scrollTop, previous.height) : 0;
      if (!previous || top === previous.top) return;
      viewRef.current = { ...previous, top };
      ownCommit.current = true;
      setView(viewRef.current);
    };
    list.addEventListener("scroll", scrolled, { passive: true });
    let observing = false;
    const prepareResize = (): (() => void) | undefined => {
      if (isPageHidden(doc)) {
        pendingResize = true;
        return;
      }
      pendingResize = false;
      if (list.clientHeight <= 0 && list.clientWidth <= 0) return;
      const previous = viewRef.current;
      const height = list.clientHeight || previous?.height || 0;
      const width = list.clientWidth;
      if (!previous || (height === previous.height && width === previous.width)) return;
      const next = { ...previous, height, width };
      const commit = () => {
        viewRef.current = next;
        ownCommit.current = true;
        setView(next);
      };
      return observing ? () => flushSync(commit) : commit;
    };
    const stopResize = observeElementResize(list, prepareResize);
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      if (pendingResize) {
        pendingResize = false;
        prepareResize()?.();
      }
      if (pendingScroll) {
        pendingScroll = false;
        scrolled();
      }
    }, doc);
    return () => {
      list.removeEventListener("scroll", scrolled);
      stopResize();
      stopVisibility();
    };
  }, [list]);

  const reset = useRef(resetKey);
  const followed = useRef<string | undefined>(undefined);
  const settling = useRef(false);
  const marked = useRef("");
  // The column width the kept heights were measured at.
  const sizedAt = useRef<number | undefined>(undefined);
  // After each commit: measure the drawn items, then scroll the focused row into view. Each state set
  // keeps its value when nothing changed, so renders settle.
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- reads the layout each commit; settles as above.
  useLayoutEffect(() => {
    if (!list) return;
    viewRef.current = view;
    if (ownCommit.current) {
      ownCommit.current = false;
      onOwnCommit(list);
    }
    if (reset.current !== resetKey) {
      reset.current = resetKey;
      scrollListTo(list, 0);
    }
    const width = list.clientWidth;
    // Names wrap: another width is other heights, so the drawn items are measured afresh.
    const fresh = sizedAt.current !== undefined && sizedAt.current !== width;
    sizedAt.current = width;
    const { next, first } = measureDrawn(list, fresh ? undefined : sizes);
    const measured = next ? offsetsOf(items, next) : offsets;
    // Where the items start in the scroller (rows above them, its padding): the first drawn item's place
    // less the empty block drawn before it.
    const firstIndex = shown[0];
    const margin =
      first && firstIndex !== undefined ? Math.max(0, first.offsetTop - offsets[firstIndex]!) : (view?.margin ?? 0);
    // A list not laid out (a test DOM) takes the window's height, so it still draws rows.
    const height = list.clientHeight || list.ownerDocument.defaultView?.innerHeight || 0;
    // The focused row's slot as the next layout draws it (from the heights just measured, so a glide's
    // transform never moves it). Followed again while the window moves and the rows around it are first
    // measured, so it ends in view; never after, or a wheel scroll that draws new rows would pull the
    // list back to it.
    if (followed.current !== followKey) {
      followed.current = followKey;
      settling.current = true;
    }
    if (settling.current && focus >= 0 && focus < items.length) {
      const top = margin + measured[focus]!;
      const bottom = margin + measured[focus + 1]!;
      const scrollTop = list.scrollTop;
      // A row taller than the view shows its top.
      const target =
        top < scrollTop || bottom - top > height ? top : bottom > scrollTop + height ? bottom - height : scrollTop;
      if (target !== scrollTop) scrollListTo(list, target);
    } else if (next && list.scrollTop > 0) {
      // Rows above the view measured at last (WebKit anchors no scroll here): the rows in view stay put.
      const anchor = itemAt(offsets, list.scrollTop - margin);
      const delta = measured[anchor]! - offsets[anchor]!;
      if (delta !== 0) scrollListTo(list, list.scrollTop + delta);
    }
    const nextView = { top: quantized(list.scrollTop, height), height, margin, width };
    const moved = !view || !sameView(view, nextView);
    if (!next && !moved) settling.current = false;
    if (next) {
      ownCommit.current = true;
      setSizes(next);
    }
    if (moved) {
      viewRef.current = nextView;
      ownCommit.current = true;
      setView(nextView);
    }
    const marks = `${shownKey}\u0001${marksKey}`;
    if (marked.current !== marks) {
      marked.current = marks;
      onShown(list);
    }
  });

  const parts: ReactNode[] = [];
  let reached = 0;
  for (const index of shown) {
    const start = offsets[index]!;
    if (start > reached)
      parts.push(<div key={`gap:${index}`} aria-hidden="true" style={{ height: start - reached }} />);
    parts.push(renderItem(index));
    reached = offsets[index + 1]!;
  }
  const total = offsets[items.length]!;
  if (total > reached) parts.push(<div key="gap:end" aria-hidden="true" style={{ height: total - reached }} />);
  return <>{parts}</>;
}
