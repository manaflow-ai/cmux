// The entries of a long list that scrolls in `scroller`, drawn in the list's own flow but only those
// near its viewport: the viewport's, half a viewport more each side, and the active one. A spacer as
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
export type WindowKeys = {
  count: number;
  key(index: number): string;
  known(index: number): string | undefined;
  /** Optional: every entry `known` gives a key for, in increasing order (any other gives undefined), so
   * placing a search's 10,000 entries reads the few made, not each one (cmux#74194). */
  knownIndices?(): readonly number[];
  /** Optional: the entries whose estimate can differ from the entry's before them, in increasing order; any
   * other entry has the estimate of the entry before it. Placing a search's 10,000 entries then asks
   * `estimate` for these few, not for each one (cmux#74194: a call and a group lookup per entry were most
   * of the placing on each key). */
  estimateBreaks?(): readonly number[];
};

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

/** How much more than the viewport is drawn each side, in viewports: what a scroll shows before the
 * window draws again (on its scroll event). Each key of a search draws its window anew, so every entry
 * past the view is work a key pays for (cmux#74194: a whole viewport each side drew 16 rows for 8 seen). */
const OVERSCAN = 0.5;

/** The scroller's height, or the window's when it is not laid out (JSDOM), so the list still draws. */
const laidOutHeight = (scroller: HTMLElement) =>
  scroller.clientHeight || (scroller.ownerDocument.defaultView?.innerHeight ?? 0);

/** The least scroll from `top` that shows entry `active` whole (its nearest edge). */
function followedTop(view: View, starts: ArrayLike<number>, active: number, top: number): number {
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
  starts: ArrayLike<number>,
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
    } else if (size > 0 && starts[index + 1]! - starts[index]! !== size && keys.known(index) !== undefined)
      stale = true;
    firstNode = node;
    node = node.previousElementSibling as HTMLElement | null;
  }
  return { changed, learned: learnedNow, stale, firstNode };
}

/** Where each entry starts, from the list's top, and where the last ends: its measured height, else its
 * estimate's (`unmeasured`). An entry starting above `reach` is read by `key` (made, as drawing it would),
 * one below it only if made already (`known`). */
function placeEntries(
  keys: WindowKeys,
  sizes: ReadonlyMap<string, number>,
  learned: ReadonlyMap<number, number>,
  estimate: (index: number) => number,
  reach: number,
): Float64Array {
  // A typed array: one object however long the list (cmux#74194: a search over 10,000 router models
  // placed 10,000 entries on each key, an array the garbage collector then traced).
  const at = new Float64Array(keys.count + 1);
  // An entry below `reach` counts a height of its own only when one is kept for its key: with none kept
  // (every drawn entry was the height of its kind), its key is not read (cmux#74194: reading whether each of
  // a search's 10,000 entries was made took half a millisecond of a key). Most entries share an estimate,
  // so the last one's height is kept.
  const anySize = sizes.size > 0;
  // The made entries, when the keys list them: the next one at or after `index` is `listed[next]`. Read past
  // `reach`, after `key` made the entries above it (a group of several routes makes all its rows at once).
  let listed: readonly number[] | null | undefined;
  let next = 0;
  let lastGuess = Number.NaN;
  let lastHeight = 0;
  const guessed = (guess: number) => {
    if (guess !== lastGuess) {
      lastGuess = guess;
      lastHeight = unmeasured(learned, guess);
    }
  };
  // With breaks, the estimate is read at each break (a measured entry there too, so the entries after it
  // count their own kind's), and kept until the next one.
  const breaks = keys.estimateBreaks?.();
  let nextBreak = 0;
  for (let index = 0; index < keys.count; index++) {
    if (breaks) {
      while (nextBreak < breaks.length && breaks[nextBreak]! < index) nextBreak += 1;
      if (index === 0 || breaks[nextBreak] === index) guessed(estimate(index));
    }
    let key: string | undefined;
    if (at[index]! < reach) key = keys.key(index);
    else if (anySize) {
      if (listed === undefined) listed = keys.knownIndices?.() ?? null;
      if (listed) {
        while (next < listed.length && listed[next]! < index) next += 1;
        if (listed[next] === index) key = keys.known(index);
      } else key = keys.known(index);
    }
    let height = key === undefined ? undefined : sizes.get(key);
    if (height === undefined) {
      if (!breaks) guessed(estimate(index));
      height = lastHeight;
    }
    at[index + 1] = at[index]! + height;
  }
  return at;
}

/** The sizes to keep after a measure, or undefined to keep `sizes`: a drawn entry's new height; else, when
 * `starts` counted a drawn entry by its estimate though its height is known by its key now (an entry the
 * draw made), the same sizes again, so `starts` is counted again. */
function sizesAfter(
  measured: { changed: Map<string, number> | undefined; learned: Map<number, number> | undefined; stale: boolean },
  sizes: ReadonlyMap<string, number>,
): ReadonlyMap<string, number> | undefined {
  if (measured.changed) return measured.changed;
  return measured.stale && !measured.learned ? new Map(sizes) : undefined;
}

/** The drawn entries' keys, as one string: it changes only when another entry is drawn. */
function drawnKeys(keys: WindowKeys, first: number, last: number): string {
  const drawn: string[] = [];
  for (let index = first; index <= last; index++) drawn.push(keys.key(index));
  return drawn.join("\u0001");
}

/** The entries from the one that ends after `from` to the one that starts before `to` (none of an empty list). */
function drawnRange(starts: ArrayLike<number>, from: number, to: number) {
  const count = starts.length - 1;
  let first = 0;
  while (first < count - 1 && starts[first + 1]! <= from) first += 1;
  let last = first;
  while (last < count - 1 && starts[last + 1]! < to) last += 1;
  return { first, last: count === 0 ? -1 : last };
}

export function ListWindow({ scroller, keys, estimate, active, listKey, render, onDrawn }: ListWindowProps) {
  const end = useRef<HTMLDivElement>(null);
  const afterExtra = useRef<HTMLDivElement>(null);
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
  // and per new measure, not per scroll. Another list shows from its top, so the entries its first draw
  // shows (those starting above `reach`) are read by `key`, as their draw reads them anyway: one measured
  // before (the same row listed by the key before) counts its height at once, and the window drawn is
  // the one that stays. Counted by their estimates, an entry taller than its estimate moved the window
  // after the draw and drew it again (cmux#74194: "s" of "opus" restyled 26 elements, 0 before).
  // The viewport, before the first measure a menu's tallest, and where the entries start in it.
  const height = view?.height ?? FIRST_VIEWPORT;
  const margin = view?.margin ?? 0;
  const reach = (1 + OVERSCAN) * height - margin;
  const starts = useMemo(
    () => placeEntries(keys, sizes, learned, estimate, reach),
    [keys, sizes, learned, estimate, reach],
  );
  const total = starts[keys.count]!;

  // Another list shows from its top, with the active entry in view: a query that keeps the highlight on
  // one row (the running model's, deep in the matches) shows that row, as each query did before the window.
  const newList = shownList !== listKey;
  if (newList) setShownList(listKey);
  const activeKey = active >= 0 && active < keys.count ? keys.key(active) : undefined;
  const fromTop = newList ? 0 : top;
  if (newList || (view && followed !== activeKey)) {
    setFollowed(activeKey);
    const next = view && activeKey !== undefined ? followedTop(view, starts, active, fromTop) : fromTop;
    if (newList || next !== top) {
      setTop(next);
      setScrollTo({ top: next });
    }
  }

  // The entries the viewport shows, and half a viewport more each side.
  const from = top - margin - OVERSCAN * height;
  const to = top - margin + (1 + OVERSCAN) * height;
  const range = drawnRange(starts, from, to);
  // Drawn again for the same list at the same scroll (an entry measured taller or shorter than counted, a
  // row whose name wraps), the entries drawn stay drawn: the draw changes a spacer's height and removes no
  // element, whose removal restyled the page a second time on the key (cmux#74194: "p" after "o").
  const lastDraw = useRef<{ list: string; top: number; count: number; first: number; last: number }>(undefined);
  const held = lastDraw.current;
  const same = !newList && held?.list === listKey && held.top === top && held.count === keys.count && range.last >= 0;
  const first = same ? Math.min(range.first, held.first) : range.first;
  const last = same ? Math.max(range.last, held.last) : range.last;
  const extra = active >= 0 && active < keys.count && last >= 0 && (active < first || active > last) ? active : -1;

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
    const run = measureDrawn(tail, first, last, keys, starts, sizes, learned, estimate);
    // The active entry drawn apart, measured as the run's entries are.
    const apart =
      extra >= 0 && afterExtra.current
        ? measureDrawn(
            afterExtra.current,
            extra,
            extra,
            keys,
            starts,
            run.changed ?? sizes,
            run.learned ?? learned,
            estimate,
          )
        : undefined;
    const measured = {
      changed: apart?.changed ?? run.changed,
      learned: apart?.learned ?? run.learned,
      stale: run.stale || !!apart?.stale,
    };
    const { firstNode } = run;
    if (measured.learned) setLearned(measured.learned);
    const sized = sizesAfter(measured, sizes);
    if (sized) setSizes(sized);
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
  }, [scroller, scrollTo, first, last, extra, keys, sizes, learned, estimate, starts, view]);
  useLayoutEffect(() => {
    lastDraw.current = { list: listKey, top, count: keys.count, first, last };
  });
  // Every drawn entry's key: a mark on drawn rows is set again only when another entry is drawn.
  const drawn = drawnKeys(keys, first, last) + (extra >= 0 ? `\u0002${keys.key(extra)}` : "");
  useLayoutEffect(() => onDrawn?.(), [drawn, onDrawn]);

  // Keyed by place, not by entry: "o" turns a tab's rows into a search's, and each key of a search
  // lists other matches at the same places. Kept elements take the new entry's text and attributes;
  // made ones would be created, styled and laid out whole (Lawrence 2026-12-03, typing "opus": the
  // first key removed 15 rows and made 15).
  const entries: ReactNode[] = [];
  for (let place = first; place <= last; place++) entries.push(<Fragment key={place}>{render(place)}</Fragment>);
  // The active entry away from the drawn ones (a wheel scrolled past it) is drawn in its place too, between
  // spacers: the search field names it as its active option (aria-activedescendant).
  if (extra >= 0 && extra < first)
    return (
      <>
        {extra > 0 && <div aria-hidden="true" style={{ height: starts[extra] }} />}
        <Fragment key={extra}>{render(extra)}</Fragment>
        <div ref={afterExtra} aria-hidden="true" style={{ height: starts[first]! - starts[extra + 1]! }} />
        {entries}
        <div ref={end} aria-hidden="true" style={{ height: total - starts[last + 1]! }} />
      </>
    );
  if (extra > last)
    return (
      <>
        {first > 0 && <div aria-hidden="true" style={{ height: starts[first] }} />}
        {entries}
        <div ref={end} aria-hidden="true" style={{ height: starts[extra]! - starts[last + 1]! }} />
        <Fragment key={extra}>{render(extra)}</Fragment>
        <div ref={afterExtra} aria-hidden="true" style={{ height: total - starts[extra + 1]! }} />
      </>
    );
  return (
    <>
      {first > 0 && <div aria-hidden="true" style={{ height: starts[first] }} />}
      {entries}
      <div ref={end} aria-hidden="true" style={{ height: total - starts[last + 1]! }} />
    </>
  );
}
