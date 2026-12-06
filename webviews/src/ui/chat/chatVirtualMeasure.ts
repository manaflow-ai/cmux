// Types, immutable snapshot equality, and DOM measurement helpers for useChatVirtualizer.
import {
  elementScroll,
  observeElementRect,
  type ScrollToOptions,
  type VirtualItem,
  type Virtualizer,
} from "@tanstack/react-virtual";

export type VirtualKey = string | number | bigint;
export type ScrollToIndexOptions = ScrollToOptions;

export type ChatVirtualSnapshot = Readonly<{
  virtualItems: readonly VirtualItem[];
  totalSize: number;
  isAtEnd: boolean;
  isFollowing: boolean;
  jumpShown: boolean;
  distanceFromEnd: number;
  scrollOffset: number;
  viewportWidth: number;
  viewportHeight: number;
}>;

export type ChatVirtualizerOptions = {
  count: number;
  getItemKey: (index: number) => VirtualKey;
  estimateSize: (index: number) => number;
  overscan?: number;
  paddingStart?: number;
  paddingEnd?: number;
  scrollEndThreshold?: number;
  followOnAppend?: boolean | ScrollBehavior;
  /** Optional scroll writer hook so chat timelines can route all scroll writes through one owner. */
  onWriteScrollTop?: (element: HTMLElement, top: number) => void;
  /** Called synchronously whenever sticky follow mode changes (including explicit park or RAF reconcile). */
  onFollowingChange?: (following: boolean) => void;
  /** Called when direct user scroll/wheel input occurs so callers can cancel pending reveals. */
  onUserInput?: () => void;
  /** Initial index + sub-row offset to align on mount instead of jumping straight to the end. */
  initialIndex?: number;
  initialOffsetInItem?: number;
};

export type ChatVirtualizerHandle = Readonly<{
  snapshot: ChatVirtualSnapshot;
  getSnapshot: () => ChatVirtualSnapshot;
  viewportRef: (node: HTMLDivElement | null) => (() => void) | void;
  measureElement: (node: HTMLElement | null) => (() => void) | void;
  scrollToEnd: (options?: { behavior?: ScrollBehavior }) => void;
  scrollToIndex: (index: number, options?: ScrollToIndexOptions) => void;
  scrollToOffset: (offset: number, options?: ScrollToOptions) => void;
  /** Explicitly leave follow mode without moving scrollTop (e.g. Find selected a visible match). */
  park: () => void;
  /** Returns true when item `index` is already fully inside the current viewport. */
  isIndexVisible: (index: number) => boolean;
  getScrollElement: () => HTMLDivElement | null;
  getVirtualItemForOffset: (offset: number) => VirtualItem | undefined;
  getItemStart: (index: number) => number | undefined;
  getItemEnd: (index: number) => number | undefined;
}>;

export type ParkedAnchor = {
  key: VirtualKey;
  index: number;
  start: number;
  offsetInViewport: number;
};

export function captureViewportAnchor(
  el: HTMLDivElement | null,
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
): ParkedAnchor | null {
  if (!el || el.clientHeight <= 0) return null;
  const scrollTop = el.scrollTop;
  const item = virtualizer.getVirtualItemForOffset(scrollTop);
  if (!item) return null;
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
  const unappliedUserDelta = el.scrollTop - clampedLastKnown;
  const desired = Math.min(maxScroll, Math.max(0, current.start - anchor.offsetInViewport + unappliedUserDelta));
  return { current, desired };
}

export const JUMP_HIDE_THRESHOLD = 24;

export function buildChatSnapshot(args: {
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  scrollElement: HTMLDivElement | null;
  showThreshold: number;
  isFollowing: boolean;
  prevJumpShown: boolean;
}): { snapshot: ChatVirtualSnapshot; jumpShown: boolean } {
  const { virtualizer, scrollElement, showThreshold, isFollowing, prevJumpShown } = args;
  const items = virtualizer.getVirtualItems();
  const totalSize = virtualizer.getTotalSize();
  const scrollOffset = scrollElement ? scrollElement.scrollTop : (virtualizer.scrollOffset ?? 0);
  const viewportWidth = scrollElement?.clientWidth ?? virtualizer.scrollRect?.width ?? 0;
  const viewportHeight = scrollElement?.clientHeight ?? virtualizer.scrollRect?.height ?? 0;
  const distanceFromEnd = scrollElement
    ? Math.max(0, totalSize - viewportHeight - scrollOffset)
    : virtualizer.getDistanceFromEnd();
  const isAtEnd = scrollElement ? distanceFromEnd <= showThreshold : true;
  let jumpShown = prevJumpShown;
  if (!scrollElement || distanceFromEnd <= JUMP_HIDE_THRESHOLD) {
    jumpShown = false;
  } else if (distanceFromEnd > showThreshold) {
    jumpShown = true;
  }
  const snapshot: ChatVirtualSnapshot = Object.freeze({
    virtualItems: items.length === 0 ? EMPTY_SNAPSHOT.virtualItems : Object.freeze([...items]),
    totalSize,
    isAtEnd,
    isFollowing,
    jumpShown,
    distanceFromEnd,
    scrollOffset,
    viewportWidth,
    viewportHeight,
  });
  return { snapshot, jumpShown };
}

export const EMPTY_SNAPSHOT: ChatVirtualSnapshot = Object.freeze({
  virtualItems: Object.freeze([]),
  totalSize: 0,
  isAtEnd: true,
  isFollowing: true,
  jumpShown: false,
  distanceFromEnd: 0,
  scrollOffset: 0,
  viewportWidth: 0,
  viewportHeight: 0,
});

export function sameVirtualItems(a: readonly VirtualItem[], b: readonly VirtualItem[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i]!;
    const right = b[i]!;
    if (
      left.key !== right.key ||
      left.index !== right.index ||
      left.start !== right.start ||
      left.size !== right.size ||
      left.end !== right.end
    ) {
      return false;
    }
  }
  return true;
}

export function sameSnapshot(a: ChatVirtualSnapshot, b: ChatVirtualSnapshot): boolean {
  return (
    a.totalSize === b.totalSize &&
    a.isAtEnd === b.isAtEnd &&
    a.isFollowing === b.isFollowing &&
    a.jumpShown === b.jumpShown &&
    a.distanceFromEnd === b.distanceFromEnd &&
    a.scrollOffset === b.scrollOffset &&
    a.viewportWidth === b.viewportWidth &&
    a.viewportHeight === b.viewportHeight &&
    sameVirtualItems(a.virtualItems, b.virtualItems)
  );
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
  if (el && el.getBoundingClientRect().height === 0 && el.clientHeight > 0) {
    cb({ width: el.clientWidth, height: el.clientHeight });
  }
  return cleanup;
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
  onSettled: (scrollTop: number, notify: boolean) => void;
}): void {
  const { offset, options, instance, writer, lastKnownScrollTop, onSettled } = args;
  const el = instance.scrollElement;
  if (!el) return;
  const adj = options.adjustments ?? 0;
  let target = offset + adj;
  if (adj !== 0) {
    // Preserve any unapplied compositor wheel/scroll delta when Virtualizer.resizeItem adjusts scrollTop
    // before the async scroll event arrives, without double-applying a shrink-induced browser clamp.
    const maxScroll = Math.max(0, instance.getTotalSize() - el.clientHeight);
    const domMaxScroll = el.scrollHeight > 0 ? Math.max(0, el.scrollHeight - el.clientHeight) : maxScroll;
    const clampedLastKnown = Math.min(lastKnownScrollTop, domMaxScroll);
    const unappliedUserDelta = el.scrollTop - clampedLastKnown;
    target = Math.max(0, Math.min(maxScroll, offset + unappliedUserDelta + adj));
  }
  if (writer && options.behavior !== "smooth") {
    writer(el, target);
    onSettled(el.scrollTop, true);
    return;
  }
  elementScroll(target, { behavior: options.behavior }, instance);
  onSettled(el.scrollTop, options.behavior !== "smooth");
}

export function computeDomFollowTransition(args: {
  scrollTop: number;
  lastKnownScrollTop: number;
  totalSize: number;
  scrollHeight: number;
  viewportHeight: number;
  showThreshold: number;
  parkedExplicitly: boolean;
}): "unfollow" | "follow" | "keep" {
  const { scrollTop, lastKnownScrollTop, totalSize, scrollHeight, viewportHeight, showThreshold, parkedExplicitly } =
    args;
  const distanceFromEnd = Math.max(0, Math.max(totalSize, scrollHeight) - viewportHeight - scrollTop);
  const movedUp = scrollTop < lastKnownScrollTop - 0.5;
  const movedDown = scrollTop > lastKnownScrollTop + 0.5;
  if (movedUp && distanceFromEnd > JUMP_HIDE_THRESHOLD) return "unfollow";
  if ((movedUp || movedDown) && distanceFromEnd > showThreshold) return "unfollow";
  if (movedDown && distanceFromEnd <= JUMP_HIDE_THRESHOLD && !parkedExplicitly && totalSize > viewportHeight) {
    return "follow";
  }
  return "keep";
}

export function pruneDisconnectedNodes(mountedNodes: Map<string, HTMLElement>): void {
  for (const [key, mounted] of mountedNodes) {
    if (!mounted.isConnected) mountedNodes.delete(key);
  }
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

export function attachAndMeasureVirtualNode(args: {
  node: HTMLElement | null;
  mounted: boolean;
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  mountedNodes: Map<string, HTMLElement>;
  observedNodes: WeakSet<HTMLElement>;
}): (() => void) | void {
  const { node, mounted, virtualizer, mountedNodes, observedNodes } = args;
  if (!node) {
    pruneDisconnectedNodes(mountedNodes);
    if (mounted) virtualizer.measureElement(null);
    return;
  }
  const keyAttr = node.getAttribute("data-virtual-key");
  if (keyAttr !== null) mountedNodes.set(keyAttr, node);
  const index = Number(node.getAttribute("data-index"));
  if (Number.isFinite(index) && index >= 0 && index < virtualizer.options.count) {
    if (keyAttr === null || String(virtualizer.options.getItemKey(index)) === keyAttr) {
      if (mounted) {
        virtualizer.measureElement(node);
        observedNodes.add(node);
      }
      const measured = measureChatElementSync(node, virtualizer);
      if (measured !== undefined) virtualizer.resizeItem(index, measured);
    }
  }
  if (keyAttr === null) return;
  return () => {
    if (mountedNodes.get(keyAttr) === node) mountedNodes.delete(keyAttr);
  };
}

export function reconcileVirtualNodes(
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  mountedNodes: Map<string, HTMLElement>,
  observedNodes: WeakSet<HTMLElement>,
): void {
  if (mountedNodes.size === 0) return;
  for (const item of virtualizer.getVirtualItems()) {
    const key = String(item.key);
    const node = mountedNodes.get(key);
    if (!node || !node.isConnected) {
      mountedNodes.delete(key);
      continue;
    }
    if (!observedNodes.has(node) && Number(node.getAttribute("data-index")) === item.index) {
      virtualizer.measureElement(node);
      observedNodes.add(node);
    }
    const measured = measureChatElementSync(node, virtualizer);
    if (measured !== undefined && Math.abs(measured - item.size) > 0.25) {
      virtualizer.resizeItem(item.index, measured);
    }
  }
}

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
    return boxSize + readMarginBottom(element);
  }
  const syncHeight = measureChatElementSync(element, instance);
  if (syncHeight !== undefined) {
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
