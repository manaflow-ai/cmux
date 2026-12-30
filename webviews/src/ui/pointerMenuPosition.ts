import { useLayoutEffect, useState, type RefObject } from "react";
import { flushSync } from "react-dom";
import { useUiDirection } from "./UiProvider";
import { resolvePointerMenuPosition, scaleFor } from "./anchor";
import { observeElementsResize } from "./sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

const PASSIVE_OPTION: AddEventListenerOptions = { passive: true };
const EMPTY_JSON = () => ({});

export function pointerAnchor(x: number, y: number, width = 0) {
  const rect = {
    x,
    y,
    width,
    height: 0,
    left: x,
    top: y,
    right: x + width,
    bottom: y,
    toJSON: EMPTY_JSON,
  };
  return {
    getBoundingClientRect: () => rect,
  };
}

type Anchor = { getBoundingClientRect(): { left: number; top: number } };

/** Reposition the open menu when its rows or viewport change size. Base UI takes the same
 * measured edge as a virtual anchor, so it can still translate into its portal's coordinates. */
export function usePointerMenuPosition(
  popup: HTMLElement | null,
  source: Anchor | RefObject<Anchor | null> | null,
  container: HTMLElement | null = null,
) {
  const uiDirection = useUiDirection();
  const [place, setPlace] = useState<{
    left: number;
    top: number;
    side: "top" | "bottom";
    anchor: ReturnType<typeof pointerAnchor>;
  } | null>(null);
  useLayoutEffect(() => {
    const anchor = source && "current" in source ? source.current : source;
    if (!popup || !anchor) {
      setPlace(null);
      return;
    }
    const doc = popup.ownerDocument;
    const view = doc.defaultView ?? window;
    let raf = 0;
    let pending = false;
    let lastLeft = Number.NaN;
    let lastTop = Number.NaN;
    let lastSide: "top" | "bottom" | undefined;
    let lastAnchorX = Number.NaN;
    let lastAnchorY = Number.NaN;
    let lastAnchorW = Number.NaN;
    const readPlace = () => {
      const { left: x, top: y } = anchor.getBoundingClientRect();
      const size = popup.getBoundingClientRect();
      const direction = view.getComputedStyle(popup).direction === "rtl" ? "rtl" : uiDirection;
      const { left, top, side } = resolvePointerMenuPosition(
        { x, y },
        size,
        { width: view.innerWidth, height: view.innerHeight },
        undefined,
        direction,
      );
      // Base UI translates its virtual anchor. The standalone portal places its menu in a fixed
      // backdrop: its CSS offsets are local lengths, even when the document has CSS zoom.
      const bounds = container?.getBoundingClientRect();
      const scale = scaleFor(container, bounds);
      const above = side === "above";
      const nextLeft = (left - (bounds?.left ?? 0)) / scale.x;
      const nextTop = (top - (bounds?.top ?? 0)) / scale.y;
      const nextSide: "top" | "bottom" = above ? "top" : "bottom";
      const anchorY = above ? top + size.height : top;
      if (
        nextLeft === lastLeft &&
        nextTop === lastTop &&
        nextSide === lastSide &&
        left === lastAnchorX &&
        anchorY === lastAnchorY &&
        size.width === lastAnchorW
      ) {
        return null;
      }
      lastLeft = nextLeft;
      lastTop = nextTop;
      lastSide = nextSide;
      lastAnchorX = left;
      lastAnchorY = anchorY;
      lastAnchorW = size.width;
      return {
        left: nextLeft,
        top: nextTop,
        side: nextSide,
        anchor: pointerAnchor(left, anchorY, size.width),
      };
    };
    const update = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const next = readPlace();
      if (next) setPlace(next);
    };
    const runFrame = () => {
      raf = 0;
      update();
    };
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (raf) return;
      if (typeof view.requestAnimationFrame !== "function") {
        update();
        return;
      }
      raf = view.requestAnimationFrame(runFrame);
    };
    // Phase 1 reads rects cleanly; Phase 2 commits synchronously via flushSync before paint.
    const onResize = (): (() => void) | undefined => {
      if (raf && typeof view.cancelAnimationFrame === "function") {
        view.cancelAnimationFrame(raf);
        raf = 0;
      }
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      const next = readPlace();
      if (!next) return;
      return () => {
        flushSync(() => setPlace(next));
      };
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (raf) {
          if (typeof view.cancelAnimationFrame === "function") view.cancelAnimationFrame(raf);
          raf = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        schedule();
      }
    }, doc);
    update();
    const stopResize = observeElementsResize([popup, container], onResize);
    view.addEventListener("resize", schedule, PASSIVE_OPTION);
    return () => {
      stopVisibility();
      if (raf && typeof view.cancelAnimationFrame === "function") view.cancelAnimationFrame(raf);
      stopResize();
      view.removeEventListener("resize", schedule);
    };
  }, [container, popup, source, uiDirection]);
  return place;
}
