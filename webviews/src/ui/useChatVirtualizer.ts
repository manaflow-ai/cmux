import { flushSync } from "react-dom";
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
  /** Returns the row's laid-out body height in px, or `undefined` when undisplayed/unmeasured so `itemSizeCache` is never poisoned with a fallback estimate. */
  measureElement: (element: Element, entry?: ResizeObserverEntry) => number | undefined;
  /** Optional freshness predicate for `!entry` ref-attach cache hits; returning `false` forces a live DOM measurement even when `itemSizeCache` holds a prior entry. */
  isCachedSizeFresh?: (index: number) => boolean;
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
  onProgrammaticWrite?: (landed: number, delta?: number) => void;
};

export type ItemEstimateInvalidation = {
  readonly index: number;
  /** Evict any stale prior DOM size in `itemSizeCache` (true when row body estimate changed offscreen). */
  readonly evict?: boolean;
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
  hasCachedSize: (index: number) => boolean;
  getOffsetForIndex: (
    index: number,
    align?: ScrollToOptions["align"],
  ) => readonly [number, "auto" | "start" | "end" | "center"] | undefined;
  scrollToOffset: (toOffset: number, options?: ScrollToOptions) => void;
  scrollToIndex: (index: number, options?: ScrollToOptions) => void;
  scrollToEnd: (options?: { behavior?: ScrollBehavior }) => void;
  syncOffset: (offset: number) => void;
  /** Refreshes cached DOM-measured sizes for offscreen rows without applying a second scroll correction. */
  refreshItemSizes: (changes: Iterable<{ index: number; size: number }>) => void;
  /** Rebuilds offscreen layout positions from updated JS estimates without seeding estimates into
   *  `itemSizeCache`, optionally evicting stale prior DOM measurements when content changed offscreen. */
  invalidateItemEstimates: (changes: Iterable<ItemEstimateInvalidation>) => void;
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
  getItemGap: ((index: number) => number) | undefined,
  gapHolder: GapSyncHolder,
  beforeResize?: () => void,
): void {
  const elements = (instance as unknown as { elementsCache?: Map<VirtualItem["key"], Element> }).elementsCache;
  let pending: Array<{ index: number; key: VirtualItem["key"]; size: number }> | undefined;
  for (const { index, size } of changes) {
    if (!Number.isFinite(size) || index < 0 || index >= instance.options.count) continue;
    const key = instance.options.getItemKey(index);
    if (elements?.get(key)?.isConnected) continue;
    if (instance.itemSizeCache.get(key) !== size) {
      (pending ??= []).push({ index, key, size });
    }
  }
  if (!pending) return;
  beforeResize?.();
  const prevAdjust = instance.shouldAdjustScrollPositionOnItemSizeChange;
  const prevOnChange = instance.options.onChange;
  instance.shouldAdjustScrollPositionOnItemSizeChange = () => false;
  // This path runs from TanStackTranscript's layout effect. Keep the refresh notification out of
  // the synchronous lane while the effect is committing, just like remeasureMounted.
  if (prevOnChange) {
    instance.options.onChange = (inst, _sync) => prevOnChange(inst, false);
  }
  try {
    for (const { index, key, size } of pending) {
      if (getItemGap) gapHolder.noteMeasured(key, getItemGap(index));
      instance.resizeItem(index, size);
    }
  } finally {
    instance.shouldAdjustScrollPositionOnItemSizeChange = prevAdjust;
    instance.options.onChange = prevOnChange;
  }
}

/// Rebuilds offscreen virtualizer positions from updated JS estimates (e.g. cold-open `roughAbove`
/// refinement or offscreen tool-call recalculations) WITHOUT writing unmeasured estimates into
/// `itemSizeCache`. Seeding estimates into `itemSizeCache` makes `!itemSizeCache.has(key)` false,
/// defeating first-time above-fold scroll compensation during trackpad scroll. When `evict` is true
/// (the row's own body estimate changed while offscreen), any stale prior DOM size is deleted so
/// the row's next mount is compensated as a fresh first measurement.
function invalidateItemEstimatesInInstance(
  instance: Virtualizer<HTMLDivElement, Element>,
  changes: Iterable<ItemEstimateInvalidation>,
  gapHolder: GapSyncHolder,
): void {
  const elements = (instance as unknown as { elementsCache?: Map<VirtualItem["key"], Element> }).elementsCache;
  let minIndex = Number.POSITIVE_INFINITY;
  let touched = false;
  for (const { index, evict } of changes) {
    if (index < 0 || index >= instance.options.count) continue;
    const key = instance.options.getItemKey(index);
    if (elements?.get(key)?.isConnected) continue;
    if (evict && instance.itemSizeCache.delete(key)) {
      gapHolder.deleteKey(key);
    }
    if (!instance.itemSizeCache.has(key)) {
      if (index < minIndex) minIndex = index;
      touched = true;
    }
  }
  if (!touched) return;
  const internal = instance as unknown as {
    pendingMin: number | null;
    itemSizeCacheVersion: number;
    _singleLaneMeasurements: { flat: Float64Array; items: Array<VirtualItem["key"]> } | null;
    notify: (sync: boolean) => void;
  };
  const single = internal._singleLaneMeasurements;
  const canReusePrefix =
    instance.options.lanes === 1 &&
    single !== null &&
    single !== undefined &&
    single.items.length === instance.options.count &&
    single.items.length >= minIndex &&
    single.flat.length >= minIndex * 2 &&
    instance.measurementsCache.length >= minIndex;
  const nextMin = canReusePrefix ? minIndex : 0;
  internal.pendingMin =
    internal.pendingMin === null || internal.pendingMin === undefined
      ? nextMin
      : Math.min(internal.pendingMin, nextMin);
  internal.itemSizeCacheVersion += 1;
  // Synchronously materialize updated measurements so downstream commit layout effects
  // (anchor compensation, tail/stack trackers) read fresh offsets without moving scrollTop.
  freshMeasurements(instance);
  const prevOnChange = instance.options.onChange;
  if (prevOnChange) {
    instance.options.onChange = (inst, _sync) => prevOnChange(inst, false);
  }
  try {
    internal.notify(false);
  } finally {
    instance.options.onChange = prevOnChange;
  }
}

/// Keeps the inter-row gap baked into each cached `itemSizeCache` entry synchronized BEFORE
/// `Virtualizer.setOptions()` computes `anchorTo: "end"` scroll adjustments.
///
/// Why before `setOptions()` (not in `useLayoutEffect`): when a zero-height divider (DATE or
/// SINCE_DIVIDER) is inserted or removed between two turns, the preceding row's trailing gap moves
/// onto the divider. If `itemSizeCache` still holds the preceding row's old gap when `setOptions()`
/// runs, `newMeasurements` sees a double gap (+32 px) on insert or a collapsed gap (-32 px) on
/// remove, writes a bogus `anchorDelta` to `scrollTop`, and leaves the transcript shifted even after
/// a post-commit layout effect fixes the size cache.
///
/// Updating `itemSizeCache` entries without bumping `itemSizeCacheVersion` preserves the memoized
/// `prevOptions` measurements hit inside `setOptions()`, while ensuring `newMeasurements` reads the
/// exact new `body + nextGap` sizes so `anchorDelta === 0` on the very first render pass.
class GapSyncHolder {
  private instance: Virtualizer<HTMLDivElement, Element> | null = null;
  private readonly bakedGaps = new Map<VirtualItem["key"], number>();
  private initialized = false;
  private lastToken: unknown = undefined;
  private lastCount = -1;
  private lastKeyVersion: string | number | undefined = undefined;

  attach(instance: Virtualizer<HTMLDivElement, Element>): void {
    this.instance = instance;
  }

  noteMeasured(key: VirtualItem["key"], gap: number): void {
    this.bakedGaps.set(key, gap);
  }

  syncBeforeOptions(
    count: number,
    getItemKey: (index: number) => string | number,
    getItemGap: ((index: number) => number) | undefined,
    token: unknown,
    keyVersion: string | number | undefined,
  ): boolean {
    if (!getItemGap) return false;
    const shouldScan =
      this.initialized && (this.lastToken !== token || this.lastCount !== count || this.lastKeyVersion !== keyVersion);
    this.initialized = true;
    this.lastToken = token;
    this.lastCount = count;
    this.lastKeyVersion = keyVersion;
    const instance = this.instance;
    if (!shouldScan || !instance || this.bakedGaps.size === 0) return false;
    let changed = false;
    const cache = instance.itemSizeCache;
    for (let index = 0; index < count; index += 1) {
      const key = getItemKey(index);
      const oldGap = this.bakedGaps.get(key);
      if (oldGap === undefined) continue;
      const oldSize = cache.get(key);
      if (oldSize === undefined) {
        this.bakedGaps.delete(key);
        continue;
      }
      const nextGap = getItemGap(index);
      if (nextGap === oldGap) continue;
      this.bakedGaps.set(key, nextGap);
      cache.set(key, Math.max(0, oldSize + (nextGap - oldGap)));
      changed = true;
    }
    return changed;
  }

  deleteKey(key: VirtualItem["key"]): void {
    this.bakedGaps.delete(key);
  }

  prune(live: ReadonlySet<VirtualItem["key"]>): void {
    for (const key of this.bakedGaps.keys()) {
      if (!live.has(key)) this.bakedGaps.delete(key);
    }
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
    forceNewIdentity = false,
  ): (index: number) => string | number {
    if (version === undefined) {
      if (!forceNewIdentity) return read;
      const box = { read };
      this.box = box;
      this.fn = (index: number) => box.read(index);
      return this.fn;
    }
    if (this.version !== version || forceNewIdentity) {
      // Keep each version's own `{ read }` box so `prevOptions.getItemKey` still reads the previous
      // row keys while `Virtualizer.setOptions()` computes prepend/trim anchors. A fresh identity on
      // `forceNewIdentity` also invalidates `getMeasurementOptions()` when a cached item's gap changed
      // in place without changing count or edge keys.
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

/// Whether a row's size change moves the scroll offset by the same amount, compensating a re-measured row wholly above
/// the offset in every direction (virtual-core's default skips that while the reader scrolls up). Only the scroll-up
/// bench runs it (`__cmuxResizeRule = "anchor"`): the probe saw no re-measure above the view while scrolling up an
/// agy-shaped chat (0 to 1 per run), and 6 paired runs gave the same reversal and stall frames with it as without, so
/// the app keeps virtual-core's own rule. Kept for the A/B the bench reruns.
export function adjustsScrollOnResize(
  item: Pick<VirtualItem, "key" | "start" | "size">,
  scrollOffset: number,
  firstMeasure: boolean,
): boolean {
  return firstMeasure ? item.start < scrollOffset : item.start + item.size <= scrollOffset;
}

/// The scroll-up bench's resize probe: with `globalThis.__cmuxResizeTrace` set to an array before the list mounts, each
/// size change pushes what the row was (first measure or a re-measure, where it sat against the offset), the scroll
/// direction, and whether the offset moved with it. The rule is virtual-core's own, or `adjustsScrollOnResize` under
/// `__cmuxResizeRule = "anchor"`. Never installed in the app: a custom rule turns off virtual-core's batched resize path
/// (`canShiftFromPendingResizes`).
export type ResizeTraceEntry = {
  at: number;
  index: number;
  first: boolean;
  start: number;
  size: number;
  delta: number;
  offset: number;
  view: number;
  backward: boolean;
  adjusted: boolean;
};
type ResizeProbe = { __cmuxResizeTrace?: ResizeTraceEntry[]; __cmuxResizeRule?: "anchor" };

export function resizeMovesScroll(
  item: VirtualItem,
  delta: number,
  instance: Virtualizer<HTMLDivElement, Element>,
): boolean {
  const offset = instance.scrollOffset ?? 0;
  const first = !instance.itemSizeCache.has(item.key);
  const probe = globalThis as ResizeProbe;
  const adjusted =
    probe.__cmuxResizeRule === "anchor"
      ? adjustsScrollOnResize(item, offset, first)
      : first
        ? item.start < offset
        : item.start + item.size <= offset && instance.scrollDirection !== "backward";
  const trace = probe.__cmuxResizeTrace;
  if (trace && trace.length < 50_000)
    trace.push({
      at: performance.now(),
      index: item.index,
      first,
      start: item.start,
      size: item.size,
      delta,
      offset,
      view: instance.scrollRect?.height ?? 0,
      backward: instance.scrollDirection === "backward",
      adjusted,
    });
  return adjusted;
}

/// Hands the scroll element's offset to the virtualizer (`report`, its offset observer's callback) when it moved since
/// the last scroll event, so a size correction in this frame starts from where the reader is now: a wheel step moves
/// `scrollTop` at once, and its scroll event comes only in the next frame, after this frame's ResizeObserver batch.
export function readOffsetIn(
  instance: Virtualizer<HTMLDivElement, Element>,
  report: ((offset: number) => void) | null,
): void {
  const el = instance.scrollElement;
  const last =
    (instance as unknown as { _lastElementOffset?: number | null })._lastElementOffset ?? instance.scrollOffset;
  if (report && el && last != null && Math.abs(el.scrollTop - last) > 0.5) report(el.scrollTop);
}

/// During active scroll, still compensate first-time measurements (`!itemSizeCache.has(key)`)
/// of newly-mounted rows whose top sits above the viewport (`item.start < scrollOffset`) so
/// estimate->actual height deltas on tool calls / thoughts never skip visible rows under the
/// reader's trackpad. Already-measured rows re-measuring during scroll stay suppressed so live
/// growth never fights an active scroll gesture.
const adjustFirstMeasureDuringScroll = (
  item: VirtualItem,
  _delta: number,
  instance: Virtualizer<HTMLDivElement, Element>,
): boolean => !instance.itemSizeCache.has(item.key) && item.start < (instance.scrollOffset ?? 0);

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
  // True only after user scroll-initiating input (`wheel`/`touch`/`pointerdown`/`keydown`) until
  // the browser delivers its `scroll` event or `readOffsetIn` consumes it, so streaming chunks
  // with no user scroll never force synchronous `el.scrollTop` reads.
  const scrollInputPendingRef = useRef(false);
  const pointerHeldRef = useRef(false);
  // One offset read per ResizeObserver batch (`measureElement` below), cleared after the batch's task.
  const offsetReadRef = useRef(false);
  const batchReadOffsetRef = useRef(false);
  const visibleSizeChange = useRef(false);
  const lastHoldOffsetRef = useRef(0);
  const inCommitRef = useRef(false);
  const inExplicitMeasureRef = useRef(false);
  const [, updatePlacement] = useState(0);
  const fallbackRectRef = useRef<Rect | undefined>(options.initialRect);
  const onProgrammaticWriteRef = useRef(options.onProgrammaticWrite);
  const getItemGapRef = useRef(options.getItemGap);
  useLayoutEffect(() => {
    fallbackRectRef.current = options.initialRect;
    onProgrammaticWriteRef.current = options.onProgrammaticWrite;
    getItemGapRef.current = options.getItemGap;
  });
  const [gapHolder] = useState(() => new GapSyncHolder());
  const gapsChanged = gapHolder.syncBeforeOptions(
    options.count,
    options.getItemKey,
    options.getItemGap,
    options.itemGapToken,
    options.itemKeyVersion,
  );
  const [keyHolder] = useState(() => new StableKeyHolder(options.getItemKey, options.itemKeyVersion));
  const getItemKey = keyHolder.resolve(options.getItemKey, options.itemKeyVersion, gapsChanged);
  const estimateSize = options.getItemGap
    ? (index: number) => options.estimateSize(index) + options.getItemGap!(index)
    : options.estimateSize;
  const currentUnchangedSize = (index: number, instance: Virtualizer<HTMLDivElement, Element>): number => {
    if (index >= 0 && index < instance.options.count) {
      const key = instance.options.getItemKey(index);
      const cached = instance.itemSizeCache.get(key);
      if (cached !== undefined) return cached;
      return estimateSize(index);
    }
    return 0;
  };
  const measureElement = options.getItemGap
    ? (element: Element, entry: ResizeObserverEntry | undefined, instance: Virtualizer<HTMLDivElement, Element>) => {
        const index = instance.indexFromElement(element);
        const inRange = index >= 0 && index < instance.options.count;
        if (!entry && !inExplicitMeasureRef.current && inRange) {
          const cached = instance.itemSizeCache.get(instance.options.getItemKey(index));
          if (cached !== undefined && (!options.isCachedSizeFresh || options.isCachedSizeFresh(index))) {
            return cached;
          }
        }
        const body = options.measureElement(element, entry);
        if (body === undefined) return currentUnchangedSize(index, instance);
        const gap = inRange ? options.getItemGap!(index) : 0;
        if (inRange) {
          gapHolder.noteMeasured(instance.options.getItemKey(index), gap);
        }
        return body + gap;
      }
    : (element: Element, entry: ResizeObserverEntry | undefined, instance: Virtualizer<HTMLDivElement, Element>) => {
        const index = instance.indexFromElement(element);
        const inRange = index >= 0 && index < instance.options.count;
        if (!entry && !inExplicitMeasureRef.current && inRange) {
          const cached = instance.itemSizeCache.get(instance.options.getItemKey(index));
          if (cached !== undefined && (!options.isCachedSizeFresh || options.isCachedSizeFresh(index))) {
            return cached;
          }
        }
        const body = options.measureElement(element, entry);
        return body === undefined ? currentUnchangedSize(index, instance) : body;
      };
  const virtualizer = useVirtualizer({
    count: options.count,
    getScrollElement: options.getScrollElement,
    estimateSize,
    getItemKey,
    // A size change above the offset is corrected by writing `scrollOffset + delta`, and `scrollOffset` is what the last
    // scroll event said. A wheel step moves `scrollTop` at once but its scroll event comes in the next frame, after
    // this frame's ResizeObserver batch, so a row first measured in the frame the wheel moved was corrected from the
    // offset before the step: the write undid the step and the rows in view held still for that frame (the scroll-up
    // bench's probe, 2026-12-10: `writes anchor: 300` for a 228 px row and a 72 px wheel; one wheel frame in five at
    // 520 px). Before the batch's first measurement the element's offset is read in, as its scroll event would.
    measureElement: (element, entry, instance) => {
      if (entry) {
        if (!offsetReadRef.current) {
          offsetReadRef.current = true;
          queueMicrotask(() => {
            offsetReadRef.current = false;
            batchReadOffsetRef.current = false;
            visibleSizeChange.current = false;
          });
        }
        if (!batchReadOffsetRef.current) {
          let needsMomentumRead = false;
          if (instance.isScrolling) {
            const index = instance.indexFromElement(element);
            needsMomentumRead =
              index >= 0 &&
              index < instance.options.count &&
              !instance.itemSizeCache.has(instance.options.getItemKey(index));
          }
          if (scrollInputPendingRef.current || pointerHeldRef.current || needsMomentumRead) {
            batchReadOffsetRef.current = true;
            scrollInputPendingRef.current = false;
            readOffsetIn(instance, readOffsetRef.current);
          }
        }
      }
      const size = measureElement(element, entry, instance);
      if (entry && !visibleSizeChange.current && instance.range) {
        const index = instance.indexFromElement(element);
        // Trigger a synchronous placement render for any visible item whose size changed, OR any
        // overscan item above `range.startIndex` whose old or new bottom crosses into the visible
        // viewport (e.g. a tall row estimated at 32px that actually spans 950px down into view).
        if (index >= 0 && index <= instance.range.endIndex) {
          const item = instance.measurementsCache[index];
          if (item) {
            const cachedSize = instance.itemSizeCache.get(item.key) ?? item.size;
            const reachesView =
              index >= instance.range.startIndex ||
              item.start + Math.max(size, cachedSize) > (instance.scrollOffset ?? 0);
            if (reachesView && Math.abs(size - cachedSize) > 0.01) visibleSizeChange.current = true;
          }
        }
      }
      return size;
    },
    // TanStack notifies once after measuring the whole batch. Without a scroll correction
    // React can defer its render past paint while the next line still sits inside the reply.
    // Supply the callback on every render, including renders that suspend before commit.
    onChange: (instance, sync) => {
      const items = instance.getVirtualItems();
      const firstItem = items[0];
      const nextHold = firstItem
        ? (instance.measurementsCache[firstItem.index]?.start ?? firstItem.start) - firstItem.start
        : 0;
      // When @tanstack/virtual-core._flushHoldIfReady(false) clears a non-zero holdOffset before
      // writing `scrollTop += holdOffset`, synchronously commit the un-shifted DOM row positions
      // in the same frame so the viewport never flashes blank for a frame.
      const holdReleased = lastHoldOffsetRef.current !== 0 && nextHold === 0 && !inCommitRef.current;
      if (holdReleased) lastHoldOffsetRef.current = 0;
      if (!visibleSizeChange.current && !holdReleased) return;
      visibleSizeChange.current = false;
      if (!sync) flushSync(() => updatePlacement((revision) => revision + 1));
    },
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
        if (adjustment === undefined || adjustment === adjustFirstMeasureDuringScroll) {
          // A growing row must not compete with a wheel gesture. At rest, let TanStack
          // decide which rows are above the viewport and need to move the scroll position.
          instance.shouldAdjustScrollPositionOnItemSizeChange = scrolling ? adjustFirstMeasureDuringScroll : undefined;
        }
        cb(offset, scrolling);
      };
      syncOffsetRef.current = (offset: number) => reportOffset(offset, false);
      readOffsetRef.current = (offset: number) => reportOffset(offset, true);
      const el = instance.scrollElement;
      const win = el?.ownerDocument?.defaultView ?? null;
      const onScrollInput = () => {
        scrollInputPendingRef.current = true;
      };
      const onPointerDown = () => {
        scrollInputPendingRef.current = true;
        pointerHeldRef.current = true;
      };
      const onPointerMove = (event: Event) => {
        // A native scrollbar drag can release outside the window without firing `pointerup`;
        // clear `pointerHeldRef` on the first `pointermove` reporting `buttons === 0`.
        if (pointerHeldRef.current && (event as PointerEvent).buttons === 0) {
          pointerHeldRef.current = false;
        }
      };
      const onPointerEnd = () => {
        pointerHeldRef.current = false;
      };
      const onNativeScroll = (offset: number, scrolling: boolean) => {
        const hadScrollInput = scrollInputPendingRef.current || pointerHeldRef.current;
        scrollInputPendingRef.current = false;
        if (scrolling && !hadScrollInput && !instance.isScrolling) {
          const state = instance as unknown as {
            _lastElementOffset?: number;
            pendingWrite?: { target: number; smooth?: boolean } | null;
            scrollState?: unknown;
          };
          if (state.scrollState === null) {
            if (
              state.pendingWrite === null &&
              state._lastElementOffset !== undefined &&
              Math.abs(offset - state._lastElementOffset) <= 0.5
            ) {
              return;
            }
            if (
              state.pendingWrite &&
              !state.pendingWrite.smooth &&
              Math.abs(offset - state.pendingWrite.target) <= 1.5
            ) {
              reportOffset(offset, false);
              return;
            }
          }
        }
        reportOffset(offset, scrolling);
      };
      const capturePassive = { capture: true, passive: true } as const;
      const passive = { passive: true } as const;
      if (el && typeof el.addEventListener === "function") {
        el.addEventListener("wheel", onScrollInput, capturePassive);
        el.addEventListener("touchstart", onScrollInput, capturePassive);
        el.addEventListener("touchmove", onScrollInput, capturePassive);
        el.addEventListener("touchend", onScrollInput, capturePassive);
        el.addEventListener("keydown", onScrollInput, capturePassive);
        el.addEventListener("pointerdown", onPointerDown, capturePassive);
        win?.addEventListener("pointermove", onPointerMove, passive);
        win?.addEventListener("pointerup", onPointerEnd, passive);
        win?.addEventListener("pointercancel", onPointerEnd, passive);
        win?.addEventListener("lostpointercapture", onPointerEnd, passive);
        win?.addEventListener("blur", onPointerEnd, passive);
      }
      const cleanup = observeElementOffset(instance, onNativeScroll);
      return () => {
        syncOffsetRef.current = null;
        readOffsetRef.current = null;
        scrollInputPendingRef.current = false;
        pointerHeldRef.current = false;
        if (el && typeof el.removeEventListener === "function") {
          el.removeEventListener("wheel", onScrollInput, true);
          el.removeEventListener("touchstart", onScrollInput, true);
          el.removeEventListener("touchmove", onScrollInput, true);
          el.removeEventListener("touchend", onScrollInput, true);
          el.removeEventListener("keydown", onScrollInput, true);
          el.removeEventListener("pointerdown", onPointerDown, true);
          win?.removeEventListener("pointermove", onPointerMove);
          win?.removeEventListener("pointerup", onPointerEnd);
          win?.removeEventListener("pointercancel", onPointerEnd);
          win?.removeEventListener("lostpointercapture", onPointerEnd);
          win?.removeEventListener("blur", onPointerEnd);
        }
        if (instance.shouldAdjustScrollPositionOnItemSizeChange === adjustFirstMeasureDuringScroll) {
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
        const before = el.scrollTop;
        writeScrollTop(el, target, "anchor");
        const landed = el.scrollTop;
        onProgrammaticWriteRef.current?.(landed, landed - before);
      }
    },
  });

  // The scroll-up bench's probe (`resizeMovesScroll`): virtual-core reads the size-change rule from the instance, not
  // from its options. `remeasureMounted` swaps it out and back while it runs. The app installs none.
  useLayoutEffect(() => {
    if ((globalThis as ResizeProbe).__cmuxResizeTrace)
      virtualizer.shouldAdjustScrollPositionOnItemSizeChange = resizeMovesScroll;
  }, [virtualizer]);

  useLayoutEffect(() => {
    gapHolder.attach(virtualizer);
  }, [gapHolder, virtualizer]);

  // Bound `itemSizeCache` to live row keys so long-running chats that shed older records never
  // accumulate unbounded dead string keys in the JS heap, and evict keys removed within the same
  // session (e.g. collapsing "Working for" / "Worked for" whose inner disclosures were forgotten)
  // while keeping other sessions' entries intact for warm session switches.
  const prevKeysRef = useRef<Set<VirtualItem["key"]> | undefined>(undefined);
  const prevEdgesRef = useRef<{
    count: number;
    first: VirtualItem["key"] | undefined;
    last: VirtualItem["key"] | undefined;
  }>({
    count: 0,
    first: undefined,
    last: undefined,
  });
  useLayoutEffect(() => {
    const cache = virtualizer.itemSizeCache;
    const prev = prevKeysRef.current;
    const prevEdges = prevEdgesRef.current;
    const count = options.count;
    const firstKey = count > 0 ? getItemKey(0) : undefined;
    const lastKey = count > 0 ? getItemKey(count - 1) : undefined;
    // Fast-path O(delta): pure tail append or pure older-page prepend keeps every prior key live,
    // avoiding O(N) Set allocations and full-key diffs on every streamed row or history page.
    let live: Set<VirtualItem["key"]> | undefined;
    if (prev && prevEdges.count > 0 && count >= prevEdges.count) {
      if (count === prevEdges.count && firstKey === prevEdges.first && lastKey === prevEdges.last) {
        // Count and edge keys unchanged; check if all keys still belong to `prev` only when needed.
        // Note: `getItemKey` identity only changes on structural edits (`itemKeyVersion`), so fall
        // through when `count === prevEdges.count` to evict any in-place replaced key.
      } else if (
        count > prevEdges.count &&
        firstKey === prevEdges.first &&
        getItemKey(prevEdges.count - 1) === prevEdges.last
      ) {
        for (let i = prevEdges.count; i < count; i += 1) prev.add(getItemKey(i));
        live = prev;
      } else if (
        count > prevEdges.count &&
        lastKey === prevEdges.last &&
        getItemKey(count - prevEdges.count) === prevEdges.first
      ) {
        const added = count - prevEdges.count;
        for (let i = 0; i < added; i += 1) prev.add(getItemKey(i));
        live = prev;
      }
    }
    if (!live) {
      live = new Set<VirtualItem["key"]>();
      for (let i = 0; i < count; i += 1) {
        live.add(getItemKey(i));
      }
      if (prev && prev.size > 0 && live.size > 0) {
        let shared = false;
        for (const key of live) {
          if (prev.has(key)) {
            shared = true;
            break;
          }
        }
        if (shared) {
          for (const key of prev) {
            if (!live.has(key)) {
              cache.delete(key);
              gapHolder.deleteKey(key);
            }
          }
        }
      }
      prevKeysRef.current = live;
    }
    prevEdgesRef.current = { count, first: firstKey, last: lastKey };
    const limit = Math.max(count * 2, 1024);
    if (cache.size <= limit) return;
    for (const key of cache.keys()) {
      if (!live.has(key)) cache.delete(key);
    }
    gapHolder.prune(live);
  }, [gapHolder, virtualizer, options.count, getItemKey]);

  const latestRef = useRef(virtualizer);
  const prevCommittedTotalSizeRef = useRef(-1);
  useLayoutEffect(() => {
    latestRef.current = virtualizer;
    const total = virtualizer.getTotalSize();
    if (prevCommittedTotalSizeRef.current === total) {
      const state = virtualizer as unknown as { _clampedAdjustment?: unknown; scrollState?: unknown };
      if (state._clampedAdjustment !== null && state.scrollState === null) {
        state._clampedAdjustment = null;
      }
    }
    prevCommittedTotalSizeRef.current = total;
  });

  const [api] = useState<ChatVirtualizerApi>(() => ({
    measureElement: (node) => latestRef.current.measureElement(node),
    remeasureElement: (node) => {
      const instance = latestRef.current;
      inExplicitMeasureRef.current = true;
      try {
        // Registers and observes the node, and resizes it unless the person is scrolling.
        instance.measureElement(node);
        // That skipped resize: a cleared size with a box that does not change gets no ResizeObserver
        // entry after it, so the row kept its estimate. During a scroll command it resized already.
        if (!instance.isScrolling || !node.isConnected) return;
        const index = instance.indexFromElement(node);
        if (index < 0 || index >= instance.options.count) return;
        const size = instance.options.measureElement(node, undefined, instance);
        if (instance.itemSizeCache.get(instance.options.getItemKey(index)) !== size) instance.resizeItem(index, size);
      } finally {
        inExplicitMeasureRef.current = false;
      }
    },
    remeasureMounted: (nodes) => {
      inExplicitMeasureRef.current = true;
      try {
        remeasureMountedInInstance(latestRef.current, nodes);
      } finally {
        inExplicitMeasureRef.current = false;
      }
    },
    getVirtualItems: () => latestRef.current.getVirtualItems(),
    getMeasurements: () => freshMeasurements(latestRef.current),
    getTotalSize: () => latestRef.current.getTotalSize(),
    getCachedSizeCount: () => latestRef.current.itemSizeCache.size,
    hasCachedSize: (index) => {
      const instance = latestRef.current;
      if (index < 0 || index >= instance.options.count) return false;
      return instance.itemSizeCache.has(instance.options.getItemKey(index));
    },
    getOffsetForIndex: (index, align) => latestRef.current.getOffsetForIndex(index, align),
    scrollToOffset: (toOffset, opts) => latestRef.current.scrollToOffset(toOffset, opts),
    scrollToIndex: (index, opts) => latestRef.current.scrollToIndex(index, opts),
    scrollToEnd: (opts) => latestRef.current.scrollToEnd(opts),
    syncOffset: (offset) => syncOffsetRef.current?.(offset),
    refreshItemSizes: (changes) => {
      const instance = latestRef.current;
      refreshItemSizesInInstance(instance, changes, getItemGapRef.current, gapHolder, () => {
        if (scrollInputPendingRef.current || pointerHeldRef.current) {
          scrollInputPendingRef.current = false;
          readOffsetIn(instance, readOffsetRef.current);
        }
      });
    },
    invalidateItemEstimates: (changes) => {
      invalidateItemEstimatesInInstance(latestRef.current, changes, gapHolder);
    },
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
  inCommitRef.current = true;
  useLayoutEffect(() => {
    lastHoldOffsetRef.current = holdOffset;
    inCommitRef.current = false;
  });

  return {
    virtualItems,
    totalSize: virtualizer.getTotalSize(),
    holdOffset,
    measurementsCache,
    scrollOffset: virtualizer.scrollOffset,
    api,
  };
}
