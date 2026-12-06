// React Compiler-clean adapter around @tanstack/virtual-core configured for chat timelines
// (anchorTo: "end", followOnAppend, measureElement, useCachedMeasurements).
//
// Why this wraps Virtualizer directly instead of stock useVirtualizer():
// Stock useVirtualizer() mutates and reads its Virtualizer instance during render, which triggers
// react-hooks-js/incompatible-library and forces React Compiler to skip every calling component.
// This store exposes immutable snapshots via useSyncExternalStore and binds the scroll viewport
// through a React 19 ref cleanup callback, keeping 100% of callers compiler-optimizable.
import { useCallback, useLayoutEffect, useState, useSyncExternalStore } from "react";
import type { ChatVirtualizerHandle, ChatVirtualizerOptions } from "./chatVirtualMeasure";
import { ChatVirtualStore } from "./chatVirtualStore";

export type {
  ChatVirtualSnapshot,
  ChatVirtualizerHandle,
  ChatVirtualizerOptions,
  ScrollToIndexOptions,
  VirtualKey,
} from "./chatVirtualMeasure";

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

  // Keep scrollTop atomic with React's DOM commit of spacer height and item tops before paint.
  useLayoutEffect(() => {
    store.syncScrollAfterCommit(snapshot.totalSize);
  }, [store, snapshot.totalSize]);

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
