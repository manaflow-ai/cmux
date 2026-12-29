import { flushSync } from "react-dom";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// Runs `read` once, at the first frame's layout of `node` (a ResizeObserver's first delivery), not
/// now. A layout effect that reads a computed style or a box right after the commit makes the page
/// resolve its style and layout then, a pass of its own (8 ms each over a restored chat, in the
/// first-load-after-restart bench's profile), and again when the frame draws. Read here, at the
/// frame's own layout, those values are already resolved, and a state the read sets still renders
/// before that frame paints (`flushSync`), so nothing draws at the unmeasured size. Without
/// ResizeObserver it reads now. Hibernates the ResizeObserver while `node.ownerDocument` is hidden
/// so parked tabs do not hold active layout observers. Returns the stop for an effect's cleanup.
export function readAtFirstLayout(node: Element, read: () => void): () => void {
  const doc = node.ownerDocument;
  const View = doc.defaultView?.ResizeObserver ?? globalThis.ResizeObserver;
  if (typeof View !== "function") {
    read();
    return () => {};
  }
  let stopped = false;
  let observer: ResizeObserver | undefined;

  const disconnect = () => {
    if (!observer) return;
    observer.disconnect();
    observer = undefined;
  };

  const observe = () => {
    if (stopped || observer) return;
    const next = new View(() => {
      if (stopped) return;
      stopped = true;
      stopVisibility();
      disconnect();
      flushSync(read);
    });
    observer = next;
    next.observe(node);
  };

  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (stopped) return;
    if (hidden) disconnect();
    else observe();
  }, doc);

  if (!isPageHidden(doc)) observe();

  return () => {
    if (stopped) return;
    stopped = true;
    stopVisibility();
    disconnect();
  };
}
