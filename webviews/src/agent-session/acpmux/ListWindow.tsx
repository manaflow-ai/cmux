// The entries of a long list that scrolls in `scroller`, drawn in the list's own flow but only those
// near its viewport: the viewport's, one viewport more each side, and the active one. A spacer as
// tall as the entries above stands for them, another for those below, so the scroll range is the
// whole list's. Each entry is one element of its own height (a heading, a two-line row), measured
// once drawn and kept by its key; one not drawn yet counts the first height measured for its kind
// (its estimate), else the estimate.
//
// The compact model menu's search drew every match (QuickModelColumns.tsx): "o" matches most of a
// router's catalog, and each key mounted, laid out and measured about a thousand rows (Lawrence
// 2026-12-03: "our search is super slow here"). The full picker's rows are drawn this way too
// (ModelPicker.tsx ModelRows), with one row height; these entries differ in height.
import { Fragment, useLayoutEffect, useMemo, useRef, useState, type ReactNode } from "react";

/** The entries' identities, read by place: `key` reads one (the caller may make its entry for it), `known`
 * only one made already, else undefined (the entry counts its estimate): a search's thousand matches are
 * made only where the list draws them. */
export type WindowKeys = { count: number; key(index: number): string; known(index: number): string | undefined };

export type ListWindowProps = {
  /** The element that scrolls the entries (the list holding them, with rows before them). */
  scroller: HTMLElement | null;
  /** Each entry's identity, in order. */
  keys: WindowKeys;
  /** An entry's height until it is drawn and measured. Stable while `keys` are (a scroll reads no entry again). */
  estimate(index: number): number;
  /** The entry the keyboard is on: drawn and brought into view (nearest edge) when it changes; -1 for none. */
  active: number;
  /** Changes when the list is another one (a typed query, another tab): it shows from the top. */
  listKey: string;
  /** One entry's element, one element per entry (it is measured as the element after the last), with
   * no key of its own: the window keys each by its place in the list, so a key that lists other entries
   * updates the elements drawn at their places instead of removing and making them. */
  render(index: number): ReactNode;
  /** After the drawn entries change (a scroll, another list): the caller's marks on drawn rows. */
  onDrawn?(): void;
};

/** Where the entries start in the scroller's content, and the scroller's height and width (a narrower
 * list wraps names, so its entries are measured again). */
type View = { margin: number; height: number; width: number };

/** The viewport the first render draws for, before the list is measured: a tall menu's. */
const FIRST_VIEWPORT = 640;

/** The scroller's height, or the window's when it is not laid out (JSDOM), so the list still draws. */
const laidOutHeight = (scroller: HTMLElement) =>
  scroller.clientHeight || (scroller.ownerDocument.defaultView?.innerHeight ?? 0);

/** The least scroll from `top` that shows entry `active` whole (its nearest edge). */
function followedTop(view: View, starts: readonly number[], active: number, top: number): number {
  const at = view.margin + starts[active]!;
  const size = starts[active + 1]! - starts[active]!;
  if (at < top) return at;
  return at + size > top + view.height ? at + size - view.height : top;
}

/** Scrolls `element` to `top` and gives where it landed (it clamps to its scroll range). */
function scrollElement(element: HTMLElement, top: number): number {
  element.scrollTop = top;
  return element.scrollTop;
}

/** An entry's height before it is drawn: the first height measured for an entry of its estimate (a
 * heading drawn 23.4 px high where 24 was guessed), else the estimate. */
const unmeasured = (learned: ReadonlyMap<number, number>, estimate: number) => learned.get(estimate) ?? estimate;

/** The drawn entries' heights that differ from what is known (a measured height, else `unmeasured`),
 * from the elements before the bottom spacer `tail`, last to first; the first height measured for an
 * estimate not measured before; whether `starts` counted a drawn entry at another height than it has
 * (an entry made by this draw, whose key `starts` did not know); and the first drawn element. */
function measureDrawn(
  tail: HTMLElement,
  first: number,
  last: number,
  keys: WindowKeys,
  starts: readonly number[],
  sizes: ReadonlyMap<string, number>,
  learned: ReadonlyMap<number, number>,
  estimate: (index: number) => number,
) {
  let changed: Map<string, number> | undefined;
  let learnedNow: Map<number, number> | undefined;
  let stale = false;
  let firstNode: HTMLElement = tail;
  let node = tail.previousElementSibling as HTMLElement | null;
  for (let index = last; index >= first && node; index -= 1) {
    const size = node.offsetHeight;
    const guess = estimate(index);
    const key = keys.key(index);
    if (size > 0 && !learned.has(guess) && !learnedNow?.has(guess)) {
      if (!learnedNow) learnedNow = new Map(learned);
      learnedNow.set(guess, size);
    }
    if (size > 0 && (sizes.get(key) ?? unmeasured(learnedNow ?? learned, guess)) !== size) {
      if (!changed) changed = new Map(sizes);
      changed.set(key, size);
    } else if (size > 0 && starts[index + 1]! - starts[index]! !== size) stale = true;
    firstNode = node;
    node = node.previousElementSibling as HTMLElement | null;
  }
  return { changed, learned: learnedNow, stale, firstNode };
}

/** The entries from the one that ends after `from` to the one that starts before `to` (none of an empty list). */
function drawnRange(starts: readonly number[], from: number, to: number) {
  const count = starts.length - 1;
  let first = 0;
  while (first < count - 1 && starts[first + 1]! <= from) first += 1;
  let last = first;
  while (last < count - 1 && starts[last + 1]! < to) last += 1;
  return { first, last: count === 0 ? -1 : last };
}

export function ListWindow({ scroller, keys, estimate, active, listKey, render, onDrawn }: ListWindowProps) {
  const end = useRef<HTMLDivElement>(null);
  const [view, setView] = useState<View>();
  const [top, setTop] = useState(0);
  // Measured heights that are not their entry's estimate, by entry key; replaced (never mutated) when a
  // drawn entry's height is new. An entry its estimate fits sets nothing, so a key re-renders no more.
  const [sizes, setSizes] = useState<ReadonlyMap<string, number>>(() => new Map());
  // The first height measured for each estimate (`unmeasured`), set once: an entry counted by it and
  // never stored in `sizes` keeps its height.
  const [learned, setLearned] = useState<ReadonlyMap<number, number>>(() => new Map());
  // The list shown, and the active entry last brought into view.
  const [shownList, setShownList] = useState(listKey);
  const [followed, setFollowed] = useState<string>();
  // A scroll the list asks for, landed once by the layout effect (`landed`), with no render after it.
  const [scrollTo, setScrollTo] = useState<{ top: number }>();
  const landed = useRef<{ top: number }>(undefined);

  // Where each entry starts, from the list's top: measured heights, else the estimate. Once per list
  // and per new measure, not per scroll.
  const starts = useMemo(() => {
    const at = [0];
    for (let index = 0; index < keys.count; index++) {
      const key = keys.known(index);
      at.push(at[index]! + ((key === undefined ? undefined : sizes.get(key)) ?? unmeasured(learned, estimate(index))));
    }
    return at;
  }, [keys, sizes, learned, estimate]);
  const total = starts[keys.count]!;

  if (shownList !== listKey) {
    // Another list shows from its top.
    setShownList(listKey);
    setTop(0);
    setScrollTo({ top: 0 });
  }
  const activeKey = active >= 0 && active < keys.count ? keys.key(active) : undefined;
  if (view && followed !== activeKey) {
    setFollowed(activeKey);
    if (activeKey !== undefined) {
      const next = followedTop(view, starts, active, top);
      if (next !== top) {
        setTop(next);
        setScrollTo({ top: next });
      }
    }
  }

  // The entries the viewport shows, and one viewport more each side.
  // Before the first measure, a menu's tallest viewport.
  const height = view?.height ?? FIRST_VIEWPORT;
  const from = top - (view?.margin ?? 0) - height;
  const to = top - (view?.margin ?? 0) + 2 * height;
  const { first, last } = drawnRange(starts, from, to);

  useLayoutEffect(() => {
    if (!scroller) return;
    const scrolled = () => setTop(scroller.scrollTop);
    scrolled();
    scroller.addEventListener("scroll", scrolled, { passive: true });
    // A taller or shorter menu shows more or fewer entries; a narrower or wider one wraps names
    // otherwise, so its drawn entries are measured again.
    const resized = () =>
      setView((previous) => {
        const height = laidOutHeight(scroller);
        const width = scroller.clientWidth;
        return previous && (previous.height !== height || previous.width !== width)
          ? { ...previous, height, width }
          : previous;
      });
    const observer = typeof ResizeObserver === "function" ? new ResizeObserver(resized) : undefined;
    observer?.observe(scroller);
    return () => {
      scroller.removeEventListener("scroll", scrolled);
      observer?.disconnect();
    };
  }, [scroller]);
  // After the drawn entries, the list or the view change: measure the drawn entries and where they
  // start, and land a scroll the list asked for (read back: the scroller clamps). Each state set keeps
  // its value when nothing moved, so renders settle.
  useLayoutEffect(() => {
    const tail = end.current;
    if (!scroller || !tail) return;
    if (scrollTo && landed.current !== scrollTo) {
      landed.current = scrollTo;
      // Where it landed (the scroller clamps); the same top sets nothing.
      setTop(scrollElement(scroller, scrollTo.top));
    }
    const measured = measureDrawn(tail, first, last, keys, starts, sizes, learned, estimate);
    const { changed, firstNode } = measured;
    if (measured.learned) setLearned(measured.learned);
    // An entry this draw made counts its own height now (`starts` read it as unknown).
    if (changed) setSizes(changed);
    else if (measured.stale && !measured.learned) setSizes(new Map(sizes));
    // Where the entries start in the scroller's content: the first drawn one's top, less the entries
    // above it (the top spacer's height).
    const box = scroller.getBoundingClientRect();
    const next: View = {
      margin:
        firstNode.getBoundingClientRect().top -
        box.top -
        scroller.clientTop +
        scroller.scrollTop -
        (keys.count > 0 ? starts[first]! : 0),
      height: laidOutHeight(scroller),
      width: scroller.clientWidth,
    };
    setView((previous) =>
      previous &&
      Math.abs(previous.margin - next.margin) < 0.5 &&
      previous.height === next.height &&
      previous.width === next.width
        ? previous
        : next,
    );
  }, [scroller, scrollTo, first, last, keys, sizes, learned, estimate, starts, view]);
  // Every drawn entry's key: a mark on drawn rows is set again only when another entry is drawn.
  const drawnKeys: string[] = [];
  for (let index = first; index <= last; index++) drawnKeys.push(keys.key(index));
  const drawn = drawnKeys.join("\u0001");
  useLayoutEffect(() => onDrawn?.(), [drawn, onDrawn]);

  // Keyed by place, not by entry: "o" turns a tab's rows into a search's, and each key of a search
  // lists other matches at the same places. Kept elements take the new entry's text and attributes;
  // made ones would be created, styled and laid out whole (Lawrence 2026-12-03, typing "opus": the
  // first key removed 15 rows and made 15).
  const entries: ReactNode[] = [];
  for (let place = first; place <= last; place++) entries.push(<Fragment key={place}>{render(place)}</Fragment>);
  return (
    <>
      {first > 0 && <div aria-hidden="true" style={{ height: starts[first] }} />}
      {entries}
      <div ref={end} aria-hidden="true" style={{ height: total - starts[last + 1]! }} />
    </>
  );
}
