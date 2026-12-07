// DOM measurement, viewport observation, scroll writing, and parked-anchor math for useChatVirtualizer.
import {
  elementScroll,
  observeElementRect,
  type VirtualItem,
  type Virtualizer,
  type VirtualizerOptions,
} from "@tanstack/react-virtual";
import {
  JUMP_HIDE_THRESHOLD,
  type ChatVirtualizerOptions,
  type ParkedAnchor,
  type VirtualKey,
} from "./chatVirtualTypes";

export {
  EMPTY_SNAPSHOT,
  JUMP_HIDE_THRESHOLD,
  buildChatSnapshot,
  sameSnapshot,
  sameVirtualItems,
  type ChatVirtualSnapshot,
  type ChatVirtualizerHandle,
  type ChatVirtualizerOptions,
  type ParkedAnchor,
  type ScrollToIndexOptions,
  type VirtualKey,
} from "./chatVirtualTypes";

export function captureViewportAnchor(
  el: HTMLDivElement | null,
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  isStableAnchorIndex?: (index: number) => boolean,
): ParkedAnchor | null {
  if (!el || el.clientHeight <= 0) return null;
  const scrollTop = el.scrollTop;
  const first = virtualizer.getVirtualItemForOffset(scrollTop);
  if (!first) return null;
  let item = first;
  if (isStableAnchorIndex && !isStableAnchorIndex(first.index)) {
    const viewBottom = scrollTop + el.clientHeight;
    const cache = virtualizer.measurementsCache;
    for (let i = first.index + 1; i < cache.length; i += 1) {
      const candidate = cache[i]!;
      if (candidate.start >= viewBottom) break;
      if (isStableAnchorIndex(candidate.index)) {
        item = candidate;
        break;
      }
    }
  }
  return {
    key: item.key,
    index: item.index,
    start: item.start,
    offsetInViewport: item.start - scrollTop,
  };
}

export function resolveAnchoredScroll(
  el: HTMLDivElement,
  anchor: ParkedAnchor,
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  lastKnownScrollTop: number,
  allowUnappliedDelta: boolean,
): { current: VirtualItem; desired: number } | null {
  const cache = virtualizer.measurementsCache;
  let current: VirtualItem | undefined = cache[anchor.index];
  if (!current || current.key !== anchor.key) {
    current = cache.find((item) => item.key === anchor.key);
  }
  if (!current || current.start === anchor.start) return null;
  const maxScroll = Math.max(0, virtualizer.getTotalSize() - el.clientHeight);
  const domMaxScroll = el.scrollHeight > 0 ? Math.max(0, el.scrollHeight - el.clientHeight) : maxScroll;
  // Distinguish a browser clamp when content above shrinks from an unapplied user wheel/scroll delta.
  const clampedLastKnown = Math.min(lastKnownScrollTop, domMaxScroll);
  const unappliedUserDelta = allowUnappliedDelta ? el.scrollTop - clampedLastKnown : 0;
  const desired = Math.min(maxScroll, Math.max(0, current.start - anchor.offsetInViewport + unappliedUserDelta));
  return { current, desired };
}

export function isShrinkInducedClamp(
  el: HTMLDivElement,
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  lastKnownScrollTop: number,
  liveTop: number,
): boolean {
  const maxScroll = Math.max(0, virtualizer.getTotalSize() - el.clientHeight);
  const domMaxScroll = el.scrollHeight > 0 ? Math.max(0, el.scrollHeight - el.clientHeight) : maxScroll;
  return lastKnownScrollTop > domMaxScroll + 0.25 && Math.abs(liveTop - domMaxScroll) <= 0.5;
}

export function computeLatestScrollOffset(
  el: HTMLDivElement | null,
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
): number {
  const height = el?.clientHeight ?? virtualizer.scrollRect?.height ?? 0;
  const contentHeight = Math.max(virtualizer.getTotalSize(), el?.scrollHeight ?? 0);
  return Math.max(0, contentHeight - height);
}

export function buildChatVirtualizerOptions(args: {
  opts: ChatVirtualizerOptions;
  isFollowing: boolean;
  pointerHoldActive: boolean;
  extraPaddingStart?: number;
  extraPaddingEnd?: number;
  getScrollElement: () => HTMLDivElement | null;
  estimateSize: (index: number) => number;
  getItemKey: (index: number) => VirtualKey;
  observeElementRect: VirtualizerOptions<HTMLDivElement, HTMLElement>["observeElementRect"];
  observeElementOffset: VirtualizerOptions<HTMLDivElement, HTMLElement>["observeElementOffset"];
  scrollToFn: VirtualizerOptions<HTMLDivElement, HTMLElement>["scrollToFn"];
  onChange: () => void;
}): VirtualizerOptions<HTMLDivElement, HTMLElement> {
  const { opts, isFollowing, pointerHoldActive, extraPaddingStart = 0, extraPaddingEnd = 0 } = args;
  const canAutoFollow = isFollowing && !pointerHoldActive && (opts.followOnAppend ?? true);
  return {
    count: opts.count,
    getScrollElement: args.getScrollElement,
    estimateSize: args.estimateSize,
    getItemKey: args.getItemKey,
    overscan: opts.overscan ?? 6,
    paddingStart: (opts.paddingStart ?? 0) + extraPaddingStart,
    paddingEnd: (opts.paddingEnd ?? 0) + extraPaddingEnd,
    scrollEndThreshold: canAutoFollow ? (opts.scrollEndThreshold ?? 80) : -1,
    anchorTo: "end",
    followOnAppend: canAutoFollow,
    useCachedMeasurements: true,
    observeElementRect: args.observeElementRect,
    observeElementOffset: args.observeElementOffset,
    measureElement: measureChatElement,
    scrollToFn: args.scrollToFn,
    onChange: args.onChange,
  };
}

export function reconcileParkedAnchorState(args: {
  el: HTMLDivElement | null;
  anchor: ParkedAnchor | null;
  isFollowing: boolean;
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  lastKnownScrollTop: number;
  allowUnappliedDelta: boolean;
  isStableAnchorIndex?: (index: number) => boolean;
}): { anchor: ParkedAnchor | null; lastKnownScrollTop: number } {
  const { el, anchor, isFollowing, virtualizer, lastKnownScrollTop, allowUnappliedDelta, isStableAnchorIndex } = args;
  if (!el || !anchor || isFollowing || el.clientHeight <= 0) return { anchor, lastKnownScrollTop };
  const resolved = resolveAnchoredScroll(el, anchor, virtualizer, lastKnownScrollTop, allowUnappliedDelta);
  if (!resolved) {
    const missing = !virtualizer.measurementsCache.some((item) => item.key === anchor.key);
    return {
      anchor: missing ? captureViewportAnchor(el, virtualizer, isStableAnchorIndex) : anchor,
      lastKnownScrollTop,
    };
  }
  const { current, desired } = resolved;
  if (Math.abs(el.scrollTop - desired) > 0.5 || Math.abs((virtualizer.scrollOffset ?? 0) - desired) > 0.5) {
    virtualizer.scrollToOffset(desired);
  }
  const liveTop = el.scrollTop;
  return {
    lastKnownScrollTop: liveTop,
    anchor: { key: current.key, index: current.index, start: current.start, offsetInViewport: current.start - liveTop },
  };
}

export function observeChatViewportRect(
  instance: Virtualizer<HTMLDivElement, HTMLElement>,
  cb: (rect: { width: number; height: number }) => void,
): (() => void) | undefined {
  const el = instance.scrollElement;
  const fallback = (rect: { width: number; height: number }) =>
    rect.height === 0 && el && el.clientHeight > 0
      ? { width: el.clientWidth || rect.width, height: el.clientHeight }
      : rect;
  const cleanup = observeElementRect(instance, (rect) => cb(fallback(rect)));
  let globalObserver: ResizeObserver | undefined;
  const GlobalRO = globalThis.ResizeObserver;
  if (el && typeof GlobalRO === "function" && GlobalRO !== el.ownerDocument?.defaultView?.ResizeObserver) {
    globalObserver = new GlobalRO(() => cb({ width: el.clientWidth, height: el.clientHeight }));
    globalObserver.observe(el);
  }
  if (el && el.getBoundingClientRect().height === 0 && el.clientHeight > 0) {
    cb({ width: el.clientWidth, height: el.clientHeight });
  }
  return () => {
    globalObserver?.disconnect();
    cleanup?.();
  };
}

function readMarginBottom(element: HTMLElement): number {
  const win = element.ownerDocument?.defaultView;
  if (!win) return 0;
  const mb = Number.parseFloat(win.getComputedStyle(element).marginBottom);
  return Number.isFinite(mb) && mb > 0 ? mb : 0;
}

export function measureChatElementSync(
  element: HTMLElement,
  instance: Virtualizer<HTMLDivElement, HTMLElement>,
): number | undefined {
  const scroller = instance.scrollElement;
  if (scroller && scroller.clientHeight === 0) return undefined;
  const rectHeight = element.getBoundingClientRect().height;
  if (rectHeight > 0) return rectHeight + readMarginBottom(element);
  const offsetHeight = element.offsetHeight;
  if (offsetHeight > 0) return offsetHeight + readMarginBottom(element);
  // Real browser layout with an intentionally empty row (e.g. blank footer) reports 0 while the scroller has height.
  if (scroller && scroller.getBoundingClientRect().height > 0) return readMarginBottom(element);
  return undefined;
}

export function scrollChatElement(args: {
  offset: number;
  options: { adjustments?: number; behavior?: ScrollBehavior };
  instance: Virtualizer<HTMLDivElement, HTMLElement>;
  writer: ((element: HTMLElement, top: number) => void) | undefined;
  lastKnownScrollTop: number;
  allowUnappliedDelta: boolean;
  onSettled: (scrollTop: number, notify: boolean) => void;
}): void {
  const { offset, options, instance, writer, lastKnownScrollTop, allowUnappliedDelta, onSettled } = args;
  const el = instance.scrollElement;
  if (!el) return;
  const adj = options.adjustments ?? 0;
  let target = offset + adj;
  if (adj !== 0 && allowUnappliedDelta) {
    // Preserve any unapplied compositor wheel/scroll delta when Virtualizer.resizeItem adjusts scrollTop
    // before the async scroll event arrives, without double-applying a shrink-induced browser clamp.
    const maxScroll = Math.max(0, instance.getTotalSize() - el.clientHeight);
    const domMaxScroll = el.scrollHeight > 0 ? Math.max(0, el.scrollHeight - el.clientHeight) : maxScroll;
    const clampedLastKnown = Math.min(lastKnownScrollTop, domMaxScroll);
    const unappliedUserDelta = el.scrollTop - clampedLastKnown;
    target = Math.max(0, Math.min(maxScroll, offset + unappliedUserDelta + adj));
  }
  if (options.behavior !== "smooth") {
    if (writer) writer(el, target);
    else el.scrollTop = target;
    onSettled(el.scrollTop, true);
    return;
  }
  elementScroll(target, { behavior: options.behavior }, instance);
  onSettled(el.scrollTop, false);
}

export function computeDomFollowTransition(args: {
  scrollTop: number;
  lastKnownScrollTop: number;
  totalSize: number;
  scrollHeight: number;
  viewportHeight: number;
  showThreshold: number;
  parkedExplicitly: boolean;
  allowFollowReengage: boolean;
}): "unfollow" | "follow" | "keep" {
  const {
    scrollTop,
    lastKnownScrollTop,
    totalSize,
    scrollHeight,
    viewportHeight,
    showThreshold,
    parkedExplicitly,
    allowFollowReengage,
  } = args;
  const distanceFromEnd = Math.max(0, Math.max(totalSize, scrollHeight) - viewportHeight - scrollTop);
  const movedUp = scrollTop < lastKnownScrollTop - 0.5;
  const movedDown = scrollTop > lastKnownScrollTop + 0.5;
  if (movedUp && distanceFromEnd > JUMP_HIDE_THRESHOLD) return "unfollow";
  if ((movedUp || movedDown) && distanceFromEnd > showThreshold) return "unfollow";
  if (
    allowFollowReengage &&
    movedDown &&
    distanceFromEnd <= JUMP_HIDE_THRESHOLD &&
    !parkedExplicitly &&
    totalSize > viewportHeight
  ) {
    return "follow";
  }
  return "keep";
}

export function shouldAdjustChatScrollOnResize(
  isFollowing: boolean,
  item: VirtualItem,
  instance: Virtualizer<HTMLDivElement, HTMLElement>,
): boolean {
  if (isFollowing) return false;
  const offset = (instance.scrollElement?.scrollTop ?? instance.scrollOffset ?? 0) + instance.scrollAdjustments;
  if (!instance.itemSizeCache.has(item.key)) return item.start < offset;
  return item.end <= offset;
}

export const DOM_MEASURED_NODES = new WeakSet<HTMLElement>();

export function measureChatElement(
  element: HTMLElement,
  entry: ResizeObserverEntry | undefined,
  instance: Virtualizer<HTMLDivElement, HTMLElement>,
): number {
  const scroller = instance.scrollElement;
  // When a tab/pane is hidden (display: none, clientHeight === 0), preserve cached/estimated heights.
  if (scroller && scroller.clientHeight === 0) {
    const index = Number(element.getAttribute("data-index"));
    if (!Number.isFinite(index)) return 0;
    const key = instance.options.getItemKey(index);
    return instance.itemSizeCache.get(key) ?? instance.options.estimateSize(index);
  }
  const boxSize = entry?.borderBoxSize?.[0]?.blockSize;
  if (
    typeof boxSize === "number" &&
    boxSize >= 0 &&
    (boxSize > 0 || (scroller?.getBoundingClientRect().height ?? 0) > 0)
  ) {
    DOM_MEASURED_NODES.add(element);
    return boxSize + readMarginBottom(element);
  }
  const syncHeight = measureChatElementSync(element, instance);
  if (syncHeight !== undefined) {
    DOM_MEASURED_NODES.add(element);
    return syncHeight;
  }
  // In JSDOM tests that stub clientHeight without a CSS layout engine, getBoundingClientRect() returns 0
  // for both the viewport and every child; keep the row's estimate rather than collapsing to 0 px.
  if (scroller && scroller.getBoundingClientRect().height === 0 && scroller.clientHeight > 0) {
    const index = Number(element.getAttribute("data-index"));
    return Number.isFinite(index) ? instance.options.estimateSize(index) : 0;
  }
  return 0;
}
