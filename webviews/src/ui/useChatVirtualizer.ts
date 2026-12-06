import { useLayoutEffect, useReducer, useRef, useState } from "react";
import { flushSync } from "react-dom";
import { observeElementOffset, useVirtualizer, type ScrollToOptions, type VirtualItem } from "@tanstack/react-virtual";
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
};

export type ChatVirtualizerApi = {
  measureElement: (node: Element | null) => void;
  getVirtualItems: () => VirtualItem[];
  getMeasurements: () => VirtualItem[];
  getOffsetForIndex: (
    index: number,
    align?: ScrollToOptions["align"],
  ) => readonly [number, "auto" | "start" | "end" | "center"] | undefined;
  scrollToOffset: (toOffset: number, options?: ScrollToOptions) => void;
  scrollToIndex: (index: number, options?: ScrollToOptions) => void;
  scrollToEnd: (options?: { behavior?: ScrollBehavior }) => void;
  syncOffset: (offset: number) => void;
  cancelScroll: () => void;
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
  // A followed view's rows grow in place before paint (Leo, 2026-10-21: "when we're at the bottom and
  // the new stuff sends in, it still jitters"). TanStack Virtual measures a grown row in its
  // ResizeObserver and asks for the end-anchored scroll adjustment there, but the spacer only takes
  // the new total size when React renders, which it schedules after the paint (`notify(false)`). The
  // adjustment clamps at the old end, so one frame drew the new line or row lower, into the room over
  // the composer, and the next rose by it: 20 to 104 px down then up (agent-pane-bottom-jitter-probe).
  // While the view follows the end, a total size that moved since the last render renders now, in a
  // microtask of the same observer callback: TanStack Virtual's clamp retry and the transcript's
  // pin to the end run before that frame paints. One render per observer delivery at most.
  const [, renderNow] = useReducer((count: number) => count + 1, 0);
  const renderedTotal = useRef(0);
  const following = useRef(false);
  const flushQueued = useRef(false);
  const virtualizer = useVirtualizer({
    count: options.count,
    getScrollElement: options.getScrollElement,
    estimateSize: options.estimateSize,
    getItemKey: options.getItemKey,
    measureElement: options.measureElement,
    anchorTo: "end",
    followOnAppend: options.followOnAppend,
    scrollEndThreshold: options.scrollEndThreshold,
    overscan: options.overscan,
    paddingStart: options.paddingStart,
    paddingEnd: options.paddingEnd,
    ...(options.initialOffset !== undefined ? { initialOffset: options.initialOffset } : {}),
    onChange: (instance, sync) => {
      if (sync || flushQueued.current || !following.current) return;
      if (Math.abs(instance.getTotalSize() - renderedTotal.current) < 0.5) return;
      flushQueued.current = true;
      queueMicrotask(() => {
        flushQueued.current = false;
        if (following.current && Math.abs(instance.getTotalSize() - renderedTotal.current) >= 0.5) flushSync(renderNow);
      });
    },
    observeElementOffset: (instance, cb) => {
      syncOffsetRef.current = (offset: number) => cb(offset, false);
      const cleanup = observeElementOffset(instance, cb);
      return () => {
        syncOffsetRef.current = null;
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
        syncOffsetRef.current?.(el.scrollTop);
      }
    },
  });

  const latestRef = useRef(virtualizer);
  useLayoutEffect(() => {
    latestRef.current = virtualizer;
    renderedTotal.current = virtualizer.getTotalSize();
    following.current = options.scrollEndThreshold >= 0;
  });

  const [api] = useState<ChatVirtualizerApi>(() => ({
    measureElement: (node) => latestRef.current.measureElement(node),
    getVirtualItems: () => latestRef.current.getVirtualItems(),
    getMeasurements: () => latestRef.current.measurementsCache,
    getOffsetForIndex: (index, align) => latestRef.current.getOffsetForIndex(index, align),
    scrollToOffset: (toOffset, opts) => latestRef.current.scrollToOffset(toOffset, opts),
    scrollToIndex: (index, opts) => latestRef.current.scrollToIndex(index, opts),
    scrollToEnd: (opts) => latestRef.current.scrollToEnd(opts),
    syncOffset: (offset) => syncOffsetRef.current?.(offset),
    cancelScroll: () => latestRef.current.cancelScroll(),
    measure: () => latestRef.current.measure(),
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
