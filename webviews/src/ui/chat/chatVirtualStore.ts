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
import { attachViewportListeners } from "./chatVirtualListeners";
import {
  EMPTY_SNAPSHOT,
  attachAndMeasureVirtualNode,
  buildChatSnapshot,
  captureViewportAnchor,
  computeDomFollowTransition,
  measureChatElement,
  observeChatViewportRect,
  reconcileVirtualNodes,
  resolveAnchoredScroll,
  sameSnapshot,
  scrollChatElement,
  shouldAdjustChatScrollOnResize,
  type ChatVirtualSnapshot,
  type ChatVirtualizerOptions,
  type ParkedAnchor,
  type ScrollToIndexOptions,
} from "./chatVirtualMeasure";

export class ChatVirtualStore {
  private scrollElement: HTMLDivElement | null = null;
  private readonly listeners = new Set<() => void>();
  private readonly mountedNodes = new Map<string, HTMLElement>();
  private readonly observedNodes = new WeakSet<HTMLElement>();
  private lastViewportSize = "";
  private snapshot: ChatVirtualSnapshot = EMPTY_SNAPSHOT;
  private mounted = false;
  private pendingInitialDone = false;
  private isFollowingState: boolean;
  private parkedExplicitly = false;
  private jumpShownState = false;
  private pointerHoldActive = false;
  private lastKnownScrollTop = 0;
  private lastObservedTotalSize = 0;
  private notifyVirtualOffset: ((offset: number, isScrolling: boolean) => void) | null = null;
  private parkedAnchor: ParkedAnchor | null = null;
  private latestOptions: ChatVirtualizerOptions;
  private readonly virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;

  constructor(initial: ChatVirtualizerOptions) {
    this.latestOptions = initial;
    this.isFollowingState = initial.initialIndex === undefined;
    this.parkedExplicitly = initial.initialIndex !== undefined;
    this.virtualizer = new Virtualizer<HTMLDivElement, HTMLElement>(this.buildOptions(initial));
    this.virtualizer.shouldAdjustScrollPositionOnItemSizeChange = (item, _delta, instance) =>
      shouldAdjustChatScrollOnResize(this.isFollowingState, item, instance);
    this.refreshSnapshot(false);
  }

  private buildOptions(opts: ChatVirtualizerOptions): VirtualizerOptions<HTMLDivElement, HTMLElement> {
    const canAutoFollow = this.isFollowingState && !this.pointerHoldActive && (opts.followOnAppend ?? true);
    return {
      count: opts.count,
      getScrollElement: () => this.scrollElement,
      estimateSize: opts.estimateSize,
      getItemKey: opts.getItemKey,
      overscan: opts.overscan ?? 6,
      paddingStart: opts.paddingStart ?? 0,
      paddingEnd: opts.paddingEnd ?? 0,
      // Disable resizeItem wasAtEnd writes while follow is off so WebKit's wheel-up glide isn't aborted.
      scrollEndThreshold: canAutoFollow ? (opts.scrollEndThreshold ?? 80) : -1,
      anchorTo: "end",
      followOnAppend: canAutoFollow,
      useCachedMeasurements: true,
      observeElementRect: (instance, cb) =>
        observeChatViewportRect(instance, (rect) => {
          cb(rect);
          const nextSize = `${rect.width}x${rect.height}`;
          if (rect.height > 0 && nextSize !== this.lastViewportSize) {
            this.lastViewportSize = nextSize;
            this.reconcileMountedMeasurements();
          }
        }),
      observeElementOffset: (instance, cb) => {
        this.notifyVirtualOffset = cb;
        const cleanup = observeElementOffset(instance, (offset, isScrolling) => {
          this.reconcileFromDom();
          cb(offset, isScrolling);
        });
        return () => {
          if (this.notifyVirtualOffset === cb) {
            this.notifyVirtualOffset = null;
          }
          cleanup?.();
        };
      },
      measureElement: measureChatElement,
      scrollToFn: (offset, options, instance) => {
        scrollChatElement({
          offset,
          options,
          instance,
          writer: this.latestOptions.onWriteScrollTop,
          lastKnownScrollTop: this.lastKnownScrollTop,
          onSettled: (scrollTop, notify) => {
            this.lastKnownScrollTop = scrollTop;
            if (notify) this.notifyVirtualOffset?.(scrollTop, false);
          },
        });
      },
      onChange: () => {
        this.refreshSnapshot(true);
      },
    };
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
    if (!el || !this.mounted || this.isFollowingState) return;
    const liveTop = el.scrollTop;
    const maxScroll = Math.max(0, this.virtualizer.getTotalSize() - el.clientHeight);
    const domMaxScroll = el.scrollHeight > 0 ? Math.max(0, el.scrollHeight - el.clientHeight) : maxScroll;
    if (this.lastKnownScrollTop > domMaxScroll + 0.25 && Math.abs(liveTop - domMaxScroll) <= 0.5) return;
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
    const el = this.scrollElement;
    const anchor = this.parkedAnchor;
    if (!el || !anchor || this.isFollowingState || el.clientHeight <= 0) return;
    const resolved = resolveAnchoredScroll(el, anchor, this.virtualizer, this.lastKnownScrollTop);
    if (!resolved) {
      if (!this.virtualizer.measurementsCache.some((item) => item.key === anchor.key)) {
        this.captureParkedAnchor();
      }
      return;
    }
    const { current, desired } = resolved;
    if (Math.abs(el.scrollTop - desired) > 0.5 || Math.abs((this.virtualizer.scrollOffset ?? 0) - desired) > 0.5) {
      this.virtualizer.scrollToOffset(desired);
    }
    this.lastKnownScrollTop = el.scrollTop;
    this.parkedAnchor = {
      key: current.key,
      index: current.index,
      start: current.start,
      offsetInViewport: current.start - el.scrollTop,
    };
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

  private reconcileFromDom(): void {
    const el = this.scrollElement;
    if (!el || !this.mounted || el.clientHeight <= 0) return;
    const scrollTop = el.scrollTop;
    const transition = computeDomFollowTransition({
      scrollTop,
      lastKnownScrollTop: this.lastKnownScrollTop,
      totalSize: this.virtualizer.getTotalSize(),
      scrollHeight: el.scrollHeight,
      viewportHeight: el.clientHeight,
      showThreshold: this.latestOptions.scrollEndThreshold ?? 80,
      parkedExplicitly: this.parkedExplicitly,
    });
    this.lastKnownScrollTop = scrollTop;
    if (transition === "unfollow") {
      this.parkedExplicitly = false;
      this.setFollowing(false);
      this.captureParkedAnchor();
    } else if (transition === "follow") {
      this.setFollowing(true);
    } else if (!this.isFollowingState) {
      this.captureParkedAnchor();
    }
    this.refreshSnapshot(true);
  }

  private applyInitialPosition(count: number): void {
    if (!this.mounted || this.pendingInitialDone || count <= 0) return;
    this.pendingInitialDone = true;
    const initialIndex = this.latestOptions.initialIndex;
    const initialOffsetInItem = this.latestOptions.initialOffsetInItem ?? 0;
    if (initialIndex !== undefined && initialIndex >= 0 && initialIndex < count) {
      this.parkedExplicitly = true;
      this.setFollowing(false);
      const start = this.getItemStart(initialIndex);
      if (start !== undefined && initialOffsetInItem !== 0) {
        this.writeScrollDirect(Math.max(0, start + initialOffsetInItem));
      } else {
        this.virtualizer.scrollToIndex(initialIndex, { align: "start" });
      }
      this.captureParkedAnchor();
      return;
    }
    this.scrollToEnd();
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
    this.refreshSnapshot(true);

    const detachListeners = attachViewportListeners(node, {
      onScroll: () => this.reconcileFromDom(),
      onWheelUp: () => {
        this.latestOptions.onUserInput?.();
        this.parkedExplicitly = false;
        const wasFollowing = this.isFollowingState;
        this.setFollowing(false);
        if (wasFollowing || !this.parkedAnchor) this.captureParkedAnchor();
        this.refreshSnapshot(true);
      },
      onPointerHoldChange: (active) => this.handlePointerHoldChange(active),
    });

    return () => {
      detachListeners();
      this.pointerHoldActive = false;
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
    this.syncLiveOffsetIfMoved();
    if (this.mounted && this.scrollElement && !this.isFollowingState && structural && !this.parkedAnchor) {
      this.captureParkedAnchor();
    }
    this.virtualizer.setOptions(this.buildOptions(opts));
    this.virtualizer._willUpdate();
    if (structural) this.reconcileMountedMeasurements();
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
    if (!this.mounted || !this.scrollElement || this.scrollElement.clientHeight <= 0) return;
    if (this.isFollowingState && !this.pointerHoldActive) {
      const effectiveHeight = Math.max(committedTotalSize, this.scrollElement.scrollHeight);
      const latest = Math.max(0, effectiveHeight - this.scrollElement.clientHeight);
      if (Math.abs(this.scrollElement.scrollTop - latest) > 0.5) {
        this.writeScrollDirect(latest);
        this.refreshSnapshot(true);
      }
    } else if (totalChanged && !this.isFollowingState) {
      this.reconcileParkedAnchorAfterResize();
      this.refreshSnapshot(true);
    }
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
    this.jumpShownState = false;
    this.parkedExplicitly = false;
    this.setFollowing(true);
    const height = this.scrollElement?.clientHeight ?? this.virtualizer.scrollRect?.height ?? 0;
    this.virtualizer.scrollToOffset(Math.max(0, this.virtualizer.getTotalSize() - height), options);
    this.refreshSnapshot(true);
  };

  readonly scrollToIndex = (index: number, options?: ScrollToIndexOptions): void => {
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
