import { observeElementsResize } from "../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { use, useLayoutEffect, useMemo, useRef, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { naturalHeight } from "../../ui/popupHost";
import { listPlacement } from "../../ui/listPlacement";
import { backdropLayer, ListAnchor } from "./backdropLayerModel";

const passiveOptions: AddEventListenerOptions = { passive: true };
const capturePassiveOptions: AddEventListenerOptions = { capture: true, passive: true };
const childSubtreeOptions: MutationObserverInit = { childList: true, subtree: true };

/** The box the composer's lists float above (the chat's `.acpmux-composer-box`, New Tab's `.nt-box`). */
export function ComposerListAnchor({
  box,
  inert = false,
  children,
}: {
  box: HTMLElement | null;
  /// The box takes no input (a locked composer, a cloud start): nor do its lists.
  inert?: boolean;
  children: ReactNode;
}) {
  const value = useMemo(() => ({ box, inert }), [box, inert]);
  return <ListAnchor value={value}>{children}</ListAnchor>;
}

/**
 * Draws a composer list in its layer over the box. Outside a composer (no anchor) it draws in place.
 * Layout is read as the list opens and again only when the box, a box between it and the layer's
 * host, or the layer's parent changes size (the draft grows, a notice shows over the box, the pane
 * resizes), a scroller between them moves the box, or the list's rows change: no frame loop.
 *
 * The layer also tells the list (styles.css `.acpmux-composer-list-layer`) which side of the box
 * has room (`data-side`, listPlacement.ts), how tall it may grow there (`--composer-list-room`), and
 * the box's corner (`--composer-list-radius`), so the list never runs past the window's edge and
 * reads as the box's own surface (David Beyer 2026-11-20: New Tab's `/` list ran over the screen's
 * edge, in corners and type that were not the box's).
 */
export function ComposerListLayer({ children }: { children: ReactNode }) {
  const { box, inert } = use(ListAnchor);
  const layer = useRef<HTMLDivElement>(null);
  // Found as the list opens (it mounts open): out of the box's glass, or beside the box when no
  // backdrop root is around it.
  const host = useMemo(() => (box ? (backdropLayer(box) ?? box.parentElement) : null), [box]);
  useLayoutEffect(() => {
    const node = layer.current;
    if (!box || !node) return;
    const parent = node.offsetParent instanceof HTMLElement ? node.offsetParent : null;
    let lastRoom = "";
    let lastRadius = "";
    let radiusDirty = true;
    let initialized = false;
    let lastScaleY = 1;
    let frame = 0;
    const place = () => {
      frame = 0;
      const at = box.getBoundingClientRect();
      let scaleY = lastScaleY;
      // Fast path: when rows filter on keystrokes while the anchor box has not moved or resized,
      // skip the two-step write-then-read zoom calibration and only recompute list side/room.
      const current = initialized && !radiusDirty ? node.getBoundingClientRect() : null;
      const aligned =
        current !== null &&
        Math.abs(current.left - at.left) < 0.01 &&
        Math.abs(current.top - at.top) < 0.01 &&
        Math.abs(current.width - at.width) < 0.01 &&
        Math.abs(current.height - at.height) < 0.01;
      if (!aligned) {
        // Where the layer lands and how much its CSS pixels are scaled, read off the layer itself rather
        // than derived from its offset parent. New Tab's `.nt-composer` carries the density's zoom
        // (`--cmux-composer-zoom`) and `.nt-screen` around it does not, and WebKit names `.nt-screen` (a
        // size container) the offset parent while it places the layer against a box further up. So at
        // Compact the `@` and `/` lists drew 0.9 times the box's size, left of it and far over it.
        // One frame at the last place (or the origin) and the box's size measures both; the second is it.
        const wasLeft = Number.parseFloat(node.style.left) || 0;
        const wasTop = Number.parseFloat(node.style.top) || 0;
        node.style.left = `${wasLeft}px`;
        node.style.top = `${wasTop}px`;
        node.style.width = `${at.width}px`;
        node.style.height = `${at.height}px`;
        const drawn = node.getBoundingClientRect();
        const scaleX = at.width > 0 && drawn.width > 0 ? drawn.width / at.width : 1;
        scaleY = at.height > 0 && drawn.height > 0 ? drawn.height / at.height : scaleX;
        lastScaleY = scaleY;
        initialized = true;
        node.style.left = `${wasLeft + (at.left - drawn.left) / scaleX}px`;
        node.style.top = `${wasTop + (at.top - drawn.top) / scaleY}px`;
        // The rect's own fractions, not offsetHeight's rounding: the list's bottom stays 6 px off the box.
        node.style.width = `${at.width / scaleX}px`;
        node.style.height = `${at.height / scaleY}px`;
      }
      const list = node.firstElementChild instanceof HTMLElement ? node.firstElementChild : null;
      const view = box.ownerDocument.defaultView;
      if (list && view) {
        // Window pixels to the layer's CSS pixels (a zoomed page).
        const placed = listPlacement(at, view.innerHeight, naturalHeight(list) * scaleY);
        if (node.dataset.side !== placed.side) node.dataset.side = placed.side;
        const room = `${Math.max(0, placed.room / scaleY)}px`;
        if (room !== lastRoom) {
          lastRoom = room;
          node.style.setProperty("--composer-list-room", room);
        }
      }
      if (radiusDirty) {
        radiusDirty = false;
        const corners = view?.getComputedStyle(box);
        const radius = corners
          ? Math.max(
              Number.parseFloat(corners.borderTopLeftRadius) || 0,
              Number.parseFloat(corners.borderTopRightRadius) || 0,
              Number.parseFloat(corners.borderBottomLeftRadius) || 0,
              Number.parseFloat(corners.borderBottomRightRadius) || 0,
            )
          : 0;
        if (radius > 0) {
          const nextRadius = `${radius}px`;
          if (nextRadius !== lastRadius) {
            lastRadius = nextRadius;
            node.style.setProperty("--composer-list-radius", nextRadius);
          }
        }
      }
    };
    const doc = node.ownerDocument;
    let pending = false;
    const schedule = () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (typeof requestAnimationFrame !== "function") {
        place();
        return;
      }
      if (!frame) frame = requestAnimationFrame(place);
    };
    const scheduleWithRadius = () => {
      radiusDirty = true;
      schedule();
    };
    const placeOnResize = (): (() => void) | undefined => {
      radiusDirty = true;
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
      }
      if (isPageHidden(doc)) {
        pending = true;
        return undefined;
      }
      const at = box.getBoundingClientRect();
      // Ignore hidden-tab 0x0 collapse once placed so the composer list layer keeps its geometry across tab switches.
      if (initialized && at.width <= 0 && at.height <= 0) return undefined;
      return place;
    };
    place();
    // A scroller around the box but not the layer moves one without the other; the transcript's
    // scroll and the list's own rows move neither.
    const onScroll = (event: Event) => {
      const scroller = event.target;
      if (scroller instanceof Node && scroller.contains(box) && !scroller.contains(node)) schedule();
    };
    // A notice over the box (New Tab's sign-in note, a start error, cloud status) moves it down and
    // resizes neither it nor the layer's parent: it grows a box between them (`.nt-composer`). So
    // each one from the box up to the layer's host is watched too, a short fixed chain.
    const resizeTargets: Element[] = [box];
    if (parent) resizeTargets.push(parent);
    for (let ancestor = box.parentElement; ancestor && ancestor !== parent; ancestor = ancestor.parentElement) {
      resizeTargets.push(ancestor);
      if (ancestor === host) break;
    }
    // Place synchronously pre-paint on ResizeObserver: `node` is an absolutely-positioned portal
    // outside `resizeTargets`, so aligning it before paint causes zero ResizeObserver loop and avoids
    // a one-frame detached backdrop on pane split, close, or resize.
    const stopResize = observeElementsResize(resizeTargets, placeOnResize);
    window.addEventListener("resize", scheduleWithRadius, passiveOptions);
    window.addEventListener("scroll", onScroll, capturePassiveOptions);
    // The list's rows change as the query narrows it: its natural height decides the side.
    const rows = typeof MutationObserver === "undefined" ? undefined : new MutationObserver(schedule);
    rows?.observe(node, childSubtreeOptions);
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
          pending = true;
        }
      } else if (pending) {
        pending = false;
        schedule();
      }
    }, doc);
    return () => {
      stopVisibility();
      if (frame) cancelAnimationFrame(frame);
      rows?.disconnect();
      stopResize();
      window.removeEventListener("resize", scheduleWithRadius);
      window.removeEventListener("scroll", onScroll, true);
    };
  }, [box, host]);
  if (!box || !host) return <>{children}</>;
  return createPortal(
    <div ref={layer} className="acpmux-composer-list-layer" inert={inert}>
      {children}
    </div>,
    host,
  );
}
