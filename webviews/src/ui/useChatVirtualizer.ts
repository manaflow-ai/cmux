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
  /** Trailing inter-row gap (px) added to each item's body height; tracked separately so cached sizes stay accurate when zero-height dividers (DATE, SINCE_DIVIDER) are inserted, moved, or removed. */
  getItemGap?: (index: number) => number;
  /** Token whose identity changes whenever `getItemGap` may return different values (e.g. layout estimate object). */
  itemGapToken?: unknown;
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

class GapSizeSync {
  instance: Virtualizer<HTMLDivElement, Element> | null = null;
  readonly bakedGaps = new Map<VirtualItem["key"], number>();
  private lastToken: unknown = undefined;
  private lastCount = -1;
  private lastKeyVersion: string | number | undefined = undefined;
  gapVersion = 0;

  sync(
    count: number,
    getItemKey: (index: number) => string | number,
    getItemGap: ((index: number) => number) | undefined,
    token: unknown,
    keyVersion: string | number | undefined,
  ): void {
    const instance = this.instance;
    if (!instance || !getItemGap) return;
    if (this.bakedGaps.size === 0 || instance.itemSizeCache.size === 0) {
      this.lastToken = token;
      this.lastCount = count;
      this.lastKeyVersion = keyVersion;
      return;
    }
    if (
      token !== undefined &&
      token === this.lastToken &&
      count === this.lastCount &&
      keyVersion === this.lastKeyVersion
    ) {
      return;
    }
    this.lastToken = token;
    this.lastCount = count;
    this.lastKeyVersion = keyVersion;
    let changed = false;
    for (let i = 0; i < count; i += 1) {
      const key = getItemKey(i);
      const oldGap = this.bakedGaps.get(key);
      if (oldGap === undefined) continue;
      const oldSize = instance.itemSizeCache.get(key);
      if (oldSize === undefined) {
        this.bakedGaps.delete(key);
        continue;
      }
      const nextGap = getItemGap(i);
      if (nextGap !== oldGap) {
        instance.itemSizeCache.set(key, Math.max(0, oldSize + (nextGap - oldGap)));
        this.bakedGaps.set(key, nextGap);
        changed = true;
      }
    }
    if (changed) this.gapVersion += 1;
  }

  clear(): void {
    this.bakedGaps.clear();
  }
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
  const [gapSync] = useState(() => new GapSizeSync());
  gapSync.sync(options.count, options.getItemKey, options.getItemGap, options.itemGapToken, options.itemKeyVersion);
  const effectiveKeyVersion =
    options.itemKeyVersion === undefined
      ? gapSync.gapVersion === 0
        ? undefined
        : gapSync.gapVersion
      : gapSync.gapVersion === 0
        ? options.itemKeyVersion
        : `${options.itemKeyVersion}:${gapSync.gapVersion}`;
  const [keyHolder] = useState(() => new StableKeyHolder(options.getItemKey, effectiveKeyVersion));
  const getItemKey = keyHolder.resolve(options.getItemKey, effectiveKeyVersion);
  const estimateSize = options.getItemGap
    ? (index: number) => options.estimateSize(index) + options.getItemGap!(index)
    : options.estimateSize;
  const measureElement = options.getItemGap
    ? (element: Element, _entry: ResizeObserverEntry | undefined, instance: Virtualizer<HTMLDivElement, Element>) => {
        const body = options.measureElement(element);
        const index = instance.indexFromElement(element);
        const gap = index >= 0 && index < instance.options.count ? options.getItemGap!(index) : 0;
        if (index >= 0 && index < instance.options.count) {
          gapSync.bakedGaps.set(instance.options.getItemKey(index), gap);
        }
        return body + gap;
      }
    : options.measureElement;
  const virtualizer = useVirtualizer({
    count: options.count,
    getScrollElement: options.getScrollElement,
    estimateSize,
    getItemKey,
    measureElement,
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

  gapSync.instance = virtualizer;

  // Bound `itemSizeCache` to live row keys so long-running chats that shed older records never
  // accumulate unbounded dead string keys in the JS heap.
  useLayoutEffect(() => {
    const cache = virtualizer.itemSizeCache;
    const limit = Math.max(options.count * 2, 1024);
    if (cache.size <= limit && gapSync.bakedGaps.size <= limit) return;
    const live = new Set<VirtualItem["key"]>();
    for (let i = 0; i < options.count; i += 1) {
      live.add(getItemKey(i));
    }
    for (const key of cache.keys()) {
      if (!live.has(key)) cache.delete(key);
    }
    for (const key of gapSync.bakedGaps.keys()) {
      if (!live.has(key)) gapSync.bakedGaps.delete(key);
    }
  }, [virtualizer, gapSync, options.count, getItemKey]);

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
    remeasureMounted: (nodes) => {
      gapSync.clear();
      remeasureMountedInInstance(latestRef.current, nodes);
    },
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
    measure: () => {
      gapSync.clear();
      latestRef.current.measure();
    },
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
