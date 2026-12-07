import { useLayoutEffect, useRef, useState } from "react";
import {
  observeElementOffset,
  observeElementRect,
  useVirtualizer,
  type Rect,
  type ScrollToOptions,
  type VirtualItem,
} from "@tanstack/react-virtual";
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
  initialRect?: Rect;
  onProgrammaticWrite?: (landed: number) => void;
};

export type ChatVirtualizerApi = {
  measureElement: (node: Element | null) => void;
  /** Measures a mounted row now, also while the list scrolls (`measureElement` skips that). */
  remeasureElement: (node: Element) => void;
  getVirtualItems: () => VirtualItem[];
  getMeasurements: () => VirtualItem[];
  getTotalSize: () => number;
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
  const fallbackRectRef = useRef<Rect | undefined>(options.initialRect);
  const onProgrammaticWriteRef = useRef(options.onProgrammaticWrite);
  useLayoutEffect(() => {
    fallbackRectRef.current = options.initialRect;
    onProgrammaticWriteRef.current = options.onProgrammaticWrite;
  });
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
        onProgrammaticWriteRef.current?.(el.scrollTop);
      }
    },
  });

  const latestRef = useRef(virtualizer);
  useLayoutEffect(() => {
    latestRef.current = virtualizer;
  });

  const [api] = useState<ChatVirtualizerApi>(() => ({
    measureElement: (node) => latestRef.current.measureElement(node),
    remeasureElement: (node) => {
      const instance = latestRef.current;
      // Registers and observes the node, and resizes it unless the person is scrolling.
      instance.measureElement(node);
      // That skipped resize: a cleared size with a box that does not change gets no ResizeObserver
      // entry after it, so the row kept its estimate. During a scroll command it resized already.
      if (!instance.isScrolling || !node.isConnected) return;
      const index = instance.indexFromElement(node);
      if (index < 0 || index >= instance.options.count) return;
      const size = instance.options.measureElement(node, undefined, instance);
      if (instance.itemSizeCache.get(instance.options.getItemKey(index)) !== size) instance.resizeItem(index, size);
    },
    getVirtualItems: () => latestRef.current.getVirtualItems(),
    getMeasurements: () => latestRef.current.measurementsCache,
    getTotalSize: () => latestRef.current.getTotalSize(),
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
