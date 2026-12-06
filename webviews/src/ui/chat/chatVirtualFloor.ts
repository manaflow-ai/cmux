// Tail-hold floor (#66758), short-page bottom-seating (#51174), DOM node registration,
// and JSDOM fallback ResizeObserver for ChatVirtualStore.
import type { Virtualizer } from "@tanstack/react-virtual";
import {
  DOM_MEASURED_NODES,
  measureChatElement,
  measureChatElementSync,
  type ChatVirtualizerOptions,
  type VirtualKey,
} from "./chatVirtualMeasure";

const TAIL_MOVED_PX = 0.5;

export type TailHoldState = {
  anchorKey: VirtualKey;
  tail: number;
  hold: number;
};

export type FloorPaddingResult = {
  tailHold: TailHoldState | undefined;
  extraPaddingEnd: number;
  extraPaddingStart: number;
};

export function computeFloorPadding(args: {
  virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
  scrollElement: HTMLDivElement | null;
  isFollowing: boolean;
  allowArmHold: boolean;
  opts: ChatVirtualizerOptions;
  prevTailHold: TailHoldState | undefined;
}): FloorPaddingResult {
  const { virtualizer, scrollElement, isFollowing, allowArmHold, opts, prevTailHold } = args;
  virtualizer.getTotalSize();
  const cache = virtualizer.measurementsCache;
  let tailHold: TailHoldState | undefined;
  let extraPaddingEnd = 0;

  if (
    isFollowing &&
    opts.count > 0 &&
    opts.tailAnchorKey !== undefined &&
    opts.tailAnchorIndex !== undefined &&
    opts.tailAnchorIndex >= 0 &&
    opts.tailAnchorIndex < opts.count &&
    cache.length >= opts.count
  ) {
    const anchorItem = cache[opts.tailAnchorIndex];
    const lastItem = cache[opts.count - 1];
    if (anchorItem && lastItem) {
      const tail = Math.max(0, lastItem.end - anchorItem.start);
      const same = prevTailHold !== undefined && prevTailHold.anchorKey === opts.tailAnchorKey;
      const change = same ? tail - prevTailHold.tail : 0;
      const gave = allowArmHold && change < -TAIL_MOVED_PX && opts.working === true ? -change : 0;
      const grew = change > TAIL_MOVED_PX ? change : 0;
      const hold = same ? Math.max(0, prevTailHold.hold + gave - grew) : 0;
      tailHold = { anchorKey: opts.tailAnchorKey, tail, hold };
      extraPaddingEnd = hold;
    } else if (prevTailHold && prevTailHold.anchorKey === opts.tailAnchorKey) {
      tailHold = prevTailHold;
      extraPaddingEnd = prevTailHold.hold;
    }
  }

  const baseStart = opts.paddingStart ?? 0;
  const baseEnd = opts.paddingEnd ?? 0;
  const rowsHeight =
    opts.count > 0 && cache.length >= opts.count ? Math.max(0, cache[opts.count - 1]!.end - cache[0]!.start) : 0;
  const viewportHeight = scrollElement?.clientHeight ?? virtualizer.scrollRect?.height ?? 0;
  const extraPaddingStart =
    opts.seatAtBottomWhenShort && opts.count > 0 && viewportHeight > 0
      ? Math.max(0, viewportHeight - (baseStart + rowsHeight + baseEnd + extraPaddingEnd))
      : 0;

  return { tailHold, extraPaddingEnd, extraPaddingStart };
}

export class ChatFloorController {
  readonly mountedNodes = new Map<string, HTMLElement>();
  readonly observedNodes = new WeakSet<HTMLElement>();
  extraPaddingStart = 0;
  extraPaddingEnd = 0;
  private tailHoldState: TailHoldState | undefined = undefined;
  private reconciling = false;
  private measuringInitialMount = false;
  private fallbackObserver: ResizeObserver | null = null;

  attachViewport(scrollElement: HTMLDivElement, virtualizer: Virtualizer<HTMLDivElement, HTMLElement>): void {
    this.detachViewport();
    const GlobalRO = globalThis.ResizeObserver;
    const winRO = scrollElement.ownerDocument?.defaultView?.ResizeObserver;
    if (typeof GlobalRO !== "function" || GlobalRO === winRO) return;
    const observer = new GlobalRO((entries) => {
      for (const entry of entries) {
        const node = entry.target as HTMLElement;
        if (!node.isConnected) {
          observer.unobserve(node);
          continue;
        }
        const index = Number(node.getAttribute("data-index"));
        if (!Number.isFinite(index) || index < 0 || index >= virtualizer.options.count) continue;
        virtualizer.resizeItem(index, measureChatElement(node, entry, virtualizer));
      }
    });
    this.fallbackObserver = observer;
  }

  detachViewport(): void {
    this.fallbackObserver?.disconnect();
    this.fallbackObserver = null;
  }

  clearMountedNodes(): void {
    this.mountedNodes.clear();
  }

  canArmHold(pendingInitialDone: boolean): boolean {
    return pendingInitialDone && !this.measuringInitialMount;
  }

  private runInitialMeasure(run: () => void): void {
    const prev = this.measuringInitialMount;
    this.measuringInitialMount = true;
    try {
      run();
    } finally {
      this.measuringInitialMount = prev;
    }
  }

  private observeAndMeasureInitial(
    virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
    node: HTMLElement,
    index: number,
  ): void {
    this.runInitialMeasure(() => {
      virtualizer.measureElement(node);
      this.fallbackObserver?.observe(node, { box: "border-box" });
      this.observedNodes.add(node);
      // TanStack Virtual skips synchronous measurement inside measureElement() while isScrolling === true.
      // Measure newly mounted rows once before paint so upward scrolling adjusts scrollTop atomically.
      if (!DOM_MEASURED_NODES.has(node)) {
        const measured = measureChatElementSync(node, virtualizer);
        if (measured !== undefined) {
          DOM_MEASURED_NODES.add(node);
          virtualizer.resizeItem(index, measured);
        }
      }
    });
  }

  attachNode(
    node: HTMLElement | null,
    mounted: boolean,
    virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  ): (() => void) | void {
    if (!node) {
      for (const [key, el] of this.mountedNodes) {
        if (!el.isConnected) this.mountedNodes.delete(key);
      }
      if (mounted) virtualizer.measureElement(null);
      return;
    }
    const keyAttr = node.getAttribute("data-virtual-key");
    if (keyAttr !== null) this.mountedNodes.set(keyAttr, node);
    const index = Number(node.getAttribute("data-index"));
    if (
      mounted &&
      !this.observedNodes.has(node) &&
      Number.isFinite(index) &&
      index >= 0 &&
      index < virtualizer.options.count &&
      (keyAttr === null || String(virtualizer.options.getItemKey(index)) === keyAttr)
    ) {
      this.observeAndMeasureInitial(virtualizer, node, index);
    }
    if (keyAttr === null) return;
    return () => {
      this.fallbackObserver?.unobserve(node);
      if (this.mountedNodes.get(keyAttr) === node) this.mountedNodes.delete(keyAttr);
    };
  }

  remeasureNode(
    node: HTMLElement | null,
    mounted: boolean,
    virtualizer: Virtualizer<HTMLDivElement, HTMLElement>,
  ): void {
    if (!node || !mounted) return;
    const keyAttr = node.getAttribute("data-virtual-key");
    const index = Number(node.getAttribute("data-index"));
    if (!Number.isFinite(index) || index < 0 || index >= virtualizer.options.count) return;
    if (keyAttr !== null && String(virtualizer.options.getItemKey(index)) !== keyAttr) return;
    if (!this.observedNodes.has(node)) {
      this.observeAndMeasureInitial(virtualizer, node, index);
      return;
    }
    const measured = measureChatElementSync(node, virtualizer);
    if (measured !== undefined) virtualizer.resizeItem(index, measured);
  }

  reconcileNodes(virtualizer: Virtualizer<HTMLDivElement, HTMLElement>): void {
    if (this.mountedNodes.size === 0) return;
    for (const item of virtualizer.getVirtualItems()) {
      const key = String(item.key);
      const node = this.mountedNodes.get(key);
      if (!node || !node.isConnected) {
        this.mountedNodes.delete(key);
        continue;
      }
      if (!this.observedNodes.has(node) && Number(node.getAttribute("data-index")) === item.index) {
        this.observeAndMeasureInitial(virtualizer, node, item.index);
        continue;
      }
      const measured = measureChatElementSync(node, virtualizer);
      if (measured !== undefined && Math.abs(measured - item.size) > 0.25) {
        virtualizer.resizeItem(item.index, measured);
      }
    }
  }

  sync(args: {
    virtualizer: Virtualizer<HTMLDivElement, HTMLElement>;
    scrollElement: HTMLDivElement | null;
    isFollowing: boolean;
    allowArmHold: boolean;
    opts: ChatVirtualizerOptions;
    applyPadding: () => void;
  }): void {
    if (this.reconciling) return;
    this.reconciling = true;
    try {
      const next = computeFloorPadding({
        virtualizer: args.virtualizer,
        scrollElement: args.scrollElement,
        isFollowing: args.isFollowing,
        allowArmHold: args.allowArmHold,
        opts: args.opts,
        prevTailHold: this.tailHoldState,
      });
      this.tailHoldState = next.tailHold;
      if (
        Math.abs(next.extraPaddingEnd - this.extraPaddingEnd) > 0.25 ||
        Math.abs(next.extraPaddingStart - this.extraPaddingStart) > 0.25
      ) {
        this.extraPaddingEnd = next.extraPaddingEnd;
        this.extraPaddingStart = next.extraPaddingStart;
        args.applyPadding();
      }
    } finally {
      this.reconciling = false;
    }
  }
}
