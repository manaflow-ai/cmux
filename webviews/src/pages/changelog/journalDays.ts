// The day list's logic for JournalPage and SheetPage: a sibling .ts so JournalPage.tsx exports only
// components (Fast Refresh).
import { prefersReducedMotion } from "../../ui/mediaQuery";
import { hasIntersectionObserver, observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { flushSync } from "react-dom";
import { observeElementResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  useCallback,
  useLayoutEffect,
  useMemo,
  useState,
  type FocusEvent,
  type KeyboardEvent,
  type RefObject,
} from "react";
import {
  defaultRangeExtractor,
  measureElement,
  useWindowVirtualizer,
  type Range,
  type Virtualizer,
} from "@tanstack/react-virtual";
import type { ChangelogSnapshot, ChangelogStore } from "./store";
import type { IndexEntry } from "./types";

/** Whether a day draws the same: the same props, and in the snapshot the same notes and the same
    running build for its own builds. A note that loads for one day leaves every other day as it was. */
export function sameDay<P extends { s: ChangelogSnapshot; builds: IndexEntry[] }>(a: P, b: P): boolean {
  for (const key in a) if (key !== "s" && !Object.is(a[key], b[key])) return false;
  if (a.s === b.s) return true;
  if (a.s.current !== b.s.current) return false;
  for (let i = 0; i < a.builds.length; i += 1) {
    const { build } = a.builds[i]!;
    if (a.s.loaded[build] !== b.s.loaded[build] || a.s.unavailable[build] !== b.s.unavailable[build]) return false;
  }
  return true;
}

/** A day's key in the list: its date and newest build. */
export function dayKey(day: { day: string; builds: IndexEntry[] }): string {
  return day.day + day.builds[0]!.build;
}

/** A day section's ref: `measure` sizes it for the day list (and lets it go when it unmounts),
    `near` loads its notes. */
export function dayRef(measure: (el: Element | null) => void, near: ReturnType<typeof loadNear>) {
  return (el: HTMLElement | null) => {
    measure(el);
    const stop = near(el);
    return () => {
      if (typeof stop === "function") stop();
      measure(null);
    };
  };
}

/** A day list longer than this draws only the days in or near the viewport; a shorter one draws
    every day, as the page always did. */
export const WINDOW_DAYS = 40;

/** How many days past each edge of the viewport a long list keeps drawn. A day is about a screen
    tall or more, so this is a screen or more either side: J and K always find the next day drawn. */
const DAY_OVERSCAN = 2;

const NO_DAYS: readonly number[] = [];

function insertSortedUniqueIndex(list: number[], value: number): void {
  let low = 0;
  let high = list.length;
  while (low < high) {
    const mid = (low + high) >> 1;
    const cur = list[mid]!;
    if (cur === value) return;
    if (cur < value) low = mid + 1;
    else high = mid;
  }
  list.splice(low, 0, value);
}

/** What a day list draws: `days`, the indexes of the days in or near the viewport in order (every
    day, under WINDOW_DAYS), each with the room the days not drawn above it take (`gap`); `after`,
    the room under the last; `measure`, each drawn day's ref (with `data-index`), which sizes it;
    `onFocus`, the list's, which keeps the day holding the focus drawn. */
export interface DayWindow {
  days: { index: number; gap: number }[];
  after: number;
  measure: (el: Element | null) => void;
  onFocus: (event: FocusEvent<HTMLElement>) => void;
}

/** Windows a page's day list over the document's scroll (TanStack's window virtualizer): a long
    nightly index mounts the days on screen and DAY_OVERSCAN either side, and holds the rest as
    room, so the page is as tall, scrolls and keeps its place as with every day mounted. `list` wraps
    the days; `height` guesses a day's height before it is drawn; `pinned` days stay drawn wherever
    the page is scrolled (the days a focus may scroll to), and so does the day holding the keyboard
    focus, so scrolling it away keeps the focus, and J and K, in the page. */
export function useDayWindow(
  list: RefObject<HTMLElement | null>,
  days: { day: string; builds: IndexEntry[] }[],
  height: number | ((day: { day: string; builds: IndexEntry[] }) => number),
  pinned: readonly number[] = NO_DAYS,
): DayWindow {
  const windowed = days.length > WINDOW_DAYS;
  // Where the list starts on the page: what is above it (the update's section) grows as it loads.
  const [top, setTop] = useState(0);
  useLayoutEffect(() => {
    const element = list.current;
    if (!windowed || !element) return undefined;
    let lastTop = -1;
    const read = (): number | undefined => {
      const rect = element.getBoundingClientRect();
      if (rect.width <= 0 && rect.height <= 0) return undefined;
      return Math.round(rect.top + (element.ownerDocument.defaultView?.scrollY ?? 0));
    };
    const doc = element.ownerDocument;
    let pending = false;
    if (isPageHidden(doc)) {
      pending = true;
    } else {
      const initial = read();
      if (initial !== undefined) {
        lastTop = initial;
        setTop((was) => (was === initial ? was : initial));
      }
    }
    let observing = false;
    const stop = observeElementResize(element.closest("main") ?? element, () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const next = read();
      if (next === undefined || next === lastTop) return;
      const commit = () => {
        lastTop = next;
        setTop((was) => (was === next ? was : next));
      };
      return observing ? () => flushSync(commit) : commit;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending) return;
      pending = false;
      const next = read();
      if (next === undefined || next === lastTop) return;
      lastTop = next;
      setTop((was) => (was === next ? was : next));
    }, doc);
    return () => {
      stopVisibility();
      stop();
    };
  }, [list, windowed]);
  const [focused, setFocused] = useState<number>();
  const onFocus = (event: FocusEvent<HTMLElement>) => {
    const index = Number((event.target as Element).closest("[data-index]")?.getAttribute("data-index"));
    setFocused(Number.isInteger(index) ? index : undefined);
  };
  // Each day's key, read once per list: TanStack asks for every day's key after a day changes size.
  const keys = useMemo(() => {
    const out: string[] = [];
    for (let i = 0; i < days.length; i += 1) out.push(dayKey(days[i]!));
    return out;
  }, [days]);
  const unwindowedDays = useMemo(() => {
    if (windowed) return null;
    const out: { index: number; gap: number }[] = [];
    for (let index = 0; index < days.length; index += 1) out.push({ index, gap: 0 });
    return out;
  }, [windowed, days.length]);
  // A day not drawn yet is guessed as tall as the first day measured, so drawing one as the page
  // scrolls does not move every day under it (TanStack places each again when a size differs from
  // its guess); `height` guesses until then.
  const first = useMemo<{ size?: number }>(() => ({}), []);
  const sizes = useMemo(
    () => ({
      estimateSize: (index: number) => first.size ?? (typeof height === "number" ? height : height(days[index]!)),
      getItemKey: (index: number) => keys[index]!,
      measureElement: (
        element: Element,
        entry: ResizeObserverEntry | undefined,
        instance: Virtualizer<Window, Element>,
      ) => {
        const size = withMarginBelow(element, entry, instance);
        if (first.size === undefined && size > 0) first.size = size;
        return size;
      },
    }),
    [days, keys, height, first],
  );
  const rangeExtractor = useCallback(
    (range: Range) => {
      const near = defaultRangeExtractor(range);
      if (pinned.length === 0 && focused === undefined) return near;
      const nearStart = near.length > 0 ? near[0]! : -1;
      const nearEnd = near.length > 0 ? near[near.length - 1]! : -1;
      const contiguous = near.length > 0 && nearEnd - nearStart + 1 === near.length;
      const inNear = (index: number) => (contiguous ? index >= nearStart && index <= nearEnd : near.includes(index));
      let merged: number[] | undefined;
      for (let i = 0; i < pinned.length; i += 1) {
        const index = pinned[i]!;
        if (index >= 0 && index < range.count && !inNear(index)) {
          if (!merged) merged = near.slice();
          insertSortedUniqueIndex(merged, index);
        }
      }
      if (focused !== undefined && focused >= 0 && focused < range.count && !inNear(focused)) {
        if (!merged) merged = near.slice();
        insertSortedUniqueIndex(merged, focused);
      }
      return merged ?? near;
    },
    [pinned, focused],
  );
  const virtualizer = useWindowVirtualizer({
    count: days.length,
    enabled: windowed,
    overscan: DAY_OVERSCAN,
    scrollMargin: top,
    rangeExtractor,
    ...sizes,
  });
  if (!windowed) return { days: unwindowedDays!, after: 0, measure: noMeasure, onFocus };
  let end = top;
  const virtualItems = virtualizer.getVirtualItems();
  const shown: { index: number; gap: number }[] = [];
  for (let i = 0; i < virtualItems.length; i += 1) {
    const item = virtualItems[i]!;
    const gap = item.start - end;
    end = item.end;
    shown.push({ index: item.index, gap });
  }
  const after = Math.max(0, virtualizer.getTotalSize() + top - end);
  return { days: shown, after, measure: virtualizer.measureElement, onFocus };
}

const noMeasure = () => {};

/** A day's height with the margin under it (styles.css .clj-section), which its box leaves out. */
function withMarginBelow(
  element: Element,
  entry: ResizeObserverEntry | undefined,
  instance: Virtualizer<Window, Element>,
) {
  const margin = element.ownerDocument.defaultView?.getComputedStyle(element).marginBottom;
  return measureElement(element, entry, instance) + (Number.parseFloat(margin ?? "") || 0);
}

/** A day section's ref: it loads the notes of `builds` once the section nears the viewport (at once
    when it already is: the first frame waits for it, paintGate.ts). Nothing while none is pending. */
export function loadNear(builds: IndexEntry[], store: ChangelogStore, pending: boolean) {
  return (el: HTMLElement | null) => {
    if (!el || !pending) return;
    const load = () => {
      for (let i = 0; i < builds.length; i += 1) void store.ensure(builds[i]!.build);
    };
    if (!hasIntersectionObserver(el) || nearViewport(el)) return load();
    return observeElementIntersection(
      el,
      (entry, stop) => {
        if (!entry.isIntersecting) return;
        stop();
        load();
      },
      NEAR_OBSERVER_OPTIONS,
    );
  };
}

/** How far outside the viewport a day starts loading its notes. */
const NEAR_MARGIN = 800;
const NEAR_OBSERVER_OPTIONS: IntersectionObserverInit = { rootMargin: `${NEAR_MARGIN}px 0px` };

function nearViewport(el: HTMLElement): boolean {
  const height = el.ownerDocument.defaultView?.innerHeight ?? 0;
  const rect = el.getBoundingClientRect();
  return rect.top < height + NEAR_MARGIN && rect.bottom > -NEAR_MARGIN;
}

function reducedMotionMatches(view: Window | null | undefined): boolean {
  return prefersReducedMotion(view);
}

/** J and K (from any focused control in the page) jump to the next or previous section. The
    document scrolls, so Space, Page Down and the arrows work with nothing focused. */
export function journalKeys(event: KeyboardEvent<HTMLDivElement>) {
  if (event.metaKey || event.ctrlKey || event.altKey || event.defaultPrevented) return;
  const key = event.key.toLowerCase();
  if (key !== "j" && key !== "k") return;
  const doc = event.currentTarget.ownerDocument;
  const sections = event.currentTarget.querySelectorAll<HTMLElement>(".clj-section");
  // A section scrolled into view rests at the scroll padding, not at 0.
  const padding = Number.parseFloat(doc.defaultView?.getComputedStyle(doc.documentElement).scrollPaddingTop ?? "") || 0;
  let target: HTMLElement | undefined;
  if (key === "j") {
    for (let i = 0; i < sections.length; i += 1) {
      const section = sections[i]!;
      if (section.getBoundingClientRect().top - padding > 8) {
        target = section;
        break;
      }
    }
  } else {
    for (let i = sections.length - 1; i >= 0; i -= 1) {
      const section = sections[i]!;
      if (section.getBoundingClientRect().top - padding < -8) {
        target = section;
        break;
      }
    }
  }
  if (!target) return;
  event.preventDefault();
  const reduce = reducedMotionMatches(doc.defaultView);
  target.scrollIntoView({ block: "start", behavior: reduce ? "auto" : "smooth" });
  target.querySelector<HTMLElement>("button, a[href], summary")?.focus({ preventScroll: true });
}
