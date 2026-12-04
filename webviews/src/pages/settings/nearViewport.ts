// Search results draw a row's editor only once the row is near the page's viewport (SearchSlot,
// GroupList): one IntersectionObserver per scroller watches every slot that waits, and calls the
// slot back once, when it comes within half a viewport of the visible part. A document without
// IntersectionObserver draws every waiting slot at once.
import { useEffect, useLayoutEffect, useRef, useState, type RefObject } from "react";

type Watch = { observer: IntersectionObserver; calls: Map<Element, () => void> };

/** The observers, one per scroller (null: the document's viewport). */
const watches = new Map<Element | null, Watch>();

/** The page's scroller: Settings' `main.content`; else the document's viewport. */
const scrollerOf = (node: Element) => node.closest("main.content");

function watch(node: Element, near: () => void): () => void {
  const root = scrollerOf(node);
  let entry = watches.get(root);
  if (!entry) {
    const calls = new Map<Element, () => void>();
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

/**
 * The ref of an element that waits to draw: while `waiting`, `near` runs once the element comes
 * near the viewport (at once without IntersectionObserver). A ref, not state: a slot's mount draws
 * it once.
 */
export function useNearViewport<T extends Element>(waiting: boolean, near: () => void): RefObject<T | null> {
  const node = useRef<T | null>(null);
  useEffect(() => {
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
