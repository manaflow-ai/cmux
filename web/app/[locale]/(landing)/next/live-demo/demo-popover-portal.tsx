"use client";

import { createContext, useContext, useLayoutEffect, type RefObject } from "react";
import { DEMO_STAGE_H, DEMO_STAGE_W } from "./tour-cursor";

export const DemoWindowPortalContext = createContext<HTMLDivElement | null>(null);

export function useDemoWindowPortal(): HTMLDivElement | null {
  return useContext(DemoWindowPortalContext);
}

export type PopoverCoords = {
  left: number;
  top?: number;
  bottom?: number;
  placement: "below" | "above";
};

const POPOVER_GAP = 6;
const WINDOW_MARGIN = 8;

export function computeWindowPopoverPosition({
  windowRect,
  triggerRect,
  popoverWidth,
  popoverHeight,
  placement,
  align,
}: {
  windowRect: DOMRect;
  triggerRect: DOMRect;
  popoverWidth: number;
  popoverHeight: number;
  placement: "below" | "above";
  align: "start" | "end";
}): PopoverCoords | null {
  if (windowRect.width <= 0 || windowRect.height <= 0) return null;
  const scaleX = windowRect.width / DEMO_STAGE_W;
  const scaleY = windowRect.height / DEMO_STAGE_H;

  const trigLeft = (triggerRect.left - windowRect.left) / scaleX;
  const trigRight = (triggerRect.right - windowRect.left) / scaleX;
  const trigTop = (triggerRect.top - windowRect.top) / scaleY;
  const trigBottom = (triggerRect.bottom - windowRect.top) / scaleY;

  const rawLeft = align === "end" ? trigRight - popoverWidth : trigLeft;
  const maxLeft = Math.max(WINDOW_MARGIN, DEMO_STAGE_W - popoverWidth - WINDOW_MARGIN);
  const left = Math.round(Math.max(WINDOW_MARGIN, Math.min(maxLeft, rawLeft)));

  const fitsBelow = trigBottom + POPOVER_GAP + popoverHeight <= DEMO_STAGE_H - WINDOW_MARGIN;
  const fitsAbove = trigTop - POPOVER_GAP - popoverHeight >= WINDOW_MARGIN;
  const resolved: "below" | "above" =
    placement === "below"
      ? fitsBelow || !fitsAbove
        ? "below"
        : "above"
      : fitsAbove || !fitsBelow
        ? "above"
        : "below";

  if (resolved === "below") {
    const maxTop = Math.max(WINDOW_MARGIN, DEMO_STAGE_H - popoverHeight - WINDOW_MARGIN);
    const top = Math.round(Math.max(WINDOW_MARGIN, Math.min(maxTop, trigBottom + POPOVER_GAP)));
    return { left, top, placement: "below" };
  }

  const maxBottom = Math.max(WINDOW_MARGIN, DEMO_STAGE_H - popoverHeight - WINDOW_MARGIN);
  const rawBottom = DEMO_STAGE_H - trigTop + POPOVER_GAP;
  const bottom = Math.round(Math.max(WINDOW_MARGIN, Math.min(maxBottom, rawBottom)));
  return { left, bottom, placement: "above" };
}

export function useWindowPopoverPosition({
  open,
  portalHost,
  triggerRef,
  popoverRef,
  placement,
  align,
}: {
  open: boolean;
  portalHost: HTMLDivElement | null;
  triggerRef?: RefObject<HTMLElement | null>;
  popoverRef: RefObject<HTMLDivElement | null>;
  placement: "below" | "above";
  align: "start" | "end";
}) {
  useLayoutEffect(() => {
    if (!open || !portalHost) return;
    const triggerEl = triggerRef?.current;
    const popoverEl = popoverRef.current;
    if (!triggerEl || !popoverEl) return;

    const place = () => {
      const coords = computeWindowPopoverPosition({
        windowRect: portalHost.getBoundingClientRect(),
        triggerRect: triggerEl.getBoundingClientRect(),
        popoverWidth: popoverEl.offsetWidth,
        popoverHeight: popoverEl.offsetHeight,
        placement,
        align,
      });
      if (!coords) return;
      popoverEl.style.left = `${coords.left}px`;
      popoverEl.style.top = coords.top !== undefined ? `${coords.top}px` : "";
      popoverEl.style.bottom = coords.bottom !== undefined ? `${coords.bottom}px` : "";
      popoverEl.dataset.placement = coords.placement;
    };

    place();

    const ro = new ResizeObserver(place);
    ro.observe(portalHost);
    ro.observe(triggerEl);
    ro.observe(popoverEl);
    const paneEl = triggerEl.closest<HTMLElement>(".cm-pane");
    if (paneEl) ro.observe(paneEl);
    window.addEventListener("resize", place);
    return () => {
      ro.disconnect();
      window.removeEventListener("resize", place);
    };
  }, [open, portalHost, triggerRef, popoverRef, placement, align]);
}
