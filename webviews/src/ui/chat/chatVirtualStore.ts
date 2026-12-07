// Imperative external store wrapping @tanstack/virtual-core for chat timelines.
// Exposes immutable snapshots for useSyncExternalStore and owns scrollTop, anchor preservation,
// follow-on-append, tail-hold floor, and synchronous pre-paint element measurement.
import {
  Virtualizer,
  observeElementOffset,
  type ScrollToOptions,
  type VirtualItem,
  type VirtualizerOptions,
} from "@tanstack/react-virtual";
import { ChatFloorController } from "./chatVirtualFloor";
import {
  EMPTY_SNAPSHOT,
  buildChatSnapshot,
  buildChatVirtualizerOptions,
  captureViewportAnchor,
  computeLatestScrollOffset,
  observeChatViewportRect,
  reconcileParkedAnchorState,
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
  isVirtualIndexVisible,
  reconcileStoreDomScroll,
  reconcileStoreOptionsUpdate,
  syncLiveDomOffset,
  syncStoreScrollAfterCommit,
  writeDomScrollTop,
  type StoreLifecycleHost,
} from "./chatVirtualReconcile";

export class ChatVirtualStore {
  private scrollElement: HTMLDivElement | null = null;
  private readonly listeners = new Set<() => void>();
  private readonly momentum = new JumpMomentumGuard();
  private readonly floor = new ChatFloorController();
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
  private pendingRowJump: { rowId: string; topOffset: number } | null = null;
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
    this.host = this.buildHost();
    this.refreshSnapshot(false);
  }

  private buildHost(): StoreLifecycleHost {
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
      setLastKnownScrollTop: (top) => (this.lastKnownScrollTop = top),
      setParkedExplicitly: (value) => (this.parkedExplicitly = value),
      setDownwardInput: (value) => (this.sawDownwardInput = value),
      setFollowing: (next) => this.setFollowing(next),
      captureParkedAnchor: () => this.captureParkedAnchor(),
      reconcileParkedAnchorAfterResize: () => this.reconcileParkedAnchorAfterResize(),
      writeScrollDirect: (target) => this.writeScrollDirect(target),
      refreshSnapshot: (emit) => this.refreshSnapshot(emit),
      handlePointerHoldChange: (active) => this.handlePointerHoldChange(active),
      reconcileMountedMeasurements: () => this.reconcileMountedMeasurements(),
      getItemStart: (index) => this.getItemStart(index),
      scrollToEnd: () => this.scrollToEnd(),
      clearPendingJump: () => {
        this.pendingRowJump = null;
      },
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
    if (this.isFollowingState && !this.pointerHoldActive && (options.adjustments ?? 0) !== 0) {
      this.syncFloor(this.floor.canArmHold(this.pendingInitialDone));
      const latest = computeLatestScrollOffset(this.scrollElement, instance);
      if (this.scrollElement && Math.abs(this.scrollElement.scrollTop - latest) <= 0.5) return;
      this.writeScrollDirect(latest);
      return;
    }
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

  private readonly handleVirtualizerChange = () => {
    if (this.mounted) this.syncFloor(this.floor.canArmHold(this.pendingInitialDone));
    this.refreshSnapshot(true);
  };

  private syncFloor(allowArmHold: boolean): void {
    this.floor.sync({
      virtualizer: this.virtualizer,
      scrollElement: this.scrollElement,
      isFollowing: this.isFollowingState,
      allowArmHold,
      opts: this.latestOptions,
      applyPadding: () => {
        this.virtualizer.setOptions(this.buildOptions(this.latestOptions));
        this.virtualizer._willUpdate();
      },
    });
  }

  private buildOptions(opts: ChatVirtualizerOptions): VirtualizerOptions<HTMLDivElement, HTMLElement> {
    return buildChatVirtualizerOptions({
      opts,
      isFollowing: this.isFollowingState,
      pointerHoldActive: this.pointerHoldActive,
      extraPaddingStart: this.floor.extraPaddingStart,
      extraPaddingEnd: this.floor.extraPaddingEnd,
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
    const next = captureViewportAnchor(this.scrollElement, this.virtualizer, this.latestOptions.isStableAnchorIndex);
    if (next) this.parkedAnchor = next;
  }

  private syncLiveOffsetIfMoved(): void {
    syncLiveDomOffset({
      el: this.scrollElement,
      mounted: this.mounted,
      isFollowing: this.isFollowingState,
      suppressUnappliedDelta: this.suppressUnappliedDelta,
      virtualizer: this.virtualizer,
      lastKnownScrollTop: this.lastKnownScrollTop,
      setLastKnownScrollTop: (top) => (this.lastKnownScrollTop = top),
      notifyOffset: this.notifyVirtualOffset,
      captureParkedAnchor: () => this.captureParkedAnchor(),
    });
  }

  private reconcileParkedAnchorAfterResize(): void {
    const prevTop = this.lastKnownScrollTop;
    const next = reconcileParkedAnchorState({
      el: this.scrollElement,
      anchor: this.parkedAnchor,
      isFollowing: this.isFollowingState,
      virtualizer: this.virtualizer,
      lastKnownScrollTop: this.lastKnownScrollTop,
      allowUnappliedDelta: !this.suppressUnappliedDelta,
      isStableAnchorIndex: this.latestOptions.isStableAnchorIndex,
    });
    this.parkedAnchor = next.anchor;
    this.lastKnownScrollTop = next.lastKnownScrollTop;
    if (Math.abs(next.lastKnownScrollTop - prevTop) > 0.5) this.refreshSnapshot(true);
  }

  private writeScrollDirect(target: number): void {
    writeDomScrollTop({
      el: this.scrollElement,
      target,
      writer: this.latestOptions.onWriteScrollTop,
      setLastKnownScrollTop: (top) => (this.lastKnownScrollTop = top),
      notifyOffset: this.notifyVirtualOffset,
    });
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
    if (emit) for (const listener of this.listeners) listener();
  }

  readonly subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };
  readonly getSnapshot = (): ChatVirtualSnapshot => this.snapshot;
  readonly getServerSnapshot = (): ChatVirtualSnapshot => EMPTY_SNAPSHOT;

  readonly attach = (node: HTMLDivElement | null): (() => void) | void => {
    if (!node) return;
    this.scrollElement = node;
    this.mounted = true;
    this.floor.attachViewport(node, this.virtualizer);
    this.virtualizer._willUpdate();
    const unmount = this.virtualizer._didMount();
    this.reconcileMountedMeasurements();
    this.syncFloor(false);
    this.applyInitialPosition(this.virtualizer.options.count);
    this.lastKnownScrollTop = node.scrollTop;
    this.latestOptions.onFollowingChange?.(this.isFollowingState);
    this.refreshSnapshot(true);

    const detachListeners = attachStoreViewportInput(this.host, node);
    return () => {
      detachListeners();
      this.floor.detachViewport();
      this.pointerHoldActive = false;
      this.suppressUnappliedDelta = false;
      unmount();
      if (this.scrollElement === node) {
        this.scrollElement = null;
        this.mounted = false;
        this.lastViewportSize = "";
        this.floor.clearMountedNodes();
      }
    };
  };

  updateOptions(opts: ChatVirtualizerOptions): void {
    const prev = this.latestOptions;
    this.latestOptions = opts;
    reconcileStoreOptionsUpdate({
      host: this.host,
      prev,
      next: opts,
      mountedNodes: this.floor.mountedNodes,
      readItemKey: this.readItemKey,
      readEstimateSize: this.readEstimateSize,
      setSuppressUnappliedDelta: (value) => (this.suppressUnappliedDelta = value),
      syncLiveOffset: () => this.syncLiveOffsetIfMoved(),
      applyOptions: () => {
        this.virtualizer.setOptions(this.buildOptions(opts));
        this.virtualizer._willUpdate();
      },
    });
    if (this.mounted) this.syncFloor(this.pendingInitialDone);
    this.applyInitialPosition(opts.count);
    this.resolvePendingRowJump();
    this.refreshSnapshot(true);
  }

  private reconcileMountedMeasurements(): void {
    if (!this.mounted) return;
    this.syncLiveOffsetIfMoved();
    this.floor.reconcileNodes(this.virtualizer);
  }

  syncScrollAfterCommit(committedTotalSize: number): void {
    const totalChanged = committedTotalSize !== this.lastObservedTotalSize;
    this.lastObservedTotalSize = committedTotalSize;
    if (this.pendingRowJump && this.resolvePendingRowJump()) {
      this.suppressUnappliedDelta = false;
      this.refreshSnapshot(true);
      return;
    }
    if (Math.abs(committedTotalSize - this.snapshot.totalSize) > 0.5) return;
    syncStoreScrollAfterCommit(this.host, committedTotalSize, totalChanged);
    this.suppressUnappliedDelta = false;
  }

  readonly measureElement = (node: HTMLElement | null): (() => void) | void => {
    this.syncLiveOffsetIfMoved();
    return this.floor.attachNode(node, this.mounted, this.virtualizer);
  };

  readonly remeasureElement = (node: HTMLElement | null): void => {
    this.syncLiveOffsetIfMoved();
    this.floor.remeasureNode(node, this.mounted, this.virtualizer);
  };

  readonly park = (): void => {
    this.parkedExplicitly = true;
    this.captureParkedAnchor();
    this.setFollowing(false);
    this.refreshSnapshot(true);
  };

  readonly isIndexVisible = (index: number): boolean =>
    isVirtualIndexVisible(this.scrollElement, this.virtualizer, index);

  readonly scrollToEnd = (options?: { behavior?: ScrollBehavior }): void => {
    this.pendingRowJump = null;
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
    this.pendingRowJump = null;
    this.suppressUnappliedDelta = false;
    this.parkedExplicitly = true;
    this.setFollowing(false);
    this.virtualizer.scrollToIndex(index, options);
    this.captureParkedAnchor();
    this.refreshSnapshot(true);
  };

  readonly scrollToOffset = (offset: number, options?: ScrollToOptions): void => {
    this.pendingRowJump = null;
    this.suppressUnappliedDelta = false;
    this.parkedExplicitly = true;
    this.setFollowing(false);
    if (options?.behavior === "smooth") this.virtualizer.scrollToOffset(offset, options);
    else this.writeScrollDirect(offset);
    this.captureParkedAnchor();
    this.refreshSnapshot(true);
  };

  private resolvePendingRowJump(): boolean {
    const pending = this.pendingRowJump;
    if (!pending) return false;
    const idx = this.latestOptions.getIndexById?.(pending.rowId) ?? -1;
    if (idx < 0 || idx >= this.virtualizer.options.count) return false;
    const start = this.getItemStart(idx);
    if (start === undefined) return false;
    const el = this.scrollElement;
    const desired = Math.max(0, start - pending.topOffset);
    this.suppressUnappliedDelta = false;
    this.parkedExplicitly = true;
    this.setFollowing(false);
    if (el) {
      this.writeScrollDirect(desired);
      const maxTotal = Math.max(0, this.virtualizer.getTotalSize() - el.clientHeight);
      const clampedDesired = Math.min(desired, maxTotal);
      this.parkedAnchor = {
        key: this.readItemKey(idx),
        index: idx,
        start,
        offsetInViewport: start - clampedDesired,
      };
      // Keep armed until the DOM spacer grows enough to reach clampedDesired (resolved in syncScrollAfterCommit).
      if (Math.abs(el.scrollTop - clampedDesired) <= 1 || el.scrollHeight >= this.virtualizer.getTotalSize() - 1) {
        this.pendingRowJump = null;
      }
      return true;
    }
    this.virtualizer.scrollToIndex(idx, { align: "start" });
    this.pendingRowJump = null;
    return true;
  }

  readonly jumpToRow = (rowId: string, topOffset = 0): boolean => {
    this.pendingRowJump = { rowId, topOffset };
    this.suppressUnappliedDelta = false;
    this.parkedExplicitly = true;
    this.setFollowing(false);
    const landed = this.resolvePendingRowJump();
    this.refreshSnapshot(true);
    return landed;
  };

  readonly clearPendingJump = (): void => {
    this.pendingRowJump = null;
  };

  readonly getScrollElement = (): HTMLDivElement | null => this.scrollElement;
  readonly getVirtualItemForOffset = (offset: number): VirtualItem | undefined =>
    this.virtualizer.getVirtualItemForOffset(offset);
  readonly getItemStart = (index: number): number | undefined => this.virtualizer.measurementsCache[index]?.start;
  readonly getItemEnd = (index: number): number | undefined => this.virtualizer.measurementsCache[index]?.end;
}
