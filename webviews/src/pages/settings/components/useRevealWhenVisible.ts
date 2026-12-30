import { useLayoutEffect, type RefObject } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/** Scroll `target` into view when `ready` is true, deferring while the page is hidden
 *  and replaying once when the page returns visible. */
export function useRevealWhenVisible(
  target: RefObject<HTMLElement | null>,
  ready: boolean,
  block: ScrollLogicalPosition = "start",
  trigger?: unknown,
): void {
  useLayoutEffect(() => {
    void trigger;
    if (!ready) return;
    const el = target.current;
    if (!el) return;
    const doc = el.ownerDocument;
    if (!isPageHidden(doc)) {
      el.scrollIntoView?.({ block });
      return;
    }
    let done = false;
    let stop = () => {};
    const reveal = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      if (el.isConnected) el.scrollIntoView?.({ block });
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) reveal();
    }, doc);
    if (!isPageHidden(doc)) reveal();
    return () => {
      done = true;
      stop();
    };
  }, [target, ready, block, trigger]);
}
