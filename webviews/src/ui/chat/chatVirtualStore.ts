// Imperative external store wrapping @tanstack/virtual-core for chat timelines.
// Exposes immutable snapshots for useSyncExternalStore and owns scrollTop, anchor preservation,
// follow-on-append, and synchronous pre-paint element measurement.
import {
  Virtualizer,
  observeElementOffset,
  type ScrollToOptions,
  type VirtualItem,
  type VirtualizerOptions,
} from "@tanstack/react-virtual";
import {
  EMPTY_SNAPSHOT,
  attachAndMeasureVirtualNode,
  buildChatSnapshot,
  buildChatVirtualizerOptions,
  captureViewportAnchor,
  computeLatestScrollOffset,
  isShrinkInducedClamp,
  observeChatViewportRect,
  reconcileParkedAnchorState,
  reconcileVirtualNodes,
  sameSnapshot,
  scrollChatElement,
  shouldAdjustChatScrollOnResize,
  type ChatVirtualSnapshot,
  type ChatVirtualizerOptions,
  type ParkedAnchor,
  type ScrollToIndexOptions,
} from "./chatVirtualMeasure";
import { JumpMomentumGuard } from "./chatVirtualMomentum";
import {
  applyInitialScrollPosition,
  attachStoreViewportInput,
  handleStoreViewportResize,
  hasMatchingUnmountedShrinkAbove,
  reconcileStoreDomScroll,
  syncStoreScrollAfterCommit,
  syncUnmountedItemEstimates,
  type StoreLifecycleHost,
} from "./chatVirtualReconcile";

export class ChatVirtualStore {
  private scrollElement: HTMLDivElement | null = null;
  private readonly listeners = new Set<() => void>();
  private readonly mountedNodes = new Map<string, HTMLElement>();
  private readonly observedNodes = new WeakSet<HTMLElement>();
  private readonly momentum = new JumpMomentumGuard();
  private lastViewportSize = "";
  private snapshot: ChatVirtualSnapshot = EMPTY_SNAPSHOT;
  private mounted = false;
  private pendingInitialDone = false;
  private isFollowingState: boolean;
  private parkedExplicitly = false;
  private jumpShownState = false;
  private pointerHoldActive = false;
  private sawDownwardInput = false;
  private suppressUnappliedDelta = false;
  private lastKnownScrollTop = 0;
  private lastObservedTotalSize = 0;
  private notifyVirtualOffset: ((offset: number, isScrolling: boolean) => void) | null = null;
  private parkedAnchor: ParkedAnchor | null = null;
  private latestOptions: ChatVirtualizerOptions;
  private readonly virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  private readonly host: StoreLifecycleHost;

  constructor(initial: ChatVirtualizerOptions) {
    this.latestOptions = initial;
    this.isFollowingState = initial.initialIndex === undefined;
    this.parkedExplicitly = initial.initialIndex !== undefined;
    this.virtualizer = new Virtualizer<HTMLDivElement, HTMLElement>(this.buildOptions(initial));
    this.virtualizer.shouldAdjustScrollPositionOnItemSizeChange = (item, _delta, instance) =>
      shouldAdjustChatScrollOnResize(this.isFollowingState, item, instance);
    this.host = this.createLifecycleHost();
    this.refreshSnapshot(false);
  }

  private createLifecycleHost(): StoreLifecycleHost {
    return {
      momentum: this.momentum,
      virtualizer: this.virtualizer,
      getScrollElement: () => this.scrollElement,
      getOptions: () => this.latestOptions,
      isMounted: () => this.mounted,
      isFollowing: () => this.isFollowingState,
      isParkedExplicitly: () => this.parkedExplicitly,
      isPointerHoldActive: () => this.pointerHoldActive,
      hasDownwardInput: () => this.sawDownwardInput,
      hasParkedAnchor: () => this.parkedAnchor !== null,
      getLastKnownScrollTop: () => this.lastKnownScrollTop,
      setLastKnownScrollTop: (top) => {
        this.lastKnownScrollTop = top;
      },
      setParkedExplicitly: (value) => {
        this.parkedExplicitly = value;
      },
      setDownwardInput: (value) => {
        this.sawDownwardInput = value;
      },
      setFollowing: (next) => this.setFollowing(next),
      captureParkedAnchor: () => this.captureParkedAnchor(),
      reconcileParkedAnchorAfterResize: () => this.reconcileParkedAnchorAfterResize(),
      writeScrollDirect: (target) => this.writeScrollDirect(target),
      refreshSnapshot: (emit) => this.refreshSnapshot(emit),
      handlePointerHoldChange: (active) => this.handlePointerHoldChange(active),
      reconcileMountedMeasurements: () => this.reconcileMountedMeasurements(),
      getItemStart: (index) => this.getItemStart(index),
      scrollToEnd: () => this.scrollToEnd(),
    };
  }

  private readonly readScrollElement = (): HTMLDivElement | null => this.scrollElement;
  private readonly readItemKey = (index: number) => this.latestOptions.getItemKey(index);
  private readonly readEstimateSize = (index: number) => this.latestOptions.estimateSize(index);

  private readonly handleObserveRect = (
    instance: Virtualizer<HTMLDivElement, HTMLElement>,
    cb: (rect: { width: number; height: number }) => void,
  ) =>
    observeChatViewportRect(instance, (rect) => {
      cb(rect);
      this.lastViewportSize = handleStoreViewportResize(this.host, rect, this.lastViewportSize);
    });

  private readonly handleObserveOffset = (
    instance: Virtualizer<HTMLDivElement, HTMLElement>,
    cb: (offset: number, isScrolling: boolean) => void,
  ) => {
    this.notifyVirtualOffset = cb;
    const cleanup = observeElementOffset(instance, (offset, isScrolling) => {
      reconcileStoreDomScroll(this.host);
      cb(offset, isScrolling);
    });
    return () => {
      if (this.notifyVirtualOffset === cb) this.notifyVirtualOffset = null;
      cleanup?.();
    };
  };

  private readonly handleScrollTo = (
    offset: number,
    options: { adjustments?: number; behavior?: ScrollBehavior },
    instance: Virtualizer<HTMLDivElement, HTMLElement>,
  ) => {
    scrollChatElement({
      offset,
      options,
      instance,
      writer: this.latestOptions.onWriteScrollTop,
      lastKnownScrollTop: this.lastKnownScrollTop,
      allowUnappliedDelta: !this.suppressUnappliedDelta,
      onSettled: (scrollTop, notify) => {
        this.lastKnownScrollTop = scrollTop;
        if (notify) this.notifyVirtualOffset?.(scrollTop, false);
      },
    });
  };

  private readonly handleVirtualizerChange = () => this.refreshSnapshot(true);

  private buildOptions(opts: ChatVirtualizerOptions): VirtualizerOptions<HTMLDivElement, HTMLElement> {
    return buildChatVirtualizerOptions({
      opts,
      isFollowing: this.isFollowingState,
      pointerHoldActive: this.pointerHoldActive,
      getScrollElement: this.readScrollElement,
      estimateSize: this.readEstimateSize,
      getItemKey: this.readItemKey,
      observeElementRect: this.handleObserveRect,
      observeElementOffset: this.handleObserveOffset,
      scrollToFn: this.handleScrollTo,
      onChange: this.handleVirtualizerChange,
    });
  }

  private setFollowing(next: boolean): void {
    if (next === this.isFollowingState) return;
    this.isFollowingState = next;
    if (next) {
      this.parkedExplicitly = false;
      this.parkedAnchor = null;
    }
    this.virtualizer.setOptions(this.buildOptions(this.latestOptions));
    this.latestOptions.onFollowingChange?.(next);
  }

  private captureParkedAnchor(): void {
    const next = captureViewportAnchor(this.scrollElement, this.virtualizer);
    if (next) this.parkedAnchor = next;
  }

  private syncLiveOffsetIfMoved(): void {
    const el = this.scrollElement;
    if (!el || !this.mounted || this.isFollowingState || this.suppressUnappliedDelta) return;
    const liveTop = el.scrollTop;
    if (isShrinkInducedClamp(el, this.virtualizer, this.lastKnownScrollTop, liveTop)) return;
    if (
      Math.abs(liveTop - (this.virtualizer.scrollOffset ?? 0)) > 0.25 ||
      Math.abs(liveTop - this.lastKnownScrollTop) > 0.25
    ) {
      this.lastKnownScrollTop = liveTop;
      this.notifyVirtualOffset?.(liveTop, false);
      this.captureParkedAnchor();
    }
  }

  private reconcileParkedAnchorAfterResize(): void {
    const next = reconcileParkedAnchorState({
      el: this.scrollElement,
      anchor: this.parkedAnchor,
      isFollowing: this.isFollowingState,
      virtualizer: this.virtualizer,
      lastKnownScrollTop: this.lastKnownScrollTop,
      allowUnappliedDelta: !this.suppressUnappliedDelta,
    });
    this.parkedAnchor = next.anchor;
    this.lastKnownScrollTop = next.lastKnownScrollTop;
  }

  private writeScrollDirect(target: number): void {
    const el = this.scrollElement;
    if (!el) return;
    if (this.latestOptions.onWriteScrollTop) this.latestOptions.onWriteScrollTop(el, target);
    else el.scrollTop = target;
    this.lastKnownScrollTop = el.scrollTop;
    this.notifyVirtualOffset?.(el.scrollTop, false);
  }

  private handlePointerHoldChange(active: boolean): void {
    this.pointerHoldActive = active;
    this.virtualizer.setOptions(this.buildOptions(this.latestOptions));
    if (!active && this.isFollowingState && this.scrollElement) {
      const latest = Math.max(0, this.virtualizer.getTotalSize() - this.scrollElement.clientHeight);
      if (latest > this.scrollElement.scrollTop + 0.5) this.scrollToEnd();
    }
  }

  private applyInitialPosition(count: number): void {
    if (!this.mounted || this.pendingInitialDone || count <= 0) return;
    this.pendingInitialDone = true;
    applyInitialScrollPosition(this.host, count);
  }

  private refreshSnapshot(emit: boolean): void {
    const built = buildChatSnapshot({
      virtualizer: this.virtualizer,
      scrollElement: this.scrollElement,
      showThreshold: this.latestOptions.scrollEndThreshold ?? 80,
      isFollowing: this.isFollowingState,
      prevJumpShown: this.jumpShownState,
    });
    this.jumpShownState = built.jumpShown;
    if (sameSnapshot(this.snapshot, built.snapshot)) return;
    this.snapshot = built.snapshot;
    if (emit) {
      for (const listener of this.listeners) listener();
    }
  }

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => {
      this.listeners.delete(listener);
    };
  };
  readonly getSnapshot = (): ChatVirtualSnapshot => this.snapshot;
  readonly getServerSnapshot = (): ChatVirtualSnapshot => EMPTY_SNAPSHOT;

  readonly attach = (node: HTMLDivElement | null): (() => void) | void => {
    if (!node) return;
    this.scrollElement = node;
    this.mounted = true;
    this.virtualizer._willUpdate();
    const unmount = this.virtualizer._didMount();
    this.reconcileMountedMeasurements();
    this.applyInitialPosition(this.virtualizer.options.count);
    this.lastKnownScrollTop = node.scrollTop;
    this.latestOptions.onFollowingChange?.(this.isFollowingState);
    this.refreshSnapshot(true);

    const detachListeners = attachStoreViewportInput(this.host, node);
    return () => {
      detachListeners();
      this.pointerHoldActive = false;
      this.suppressUnappliedDelta = false;
      unmount();
      if (this.scrollElement === node) {
        this.scrollElement = null;
        this.mounted = false;
        this.lastViewportSize = "";
        this.mountedNodes.clear();
      }
    };
  };

  updateOptions(opts: ChatVirtualizerOptions): void {
    const prev = this.latestOptions;
    const structural =
      prev.count !== opts.count || prev.paddingStart !== opts.paddingStart || prev.paddingEnd !== opts.paddingEnd;
    this.latestOptions = opts;
    const itemCtx = {
      el: this.scrollElement,
      prevItems: prev.items,
      nextItems: opts.items,
      virtualizer: this.virtualizer,
      mountedNodes: this.mountedNodes,
      lastKnownScrollTop: this.lastKnownScrollTop,
      readItemKey: this.readItemKey,
      readEstimateSize: this.readEstimateSize,
    };
    this.suppressUnappliedDelta = this.mounted && !this.isFollowingState && hasMatchingUnmountedShrinkAbove(itemCtx);
    this.syncLiveOffsetIfMoved();
    if (this.mounted && this.scrollElement && !this.isFollowingState && structural && !this.parkedAnchor) {
      this.captureParkedAnchor();
    }
    this.virtualizer.setOptions(this.buildOptions(opts));
    this.virtualizer._willUpdate();
    if (structural) this.reconcileMountedMeasurements();
    if (this.mounted && syncUnmountedItemEstimates(itemCtx)) this.virtualizer._willUpdate();
    this.applyInitialPosition(opts.count);
    this.refreshSnapshot(true);
  }

  private reconcileMountedMeasurements(): void {
    if (!this.mounted) return;
    this.syncLiveOffsetIfMoved();
    reconcileVirtualNodes(this.virtualizer, this.mountedNodes, this.observedNodes);
  }

  syncScrollAfterCommit(committedTotalSize: number): void {
    const totalChanged = committedTotalSize !== this.lastObservedTotalSize;
    this.lastObservedTotalSize = committedTotalSize;
    syncStoreScrollAfterCommit(this.host, committedTotalSize, totalChanged);
    this.suppressUnappliedDelta = false;
  }

  readonly measureElement = (node: HTMLElement | null): (() => void) | void => {
    this.syncLiveOffsetIfMoved();
    return attachAndMeasureVirtualNode({
      node,
      mounted: this.mounted,
      virtualizer: this.virtualizer,
      mountedNodes: this.mountedNodes,
      observedNodes: this.observedNodes,
    });
  };

  readonly park = (): void => {
    this.parkedExplicitly = true;
    this.captureParkedAnchor();
    this.setFollowing(false);
    this.refreshSnapshot(true);
  };

  readonly isIndexVisible = (index: number): boolean => {
    const el = this.scrollElement;
    const item = el && el.clientHeight > 0 ? this.virtualizer.measurementsCache[index] : undefined;
    return item !== undefined && item.start >= el!.scrollTop && item.end <= el!.scrollTop + el!.clientHeight;
  };

  readonly scrollToEnd = (options?: { behavior?: ScrollBehavior }): void => {
    this.momentum.armOnJumpToEnd(performance.now());
    this.sawDownwardInput = false;
    this.suppressUnappliedDelta = false;
    this.jumpShownState = false;
    this.parkedExplicitly = false;
    this.setFollowing(true);
    const target = computeLatestScrollOffset(this.scrollElement, this.virtualizer);
    if (options?.behavior === "smooth") this.virtualizer.scrollToOffset(target, options);
    else this.writeScrollDirect(target);
    this.refreshSnapshot(true);
  };

  readonly scrollToIndex = (index: number, options?: ScrollToIndexOptions): void => {
    this.suppressUnappliedDelta = false;
    this.parkedExplicitly = true;
    this.setFollowing(false);
    this.virtualizer.scrollToIndex(index, options);
    this.captureParkedAnchor();
    this.refreshSnapshot(true);
  };

  readonly scrollToOffset = (offset: number, options?: ScrollToOptions): void => {
    this.virtualizer.scrollToOffset(offset, options);
    this.captureParkedAnchor();
    this.refreshSnapshot(true);
  };

  readonly getScrollElement = (): HTMLDivElement | null => this.scrollElement;
  readonly getVirtualItemForOffset = (offset: number): VirtualItem | undefined =>
    this.virtualizer.getVirtualItemForOffset(offset);
  readonly getItemStart = (index: number): number | undefined => this.virtualizer.measurementsCache[index]?.start;
  readonly getItemEnd = (index: number): number | undefined => this.virtualizer.measurementsCache[index]?.end;
}
