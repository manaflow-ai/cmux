import { useEffectEvent, useLayoutEffect, type RefObject } from "react";
import { flushSync } from "react-dom";
import { observeElementResize } from "../ui/sharedResizeObserver";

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
    let lastWidth = Math.round(viewer.clientWidth);
    if (lastWidth > 0) report(lastWidth);
    return observeElementResize(viewer, (entry) => {
      const raw = entry?.contentRect?.width;
      const measured = Math.round(raw && raw > 0 ? raw : viewer.clientWidth);
      if (measured <= 0 || measured === lastWidth) return;
      lastWidth = measured;
      return () => {
        flushSync(() => report(measured));
      };
    });
  }, [viewerRef]);
}
