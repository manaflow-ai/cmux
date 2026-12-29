// Lazy transcript content (videos, charts): true once an element comes within a screen of the
// viewport, so a long transcript loads and draws only what is near the reader. Where there is no
// IntersectionObserver it is true at once.
import { hasIntersectionObserver, observeElementIntersection } from "../../ui/sharedIntersectionObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { useEffect, useState } from "react";

/// Where an element is from the viewport: `near` once it came within a screen of it (and from then
/// on), `far` while the observer has said it is not, `unknown` before the observer's first answer.
/// A part that waits to draw until it is near is on its way to its height only while not `far`
/// (unsettledHeights.ts): one a screen or more away, or in a hidden pane, never draws there.
export type ViewportReach = "unknown" | "near" | "far";

export function useViewportReach(element: Element | null): ViewportReach {
  const [reach, setReach] = useState<ViewportReach>("unknown");
  const near = reach === "near";
  useEffect(() => {
    if (near || !element) return;
    const doc = element.ownerDocument;
    let pendingNear = false;
    const commitNear = () => {
      if (isPageHidden(doc)) {
        pendingNear = true;
        return;
      }
      pendingNear = false;
      setReach("near");
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pendingNear) {
        pendingNear = false;
        setReach("near");
      }
    }, doc);
    if (!hasIntersectionObserver(element)) {
      commitNear();
      return stopVisibility;
    }
    const stopIntersection = observeElementIntersection(
      element,
      (entry, stop) => {
        if (entry.isIntersecting) {
          stop();
          commitNear();
        } else {
          setReach("far");
        }
      },
      { rootMargin: "100% 0px" },
    );
    return () => {
      stopVisibility();
      stopIntersection();
    };
  }, [element, near]);
  return reach;
}

export function useNearViewport(element: Element | null): boolean {
  return useViewportReach(element) === "near";
}
