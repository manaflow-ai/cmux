import { flushSync } from "react-dom";
import { useLayoutEffect, useRef, useState, type CSSProperties, type RefObject } from "react";
import { observeElementResize } from "./sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/** The gap used by every anchored menu and popover. Keep this in one place. */
export const UI_ANCHOR_GAP = 6;

export type UiAnchorSide = "above" | "below";
export type UiAnchorAlign = "start" | "end";

export interface UiAnchorBox {
  left: number;
  top: number;
  right: number;
  bottom: number;
}

export interface UiOverlaySize {
  width: number;
  height: number;
}

export interface UiViewport {
  width: number;
  height: number;
}

export interface UiOverlayPosition {
  left: number;
  top: number;
  side: UiAnchorSide;
  maxHeight: number;
}

export interface UiAnchorOptions {
  side?: UiAnchorSide;
  align?: UiAnchorAlign;
  gap?: number;
  margin?: number;
  direction?: "ltr" | "rtl";
  /** The shortest the overlay will be once its content is in (the model picker's floor). The side
   * is chosen for this height, not only the measured one, so an overlay that opens before its
   * content (and measures short) still opens on the side it will fit. When neither side has it,
   * the overlay opens below and runs past the visible box, where its scroller can scroll to it
   * (above, it would run off the top, out of reach). */
  minHeight?: number;
  /** A selector for the box the overlay stays inside, found from the anchor (the agent pane's chat
   * column), cut with the visible box; the overlay learns its width as `--available-width`. */
  boundary?: string;
}

// An overlay is mounted before its measured coordinates are available. Keep that first hidden
// frame out of document flow; otherwise a menu without its own absolute-positioning class (the
// model picker) briefly pushes the composer before the layout effect can place it.
const HIDDEN_ANCHOR_STYLE: CSSProperties = {
  position: "absolute",
  left: 0,
  top: 0,
  right: "auto",
  bottom: "auto",
  visibility: "hidden",
};

/**
 * The side an overlay opens on, the one rule every anchored overlay uses: the requested side when
 * the overlay fits there or that side has at least the other's room, else the other side. A
 * portaled popover takes it once, when it opens (`useOpenSide`), so it never flips while open.
 */
export function resolveUiSide(
  anchor: Pick<UiAnchorBox, "top" | "bottom">,
  height: number,
  viewportHeight: number,
  options: Pick<UiAnchorOptions, "side" | "gap" | "margin"> = {},
): UiAnchorSide {
  const gap = options.gap ?? UI_ANCHOR_GAP;
  const margin = options.margin ?? 8;
  const below = Math.max(0, viewportHeight - anchor.bottom - gap - margin);
  const above = Math.max(0, anchor.top - gap - margin);
  return (options.side ?? "below") === "below"
    ? below >= height || below >= above
      ? "below"
      : "above"
    : above >= height || above >= below
      ? "above"
      : "below";
}

/** A right-click menu keeps a corner at the pointer wherever the whole menu fits. When neither
 * side fits, the menu can cross the pointer so every row that fits in the window stays visible. */
export function resolvePointerMenuPosition(
  point: { x: number; y: number },
  size: UiOverlaySize,
  viewport: UiViewport,
  margin = 4,
  direction: "ltr" | "rtl" = "ltr",
): UiOverlayPosition {
  // Give up the edge inset before making a menu scroll.
  const insetX = Math.min(margin, Math.max(0, (viewport.width - size.width) / 2));
  const insetY = Math.min(margin, Math.max(0, (viewport.height - size.height) / 2));
  const side = resolveUiSide({ top: point.y, bottom: point.y }, size.height, viewport.height, {
    gap: 0,
    margin: insetY,
  });
  const right = viewport.width - insetX - point.x;
  const left = point.x - insetX;
  const opensLeft = direction === "rtl" ? left >= size.width || left >= right : right < size.width && left > right;
  const x = opensLeft ? point.x - size.width : point.x;
  const y = side === "above" ? point.y - size.height : point.y;
  return {
    left: Math.max(insetX, Math.min(x, viewport.width - insetX - size.width)),
    top: Math.max(insetY, Math.min(y, viewport.height - insetY - size.height)),
    side,
    maxHeight: viewport.height - 2 * insetY,
  };
}

/**
 * Resolve an overlay in viewport coordinates. Both inputs are DOM rects, so a
 * page zoom or a device scale factor cannot introduce a second coordinate
 * space. The requested side is preferred, then flipped when the other side
 * has more room. The leading edge stays attached while the overlay is clamped
 * to the viewport.
 */
export function resolveUiOverlayPosition(
  anchor: UiAnchorBox,
  overlay: UiOverlaySize,
  viewport: UiViewport,
  options: UiAnchorOptions = {},
): UiOverlayPosition {
  const side = options.side ?? "below";
  const align = options.align ?? "start";
  const gap = options.gap ?? UI_ANCHOR_GAP;
  const margin = options.margin ?? 8;
  const direction = options.direction ?? "ltr";
  const spaceBelow = Math.max(0, viewport.height - anchor.bottom - gap - margin);
  const spaceAbove = Math.max(0, anchor.top - gap - margin);
  const floor = options.minHeight ?? 0;
  const resolvedSide =
    floor > 0 && spaceAbove < floor && spaceBelow < floor
      ? "below"
      : resolveUiSide(anchor, Math.max(overlay.height, floor), viewport.height, { side, gap, margin });
  const available = resolvedSide === "below" ? spaceBelow : spaceAbove;
  const idealLeft =
    align === "start"
      ? direction === "rtl"
        ? anchor.right - overlay.width
        : anchor.left
      : direction === "rtl"
        ? anchor.left
        : anchor.right - overlay.width;
  const maxLeft = Math.max(margin, viewport.width - overlay.width - margin);
  const left = Math.min(Math.max(idealLeft, margin), maxLeft);
  const top = resolvedSide === "below" ? anchor.bottom + gap : anchor.top - gap - overlay.height;
  return { left, top, side: resolvedSide, maxHeight: Math.max(0, available) };
}

/**
 * The part of the window a local overlay can show in: the window, cut by every ancestor from its
 * offset parent up that clips overflow (a scroller), as those are the boxes that clip an
 * absolutely positioned overlay. A menu inside the New Tab scroller is sized to what the scroller
 * shows, not to the window (cx-m6jn0).
 */
function intersectBox(a: UiAnchorBox, b: UiAnchorBox): UiAnchorBox {
  return {
    left: Math.max(a.left, b.left),
    top: Math.max(a.top, b.top),
    right: Math.min(a.right, b.right),
    bottom: Math.min(a.bottom, b.bottom),
  };
}

function visibleBox(overlay: HTMLElement): UiAnchorBox {
  const view = overlay.ownerDocument.defaultView ?? window;
  let box: UiAnchorBox = { left: 0, top: 0, right: view.innerWidth, bottom: view.innerHeight };
  for (let node = overlay.offsetParent; node instanceof HTMLElement; node = node.parentElement) {
    const style = view.getComputedStyle(node);
    if (style.overflowX === "visible" && style.overflowY === "visible") continue;
    box = intersectBox(box, node.getBoundingClientRect());
  }
  return box;
}

export function scaleFor(
  container: HTMLElement | null,
  rect = container?.getBoundingClientRect(),
): { x: number; y: number } {
  if (!container || !rect || container.offsetWidth === 0 || container.offsetHeight === 0) return { x: 1, y: 1 };
  return { x: rect.width / container.offsetWidth || 1, y: rect.height / container.offsetHeight || 1 };
}

const PX_VALUE_RE = /^[\d.]+px$/;
/** Computed max-height can still be a min()/calc() expression. Let layout resolve its units. */
function cssMaxHeight(node: HTMLElement): number {
  const value = (node.ownerDocument.defaultView ?? window).getComputedStyle(node).maxHeight;
  if (!value || value === "none") return Number.POSITIVE_INFINITY;
  if (PX_VALUE_RE.test(value)) return Number.parseFloat(value);
  const parent = node.parentElement;
  if (!parent) return Number.POSITIVE_INFINITY;
  const probe = node.ownerDocument.createElement("div");
  probe.style.cssText = "position:absolute;visibility:hidden;pointer-events:none;width:0;padding:0;border:0";
  probe.style.height = value;
  if (!probe.style.height) return Number.POSITIVE_INFINITY;
  parent.appendChild(probe);
  const scale = scaleFor(probe.offsetParent instanceof HTMLElement ? probe.offsetParent : null);
  const height = probe.getBoundingClientRect().height / scale.y;
  probe.remove();
  return height;
}

/**
 * Position a local (non-portal) overlay against its trigger. The conversion
 * through the offset parent accounts for transformed/zoomed webview roots and
 * keeps the overlay in the same coordinate space as the trigger.
 */
export function useUiAnchor(
  anchor: RefObject<HTMLElement | null>,
  overlay: RefObject<HTMLElement | null>,
  open: boolean,
  options: UiAnchorOptions = {},
): CSSProperties {
  const { align, boundary, direction: requestedDirection, gap, margin, minHeight, side } = options;
  const [style, setStyle] = useState<CSSProperties>(HIDDEN_ANCHOR_STYLE);
  const heightOwner = useRef<{ node: HTMLElement; caller: boolean; cssCap?: number } | null>(null);
  useLayoutEffect(() => {
    if (!open) {
      setStyle(HIDDEN_ANCHOR_STYLE);
      return;
    }
    // `scrolledOnly`: a scroller moved the anchor, which changes neither the overlay's rows nor its
    // stylesheet cap.
    const update = (scrolledOnly = false) => {
      const anchorNode = anchor.current;
      const overlayNode = overlay.current;
      if (!anchorNode || !overlayNode) return;
      // A caller such as ModelPicker owns its numeric height bounds. Ordinary menus use their
      // stylesheet cap; remove our prior inline bound before reading it again on resize.
      if (heightOwner.current?.node !== overlayNode)
        heightOwner.current = { node: overlayNode, caller: overlayNode.style.maxHeight !== "" };
      const callerHeight = heightOwner.current.caller;
      // Measuring takes the inline bound off, and an overlay that then grows past its rows clamps
      // its scroll: keep where its rows were scrolled to and put it back once it is bounded again.
      const scrolled = overlayNode.scrollTop;
      // On a scroll, an overlay whose rows its bound does not clip already shows its natural
      // height: measure it as it is. Taking the bound off and putting it back would lay the page out
      // twice, synchronously, on every scroll event (web.dev, avoid layout thrashing).
      const owner = heightOwner.current!;
      const asIs =
        scrolledOnly &&
        !callerHeight &&
        owner.cssCap !== undefined &&
        overlayNode.style.maxHeight !== "" &&
        overlayNode.scrollHeight <= overlayNode.clientHeight;
      if (!callerHeight && !asIs) {
        overlayNode.style.visibility = "hidden";
        overlayNode.style.maxHeight = "";
      }
      const cssCap = callerHeight
        ? Number.POSITIVE_INFINITY
        : asIs
          ? owner.cssCap!
          : (owner.cssCap = cssMaxHeight(overlayNode));
      const a = anchorNode.getBoundingClientRect();
      const o = overlayNode.getBoundingClientRect();
      const direction =
        requestedDirection ??
        (anchorNode.ownerDocument.defaultView?.getComputedStyle(anchorNode).direction === "rtl" ? "rtl" : "ltr");
      // Resolved in the visible box's coordinates, then back in the window's.
      let box = visibleBox(overlayNode);
      const bound = boundary ? anchorNode.closest(boundary)?.getBoundingClientRect() : undefined;
      if (bound) box = intersectBox(box, bound);
      const anchorBox = {
        left: a.left - box.left,
        top: a.top - box.top,
        right: a.right - box.left,
        bottom: a.bottom - box.top,
      };
      const boxSize = { width: box.right - box.left, height: box.bottom - box.top };
      const inBox = resolveUiOverlayPosition(anchorBox, o, boxSize, { align, direction, gap, margin, minHeight, side });
      const parent = overlayNode.offsetParent instanceof HTMLElement ? overlayNode.offsetParent : null;
      const parentRect = parent?.getBoundingClientRect() ?? { left: 0, top: 0 };
      const scale = scaleFor(parent);
      const maxHeight = Math.min(inBox.maxHeight / scale.y, cssCap);
      // Constraining the height can change an above-menu's top. Measure that final box before
      // revealing it, rather than asking ResizeObserver to correct the next visible frame.
      // A bound at or above the natural height changes nothing: that box is the one already read.
      if (!callerHeight) overlayNode.style.maxHeight = `${maxHeight}px`;
      const sized = callerHeight || o.height / scale.y <= maxHeight ? o : overlayNode.getBoundingClientRect();
      const placed = resolveUiOverlayPosition(anchorBox, sized, boxSize, {
        align,
        direction,
        gap,
        margin,
        minHeight,
        side: inBox.side,
      });
      const left = (placed.left + box.left - parentRect.left) / scale.x + (parent?.scrollLeft ?? 0);
      const top = (placed.top + box.top - parentRect.top) / scale.y + (parent?.scrollTop ?? 0);
      // With a boundary, the width the overlay may take: the box less its margin on both sides.
      const room = Math.max(0, box.right - box.left - 2 * (margin ?? 8)) / scale.x;
      const nextStyle = {
        position: "absolute",
        left,
        top,
        right: "auto",
        bottom: "auto",
        maxHeight,
        visibility: "visible",
        ...(bound ? { "--available-width": `${room}px` } : {}),
      } as CSSProperties;
      if (!callerHeight) {
        overlayNode.style.left = `${left}px`;
        overlayNode.style.top = `${top}px`;
        overlayNode.style.maxHeight = `${maxHeight}px`;
        overlayNode.style.visibility = "visible";
        if (!asIs && overlayNode.scrollTop !== scrolled) overlayNode.scrollTop = scrolled;
      }
      setStyle((prev) =>
        prev.position === nextStyle.position &&
        prev.left === nextStyle.left &&
        prev.top === nextStyle.top &&
        prev.right === nextStyle.right &&
        prev.bottom === nextStyle.bottom &&
        prev.maxHeight === nextStyle.maxHeight &&
        prev.visibility === nextStyle.visibility &&
        (prev as Record<string, unknown>)["--available-width"] ===
          (nextStyle as Record<string, unknown>)["--available-width"]
          ? prev
          : nextStyle,
      );
    };
    const doc = anchor.current?.ownerDocument ?? overlay.current?.ownerDocument ?? document;
    let raf = 0;
    let pendingScroll = false;
    let pendingLayout = false;
    const cancelRaf = () => {
      if (raf && typeof cancelAnimationFrame === "function") cancelAnimationFrame(raf);
      raf = 0;
    };
    const flush = () => {
      raf = 0;
      if (isPageHidden(doc)) return;
      const scrollOnly = pendingScroll && !pendingLayout;
      pendingScroll = pendingLayout = false;
      update(scrollOnly);
    };
    const schedule = (fromScroll: boolean) => {
      if (fromScroll) pendingScroll = true;
      else pendingLayout = true;
      if (raf || isPageHidden(doc)) return;
      if (typeof requestAnimationFrame !== "function") return flush();
      raf = requestAnimationFrame(flush);
    };
    const relayout = () => schedule(false);
    if (isPageHidden(doc)) pendingLayout = true;
    else update();
    const onScroll = ({ target }: Event) => {
      if (
        target instanceof Node &&
        (overlay.current?.contains(target) || (anchor.current && !target.contains(anchor.current)))
      )
        return;
      schedule(true);
    };
    // Anchor resize defers its DOM write + state commit to the hub's Phase-2 pass (still
    // synchronously pre-paint, without dirtying styles during sibling Phase-1 reads); overlay
    // resize stays rAF-coalesced because update writes overlay maxHeight.
    const onAnchorResize = () => {
      if (isPageHidden(doc)) {
        pendingLayout = true;
        return;
      }
      return () => {
        cancelRaf();
        if (isPageHidden(doc)) pendingLayout = true;
        else {
          pendingScroll = pendingLayout = false;
          flushSync(() => update(false));
        }
      };
    };
    window.addEventListener("resize", relayout, { passive: true });
    window.addEventListener("scroll", onScroll, { capture: true, passive: true });
    const stopAnchorResize = anchor.current ? observeElementResize(anchor.current, onAnchorResize) : undefined;
    const stopOverlayResize = overlay.current ? observeElementResize(overlay.current, relayout) : undefined;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancelRaf();
      else if (pendingScroll || pendingLayout) schedule(!pendingLayout);
    }, doc);
    return () => {
      cancelRaf();
      window.removeEventListener("resize", relayout);
      window.removeEventListener("scroll", onScroll, true);
      stopAnchorResize?.();
      stopOverlayResize?.();
      stopVisibility();
    };
  }, [align, anchor, boundary, gap, margin, minHeight, open, overlay, requestedDirection, side]);
  return style;
}
