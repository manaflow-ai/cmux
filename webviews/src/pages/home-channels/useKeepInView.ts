// Keeps the keyboard's current row in view: when `key` changes, the row with that `data-key`
// scrolls to the nearest edge (no jump when it is already visible). One narrow layout effect on
// the key alone; the timeline's virtual window renders rows near the viewport, so the next row
// of j/k is always in the DOM.
import { useLayoutEffect, type RefObject } from "react";
import { cssEscape } from "../../cssEscape";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

export function useKeepInView(scroller: RefObject<HTMLElement | null>, key: string | undefined): void {
  useLayoutEffect(() => {
    if (!key) return;
    const host = scroller.current;
    if (!host) return;
    const scrollCurrent = () => {
      const row = scroller.current?.querySelector<HTMLElement>(`[data-key="${cssEscape(key)}"]`);
      row?.scrollIntoView({ block: "nearest" });
    };
    const doc = host.ownerDocument;
    if (isPageHidden(doc)) {
      let stop: (() => void) | null = null;
      stop = onPageVisibilityChange((hidden) => {
        if (hidden) return;
        const cancel = stop;
        stop = null;
        cancel?.();
        if (scroller.current?.isConnected) scrollCurrent();
      }, doc);
      return () => {
        stop?.();
        stop = null;
      };
    }
    scrollCurrent();
  }, [scroller, key]);
}
