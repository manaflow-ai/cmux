// Search results draw a row's editor only once the row shows on screen or comes near it
// (SearchCategory, SearchGroup, SearchSlot in GroupList). Each part that waits registers here as it
// mounts. Two paths draw it:
// - on screen, before the frame paints: the search results check every waiting part after each of
//   their commits (drawOnScreen), and once more after what that drew, until none shows. Each check
//   reads the layout once for all parts (the boxes are read together, before any part draws), and
//   a part told how much of it shows draws that many of its rows in the same render, so a key lays
//   the page out about twice, not once per level of categories, groups and rows;
// - near the viewport, after a paint: one IntersectionObserver per scroller calls a part back once,
//   when it comes within half a viewport of the visible part (a scroll finds the rows drawn).
// A document without IntersectionObserver draws every waiting part at once.
import { useLayoutEffect, useRef, useState, type RefObject } from "react";

/** The share of a part that shows on screen, from its top: 0 to 1 of its height. */
export type ShownPart = { from: number; to: number };
/** Draws a waiting part; `shown` when the screen check found it, absent from the observer. */
export type Near = (shown?: ShownPart) => void;

type Watch = { observer: IntersectionObserver; calls: Map<Element, Near> };

/** The observers, one per scroller (null: the document's viewport). */
const watches = new Map<Element | null, Watch>();

/** The page's scroller: Settings' `main.content`; else the document's viewport. */
const scrollerOf = (node: Element) => node.closest("main.content");

function watch(node: Element, near: Near): () => void {
  const root = scrollerOf(node);
  let entry = watches.get(root);
  if (!entry) {
    const calls = new Map<Element, Near>();
    const observer = new IntersectionObserver(
      (records) => {
        for (const record of records) {
          if (!record.isIntersecting) continue;
          const call = calls.get(record.target);
          calls.delete(record.target);
          observer.unobserve(record.target);
          call?.();
        }
      },
      // Half a viewport above and below the visible part: a scroll finds the rows drawn, and a key
      // draws about two screens of rows, not three (VM bench, 2026-12-03: p50 57 to 40 ms).
      { root, rootMargin: "50% 0px" },
    );
    entry = { observer, calls };
    watches.set(root, entry);
  }
  const mine = entry;
  mine.calls.set(node, near);
  mine.observer.observe(node);
  return () => {
    mine.calls.delete(node);
    mine.observer.unobserve(node);
    // Only this scroller's current observer leaves the map: an older one, already ended, must not
    // take a newer one with it.
    if (mine.calls.size === 0 && watches.get(root) === mine) {
      mine.observer.disconnect();
      watches.delete(root);
    }
  };
}

/** Checks after a check that drew: a part drawn mounts parts of its own (a category's groups). */
const MAX_PASSES = 4;
let passes = 0;

/**
 * Draws every waiting part that shows on screen now, telling each how much of it shows. Call it
 * from a layout effect: what it draws commits before the frame paints. When it drew, it checks again
 * once React has drawn that (a microtask, still before the paint), so the parts those mounted draw
 * too; the layout that check reads is the one the paint needs anyway.
 */
export function drawOnScreen(): void {
  const found: [Watch, Element, Near, ShownPart][] = [];
  const views = new Map<Element | null, { top: number; bottom: number }>();
  for (const [root, entry] of watches) {
    for (const [element, call] of entry.calls) {
      const box = element.getBoundingClientRect();
      if (box.height <= 0) continue;
      let view = views.get(root);
      if (!view) {
        view = root ? root.getBoundingClientRect() : { top: 0, bottom: innerHeight };
        views.set(root, view);
      }
      if (box.bottom <= view.top || box.top >= view.bottom) continue;
      found.push([
        entry,
        element,
        call,
        {
          from: Math.max(0, (view.top - box.top) / box.height),
          to: Math.min(1, (view.bottom - box.top) / box.height),
        },
      ]);
    }
  }
  for (const [entry, element, call, shown] of found) {
    entry.calls.delete(element);
    entry.observer.unobserve(element);
    call(shown);
  }
  if (found.length === 0 || passes >= MAX_PASSES) {
    passes = 0;
    return;
  }
  passes += 1;
  queueMicrotask(drawOnScreen);
}

/** The first rows of `keys` (one per line) a part shows when `shown` of it is on screen, one more
 * for a part whose rows are shorter than its sketch: one key per line. */
export function shownRows(keys: readonly string[], shown: ShownPart | undefined): string {
  if (!shown) return "";
  return keys.slice(0, Math.ceil(shown.to * keys.length) + 1).join("\n");
}

/**
 * The ref of a part that waits to draw: while `waiting`, `near` runs once the part shows on screen
 * (drawOnScreen) or comes near the viewport (at once without IntersectionObserver). It registers as
 * it mounts, before its parents' layout effects, so the check after the commit that mounted it
 * finds it.
 */
export function useNearViewport<T extends Element>(waiting: boolean, near: Near): RefObject<T | null> {
  const node = useRef<T | null>(null);
  useLayoutEffect(() => {
    const element = node.current;
    if (!waiting || !element) return;
    if (typeof IntersectionObserver === "undefined") {
      near();
      return;
    }
    return watch(element, near);
  }, [waiting, near]);
  return node;
}

/**
 * A sketch that took the focus (Up/Down step onto it, keyboard.ts) draws its content, then hands the
 * focus to the content's first or last stop (`stops`, a selector), as the step would have reached
 * it. Returns the call that asks for the hand-off; it happens once `drawn` is true.
 */
export function useFocusAfterDraw(
  drawn: boolean,
  container: RefObject<HTMLElement | null>,
  stops: string,
): (which: "first" | "last") => void {
  const [wanted, setWanted] = useState<"first" | "last" | null>(null);
  useLayoutEffect(() => {
    if (!wanted || !drawn) return;
    setWanted(null);
    const found = container.current?.querySelectorAll<HTMLElement>(stops);
    const stop = found?.[wanted === "last" ? found.length - 1 : 0];
    if (!stop) return;
    // A stop that is itself a sketch hands the focus on from the same end (GroupList `enteredFrom`).
    stop.dataset.enter = wanted;
    stop.focus();
    delete stop.dataset.enter;
  }, [wanted, drawn, container, stops]);
  return setWanted;
}
