// The bottom edge of a tool output box that scrolls at a fixed height (an MCP call's request and
// response, a tool's Markdown result): `MORE_BELOW` marks it while more of its text lies under that
// edge, and conversation.css fades the edge out, as a cut preview's bottom fades (Leo 2026-10-29:
// "fade is nice ish too on these tool calls"). Scrolled to the end, the mark goes and the last line
// shows whole.
import { useLayoutEffect, useRef, type RefObject } from "react";
import { createSharedResizeBatchObserver, type SharedResizeObserverHandle } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// On a fixed-height output box while text lies under its bottom edge.
export const MORE_BELOW = "data-more-below";

/// On a fixed-height output box while text lies above its top edge.
export const MORE_ABOVE = "data-more-above";

/// Whether `box` has text under its bottom edge (a pixel of slack: zoomed pages and fractional line
/// heights end a scroll a fraction short of the content's height).
export const moreBelow = (box: Element) => box.scrollTop + box.clientHeight < box.scrollHeight - 1;

/// Whether `box` has text scrolled past its top edge (a pixel of slack for fractional scroll positions).
export const moreAbove = (box: Element) => box.scrollTop > 1;

function setMoreEdges(box: HTMLElement, below: boolean, above: boolean): void {
  if (box.hasAttribute(MORE_BELOW) !== below) box.toggleAttribute(MORE_BELOW, below);
  if (box.hasAttribute(MORE_ABOVE) !== above) box.toggleAttribute(MORE_ABOVE, above);
}

const PASSIVE_SCROLL: AddEventListenerOptions = { passive: true };

function flushSingle(box: HTMLElement): void {
  if (box.isConnected) setMoreEdges(box, moreBelow(box), moreAbove(box));
}

/// Two-phase read-then-write pass across `boxes`: reads every box's scroll geometry before mutating
/// any edge attribute so sibling tool cards never force interleaved layouts.
function flushMoreBelow(boxes: Iterable<HTMLElement>): void {
  const elements: HTMLElement[] = [];
  const belows: boolean[] = [];
  const aboves: boolean[] = [];
  for (const box of boxes) {
    if (!box.isConnected) continue;
    elements.push(box);
    belows.push(moreBelow(box));
    aboves.push(moreAbove(box));
  }
  for (let i = 0; i < elements.length; i += 1) setMoreEdges(elements[i]!, belows[i]!, aboves[i]!);
}

type DocPool = {
  doc: Document;
  resize: SharedResizeObserverHandle;
  targetToBox: Map<Element, HTMLElement>;
  boxChild: Map<HTMLElement, Element | null>;
  pending: Set<HTMLElement>;
  deferred: Set<HTMLElement>;
  stopVisibility: (() => void) | null;
  scheduled: boolean;
};

const pools = new WeakMap<Document, DocPool>();

function ensurePoolVisibility(pool: DocPool): void {
  if (pool.stopVisibility) return;
  pool.stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden || pool.deferred.size === 0) return;
    if (pool.deferred.size === 1) {
      const only = pool.deferred.values().next().value!;
      pool.deferred.clear();
      flushSingle(only);
      return;
    }
    const batch = Array.from(pool.deferred);
    pool.deferred.clear();
    flushMoreBelow(batch);
  }, pool.doc);
}

function maybeReleasePoolVisibility(pool: DocPool): void {
  if (pool.targetToBox.size > 0) return;
  pool.stopVisibility?.();
  pool.stopVisibility = null;
}

function getPool(doc: Document): DocPool {
  let pool = pools.get(doc);
  if (pool) return pool;
  const targetToBox = new Map<Element, HTMLElement>();
  const boxChild = new Map<HTMLElement, Element | null>();
  const pending = new Set<HTMLElement>();
  const deferred = new Set<HTMLElement>();
  const resize = createSharedResizeBatchObserver((entries) => {
    const hidden = isPageHidden(doc);
    const batch = hidden ? null : new Set<HTMLElement>();
    for (const entry of entries) {
      const box = targetToBox.get(entry.target);
      if (!box) continue;
      if (hidden) {
        deferred.add(box);
      } else {
        batch?.add(box);
      }
    }
    if (hidden) {
      if (pool && deferred.size > 0) ensurePoolVisibility(pool);
      return;
    }
    if (batch && batch.size > 0) flushMoreBelow(batch);
  });
  pool = { doc, resize, targetToBox, boxChild, pending, deferred, stopVisibility: null, scheduled: false };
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
  if (isPageHidden(pool.doc)) {
    pool.deferred.add(box);
    ensurePoolVisibility(pool);
    return;
  }
  pool.pending.add(box);
  if (pool.scheduled) return;
  pool.scheduled = true;
  queueMicrotask(() => {
    pool.scheduled = false;
    if (pool.pending.size === 0) return;
    if (isPageHidden(pool.doc)) {
      for (const pendingBox of pool.pending) pool.deferred.add(pendingBox);
      pool.pending.clear();
      if (pool.deferred.size > 0) ensurePoolVisibility(pool);
      return;
    }
    if (pool.pending.size === 1) {
      const only = pool.pending.values().next().value!;
      pool.pending.clear();
      flushSingle(only);
      return;
    }
    const batch = Array.from(pool.pending);
    pool.pending.clear();
    flushMoreBelow(batch);
  });
}

/// A ref for such a box that keeps `MORE_BELOW` current: once each time `content` changes (a
/// streamed response), on each of its scrolls, and when it or what it holds resizes. Its listener
/// and observer end when the box unmounts; nothing runs while it sits still.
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
    const doc = box.ownerDocument;
    const pool = getPool(doc);
    const view = doc.defaultView;
    let scrollFrame = 0;
    let pendingScroll = false;
    const onScroll = () => {
      if (isPageHidden(doc)) {
        pendingScroll = true;
        return;
      }
      if (scrollFrame) return;
      if (view?.requestAnimationFrame) {
        scrollFrame = view.requestAnimationFrame(() => {
          scrollFrame = 0;
          if (box.isConnected) setMoreEdges(box, moreBelow(box), moreAbove(box));
        });
      } else {
        setMoreEdges(box, moreBelow(box), moreAbove(box));
      }
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (scrollFrame) {
          view?.cancelAnimationFrame?.(scrollFrame);
          scrollFrame = 0;
          pendingScroll = true;
        }
      } else if (pendingScroll) {
        pendingScroll = false;
        onScroll();
      }
    }, doc);
    box.addEventListener("scroll", onScroll, PASSIVE_SCROLL);
    pool.targetToBox.set(box, box);
    pool.resize?.observe(box);
    syncObservedChild(pool, box);
    return () => {
      stopVisibility();
      if (scrollFrame) {
        view?.cancelAnimationFrame?.(scrollFrame);
        scrollFrame = 0;
      }
      box.removeEventListener("scroll", onScroll);
      pool.pending.delete(box);
      pool.deferred.delete(box);
      if (pool.targetToBox.get(box) === box) pool.targetToBox.delete(box);
      pool.resize?.unobserve(box);
      const child = pool.boxChild.get(box);
      if (child) {
        if (pool.targetToBox.get(child) === box) pool.targetToBox.delete(child);
        pool.resize?.unobserve(child);
      }
      pool.boxChild.delete(box);
      maybeReleasePoolVisibility(pool);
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
