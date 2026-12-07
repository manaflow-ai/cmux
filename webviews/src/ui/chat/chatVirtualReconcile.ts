// Pure lifecycle, DOM scroll reconciliation, and viewport input wiring extracted from ChatVirtualStore.
import type { Virtualizer } from "@tanstack/react-virtual";
import { attachViewportListeners } from "./chatVirtualListeners";
import {
  DOM_MEASURED_NODES,
  JUMP_HIDE_THRESHOLD,
  computeDomFollowTransition,
  computeLatestScrollOffset,
  isShrinkInducedClamp,
  type ChatVirtualizerOptions,
  type VirtualKey,
} from "./chatVirtualMeasure";
import type { JumpMomentumGuard } from "./chatVirtualMomentum";

export type StoreLifecycleHost = {
  readonly momentum: JumpMomentumGuard;
  readonly virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  getScrollElement(): HTMLDivElement | null;
  getOptions(): ChatVirtualizerOptions;
  isMounted(): boolean;
  isFollowing(): boolean;
  isParkedExplicitly(): boolean;
  isPointerHoldActive(): boolean;
  hasDownwardInput(): boolean;
  hasParkedAnchor(): boolean;
  getLastKnownScrollTop(): number;
  setLastKnownScrollTop(top: number): void;
  setParkedExplicitly(value: boolean): void;
  setDownwardInput(value: boolean): void;
  setFollowing(next: boolean): void;
  captureParkedAnchor(): void;
  reconcileParkedAnchorAfterResize(): void;
  writeScrollDirect(target: number): void;
  refreshSnapshot(emit: boolean): void;
  handlePointerHoldChange(active: boolean): void;
  reconcileMountedMeasurements(): void;
  getItemStart(index: number): number | undefined;
  scrollToEnd(): void;
  clearPendingJump(): void;
};

export function handleStoreViewportResize(
  host: StoreLifecycleHost,
  rect: { width: number; height: number },
  lastSize: string,
): string {
  const nextSize = `${rect.width}x${rect.height}`;
  if (rect.height <= 0 || nextSize === lastSize) return lastSize;
  host.reconcileMountedMeasurements();
  const el = host.getScrollElement();
  if (host.isFollowing() && !host.isPointerHoldActive() && el) {
    const latest = computeLatestScrollOffset(el, host.virtualizer);
    if (Math.abs(el.scrollTop - latest) > 0.5) {
      host.writeScrollDirect(latest);
      host.refreshSnapshot(true);
    }
  }
  return nextSize;
}

export function applyInitialScrollPosition(host: StoreLifecycleHost, count: number): void {
  const opts = host.getOptions();
  const initialIndex = opts.initialIndex;
  const initialOffsetInItem = opts.initialOffsetInItem ?? 0;
  if (initialIndex !== undefined && initialIndex >= 0 && initialIndex < count) {
    host.setParkedExplicitly(true);
    host.setFollowing(false);
    const start = host.getItemStart(initialIndex);
    if (start !== undefined && initialOffsetInItem !== 0) {
      host.writeScrollDirect(Math.max(0, start + initialOffsetInItem));
    } else {
      host.virtualizer.scrollToIndex(initialIndex, { align: "start" });
    }
    host.captureParkedAnchor();
    return;
  }
  host.scrollToEnd();
}

export function reconcileStoreDomScroll(host: StoreLifecycleHost): void {
  const el = host.getScrollElement();
  if (!el || !host.isMounted() || el.clientHeight <= 0) return;
  if (host.isFollowing() && host.momentum.isHolding(performance.now())) {
    const latest = computeLatestScrollOffset(el, host.virtualizer);
    if (Math.abs(el.scrollTop - latest) > 0.5) host.writeScrollDirect(latest);
    host.refreshSnapshot(true);
    return;
  }
  const prevScrollTop = host.getLastKnownScrollTop();
  const scrollTop = el.scrollTop;
  const transition = computeDomFollowTransition({
    scrollTop,
    lastKnownScrollTop: prevScrollTop,
    totalSize: host.virtualizer.getTotalSize(),
    scrollHeight: el.scrollHeight,
    viewportHeight: el.clientHeight,
    showThreshold: host.getOptions().scrollEndThreshold ?? 80,
    parkedExplicitly: host.isParkedExplicitly(),
    allowFollowReengage: host.hasDownwardInput() || host.isPointerHoldActive(),
  });
  host.setLastKnownScrollTop(scrollTop);
  if (transition === "unfollow") {
    host.setDownwardInput(false);
    host.setParkedExplicitly(false);
    host.setFollowing(false);
    host.captureParkedAnchor();
  } else if (transition === "follow") {
    host.setDownwardInput(false);
    host.setFollowing(true);
  } else if (!host.isFollowing() && (Math.abs(scrollTop - prevScrollTop) > 0.5 || !host.hasParkedAnchor())) {
    host.captureParkedAnchor();
  }
  host.refreshSnapshot(true);
}

export function syncStoreScrollAfterCommit(
  host: StoreLifecycleHost,
  committedTotalSize: number,
  totalChanged: boolean,
): void {
  const el = host.getScrollElement();
  if (!host.isMounted() || !el || el.clientHeight <= 0) return;
  if (host.isFollowing() && !host.isPointerHoldActive()) {
    const effectiveHeight = Math.max(committedTotalSize, el.scrollHeight);
    const latest = Math.max(0, effectiveHeight - el.clientHeight);
    if (Math.abs(el.scrollTop - latest) > 0.5) {
      host.writeScrollDirect(latest);
      host.refreshSnapshot(true);
    }
  } else if (!host.isFollowing()) {
    host.reconcileParkedAnchorAfterResize();
    if (totalChanged) host.refreshSnapshot(true);
  }
}

export type UnmountedEstimateContext = {
  el: HTMLDivElement | null;
  prevItems: readonly unknown[] | undefined;
  nextItems: readonly unknown[] | undefined;
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  mountedNodes: ReadonlyMap<string, HTMLElement>;
  lastKnownScrollTop: number;
  readItemKey: (index: number) => VirtualKey;
  readEstimateSize: (index: number) => number;
};

export function hasMatchingUnmountedShrinkAbove(args: UnmountedEstimateContext): boolean {
  const { el, prevItems, nextItems, virtualizer, mountedNodes, lastKnownScrollTop, readItemKey, readEstimateSize } =
    args;
  if (!el || !prevItems || !nextItems || prevItems === nextItems || prevItems.length !== nextItems.length) return false;
  const liveDelta = el.scrollTop - lastKnownScrollTop;
  if (liveDelta >= -0.5) return false;
  const cache = virtualizer.measurementsCache;
  const len = Math.min(nextItems.length, cache.length);
  let shrinkAbove = 0;
  for (let i = 0; i < len; i += 1) {
    if (prevItems[i] === nextItems[i]) continue;
    const item = cache[i];
    if (!item || item.end > lastKnownScrollTop) continue;
    const key = String(readItemKey(i));
    const node = mountedNodes.get(key);
    if (node && node.isConnected && DOM_MEASURED_NODES.has(node)) continue;
    const delta = readEstimateSize(i) - item.size;
    if (delta < 0) shrinkAbove += delta;
  }
  return shrinkAbove < -0.5 && liveDelta >= shrinkAbove - 1.5;
}

export function syncUnmountedItemEstimates(args: UnmountedEstimateContext): boolean {
  const { prevItems, nextItems, virtualizer, mountedNodes, readItemKey, readEstimateSize } = args;
  if (!prevItems || !nextItems || prevItems === nextItems || prevItems.length !== nextItems.length) return false;
  let changed = false;
  const cache = virtualizer.measurementsCache;
  const len = Math.min(nextItems.length, cache.length);
  for (let i = 0; i < len; i += 1) {
    if (prevItems[i] === nextItems[i]) continue;
    const key = String(readItemKey(i));
    const node = mountedNodes.get(key);
    if (node && node.isConnected && DOM_MEASURED_NODES.has(node)) continue;
    const nextEst = readEstimateSize(i);
    const curSize = cache[i]?.size;
    if (curSize !== undefined && Math.abs(curSize - nextEst) > 0.25) {
      virtualizer.resizeItem(i, nextEst);
      changed = true;
    }
  }
  return changed;
}

export function syncLiveDomOffset(args: {
  el: HTMLDivElement | null;
  mounted: boolean;
  isFollowing: boolean;
  suppressUnappliedDelta: boolean;
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  lastKnownScrollTop: number;
  setLastKnownScrollTop: (top: number) => void;
  notifyOffset: ((offset: number, isScrolling: boolean) => void) | null;
  captureParkedAnchor: () => void;
}): void {
  const { el, mounted, isFollowing, suppressUnappliedDelta, virtualizer, lastKnownScrollTop } = args;
  if (!el || !mounted || isFollowing || suppressUnappliedDelta) return;
  const liveTop = el.scrollTop;
  if (isShrinkInducedClamp(el, virtualizer, lastKnownScrollTop, liveTop)) return;
  if (Math.abs(liveTop - (virtualizer.scrollOffset ?? 0)) > 0.25 || Math.abs(liveTop - lastKnownScrollTop) > 0.25) {
    args.setLastKnownScrollTop(liveTop);
    args.notifyOffset?.(liveTop, false);
    args.captureParkedAnchor();
  }
}

export function isVirtualIndexVisible(
  el: HTMLDivElement | null,
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  index: number,
): boolean {
  const item = el && el.clientHeight > 0 ? virtualizer.measurementsCache[index] : undefined;
  return item !== undefined && item.start >= el!.scrollTop && item.end <= el!.scrollTop + el!.clientHeight;
}

export function writeDomScrollTop(args: {
  el: HTMLDivElement | null;
  target: number;
  writer: ((element: HTMLElement, top: number) => void) | undefined;
  setLastKnownScrollTop: (top: number) => void;
  notifyOffset: ((offset: number, isScrolling: boolean) => void) | null;
}): void {
  const { el, target, writer } = args;
  if (!el) return;
  if (writer) writer(el, target);
  else el.scrollTop = target;
  args.setLastKnownScrollTop(el.scrollTop);
  args.notifyOffset?.(el.scrollTop, false);
}

export function reconcileStoreOptionsUpdate(args: {
  host: StoreLifecycleHost;
  prev: ChatVirtualizerOptions;
  next: ChatVirtualizerOptions;
  mountedNodes: ReadonlyMap<string, HTMLElement>;
  readItemKey: (index: number) => VirtualKey;
  readEstimateSize: (index: number) => number;
  setSuppressUnappliedDelta: (value: boolean) => void;
  syncLiveOffset: () => void;
  applyOptions: () => void;
}): void {
  const { host, prev, next } = args;
  const mounted = host.isMounted();
  const isFollowing = host.isFollowing();
  const structural =
    prev.count !== next.count || prev.paddingStart !== next.paddingStart || prev.paddingEnd !== next.paddingEnd;
  const itemCtx: UnmountedEstimateContext = {
    el: host.getScrollElement(),
    prevItems: prev.items,
    nextItems: next.items,
    virtualizer: host.virtualizer,
    mountedNodes: args.mountedNodes,
    lastKnownScrollTop: host.getLastKnownScrollTop(),
    readItemKey: args.readItemKey,
    readEstimateSize: args.readEstimateSize,
  };
  args.setSuppressUnappliedDelta(mounted && !isFollowing && hasMatchingUnmountedShrinkAbove(itemCtx));
  args.syncLiveOffset();
  if (mounted && host.getScrollElement() && !isFollowing && structural && !host.hasParkedAnchor()) {
    host.captureParkedAnchor();
  }
  args.applyOptions();
  if (structural) host.reconcileMountedMeasurements();
  if (mounted && syncUnmountedItemEstimates(itemCtx)) host.virtualizer._willUpdate();
}

export function attachStoreViewportInput(host: StoreLifecycleHost, node: HTMLDivElement): () => void {
  return attachViewportListeners(node, {
    onScroll: () => reconcileStoreDomScroll(host),
    onWheelUp: (event) => {
      if (host.momentum.noteWheelUp(event.deltaY, performance.now())) {
        if (host.isFollowing()) {
          host.writeScrollDirect(computeLatestScrollOffset(node, host.virtualizer));
          host.refreshSnapshot(true);
        }
        return;
      }
      host.clearPendingJump();
      host.setDownwardInput(false);
      const opts = host.getOptions();
      opts.onUserInput?.();
      if (node.scrollTop <= 0) opts.onWheelUpAtTop?.();
      const wasFollowing = host.isFollowing();
      host.setParkedExplicitly(false);
      host.setFollowing(false);
      if (wasFollowing || !host.hasParkedAnchor()) host.captureParkedAnchor();
      host.refreshSnapshot(true);
    },
    onWheelDown: () => {
      host.clearPendingJump();
      host.momentum.clear();
      host.setDownwardInput(true);
      host.getOptions().onUserInput?.();
      if (!host.isFollowing() && node.clientHeight > 0) {
        const distanceFromEnd = Math.max(0, computeLatestScrollOffset(node, host.virtualizer) - node.scrollTop);
        if (distanceFromEnd <= JUMP_HIDE_THRESHOLD) {
          host.setParkedExplicitly(false);
          host.setFollowing(true);
          host.refreshSnapshot(true);
        }
      }
    },
    onPointerHoldChange: (active) => host.handlePointerHoldChange(active),
  });
}
