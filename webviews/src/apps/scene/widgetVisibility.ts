import { observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import type { WidgetTileMount } from "./widgetsClient";

/** Tells the daemon whether `tile` is seen: in view (shared IntersectionObserver) and its page shown
 * (`visibilitychange` or `data-cmux-page-hidden`). A state write, not a read: a hidden or scrolled-out
 * widget gets no ticks (`apps.widgets.visible`), and the switch back draws the scene the page kept,
 * with one catch-up tick from the daemon. Returns the stop function. */
export function observeTileVisibility(element: Element, tile: WidgetTileMount): () => void {
  const doc = element.ownerDocument;
  let inView = true;
  const update = () => tile.setVisible(inView && !isPageHidden(doc));
  const stopIntersection = observeElementIntersection(element, (entry) => {
    inView = entry.isIntersecting;
    update();
  });
  const stopVisibility = onPageVisibilityChange(update, doc);
  update();
  return () => {
    stopIntersection();
    stopVisibility();
  };
}
