// React Compiler-clean adapter around @tanstack/virtual-core configured for chat timelines
// (anchorTo: "end", followOnAppend, measureElement, useCachedMeasurements).
//
// Why this wraps Virtualizer directly instead of stock useVirtualizer():
// Stock useVirtualizer() mutates and reads its Virtualizer instance during render, which triggers
// react-hooks-js/incompatible-library and forces React Compiler to skip every calling component.
// This store exposes immutable snapshots via useSyncExternalStore and binds the scroll viewport
// through a React 19 ref cleanup callback, keeping 100% of callers compiler-optimizable.
import { useLayoutEffect, useState, useSyncExternalStore } from "react";
import type { ChatVirtualSnapshot, ChatVirtualizerHandle, ChatVirtualizerOptions } from "./chatVirtualMeasure";
import { ChatVirtualStore } from "./chatVirtualStore";

export type {
  ChatVirtualSnapshot,
  ChatVirtualizerHandle,
  ChatVirtualizerOptions,
  ScrollToIndexOptions,
  VirtualKey,
} from "./chatVirtualMeasure";

export function useChatVirtualOptionsSync(store: ChatVirtualStore, options: ChatVirtualizerOptions): void {
  const {
    count,
    items,
    getItemKey,
    estimateSize,
    getIndexById,
    overscan,
    paddingStart,
    paddingEnd,
    scrollEndThreshold,
    followOnAppend,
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
  } = options;

  // External system sync: push reactive list options into @tanstack/virtual-core before paint.
  useLayoutEffect(() => {
    store.updateOptions({
      count,
      items,
      getItemKey,
      estimateSize,
      getIndexById,
      overscan,
      paddingStart,
      paddingEnd,
      scrollEndThreshold,
      followOnAppend,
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
    });
  }, [
    store,
    count,
    items,
    getItemKey,
    estimateSize,
    getIndexById,
    overscan,
    paddingStart,
    paddingEnd,
    scrollEndThreshold,
    followOnAppend,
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
  ]);
}

export function useChatVirtualCommitSync(store: ChatVirtualStore, totalSize: number): void {
  // Keep scrollTop atomic with React's DOM commit of spacer height and measured item tops before paint.
  useLayoutEffect(() => {
    store.syncScrollAfterCommit(totalSize);
  }, [store, totalSize]);
}

function createVirtualizerHandle(store: ChatVirtualStore, snapshot: ChatVirtualSnapshot): ChatVirtualizerHandle {
  return {
    snapshot,
    getSnapshot: store.getSnapshot,
    viewportRef: store.attach,
    measureElement: store.measureElement,
    remeasureElement: store.remeasureElement,
    scrollToEnd: store.scrollToEnd,
    scrollToIndex: store.scrollToIndex,
    scrollToOffset: store.scrollToOffset,
    jumpToRow: store.jumpToRow,
    clearPendingJump: store.clearPendingJump,
    park: store.park,
    isIndexVisible: store.isIndexVisible,
    getScrollElement: store.getScrollElement,
    getVirtualItemForOffset: store.getVirtualItemForOffset,
    getItemStart: store.getItemStart,
    getItemEnd: store.getItemEnd,
  };
}

export function useChatVirtualStore(options: ChatVirtualizerOptions): {
  store: ChatVirtualStore;
  virtualizer: ChatVirtualizerHandle;
} {
  const [store] = useState(() => new ChatVirtualStore(options));
  const snapshot = useSyncExternalStore(store.subscribe, store.getSnapshot, store.getServerSnapshot);
  return { store, virtualizer: createVirtualizerHandle(store, snapshot) };
}

export function useChatVirtualizer(options: ChatVirtualizerOptions): ChatVirtualizerHandle {
  const { store, virtualizer } = useChatVirtualStore(options);
  useChatVirtualOptionsSync(store, options);
  useChatVirtualCommitSync(store, virtualizer.snapshot.totalSize);
  return virtualizer;
}
