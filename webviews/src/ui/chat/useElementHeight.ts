// External-store observer for a single container element's border-box height (e.g. composer dock).
// Never attached to transcript rows — keeps row rendering 100% free of ResizeObservers.
import { useCallback, useSyncExternalStore } from "react";

function measureHeight(element: HTMLElement | null | undefined): number {
  if (!element) return 0;
  return Math.round(element.getBoundingClientRect().height);
}

export function useElementHeight(element: HTMLElement | null | undefined): number {
  const subscribe = useCallback(
    (onStoreChange: () => void) => {
      if (!element || typeof ResizeObserver === "undefined") return () => {};
      const observer = new ResizeObserver(() => {
        onStoreChange();
      });
      observer.observe(element);
      return () => {
        observer.disconnect();
      };
    },
    [element],
  );

  const getSnapshot = useCallback(() => measureHeight(element), [element]);

  return useSyncExternalStore(subscribe, getSnapshot, () => 0);
}
