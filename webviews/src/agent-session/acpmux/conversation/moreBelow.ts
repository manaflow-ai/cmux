// The bottom edge of an output box that scrolls at a fixed height (every output and code card's
// body, outputScrollBox.css; an MCP call's request and response): `MORE_BELOW` marks it while more
// of its text lies under that edge, and the CSS fades the edge out (Leo 2026-10-29: "fade is nice
// ish too on these tool calls"). Scrolled to the end, the mark goes and the last line shows whole.
// `SCROLLS` marks a box whose content is taller than it: one that scrolls inside.
import { useLayoutEffect, useRef, type RefObject } from "react";

/// On a fixed-height output box while text lies under its bottom edge.
export const MORE_BELOW = "data-more-below";

/// On a fixed-height output box whose content is taller than it: it scrolls.
export const SCROLLS = "data-scrolls";

/// Whether `box` has text under its bottom edge (a pixel of slack: zoomed pages and fractional line
/// heights end a scroll a fraction short of the content's height).
export const moreBelow = (box: Element) => box.scrollTop + box.clientHeight < box.scrollHeight - 1;

/// Whether `box` holds more than it shows (the same pixel of slack).
export const scrolls = (box: Element) => box.scrollHeight > box.clientHeight + 1;

/// Sets both marks on `box` from its current size and scroll.
export function markScrollEdges(box: Element) {
  box.toggleAttribute(SCROLLS, scrolls(box));
  box.toggleAttribute(MORE_BELOW, moreBelow(box));
}

function setScrollEdges(box: HTMLElement, nextScrolls: boolean, nextMoreBelow: boolean): void {
  if (box.hasAttribute(SCROLLS) !== nextScrolls) box.toggleAttribute(SCROLLS, nextScrolls);
  if (box.hasAttribute(MORE_BELOW) !== nextMoreBelow) box.toggleAttribute(MORE_BELOW, nextMoreBelow);
}

/// Two-phase read-then-write pass across `boxes`: reads every box's scroll geometry before mutating
/// any scroll-edge attributes so sibling tool cards never force interleaved layouts.
function flushMoreBelow(boxes: Iterable<HTMLElement>): void {
  const reads: Array<[HTMLElement, boolean, boolean]> = [];
  for (const box of boxes) {
    if (!box.isConnected) continue;
    reads.push([box, scrolls(box), moreBelow(box)]);
  }
  for (const [box, nextScrolls, nextMoreBelow] of reads) {
    setScrollEdges(box, nextScrolls, nextMoreBelow);
  }
}

type DocPool = {
  resize: ResizeObserver | undefined;
  targetToBox: Map<Element, HTMLElement>;
  boxChild: Map<HTMLElement, Element | null>;
  pending: Set<HTMLElement>;
  scheduled: boolean;
};

const pools = new WeakMap<Document, DocPool>();

function getPool(doc: Document): DocPool {
  let pool = pools.get(doc);
  if (pool) return pool;
  const view = doc.defaultView;
  const targetToBox = new Map<Element, HTMLElement>();
  const boxChild = new Map<HTMLElement, Element | null>();
  const pending = new Set<HTMLElement>();
  const resize = view?.ResizeObserver
    ? new view.ResizeObserver((entries) => {
        const batch = new Set<HTMLElement>();
        for (const entry of entries) {
          const box = targetToBox.get(entry.target);
          if (box) batch.add(box);
        }
        if (batch.size > 0) flushMoreBelow(batch);
      })
    : undefined;
  pool = { resize, targetToBox, boxChild, pending, scheduled: false };
  pools.set(doc, pool);
  return pool;
}

function syncObservedChild(pool: DocPool, box: HTMLElement): void {
  const prev = pool.boxChild.get(box) ?? null;
  const next = box.firstElementChild;
  if (prev === next) return;
  if (prev) {
    if (pool.targetToBox.get(prev) === box) pool.targetToBox.delete(prev);
    pool.resize?.unobserve(prev);
  }
  pool.boxChild.set(box, next);
  if (next) {
    pool.targetToBox.set(next, box);
    pool.resize?.observe(next);
  }
}

function scheduleMeasure(pool: DocPool, box: HTMLElement): void {
  pool.pending.add(box);
  if (pool.scheduled) return;
  pool.scheduled = true;
  queueMicrotask(() => {
    pool.scheduled = false;
    if (pool.pending.size === 0) return;
    const batch = [...pool.pending];
    pool.pending.clear();
    flushMoreBelow(batch);
  });
}

/// A ref for such a box that keeps `MORE_BELOW` and `SCROLLS` current: once each time `content`
/// changes (a streamed response), on each of its scrolls, and when it or what it holds resizes.
export function useMoreBelow<T extends HTMLElement>(content: unknown) {
  const ref = useRef<T>(null);
  useMoreBelowOn(ref, content);
  return ref;
}

/// The same for a box the caller already holds a ref to (a Shell block's output, which its sideways
/// edge and its follow-the-end watch through the same ref).
export function useMoreBelowOn(ref: RefObject<HTMLElement | null>, content: unknown) {
  useLayoutEffect(() => {
    const box = ref.current;
    if (!box) return;
    const pool = getPool(box.ownerDocument);
    const onScroll = () => markScrollEdges(box);
    box.addEventListener("scroll", onScroll, { passive: true });
    pool.targetToBox.set(box, box);
    pool.resize?.observe(box);
    syncObservedChild(pool, box);
    return () => {
      box.removeEventListener("scroll", onScroll);
      pool.pending.delete(box);
      if (pool.targetToBox.get(box) === box) pool.targetToBox.delete(box);
      pool.resize?.unobserve(box);
      const child = pool.boxChild.get(box);
      if (child) {
        if (pool.targetToBox.get(child) === box) pool.targetToBox.delete(child);
        pool.resize?.unobserve(child);
      }
      pool.boxChild.delete(box);
    };
  }, [ref]);

  useLayoutEffect(() => {
    const box = ref.current;
    if (!box) return;
    const pool = getPool(box.ownerDocument);
    syncObservedChild(pool, box);
    scheduleMeasure(pool, box);
  }, [ref, content]);
}
