// React Compiler-clean adapter around @tanstack/virtual-core configured for chat timelines
// (anchorTo: "end", followOnAppend, measureElement, useCachedMeasurements).
//
// Why this wraps Virtualizer directly instead of stock useVirtualizer():
// Stock useVirtualizer() mutates and reads its Virtualizer instance during render, which triggers
// react-hooks-js/incompatible-library and forces React Compiler to skip every calling component.
// This store exposes immutable snapshots via useSyncExternalStore and binds the scroll viewport
// through a React 19 ref cleanup callback, keeping 100% of callers compiler-optimizable.
import { useCallback, useLayoutEffect, useState, useSyncExternalStore } from "react";
import {
  Virtualizer,
  elementScroll,
  measureElement as defaultMeasureElement,
  observeElementOffset,
  observeElementRect,
  type ScrollToOptions,
  type VirtualItem,
  type VirtualizerOptions,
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
  measureElement: (node: HTMLElement | null) => void;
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
}>;

const EMPTY_SNAPSHOT: ChatVirtualSnapshot = Object.freeze({
  virtualItems: Object.freeze([]),
  totalSize: 0,
  isAtEnd: true,
  isFollowing: true,
  jumpShown: false,
  distanceFromEnd: 0,
  scrollOffset: 0,
});

function sameVirtualItems(a: readonly VirtualItem[], b: readonly VirtualItem[]): boolean {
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

function sameSnapshot(a: ChatVirtualSnapshot, b: ChatVirtualSnapshot): boolean {
  return (
    a.totalSize === b.totalSize &&
    a.isAtEnd === b.isAtEnd &&
    a.isFollowing === b.isFollowing &&
    a.jumpShown === b.jumpShown &&
    a.distanceFromEnd === b.distanceFromEnd &&
    a.scrollOffset === b.scrollOffset &&
    sameVirtualItems(a.virtualItems, b.virtualItems)
  );
}

function observeChatViewportRect(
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

function measureChatElement(
  element: HTMLElement,
  entry: ResizeObserverEntry | undefined,
  instance: Virtualizer<HTMLDivElement, HTMLElement>,
): number {
  const measured = defaultMeasureElement(element, entry, instance);
  if (measured > 0) return measured;
  const scroller = instance.scrollElement;
  // In JSDOM tests that stub clientHeight without a CSS layout engine, getBoundingClientRect() returns 0
  // for both the viewport and every child; keep the row's estimate rather than collapsing to 0 px.
  if (scroller && scroller.getBoundingClientRect().height === 0 && scroller.clientHeight > 0) {
    const index = Number(element.getAttribute("data-index"));
    return Number.isFinite(index) ? instance.options.estimateSize(index) : 0;
  }
  return measured;
}

const JUMP_HIDE_THRESHOLD = 24;
const POINTER_HOLD_QUIET_MS = 1_000;

type ParkedAnchor = {
  key: VirtualKey;
  index: number;
  start: number;
  offsetInViewport: number;
};

class ChatVirtualStore {
  private scrollElement: HTMLDivElement | null = null;
  private readonly listeners = new Set<() => void>();
  private snapshot: ChatVirtualSnapshot = EMPTY_SNAPSHOT;
  private mounted = false;
  private pendingInitialDone = false;
  private isFollowingState: boolean;
  private parkedExplicitly = false;
  private jumpShownState = false;
  private pointerDown = false;
  private pointerHoldActive = false;
  private pointerHoldTimer: ReturnType<typeof setTimeout> | undefined;
  private pendingRafCheck: number | undefined;
  private lastKnownScrollTop = 0;
  private notifyVirtualOffset: ((offset: number, isScrolling: boolean) => void) | null = null;
  private parkedAnchor: ParkedAnchor | null = null;
  private latestOptions: ChatVirtualizerOptions;
  private onWriteScrollTop: ((element: HTMLElement, top: number) => void) | undefined;
  private onFollowingChange: ((following: boolean) => void) | undefined;
  private onUserInput: (() => void) | undefined;
  private initialIndex: number | undefined;
  private initialOffsetInItem: number;
  private lastPaddingEnd: number;
  private readonly virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;

  constructor(initial: ChatVirtualizerOptions) {
    this.latestOptions = initial;
    this.isFollowingState = initial.initialIndex === undefined;
    this.parkedExplicitly = initial.initialIndex !== undefined;
    this.onWriteScrollTop = initial.onWriteScrollTop;
    this.onFollowingChange = initial.onFollowingChange;
    this.onUserInput = initial.onUserInput;
    this.initialIndex = initial.initialIndex;
    this.initialOffsetInItem = initial.initialOffsetInItem ?? 0;
    this.lastPaddingEnd = initial.paddingEnd ?? 0;
    this.virtualizer = new Virtualizer<HTMLDivElement, HTMLElement>(this.buildOptions(initial));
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
      scrollEndThreshold: opts.scrollEndThreshold ?? 80,
      anchorTo: "end",
      followOnAppend: canAutoFollow,
      useCachedMeasurements: true,
      observeElementRect: observeChatViewportRect,
      observeElementOffset: (instance, cb) => {
        this.notifyVirtualOffset = cb;
        const cleanup = observeElementOffset(instance, cb);
        return () => {
          if (this.notifyVirtualOffset === cb) {
            this.notifyVirtualOffset = null;
          }
          cleanup?.();
        };
      },
      measureElement: measureChatElement,
      scrollToFn: (offset, options, instance) => {
        const el = instance.scrollElement;
        if (!el) return;
        const target = offset + (options.adjustments ?? 0);
        const writer = this.onWriteScrollTop;
        if (writer && options.behavior !== "smooth") {
          writer(el, target);
          this.lastKnownScrollTop = el.scrollTop;
          this.notifyVirtualOffset?.(el.scrollTop, false);
          return;
        }
        elementScroll(offset, options, instance);
        this.lastKnownScrollTop = el.scrollTop;
        if (options.behavior !== "smooth") {
          this.notifyVirtualOffset?.(el.scrollTop, false);
        }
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
    this.onFollowingChange?.(next);
  }

  private captureParkedAnchor(): void {
    const el = this.scrollElement;
    if (!el || el.clientHeight <= 0) return;
    const scrollTop = el.scrollTop;
    const item = this.virtualizer.getVirtualItemForOffset(scrollTop);
    if (!item) return;
    this.parkedAnchor = {
      key: item.key,
      index: item.index,
      start: item.start,
      offsetInViewport: item.start - scrollTop,
    };
  }

  private reconcileParkedAnchorAfterResize(): void {
    const el = this.scrollElement;
    const anchor = this.parkedAnchor;
    if (!el || !anchor || this.isFollowingState || el.clientHeight <= 0) return;
    const cache = this.virtualizer.measurementsCache;
    let current: VirtualItem | undefined = cache[anchor.index];
    if (!current || current.key !== anchor.key) {
      current = cache.find((item) => item.key === anchor.key);
    }
    if (!current) {
      this.captureParkedAnchor();
      return;
    }
    if (current.start === anchor.start) return;
    const maxScroll = Math.max(0, this.virtualizer.getTotalSize() - el.clientHeight);
    const desired = Math.min(maxScroll, Math.max(0, current.start - anchor.offsetInViewport));
    if (Math.abs(el.scrollTop - desired) > 0.5 || Math.abs((this.virtualizer.scrollOffset ?? 0) - desired) > 0.5) {
      this.virtualizer.scrollToOffset(desired);
    }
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
    if (this.onWriteScrollTop) {
      this.onWriteScrollTop(el, target);
    } else {
      el.scrollTop = target;
    }
    this.lastKnownScrollTop = el.scrollTop;
    this.notifyVirtualOffset?.(el.scrollTop, false);
  }

  private clearPointerHoldTimer(): void {
    if (this.pointerHoldTimer !== undefined) {
      clearTimeout(this.pointerHoldTimer);
      this.pointerHoldTimer = undefined;
    }
  }

  private endPointerHold(): void {
    this.pointerHoldTimer = undefined;
    this.pointerDown = false;
    if (!this.pointerHoldActive) return;
    this.pointerHoldActive = false;
    this.virtualizer.setOptions(this.buildOptions(this.latestOptions));
    if (this.isFollowingState && this.scrollElement) {
      const viewportHeight = this.scrollElement.clientHeight;
      const latest = Math.max(0, this.virtualizer.getTotalSize() - viewportHeight);
      if (latest > this.scrollElement.scrollTop + 0.5) {
        this.scrollToEnd();
      }
    }
  }

  private reconcileFromDom(): void {
    const el = this.scrollElement;
    if (!el || !this.mounted) return;
    const totalSize = this.virtualizer.getTotalSize();
    const viewportHeight = el.clientHeight;
    if (viewportHeight <= 0) return;
    const scrollTop = el.scrollTop;
    const distanceFromEnd = Math.max(0, totalSize - viewportHeight - scrollTop);
    const showThreshold = this.virtualizer.options.scrollEndThreshold ?? 80;
    const movedUp = scrollTop < this.lastKnownScrollTop - 0.5;
    this.lastKnownScrollTop = scrollTop;

    if (distanceFromEnd > showThreshold) {
      this.parkedExplicitly = false;
      this.setFollowing(false);
      this.captureParkedAnchor();
    } else if (movedUp && distanceFromEnd > JUMP_HIDE_THRESHOLD) {
      this.parkedExplicitly = false;
      this.setFollowing(false);
      this.captureParkedAnchor();
    } else if (distanceFromEnd <= JUMP_HIDE_THRESHOLD && !this.parkedExplicitly && totalSize > viewportHeight) {
      this.setFollowing(true);
    } else if (!this.isFollowingState) {
      this.captureParkedAnchor();
    }
    this.refreshSnapshot(true);
  }

  private applyInitialPosition(count: number): void {
    if (!this.mounted || this.pendingInitialDone || count <= 0) return;
    this.pendingInitialDone = true;
    if (this.initialIndex !== undefined && this.initialIndex >= 0 && this.initialIndex < count) {
      this.parkedExplicitly = true;
      this.setFollowing(false);
      const start = this.getItemStart(this.initialIndex);
      if (start !== undefined && this.initialOffsetInItem !== 0) {
        this.writeScrollDirect(Math.max(0, start + this.initialOffsetInItem));
      } else {
        this.virtualizer.scrollToIndex(this.initialIndex, { align: "start" });
      }
      this.captureParkedAnchor();
      return;
    }
    this.scrollToEnd();
  }

  private refreshSnapshot(emit: boolean): void {
    const items = this.virtualizer.getVirtualItems();
    const totalSize = this.virtualizer.getTotalSize();
    const showThreshold = this.virtualizer.options.scrollEndThreshold ?? 80;
    const scrollOffset = this.scrollElement ? this.scrollElement.scrollTop : (this.virtualizer.scrollOffset ?? 0);
    const viewportHeight = this.scrollElement?.clientHeight ?? this.virtualizer.scrollRect?.height ?? 0;
    const distanceFromEnd = this.scrollElement
      ? Math.max(0, totalSize - viewportHeight - scrollOffset)
      : this.virtualizer.getDistanceFromEnd();
    const isAtEnd = this.scrollElement ? distanceFromEnd <= showThreshold : true;
    if (!this.scrollElement || distanceFromEnd <= JUMP_HIDE_THRESHOLD) {
      this.jumpShownState = false;
    } else if (distanceFromEnd > showThreshold) {
      this.jumpShownState = true;
    }
    const next: ChatVirtualSnapshot = Object.freeze({
      virtualItems: items.length === 0 ? EMPTY_SNAPSHOT.virtualItems : Object.freeze([...items]),
      totalSize,
      isAtEnd,
      isFollowing: this.isFollowingState,
      jumpShown: this.jumpShownState,
      distanceFromEnd,
      scrollOffset,
    });
    if (sameSnapshot(this.snapshot, next)) return;
    this.snapshot = next;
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
    this.applyInitialPosition(this.virtualizer.options.count);
    this.lastKnownScrollTop = node.scrollTop;
    this.refreshSnapshot(true);

    const onScroll = () => {
      this.reconcileFromDom();
      if (this.pendingRafCheck !== undefined) {
        cancelAnimationFrame(this.pendingRafCheck);
      }
      this.pendingRafCheck = requestAnimationFrame(() => {
        this.pendingRafCheck = undefined;
        this.reconcileFromDom();
      });
    };

    const onWheel = (event: WheelEvent) => {
      if (event.deltaY < 0) {
        this.onUserInput?.();
        this.parkedExplicitly = false;
        this.setFollowing(false);
        this.captureParkedAnchor();
        this.refreshSnapshot(true);
      }
    };

    const onPointerDown = () => {
      this.clearPointerHoldTimer();
      this.pointerDown = true;
      this.pointerHoldActive = true;
      this.virtualizer.setOptions(this.buildOptions(this.latestOptions));
    };

    const onPointerUp = () => {
      if (!this.pointerDown) return;
      this.pointerDown = false;
      this.clearPointerHoldTimer();
      this.pointerHoldTimer = setTimeout(() => this.endPointerHold(), POINTER_HOLD_QUIET_MS);
    };

    node.addEventListener("scroll", onScroll, { passive: true });
    node.addEventListener("wheel", onWheel, { passive: true });
    node.addEventListener("pointerdown", onPointerDown, { passive: true });
    const ownerDoc = node.ownerDocument;
    ownerDoc.addEventListener("pointerup", onPointerUp, { passive: true });
    ownerDoc.addEventListener("pointercancel", onPointerUp, { passive: true });

    return () => {
      node.removeEventListener("scroll", onScroll);
      node.removeEventListener("wheel", onWheel);
      node.removeEventListener("pointerdown", onPointerDown);
      ownerDoc.removeEventListener("pointerup", onPointerUp);
      ownerDoc.removeEventListener("pointercancel", onPointerUp);
      if (this.pendingRafCheck !== undefined) {
        cancelAnimationFrame(this.pendingRafCheck);
        this.pendingRafCheck = undefined;
      }
      this.clearPointerHoldTimer();
      this.pointerDown = false;
      this.pointerHoldActive = false;
      unmount();
      if (this.scrollElement === node) {
        this.scrollElement = null;
        this.mounted = false;
      }
    };
  };

  updateOptions(opts: ChatVirtualizerOptions): void {
    const prevTotalSize = this.virtualizer.getTotalSize();
    const nextPaddingEnd = opts.paddingEnd ?? 0;
    const paddingEndChanged = nextPaddingEnd !== this.lastPaddingEnd;
    this.latestOptions = opts;
    this.lastPaddingEnd = nextPaddingEnd;
    this.onWriteScrollTop = opts.onWriteScrollTop;
    this.onFollowingChange = opts.onFollowingChange;
    this.onUserInput = opts.onUserInput;
    this.initialIndex = opts.initialIndex;
    this.initialOffsetInItem = opts.initialOffsetInItem ?? 0;
    this.virtualizer.setOptions(this.buildOptions(opts));
    this.virtualizer._willUpdate();
    this.applyInitialPosition(opts.count);
    const nextTotalSize = this.virtualizer.getTotalSize();
    if (this.mounted && opts.count > 0) {
      if (this.isFollowingState && !this.pointerHoldActive && (paddingEndChanged || nextTotalSize !== prevTotalSize)) {
        const viewportHeight = this.scrollElement?.clientHeight ?? 0;
        const latest = Math.max(0, nextTotalSize - viewportHeight);
        if (this.scrollElement && Math.abs(this.scrollElement.scrollTop - latest) > 0.5) {
          this.writeScrollDirect(latest);
        }
      } else if (!this.isFollowingState && nextTotalSize !== prevTotalSize) {
        this.reconcileParkedAnchorAfterResize();
      }
    }
    this.refreshSnapshot(true);
  }

  readonly measureElement = (node: HTMLElement | null): void => {
    this.virtualizer.measureElement(node);
  };

  readonly park = (): void => {
    this.parkedExplicitly = true;
    this.captureParkedAnchor();
    this.setFollowing(false);
    this.refreshSnapshot(true);
  };

  readonly isIndexVisible = (index: number): boolean => {
    const el = this.scrollElement;
    if (!el || el.clientHeight <= 0) return false;
    const item = this.virtualizer.measurementsCache[index];
    if (!item) return false;
    const top = el.scrollTop;
    const bottom = top + el.clientHeight;
    return item.start >= top && item.end <= bottom;
  };

  readonly scrollToEnd = (options?: { behavior?: ScrollBehavior }): void => {
    this.jumpShownState = false;
    this.parkedExplicitly = false;
    this.setFollowing(true);
    const viewportHeight = this.scrollElement?.clientHeight ?? this.virtualizer.scrollRect?.height ?? 0;
    const endOffset = Math.max(0, this.virtualizer.getTotalSize() - viewportHeight);
    this.virtualizer.scrollToOffset(endOffset, options);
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

  readonly getItemStart = (index: number): number | undefined => {
    const item = this.virtualizer.measurementsCache[index];
    return item ? item.start : undefined;
  };
}

export function useChatVirtualizer(options: ChatVirtualizerOptions): ChatVirtualizerHandle {
  const {
    count,
    getItemKey,
    estimateSize,
    overscan,
    paddingStart,
    paddingEnd,
    scrollEndThreshold,
    followOnAppend,
    onWriteScrollTop,
    onFollowingChange,
    onUserInput,
    initialIndex,
    initialOffsetInItem,
  } = options;
  const [store] = useState(() => new ChatVirtualStore(options));
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot, store.getServerSnapshot);

  // External system sync: push reactive list options into @tanstack/virtual-core before paint.
  useLayoutEffect(() => {
    store.updateOptions({
      count,
      getItemKey,
      estimateSize,
      overscan,
      paddingStart,
      paddingEnd,
      scrollEndThreshold,
      followOnAppend,
      onWriteScrollTop,
      onFollowingChange,
      onUserInput,
      initialIndex,
      initialOffsetInItem,
    });
  }, [
    store,
    count,
    getItemKey,
    estimateSize,
    overscan,
    paddingStart,
    paddingEnd,
    scrollEndThreshold,
    followOnAppend,
    onWriteScrollTop,
    onFollowingChange,
    onUserInput,
    initialIndex,
    initialOffsetInItem,
  ]);

  const viewportRef = useCallback(
    (node: HTMLDivElement | null) => {
      return store.attach(node);
    },
    [store],
  );

  return {
    snapshot,
    getSnapshot: store.getSnapshot,
    viewportRef,
    measureElement: store.measureElement,
    scrollToEnd: store.scrollToEnd,
    scrollToIndex: store.scrollToIndex,
    scrollToOffset: store.scrollToOffset,
    park: store.park,
    isIndexVisible: store.isIndexVisible,
    getScrollElement: store.getScrollElement,
    getVirtualItemForOffset: store.getVirtualItemForOffset,
    getItemStart: store.getItemStart,
  };
}
