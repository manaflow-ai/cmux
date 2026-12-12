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
  /** Token whose identity changes whenever `getItemGap` may return different values. */
  itemGapToken?: unknown;
  /** First row index whose trailing gap may have changed since the previous render (defaults to 0). Keeps `GapSizeSync.sync` O(changed suffix) on streamed tokens. */
  itemGapScanStart?: number;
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
  /** Refreshes cached sizes for offscreen rows without applying a second scroll correction. */
  refreshItemSizes: (changes: Iterable<{ index: number; size: number }>) => void;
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

/// Replaces stale offscreen sizes after the browser has already applied its native scroll-anchor
/// correction. Mounted rows remain under ResizeObserver so their drawn size wins over the estimate.
function refreshItemSizesInInstance(
  instance: Virtualizer<HTMLDivElement, Element>,
  changes: Iterable<{ index: number; size: number }>,
  gapSync?: GapSizeSync,
  getItemGap?: (index: number) => number,
): void {
  const prevAdjust = instance.shouldAdjustScrollPositionOnItemSizeChange;
  const prevOnChange = instance.options.onChange;
  const elements = (instance as unknown as { elementsCache?: Map<VirtualItem["key"], Element> }).elementsCache;
  instance.shouldAdjustScrollPositionOnItemSizeChange = () => false;
  // This path runs from TanStackTranscript's layout effect. Keep the refresh notification out of
  // the synchronous lane while the effect is committing, just like remeasureMounted.
  if (prevOnChange) {
    instance.options.onChange = (inst, _sync) => prevOnChange(inst, false);
  }
  try {
    for (const { index, size } of changes) {
      if (!Number.isFinite(size) || index < 0 || index >= instance.options.count) continue;
      const key = instance.options.getItemKey(index);
      if (elements?.get(key)?.isConnected) continue;
      if (instance.itemSizeCache.get(key) !== size) {
        instance.resizeItem(index, size);
      }
      if (gapSync && getItemGap && instance.itemSizeCache.has(key)) {
        gapSync.bakedGaps.set(key, getItemGap(index));
      }
    }
  } finally {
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

/// Hands the scroll element's offset to the virtualizer when it moved since the last scroll event.
/// A wheel step moves `scrollTop` before the browser delivers its scroll event, so a resize batch
/// must anchor from the moved offset when it measures a row above the viewport.
export function readOffsetIn(
  instance: Virtualizer<HTMLDivElement, Element>,
  report: ((offset: number) => void) | null,
): void {
  const el = instance.scrollElement;
  const last = (instance as unknown as { _lastElementOffset?: number })._lastElementOffset;
  if (report && el && last !== undefined && Math.abs(el.scrollTop - last) > 0.5) report(el.scrollTop);
}

const skipResizeAdjustmentDuringScroll = (): false => false;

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
    scanStart = 0,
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
    const start = Math.max(0, Math.min(scanStart, count));
    let changed = false;
    for (let i = start; i < count; i += 1) {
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

  /// Drops only keys evicted from `itemSizeCache`, keeping baked gaps for any cached rows.
  pruneToCache(): void {
    const cache = this.instance?.itemSizeCache;
    if (!cache) return;
    if (cache.size === 0) {
      this.bakedGaps.clear();
      return;
    }
    for (const key of this.bakedGaps.keys()) {
      if (!cache.has(key)) this.bakedGaps.delete(key);
    }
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
  const readOffsetRef = useRef<((offset: number) => void) | null>(null);
  const offsetReadRef = useRef(false);
  const fallbackRectRef = useRef<Rect | undefined>(options.initialRect);
  const onProgrammaticWriteRef = useRef(options.onProgrammaticWrite);
  const getItemGapRef = useRef(options.getItemGap);
  useLayoutEffect(() => {
    fallbackRectRef.current = options.initialRect;
    onProgrammaticWriteRef.current = options.onProgrammaticWrite;
    getItemGapRef.current = options.getItemGap;
  });
  const [gapSync] = useState(() => new GapSizeSync());
  gapSync.sync(
    options.count,
    options.getItemKey,
    options.getItemGap,
    options.itemGapToken,
    options.itemKeyVersion,
    options.itemGapScanStart,
  );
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
  const measureElement = (
    element: Element,
    _entry: ResizeObserverEntry | undefined,
    instance: Virtualizer<HTMLDivElement, Element>,
  ) => {
    if (!offsetReadRef.current) {
      offsetReadRef.current = true;
      queueMicrotask(() => (offsetReadRef.current = false));
      readOffsetIn(instance, readOffsetRef.current);
    }
    const body = options.measureElement(element);
    if (!options.getItemGap) return body;
    const index = instance.indexFromElement(element);
    const gap = index >= 0 && index < instance.options.count ? options.getItemGap(index) : 0;
    if (index >= 0 && index < instance.options.count) {
      gapSync.bakedGaps.set(instance.options.getItemKey(index), gap);
    }
    return body + gap;
  };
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
      const reportOffset = (offset: number, scrolling: boolean) => {
        const adjustment = instance.shouldAdjustScrollPositionOnItemSizeChange;
        if (adjustment === undefined || adjustment === skipResizeAdjustmentDuringScroll) {
          // A growing row must not compete with a wheel gesture. At rest, let TanStack
          // decide which rows are above the viewport and need to move the scroll position.
          instance.shouldAdjustScrollPositionOnItemSizeChange = scrolling
            ? skipResizeAdjustmentDuringScroll
            : undefined;
        }
        cb(offset, scrolling);
      };
      syncOffsetRef.current = (offset: number) => reportOffset(offset, false);
      readOffsetRef.current = (offset: number) => reportOffset(offset, true);
      const cleanup = observeElementOffset(instance, reportOffset);
      return () => {
        syncOffsetRef.current = null;
        readOffsetRef.current = null;
        if (instance.shouldAdjustScrollPositionOnItemSizeChange === skipResizeAdjustmentDuringScroll) {
          instance.shouldAdjustScrollPositionOnItemSizeChange = undefined;
        }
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
      remeasureMountedInInstance(latestRef.current, nodes);
      gapSync.pruneToCache();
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
    refreshItemSizes: (changes) => {
      const instance = latestRef.current;
      readOffsetIn(instance, readOffsetRef.current);
      refreshItemSizesInInstance(instance, changes, gapSync, getItemGapRef.current);
    },
    cancelScroll: () => latestRef.current.cancelScroll(),
    disableEndAnchor: () => {
      const instance = latestRef.current;
      instance.options.scrollEndThreshold = -1;
      instance.options.followOnAppend = false;
    },
    measure: () => {
      latestRef.current.measure();
      gapSync.pruneToCache();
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
