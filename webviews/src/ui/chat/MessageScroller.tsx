// Composable MessageScroller primitives following shadcn Base UI chat anatomy
// (MessageScrollerProvider -> MessageScroller -> MessageScrollerViewport ->
// MessageScrollerContent -> MessageScrollerItem + MessageScrollerButton),
// backed solely by TanStack Virtual (@tanstack/virtual-core) so exactly ONE scroll writer
// owns scrollTop, prepend anchoring, follow-on-append, and row measurement.
import { useLayoutEffect, useRef, type CSSProperties, type HTMLAttributes, type ReactNode, type Ref } from "react";
import type { VirtualItem } from "@tanstack/react-virtual";
import { cx } from "../cx";
import { MessageScrollerContext, useMessageScroller } from "./messageScrollerContext";
import type { ChatVirtualStore } from "./chatVirtualStore";
import {
  useChatVirtualCommitSync,
  useChatVirtualOptionsSync,
  useChatVirtualStore,
  type ChatVirtualizerOptions,
  type ScrollToIndexOptions,
  type VirtualKey,
} from "./useChatVirtualizer";

export type MessageScrollerProviderProps = {
  count: number;
  items?: readonly unknown[];
  getItemKey: (index: number) => VirtualKey;
  estimateSize: (index: number) => number;
  /** Optional index lookup by durable messageId for scrollToMessage(id). */
  getIndexById?: (messageId: string) => number;
  /** Optional predicate distinguishing durable content rows from ephemeral boundary dividers. */
  isStableAnchorIndex?: (index: number) => boolean;
  overscan?: number;
  paddingStart?: number;
  paddingEnd?: number;
  scrollEndThreshold?: number;
  autoScroll?: boolean | ScrollBehavior;
  onWriteScrollTop?: (element: HTMLElement, top: number) => void;
  onFollowingChange?: (following: boolean) => void;
  onUserInput?: () => void;
  onWheelUpAtTop?: () => void;
  tailAnchorIndex?: number;
  tailAnchorKey?: VirtualKey;
  working?: boolean;
  seatAtBottomWhenShort?: boolean;
  initialIndex?: number;
  initialOffsetInItem?: number;
  children: ReactNode;
};

function MessageScrollerOptionsSync({ store, options }: { store: ChatVirtualStore; options: ChatVirtualizerOptions }) {
  useChatVirtualOptionsSync(store, options);
  return null;
}

function MessageScrollerCommitSync({ store, totalSize }: { store: ChatVirtualStore; totalSize: number }) {
  useChatVirtualCommitSync(store, totalSize);
  return null;
}

export function MessageScrollerProvider({
  count,
  items,
  getItemKey,
  estimateSize,
  getIndexById,
  isStableAnchorIndex,
  overscan,
  paddingStart,
  paddingEnd,
  scrollEndThreshold,
  autoScroll = true,
  onWriteScrollTop,
  onFollowingChange,
  onUserInput,
  onWheelUpAtTop,
  tailAnchorIndex,
  tailAnchorKey,
  working,
  seatAtBottomWhenShort,
  initialIndex,
  initialOffsetInItem,
  children,
}: MessageScrollerProviderProps) {
  const storeOptions: ChatVirtualizerOptions = {
    count,
    items,
    getItemKey,
    estimateSize,
    getIndexById,
    isStableAnchorIndex,
    overscan,
    paddingStart,
    paddingEnd,
    scrollEndThreshold,
    followOnAppend: autoScroll,
    onWriteScrollTop,
    onFollowingChange,
    onUserInput,
    onWheelUpAtTop,
    tailAnchorIndex,
    tailAnchorKey,
    working,
    seatAtBottomWhenShort,
    initialIndex,
    initialOffsetInItem,
  };
  const { store, virtualizer } = useChatVirtualStore(storeOptions);

  const scrollToMessage = (messageId: string, options?: ScrollToIndexOptions): boolean => {
    const idx = getIndexById ? getIndexById(messageId) : -1;
    if (idx < 0) return false;
    virtualizer.scrollToIndex(idx, { align: "center", ...options });
    return true;
  };
  const contextValue = {
    virtualizer,
    scrollToMessage,
    scrollToEnd: virtualizer.scrollToEnd,
    isAtEnd: virtualizer.snapshot.isAtEnd,
    distanceFromEnd: virtualizer.snapshot.distanceFromEnd,
  };

  return (
    <MessageScrollerContext.Provider value={contextValue}>
      <MessageScrollerOptionsSync store={store} options={storeOptions} />
      <MessageScrollerCommitSync store={store} totalSize={virtualizer.snapshot.totalSize} />
      {children}
    </MessageScrollerContext.Provider>
  );
}

export function MessageScroller({ className, children, ...rest }: HTMLAttributes<HTMLDivElement>) {
  return (
    <div className={cx("ui-message-scroller", className)} {...rest}>
      {children}
    </div>
  );
}

export type MessageScrollerViewportProps = HTMLAttributes<HTMLDivElement> & {
  /** Optional extra ref callback (e.g. for keyboard/wheel listeners or scroll edge observers). */
  viewportExtraRef?: Ref<HTMLDivElement>;
};

function assignRef<T>(ref: Ref<T> | undefined, value: T | null): (() => void) | void {
  if (typeof ref === "function") return ref(value) ?? undefined;
  if (ref && typeof ref === "object") {
    (ref as { current: T | null }).current = value;
  }
  return undefined;
}

export function MessageScrollerViewport({
  className,
  children,
  viewportExtraRef,
  ...rest
}: MessageScrollerViewportProps) {
  const { virtualizer } = useMessageScroller();
  const { viewportRef } = virtualizer;

  const attachViewport = (node: HTMLDivElement | null) => {
    const cleanupVirtual = viewportRef(node);
    const cleanupExtra = assignRef(viewportExtraRef, node);
    return () => {
      if (typeof cleanupExtra === "function") cleanupExtra();
      if (typeof cleanupVirtual === "function") cleanupVirtual();
      assignRef(viewportExtraRef, null);
    };
  };

  return (
    <div
      ref={viewportExtraRef ? attachViewport : viewportRef}
      className={cx("ui-message-scroller-viewport", className)}
      {...rest}
    >
      {children}
    </div>
  );
}

export type MessageScrollerContentProps = Omit<HTMLAttributes<HTMLDivElement>, "children"> & {
  children: (items: readonly VirtualItem[]) => ReactNode;
};

export function MessageScrollerContent({ className, style, children, ...rest }: MessageScrollerContentProps) {
  const { virtualizer } = useMessageScroller();
  const { totalSize, virtualItems } = virtualizer.snapshot;
  const mergedStyle: CSSProperties = {
    position: "relative",
    width: "100%",
    height: `${totalSize}px`,
    ...style,
  };
  return (
    <div className={cx("ui-message-scroller-content", className)} style={mergedStyle} {...rest}>
      {children(virtualItems)}
    </div>
  );
}

export type MessageScrollerItemProps = HTMLAttributes<HTMLElement> & {
  as?: "div" | "article";
  virtualItem: VirtualItem;
  itemKey?: VirtualKey;
  messageId?: string;
  /** Changing this key synchronously re-measures an already-mounted item before paint (zero 1-frame overlap). */
  measureKey?: string | number;
  /** Role-independent turn/group-chat anchor marker (shadcn #group-chat pattern). */
  scrollAnchor?: boolean;
};

export function MessageScrollerItem({
  as = "div",
  virtualItem,
  itemKey,
  messageId,
  measureKey,
  scrollAnchor = false,
  className,
  style,
  children,
  ...rest
}: MessageScrollerItemProps) {
  const { virtualizer } = useMessageScroller();
  const { measureElement, remeasureElement } = virtualizer;
  const itemNodeRef = useRef<HTMLElement | null>(null);
  const prevMeasureRef = useRef<{ key: string | number | undefined; index: number } | null>(null);
  const attachItem = (node: HTMLElement | null) => {
    itemNodeRef.current = node;
    const cleanup = measureElement(node);
    if (!node) return;
    return () => {
      if (itemNodeRef.current === node) itemNodeRef.current = null;
      cleanup?.();
    };
  };

  // Re-measure already-mounted rows synchronously before paint only when structural measureKey/index changes.
  // Streaming text growth is reported asynchronously by ResizeObserver with zero commit layout reads.
  useLayoutEffect(() => {
    const prev = prevMeasureRef.current;
    prevMeasureRef.current = { key: measureKey, index: virtualItem.index };
    if (prev && (prev.key !== measureKey || prev.index !== virtualItem.index) && itemNodeRef.current) {
      remeasureElement(itemNodeRef.current);
    }
  }, [remeasureElement, measureKey, virtualItem.index]);

  // Use integral top + fractional marginTop (not translateY) so WebKit drag-selection under UI zoom
  // and large 100k-row offsets stay exact with zero transform containing-block side effects.
  const integralTop = Math.floor(virtualItem.start);
  const fraction = virtualItem.start - integralTop;
  const positionedStyle: CSSProperties = {
    position: "absolute",
    top: integralTop,
    ...(fraction !== 0 ? { marginTop: fraction } : {}),
    ...style,
  };
  const resolvedKey = itemKey ?? virtualItem.key;
  const sharedProps = {
    ref: attachItem,
    "data-index": virtualItem.index,
    "data-virtual-key": String(resolvedKey),
    ...(messageId !== undefined ? { "data-row-id": messageId } : {}),
    "data-scroll-anchor": scrollAnchor ? "true" : undefined,
    className,
    style: positionedStyle,
    ...rest,
  };
  if (as === "article") {
    return <article {...sharedProps}>{children}</article>;
  }
  return <div {...sharedProps}>{children}</div>;
}

export type MessageScrollerButtonProps = {
  children: (state: { shown: boolean; scrollToEnd: () => void }) => ReactNode;
};

export function MessageScrollerButton({ children }: MessageScrollerButtonProps) {
  const { virtualizer, scrollToEnd } = useMessageScroller();
  return <>{children({ shown: virtualizer.snapshot.jumpShown, scrollToEnd: () => scrollToEnd() })}</>;
}
