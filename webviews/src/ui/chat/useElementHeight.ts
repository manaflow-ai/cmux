// External-store observer for a single container element's border-box height (e.g. composer dock).
// Never attached to transcript rows — keeps row rendering 100% free of ResizeObservers.
import { useSyncExternalStore } from "react";

type HeightStore = {
  subscribe: (onStoreChange: () => void) => () => void;
  getSnapshot: () => number;
};

const EMPTY_STORE: HeightStore = {
  subscribe: () => () => {},
  getSnapshot: () => 0,
};

const elementStores = new WeakMap<HTMLElement, HeightStore>();

function getHeightStore(element: HTMLElement | null | undefined): HeightStore {
  if (!element) return EMPTY_STORE;
  let store = elementStores.get(element);
  if (!store) {
    store = {
      subscribe: (onStoreChange) => {
        if (typeof ResizeObserver === "undefined") return () => {};
        const observer = new ResizeObserver(() => {
          onStoreChange();
        });
        observer.observe(element);
        return () => {
          observer.disconnect();
        };
      },
      getSnapshot: () => Math.round(element.getBoundingClientRect().height),
    };
    elementStores.set(element, store);
  }
  return store;
}

export function useElementHeight(element: HTMLElement | null | undefined): number {
  const store = getHeightStore(element);
  return useSyncExternalStore(store.subscribe, store.getSnapshot, EMPTY_STORE.getSnapshot);
}
