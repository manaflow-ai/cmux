// The page's open popovers, menus and hover cards, for the App's Session Info panel to step behind
// (Leo, 2026-11-02: "layering issue the context should go over top of the session info"). The panel
// is a native view above the page (AgentPaneView+SessionInfo.swift), so a popup the page draws where
// the panel floats (the context ring's card, the model and + menus) went under it. While the panel
// shows, the page sends the rects of its open popups (`pane.sessionInfo.overlays {rects}`) and the
// App cuts them out of the panel: it draws nothing there and takes no clicks, so the popup shows
// whole and answers hover and clicks.
//
// Every shared popup surface carries `.ui-popup` (Menu, Popover, ContextMenu, Combobox, the composer
// pickers) or `.ui-tooltip` (Tooltip, AnchoredCard: the context card); a custom one opts in with
// `data-native-overlay`. They are found as they mount (a childList MutationObserver that skips
// high-churn inert subtrees such as transcript rows) and measured on animation frames only until
// their boxes settle (`STABLE_FRAMES` unchanged frames), then re-measured on resize, tracked
// attribute/style mutations, scroll/viewport/scale changes, or CSS transitions/animations, and paused
// while the page is hidden.
import { useEffect } from "react";
import { onVisualViewport, visualViewportScale } from "../../../../ui/visualViewportBox";
import { HOST_GLASS_INERT_ATTRIBUTE, hostGlassPageZoom } from "../../../../ui/glass/hostGlass";
import { onInterfaceScaleChange } from "../../../../ui/interfaceScale";
import { createSharedResizeObserver } from "../../../../ui/sharedResizeObserver";
import { isPageHidden as pageHidden, onPageVisibilityChange } from "../../../../ui/visibleInterval";
import { postNative } from "../../native";

export const OVERLAY_SELECTOR = ".ui-popup, .ui-tooltip, [data-native-overlay]";
/// High-churn subtrees (explicitly inert regions and transcript rows) never mount floating popups
/// or tooltips, which portal to the document root. Skipping them avoids `querySelectorAll` subtree
/// scans on every streaming delta and 120 Hz virtualized row mount.
const OVERLAY_INERT_SELECTOR = `[${HOST_GLASS_INERT_ATTRIBUTE}], [data-row-id]`;
/// Unchanged frames before the rAF settle loop stops (matching `hostGlass.ts`); any resize, style/
/// visibility mutation, scroll, pinch zoom, scale change, or CSS motion restarts it.
const STABLE_FRAMES = 3;
const TRACKED_ATTRIBUTES = ["style", "class", "hidden", "data-escaped"];
const MOTION_EVENTS = [
  "transitionrun",
  "transitionend",
  "transitioncancel",
  "animationstart",
  "animationend",
  "animationcancel",
] as const;

/// A popup's box in the page's viewport, CSS pixels (where it shows under a pinch zoom), with its corner radius
/// and the page zoom it was measured at (ui/glass/hostGlass.ts `hostGlassPageZoom`).
export type OverlayRect = { left: number; top: number; right: number; bottom: number; radius: number; zoom: number };

/// The most rects one report carries (the App refuses more).
export const OVERLAY_RECTS_MAX = 16;

/// The box of a shown popup, or none: unmounted, hidden, drawn by the App past the window's edge
/// (`data-escaped`, ui/popupHost.ts), or empty.
export function overlayRect(
  element: Element,
  zoom: number = hostGlassPageZoom(element.ownerDocument),
): OverlayRect | undefined {
  if (!element.isConnected || element.closest("[hidden],[data-escaped]")) return undefined;
  const view = element.ownerDocument.defaultView;
  const style = view?.getComputedStyle(element);
  if (style && (style.visibility === "hidden" || style.display === "none")) return undefined;
  const layout = element.getBoundingClientRect();
  if (!(layout.width > 0 && layout.height > 0)) return undefined;
  // Where it shows under a trackpad pinch, so the panel's cut-out zooms and pans with the popup.
  const box = onVisualViewport(layout, view);
  const radius = (Number.parseFloat(style?.borderTopLeftRadius ?? "") || 0) * visualViewportScale(view);
  const round = (value: number) => Math.round(value * 100) / 100;
  return {
    left: round(box.left),
    top: round(box.top),
    right: round(box.right),
    bottom: round(box.bottom),
    radius: round(Math.min(radius, (box.right - box.left) / 2, (box.bottom - box.top) / 2)),
    zoom,
  };
}

function isElement(node: Node | EventTarget | null): node is Element {
  return node !== null && typeof (node as Node).nodeType === "number" && (node as Node).nodeType === 1;
}

function sameOverlayRects(a: readonly OverlayRect[], b: readonly OverlayRect[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const x = a[i]!;
    const y = b[i]!;
    if (
      x.left !== y.left ||
      x.top !== y.top ||
      x.right !== y.right ||
      x.bottom !== y.bottom ||
      x.radius !== y.radius ||
      x.zoom !== y.zoom
    ) {
      return false;
    }
  }
  return true;
}

/**
 * Sends `post(rects)` whenever the set of shown popups or their boxes change, starting with the ones
 * already open; an empty list once none shows. Returns the stop, which sends an empty list if the
 * last report was not.
 */
export function reportOverlays(doc: Document, post: (rects: OverlayRect[]) => void): () => void {
  const defaultView = doc.defaultView;
  if (!defaultView) return () => undefined;
  const view: Window & typeof globalThis = defaultView;
  const root = doc.documentElement;
  const mounted = new Set<Element>();
  let frame = 0;
  let stable = 0;
  let last: OverlayRect[] | null = null;
  let sent: OverlayRect[] = [];
  let listening = false;
  let stopScale: (() => void) | undefined;

  const isPageHidden = () => pageHidden(doc);
  const cancelFrame = () => {
    if (frame) {
      view.cancelAnimationFrame(frame);
      frame = 0;
    }
  };
  const send = (rects: OverlayRect[]) => {
    if (sameOverlayRects(rects, sent)) return;
    sent = rects;
    post(rects);
  };
  const resize = createSharedResizeObserver(() => kick());
  // Watch tracked overlays and their wrapper ancestors (e.g. Base UI's `.ui-positioner` or a
  // `[hidden]` wrapper) for style, class, hidden, or escaped-state changes without observing the
  // whole document for attribute writes.
  const trackedAttrs = new view.MutationObserver(() => kick());
  const watchTracked = () => {
    trackedAttrs.disconnect();
    if (mounted.size === 0) return;
    const targets = new Set<Element>();
    for (const element of mounted) {
      let current: Element | null = element;
      while (current && current !== doc.body && current !== root) {
        targets.add(current);
        current = current.parentElement;
      }
    }
    for (const target of targets) {
      trackedAttrs.observe(target, { attributes: true, attributeFilter: TRACKED_ATTRIBUTES });
    }
  };
  const containsTracked = (target: Node): boolean => {
    for (const element of mounted) if (target.contains(element)) return true;
    return false;
  };
  const affectsTracked = (target: EventTarget | null): boolean => {
    if (!isElement(target)) return true;
    if (target === root || target === doc.body) return true;
    if (mounted.has(target)) return true;
    for (const element of mounted) if (target.contains(element) || element.contains(target)) return true;
    return false;
  };
  const followScroll = (event: Event) => {
    if (mounted.size === 0) return;
    const target = event.target;
    if (isElement(target) && target !== root && target !== doc.body && !containsTracked(target)) return;
    kick();
  };
  const followMotion = (event: Event) => {
    if (mounted.size === 0 || !affectsTracked(event.target)) return;
    kick();
  };
  const syncActiveListeners = () => {
    const want = mounted.size > 0;
    if (want === listening) return;
    listening = want;
    if (want) {
      view.addEventListener("scroll", followScroll, { capture: true, passive: true });
      view.addEventListener("resize", kick, { passive: true });
      stopScale = onInterfaceScaleChange(kick, view);
      view.visualViewport?.addEventListener?.("resize", kick, { passive: true });
      view.visualViewport?.addEventListener?.("scroll", kick, { passive: true });
      for (const type of MOTION_EVENTS) doc.addEventListener(type, followMotion, true);
    } else {
      view.removeEventListener("scroll", followScroll, true);
      view.removeEventListener("resize", kick);
      stopScale?.();
      stopScale = undefined;
      view.visualViewport?.removeEventListener?.("resize", kick);
      view.visualViewport?.removeEventListener?.("scroll", kick);
      for (const type of MOTION_EVENTS) doc.removeEventListener(type, followMotion, true);
    }
  };
  const measure = () => {
    frame = 0;
    if (isPageHidden()) return;
    let pruned = false;
    for (const element of mounted) {
      if (!element.isConnected) {
        mounted.delete(element);
        resize?.unobserve(element);
        pruned = true;
      }
    }
    if (pruned) {
      watchTracked();
      syncActiveListeners();
    }
    const rects: OverlayRect[] = [];
    if (mounted.size > 0) {
      const zoom = hostGlassPageZoom(doc);
      for (const element of mounted) {
        const rect = overlayRect(element, zoom);
        if (rect && rects.length < OVERLAY_RECTS_MAX) rects.push(rect);
      }
    }
    send(rects);
    stable = last !== null && sameOverlayRects(rects, last) ? stable + 1 : 0;
    last = rects;
    if (mounted.size > 0 && stable < STABLE_FRAMES) frame = view.requestAnimationFrame(measure);
  };
  function kick() {
    stable = 0;
    if (isPageHidden()) return;
    if (!frame) frame = view.requestAnimationFrame(measure);
  }
  const adopt = (element: Element): boolean => {
    if (mounted.has(element)) return false;
    mounted.add(element);
    resize?.observe(element);
    return true;
  };
  const isInert = (node: Node | null): boolean => isElement(node) && node.closest(OVERLAY_INERT_SELECTOR) !== null;
  const collect = (node: Node): boolean => {
    if (!isElement(node)) return false;
    if (node.hasAttribute(HOST_GLASS_INERT_ATTRIBUTE) || node.hasAttribute("data-row-id")) return false;
    let found = false;
    if (node.matches(OVERLAY_SELECTOR) && adopt(node)) found = true;
    // A portal mounts its positioner with the popup inside.
    if (node.firstElementChild) {
      for (const inner of node.querySelectorAll(OVERLAY_SELECTOR)) {
        if (adopt(inner)) found = true;
      }
    }
    return found;
  };
  const observer = new view.MutationObserver((records) => {
    let added = false;
    let hadRemovals = false;
    for (const record of records) {
      if (record.addedNodes.length > 0 && !isInert(record.target)) {
        for (const node of record.addedNodes) {
          if (collect(node)) added = true;
        }
      }
      if (record.removedNodes.length > 0) hadRemovals = true;
    }
    let removed = false;
    if (hadRemovals && mounted.size > 0) {
      for (const element of mounted) {
        if (!element.isConnected) {
          mounted.delete(element);
          resize?.unobserve(element);
          removed = true;
        }
      }
    }
    if (!added && !removed) return;
    watchTracked();
    syncActiveListeners();
    if (mounted.size === 0 && isPageHidden()) {
      cancelFrame();
      stable = 0;
      last = [];
      send([]);
      return;
    }
    kick();
  });
  observer.observe(doc.body ?? root, { childList: true, subtree: true });
  const onVisibility = () => {
    if (isPageHidden()) {
      cancelFrame();
      if (mounted.size === 0 && sent.length > 0) {
        stable = 0;
        last = [];
        send([]);
      }
      return;
    }
    if (mounted.size > 0 || sent.length > 0) kick();
  };
  const stopVisibility = onPageVisibilityChange(onVisibility, doc);
  for (const element of doc.querySelectorAll(OVERLAY_SELECTOR)) adopt(element);
  if (mounted.size > 0) {
    watchTracked();
    syncActiveListeners();
    kick();
  }
  return () => {
    observer.disconnect();
    trackedAttrs.disconnect();
    resize?.disconnect();
    stopVisibility();
    cancelFrame();
    mounted.clear();
    syncActiveListeners();
    last = null;
    send([]);
  };
}

/// While the App's Session Info panel shows, keeps it told where the page's popups are. An App that
/// does not know the call ends the reports.
export function useNativeOverlayReport(shown: boolean): void {
  useEffect(() => {
    if (!shown || typeof document === "undefined") return;
    let live = true;
    let stop: (() => void) | undefined;
    const end = () => {
      if (!live) return;
      live = false;
      stop?.();
    };
    stop = reportOverlays(document, (rects) => {
      // The stop's last empty report still goes, so the App drops its cut-outs with the panel.
      void postNative("pane.sessionInfo.overlays", { rects }).catch(end);
    });
    return end;
  }, [shown]);
}
