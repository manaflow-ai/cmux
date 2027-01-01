import { useLayoutEffect, useState, type RefObject } from "react";
import { createSharedResizeObserver } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// Lines drawn as text while the renderer loads; past this an edit's remaining lines are one block
/// of their unwrapped height, so a huge diff paints a bounded number of nodes.
export const LOADING_TEXT_LINES = 400;

/// Whether the edit's lines under `ref` are drawn: its renderer has mounted something there, and
/// every Pierre host in it has its height (a host is empty for a frame or more after it mounts).
/// Watches only until then: its observers end when it says yes or the card unmounts.
export function useDiffPainted(ref: RefObject<HTMLElement | null>): boolean {
  const [painted, setPainted] = useState(false);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node || painted) return;
    const hostsDrawn = (list: NodeListOf<HTMLElement>) => {
      if (node.childElementCount === 0) return false;
      for (let i = 0; i < list.length; i += 1) {
        if (!(list[i]!.getBoundingClientRect().height > 0)) return false;
      }
      return true;
    };
    if (node.childElementCount > 0 && hostsDrawn(node.querySelectorAll<HTMLElement>("diffs-container"))) {
      setPainted(true);
      return;
    }
    const doc = node.ownerDocument;
    const view = doc.defaultView;
    let pending = false;
    const checkDrawn = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (node.childElementCount > 0 && hostsDrawn(node.querySelectorAll<HTMLElement>("diffs-container"))) {
        setPainted(true);
      }
    };
    const resize = createSharedResizeObserver(checkDrawn);
    const watch = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const list = node.querySelectorAll<HTMLElement>("diffs-container");
      if (hostsDrawn(list)) {
        setPainted(true);
      } else {
        for (let i = 0; i < list.length; i += 1) resize.observe(list[i]!);
      }
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pending) {
        pending = false;
        watch();
      }
    }, doc);
    const added = new (view?.MutationObserver ?? MutationObserver)(watch);
    added.observe(node, { childList: true, subtree: true });
    watch();
    return () => {
      stopVisibility();
      added.disconnect();
      resize.disconnect();
    };
  }, [ref, painted]);
  return painted;
}
