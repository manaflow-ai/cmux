import { observeRootAttributes } from "./rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "./spinnerClock";

/**
 * Calls `listener` on both raw `visibilitychange` events (including wake-from-sleep wakes when
 * `visibilityState` stays `"visible"`) and `data-cmux-page-hidden` toggles on parked CEF tabs,
 * without double-firing.
 */
export function subscribePageVisibilityWake(
  listener: () => void,
  doc: Document | null | undefined = typeof document === "undefined" ? undefined : document,
): () => void {
  if (!doc) return () => {};
  doc.addEventListener("visibilitychange", listener);
  const stopHiddenAttr = observeRootAttributes(doc, [PAGE_HIDDEN_ATTRIBUTE], listener);
  return () => {
    doc.removeEventListener("visibilitychange", listener);
    stopHiddenAttr();
  };
}
