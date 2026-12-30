import { useEffectEvent, useLayoutEffect, type RefObject } from "react";
import { flushSync } from "react-dom";
import { observeElementResize } from "../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";

/**
 * Measures the diff viewer's width before first paint (`useLayoutEffect`) and on every subsequent
 * resize so a narrow split pane (< SPLIT_MIN_WIDTH) opens directly in unified layout instead of
 * painting split and snapping after the first ResizeObserver delivery. Zero-width observations
 * (hidden/parked tabs) are ignored so hiding a narrow pane never flips it back to split.
 */
export function useDiffViewerWidth(viewerRef: RefObject<HTMLElement | null>, onWidth: (width: number) => void): void {
  const report = useEffectEvent(onWidth);
  useLayoutEffect(() => {
    const viewer = viewerRef.current;
    if (!viewer) return;
    const doc = viewer.ownerDocument;
    let lastWidth = Math.round(viewer.clientWidth);
    let pending = false;
    if (lastWidth > 0) report(lastWidth);
    const stopResize = observeElementResize(viewer, (entry) => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      pending = false;
      const raw = entry?.contentRect?.width;
      const measured = Math.round(raw && raw > 0 ? raw : viewer.clientWidth);
      if (measured <= 0 || measured === lastWidth) return;
      lastWidth = measured;
      return () => {
        flushSync(() => report(measured));
      };
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pending) return;
      pending = false;
      const measured = Math.round(viewer.clientWidth);
      if (measured <= 0 || measured === lastWidth) return;
      lastWidth = measured;
      report(measured);
    }, doc);
    return () => {
      stopResize();
      stopVisibility();
    };
  }, [viewerRef]);
}
