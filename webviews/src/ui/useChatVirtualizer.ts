import { useLayoutEffect, useRef, useState } from "react";
import {
  observeElementOffset,
  observeElementRect,
  useVirtualizer,
  type Rect,
  type ScrollToOptions,
  type VirtualItem,
  type Virtualizer,
} from "@tanstack/react-virtual";
import { writeScrollTop } from "../agent-session/acpmux/conversation/scrollController";
import { motionMode } from "./motion/motionMode";

export type ChatVirtualizerOptions = {
  count: number;
  getScrollElement: () => HTMLDivElement | null;
  estimateSize: (index: number) => number;
  getItemKey: (index: number) => string | number;
  measureElement: (element: Element) => number;
  followOnAppend: boolean | ScrollBehavior;
  scrollEndThreshold: number;
  overscan: number;
  paddingStart: number;
  paddingEnd: number;
  initialOffset?: number | (() => number);
  initialRect?: Rect;
  /** Version tag for `getItemKey`: keeping it unchanged across tail-only streamed tokens avoids full O(N) measurement rebuilds. */
  itemKeyVersion?: string | number;
  onProgrammaticWrite?: (landed: number) => void;
};

export type ChatVirtualizerApi = {
  measureElement: (node: Element | null) => void;
  /** Measures a mounted row now, also while the list scrolls (`measureElement` skips that). */
  remeasureElement: (node: Element) => void;
  /** Clears cached measurements and synchronously re-measures `nodes` without triggering `flushSync` or scroll adjustments. */
  remeasureMounted: (nodes: Iterable<Element>) => void;
  getVirtualItems: () => VirtualItem[];
  getMeasurements: () => VirtualItem[];
  getTotalSize: () => number;
  getCachedSizeCount: () => number;
  getOffsetForIndex: (
    index: number,
    align?: ScrollToOptions["align"],
  ) => readonly [number, "auto" | "start" | "end" | "center"] | undefined;
  scrollToOffset: (toOffset: number, options?: ScrollToOptions) => void;
  scrollToIndex: (index: number, options?: ScrollToOptions) => void;
  scrollToEnd: (options?: { behavior?: ScrollBehavior }) => void;
  syncOffset: (offset: number) => void;
  cancelScroll: () => void;
  /** Synchronously disables end-anchoring before React commits `following = false` so a row resize
   *  (e.g., expanding a disclosure at the bottom) cannot jump `scrollTop` to the new end. */
  disableEndAnchor: () => void;
  measure: () => void;
};

export type ChatVirtualizerHandle = {
  virtualItems: VirtualItem[];
  totalSize: number;
  /** Temporary visual shift held by TanStack Virtual during WebKit wheel gestures (`measurementsCache[i].start - virtualItem.start`). */
  holdOffset: number;
  measurementsCache: VirtualItem[];
  scrollOffset: number | null;
  api: ChatVirtualizerApi;
};

/// Refreshes and returns `measurementsCache` using only public Virtualizer methods.
function freshMeasurements(instance: Virtualizer<HTMLDivElement, Element>): VirtualItem[] {
  // `getVirtualItemForOffset(0)` internally runs `getMeasurements()` first (even when `count === 0`)
  // and performs only a read-only binary search, keeping `measurementsCache` up to date.
  instance.getVirtualItemForOffset(0);
  return instance.measurementsCache;
}

/// Clears `itemSizeCache` and synchronously re-measures `nodes` with scroll adjustments and sync
/// `flushSync` notifications suppressed (safe to invoke from `useLayoutEffect`, including on WebKit).
function remeasureMountedInInstance(instance: Virtualizer<HTMLDivElement, Element>, nodes: Iterable<Element>): void {
  const prevThreshold = instance.options.scrollEndThreshold;
  const prevAdjust = instance.shouldAdjustScrollPositionOnItemSizeChange;
  const prevOnChange = instance.options.onChange;
  instance.options.scrollEndThreshold = -1;
  instance.shouldAdjustScrollPositionOnItemSizeChange = () => false;
  if (prevOnChange) {
    instance.options.onChange = (inst, _sync) => prevOnChange(inst, false);
  }
  try {
    instance.measure();
    for (const node of nodes) {
      if (!node.isConnected) continue;
      const index = instance.indexFromElement(node);
      if (index < 0 || index >= instance.options.count) continue;
      const size = instance.options.measureElement(node, undefined, instance);
      instance.resizeItem(index, size);
    }
    freshMeasurements(instance);
  } finally {
    instance.options.scrollEndThreshold = prevThreshold;
    instance.shouldAdjustScrollPositionOnItemSizeChange = prevAdjust;
    instance.options.onChange = prevOnChange;
  }
}

class StableKeyHolder {
  private version: string | number | undefined;
  private box: { read: (index: number) => string | number };
  private fn: (index: number) => string | number;

  constructor(initialRead: (index: number) => string | number, initialVersion: string | number | undefined) {
    this.box = { read: initialRead };
    this.version = initialVersion;
    const box = this.box;
    this.fn = (index: number) => box.read(index);
  }

  resolve(
    read: (index: number) => string | number,
    version: string | number | undefined,
  ): (index: number) => string | number {
    if (version === undefined) return read;
    if (this.version !== version) {
      // Keep each version's own `{ read }` box so `prevOptions.getItemKey` still reads the previous
      // row keys while `Virtualizer.setOptions()` computes prepend/trim anchors.
      this.version = version;
      const box = { read };
      this.box = box;
      this.fn = (index: number) => box.read(index);
    } else {
      this.box.read = read;
    }
    return this.fn;
  }
}

/// Whether a row's size change moves the scroll offset by the same amount, so the rows in view stay still.
/// virtual-core's default compensates a first measurement whose row starts above the offset, but a re-measurement
/// only while the reader is not scrolling up. Scrolling up a chat of tool calls is when rows above the view re-measure
/// most (a tool body, highlight or fold drawn after the row's first frame), so with the default each one moved every
/// row in view by its delta, against the wheel: the hitch Leo described from Lucas's screen (2026-12-10, "a lot of tool
/// calls in the transcript e.g. from gemini and scrolling up will cause hitches up and down a little bit"). Here a
/// re-measured row wholly above the offset is compensated in every direction. The write goes through the library's
/// own adjustment, which WebKit wheels and iOS gestures already hold as an offset until a write is safe, so momentum
/// is not interrupted. A row that spans the top edge is left to the default rule: its growth is below the anchor.
export function adjustsScrollOnResize(
  item: Pick<VirtualItem, "key" | "start" | "size">,
  scrollOffset: number,
  firstMeasure: boolean,
): boolean {
  return firstMeasure ? item.start < scrollOffset : item.start + item.size <= scrollOffset;
}

export function resizeMovesScroll(
  item: VirtualItem,
  _delta: number,
  instance: Virtualizer<HTMLDivElement, Element>,
): boolean {
  return adjustsScrollOnResize(item, instance.getScrollOffset(), !instance.itemSizeCache.has(item.key));
}

/**
 * Thin wrapper around `@tanstack/react-virtual` chat end-anchored mode (`anchorTo: "end"`).
 * Lives under `src/ui/` alongside `VirtualList.tsx` so React Compiler can optimize transcript
 * consumers without bailing on TanStack Virtual's mutable instance methods.
 *
 * `api` has a stable identity across renders so effects and event listeners in consumers do not
 * tear down on every scroll frame or streamed token.
 */
export function useChatVirtualizer(options: ChatVirtualizerOptions): ChatVirtualizerHandle {
  const syncOffsetRef = useRef<((offset: number) => void) | null>(null);
  const fallbackRectRef = useRef<Rect | undefined>(options.initialRect);
  const onProgrammaticWriteRef = useRef(options.onProgrammaticWrite);
  useLayoutEffect(() => {
    fallbackRectRef.current = options.initialRect;
    onProgrammaticWriteRef.current = options.onProgrammaticWrite;
  });
  const [keyHolder] = useState(() => new StableKeyHolder(options.getItemKey, options.itemKeyVersion));
  const getItemKey = keyHolder.resolve(options.getItemKey, options.itemKeyVersion);
  const virtualizer = useVirtualizer({
    count: options.count,
    getScrollElement: options.getScrollElement,
    estimateSize: options.estimateSize,
    getItemKey,
    measureElement: options.measureElement,
    anchorTo: "end",
    followOnAppend: options.followOnAppend,
    scrollEndThreshold: options.scrollEndThreshold,
    overscan: options.overscan,
    paddingStart: options.paddingStart,
    paddingEnd: options.paddingEnd,
    ...(options.initialOffset !== undefined ? { initialOffset: options.initialOffset } : {}),
    ...(options.initialRect !== undefined ? { initialRect: options.initialRect } : {}),
    observeElementRect: (instance, cb) =>
      observeElementRect(instance, (rect) => {
        if (rect.height > 0) {
          cb(rect);
        } else if (fallbackRectRef.current && fallbackRectRef.current.height > 0) {
          cb(fallbackRectRef.current);
        } else {
          cb(rect);
        }
      }),
    observeElementOffset: (instance, cb) => {
      syncOffsetRef.current = (offset: number) => cb(offset, false);
      const cleanup = observeElementOffset(instance, cb);
      return () => {
        syncOffsetRef.current = null;
        cleanup?.();
      };
    },
    scrollToFn: (offset, { adjustments = 0, behavior }, instance) => {
      const el = instance.scrollElement;
      if (!el) return;
      const target = Math.max(0, offset + adjustments);
      if (behavior === "smooth" && typeof el.scrollTo === "function" && motionMode(el.ownerDocument, el) === "full") {
        el.scrollTo({ top: target, behavior: "smooth" });
      } else {
        writeScrollTop(el, target, "anchor");
        onProgrammaticWriteRef.current?.(el.scrollTop);
      }
    },
  });

  // virtual-core reads the size-change rule from the instance, not from its options. `remeasureMounted` swaps it
  // out and back while it runs.
  useLayoutEffect(() => {
    virtualizer.shouldAdjustScrollPositionOnItemSizeChange = resizeMovesScroll;
  }, [virtualizer]);

  // Bound `itemSizeCache` to live row keys so long-running chats that shed older records never
  // accumulate unbounded dead string keys in the JS heap.
  useLayoutEffect(() => {
    const cache = virtualizer.itemSizeCache;
    const limit = Math.max(options.count * 2, 1024);
    if (cache.size <= limit) return;
    const live = new Set<VirtualItem["key"]>();
    for (let i = 0; i < options.count; i += 1) {
      live.add(getItemKey(i));
    }
    for (const key of cache.keys()) {
      if (!live.has(key)) cache.delete(key);
    }
  }, [virtualizer, options.count, getItemKey]);

  const latestRef = useRef(virtualizer);
  useLayoutEffect(() => {
    latestRef.current = virtualizer;
  });

  const [api] = useState<ChatVirtualizerApi>(() => ({
    measureElement: (node) => latestRef.current.measureElement(node),
    remeasureElement: (node) => {
      const instance = latestRef.current;
      // Registers and observes the node, and resizes it unless the person is scrolling.
      instance.measureElement(node);
      // That skipped resize: a cleared size with a box that does not change gets no ResizeObserver
      // entry after it, so the row kept its estimate. During a scroll command it resized already.
      if (!instance.isScrolling || !node.isConnected) return;
      const index = instance.indexFromElement(node);
      if (index < 0 || index >= instance.options.count) return;
      const size = instance.options.measureElement(node, undefined, instance);
      if (instance.itemSizeCache.get(instance.options.getItemKey(index)) !== size) instance.resizeItem(index, size);
    },
    remeasureMounted: (nodes) => remeasureMountedInInstance(latestRef.current, nodes),
    getVirtualItems: () => latestRef.current.getVirtualItems(),
    getMeasurements: () => freshMeasurements(latestRef.current),
    getTotalSize: () => latestRef.current.getTotalSize(),
    getCachedSizeCount: () => latestRef.current.itemSizeCache.size,
    getOffsetForIndex: (index, align) => latestRef.current.getOffsetForIndex(index, align),
    scrollToOffset: (toOffset, opts) => latestRef.current.scrollToOffset(toOffset, opts),
    scrollToIndex: (index, opts) => latestRef.current.scrollToIndex(index, opts),
    scrollToEnd: (opts) => latestRef.current.scrollToEnd(opts),
    syncOffset: (offset) => syncOffsetRef.current?.(offset),
    cancelScroll: () => latestRef.current.cancelScroll(),
    disableEndAnchor: () => {
      const instance = latestRef.current;
      instance.options.scrollEndThreshold = -1;
      instance.options.followOnAppend = false;
    },
    measure: () => latestRef.current.measure(),
  }));

  const virtualItems = virtualizer.getVirtualItems();
  const measurementsCache = virtualizer.measurementsCache;
  const first = virtualItems[0];
  const holdOffset = first ? (measurementsCache[first.index]?.start ?? first.start) - first.start : 0;

  return {
    virtualItems,
    totalSize: virtualizer.getTotalSize(),
    holdOffset,
    measurementsCache,
    scrollOffset: virtualizer.scrollOffset,
    api,
  };
}
