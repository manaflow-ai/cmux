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
import { INTERFACE_SCALE_EVENT } from "../../../../ui/interfaceScale";
import { PAGE_HIDDEN_ATTRIBUTE } from "../../../../ui/spinnerClock";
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

/// Elements that stay where they are while they show: found as popups are, and measured when one's box, its scroller's or an
/// attribute of its own changes. `rects` gives their boxes, and whether those move now, in which case the next frame reads
/// them again.
export type StillOverlays = {
  selector: string;
  rects(elements: Iterable<Element>, zoom: number): { rects: OverlayRect[]; moving: boolean };
};

/**
 * Sends `post(rects)` whenever the set of shown popups or their boxes change, starting with the ones
 * already open; an empty list once none shows. Returns the stop, which sends an empty list if the
 * last report was not.
 */
export function reportOverlays(
  doc: Document,
  post: (rects: OverlayRect[]) => void,
  selector = OVERLAY_SELECTOR,
  still?: StillOverlays,
): () => void {
  const defaultView = doc.defaultView;
  if (!defaultView) return () => undefined;
  const view: Window & typeof globalThis = defaultView;
  const root = doc.documentElement;
  const mounted = new Set<Element>();
  const fixed = new Set<Element>();
  const found = () => mounted.size + fixed.size;
  let frame = 0;
  let stable = 0;
  let last = "";
  let sent = "[]";
  let listening = false;

  const isPageHidden = () => doc.hidden || Boolean(root?.hasAttribute(PAGE_HIDDEN_ATTRIBUTE));
  const cancelFrame = () => {
    if (frame) {
      view.cancelAnimationFrame(frame);
      frame = 0;
    }
  };
  const send = (rects: OverlayRect[], text = JSON.stringify(rects)) => {
    if (text === sent) return;
    sent = text;
    post(rects);
  };
  const resize = typeof view.ResizeObserver === "function" ? new view.ResizeObserver(() => kick()) : undefined;
  // Watch tracked overlays and their wrapper ancestors (e.g. Base UI's `.ui-positioner` or a
  // `[hidden]` wrapper) for style, class, hidden, or escaped-state changes without observing the
  // whole document for attribute writes; and for their sizes: one that stands at the foot of a box
  // moves as the box does.
  const trackedAttrs = new view.MutationObserver(() => kick());
  let sized = new Set<Element>();
  const watchTracked = () => {
    trackedAttrs.disconnect();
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
      if (!sized.has(target)) resize?.observe(target);
    }
    for (const target of sized) if (!targets.has(target)) resize?.unobserve(target);
    sized = targets;
  };
  const stillSizes = still && view.ResizeObserver ? new view.ResizeObserver(() => kick()) : undefined;
  const stillAttrs = still && new view.MutationObserver(() => kick());
  const hold = (element: Element) => {
    if (fixed.has(element)) return;
    fixed.add(element);
    stillSizes?.observe(element);
    const scroller = element.closest(".acpmux-scroll");
    if (scroller) stillSizes?.observe(scroller);
    stillAttrs?.observe(element, { attributes: true });
  };
  /// Forgets what left the page. A still one's attributes are no longer looked at once it is
  /// collected; its scroller may hold another.
  const prune = (): boolean => {
    const before = found();
    for (const element of mounted) if (!element.isConnected) mounted.delete(element);
    for (const element of fixed) {
      if (element.isConnected) continue;
      fixed.delete(element);
      stillSizes?.unobserve(element);
    }
    return found() !== before;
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
    const want = found() > 0;
    if (want === listening) return;
    listening = want;
    if (want) {
      view.addEventListener("scroll", followScroll, { capture: true, passive: true });
      view.addEventListener("resize", kick);
      view.addEventListener(INTERFACE_SCALE_EVENT, kick);
      view.visualViewport?.addEventListener?.("resize", kick);
      view.visualViewport?.addEventListener?.("scroll", kick);
      for (const type of MOTION_EVENTS) doc.addEventListener(type, followMotion, true);
    } else {
      view.removeEventListener("scroll", followScroll, true);
      view.removeEventListener("resize", kick);
      view.removeEventListener(INTERFACE_SCALE_EVENT, kick);
      view.visualViewport?.removeEventListener?.("resize", kick);
      view.visualViewport?.removeEventListener?.("scroll", kick);
      for (const type of MOTION_EVENTS) doc.removeEventListener(type, followMotion, true);
    }
  };
  const measure = () => {
    frame = 0;
    if (isPageHidden()) return;
    if (prune()) {
      watchTracked();
      syncActiveListeners();
    }
    const rects: OverlayRect[] = [];
    let moving = false;
    if (found() > 0) {
      const zoom = hostGlassPageZoom(doc);
      for (const element of mounted) {
        const rect = overlayRect(element, zoom);
        if (rect && rects.length < OVERLAY_RECTS_MAX) rects.push(rect);
      }
      if (still && fixed.size > 0) {
        const kept = still.rects(fixed, zoom);
        rects.push(...kept.rects.slice(0, OVERLAY_RECTS_MAX - rects.length));
        moving = kept.moving;
      }
    }
    const text = JSON.stringify(rects);
    send(rects, text);
    stable = text === last ? stable + 1 : 0;
    last = text;
    if (moving || (mounted.size > 0 && stable < STABLE_FRAMES)) frame = view.requestAnimationFrame(measure);
  };
  function kick() {
    stable = 0;
    if (isPageHidden()) return;
    if (!frame) frame = view.requestAnimationFrame(measure);
  }
  const isInert = (node: Node | null): boolean => isElement(node) && node.closest(OVERLAY_INERT_SELECTOR) !== null;
  const collect = (node: Node): boolean => {
    if (!isElement(node)) return false;
    if (node.hasAttribute(HOST_GLASS_INERT_ATTRIBUTE) || node.hasAttribute("data-row-id")) return false;
    const before = found();
    if (node.matches(selector)) mounted.add(node);
    if (still && node.matches(still.selector)) hold(node);
    // A portal mounts its positioner with the popup inside.
    if (node.firstElementChild) {
      for (const inner of node.querySelectorAll(selector)) mounted.add(inner);
      if (still) for (const inner of node.querySelectorAll(still.selector)) hold(inner);
    }
    return found() !== before;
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
    const removed = hadRemovals && prune();
    if (!added && !removed) return;
    watchTracked();
    syncActiveListeners();
    if (found() === 0 && isPageHidden()) {
      cancelFrame();
      stable = 0;
      last = "[]";
      send([], "[]");
      return;
    }
    kick();
  });
  observer.observe(doc.body ?? root, { childList: true, subtree: true });
  const onVisibility = () => {
    if (isPageHidden()) {
      cancelFrame();
      if (found() === 0 && sent !== "[]") {
        stable = 0;
        last = "[]";
        send([], "[]");
      }
      return;
    }
    if (found() > 0 || sent !== "[]") kick();
  };
  doc.addEventListener("visibilitychange", onVisibility);
  const visibilityObserver = root ? new view.MutationObserver(onVisibility) : undefined;
  visibilityObserver?.observe(root, { attributes: true, attributeFilter: [PAGE_HIDDEN_ATTRIBUTE] });
  for (const element of doc.querySelectorAll(selector)) mounted.add(element);
  if (still) for (const element of doc.querySelectorAll(still.selector)) hold(element);
  if (found() > 0) {
    watchTracked();
    syncActiveListeners();
    kick();
  }
  return () => {
    observer.disconnect();
    trackedAttrs.disconnect();
    visibilityObserver?.disconnect();
    resize?.disconnect();
    stillSizes?.disconnect();
    stillAttrs?.disconnect();
    doc.removeEventListener("visibilitychange", onVisibility);
    cancelFrame();
    mounted.clear();
    fixed.clear();
    syncActiveListeners();
    last = "";
    send([]);
  };
}

/// While the App's Session Info panel shows, keeps it told where the page's popups are. An App that
/// does not know the call ends the reports. `selector`: other surfaces to report, for the app's Metal
/// transcript (metalRows/overTranscript.ts); `still`: those of them that stay in their place.
export function useNativeOverlayReport(shown: boolean, selector = OVERLAY_SELECTOR, still?: StillOverlays): void {
  useEffect(() => {
    if (!shown || typeof document === "undefined") return;
    let live = true;
    let stop: (() => void) | undefined;
    const end = () => {
      if (!live) return;
      live = false;
      stop?.();
    };
    stop = reportOverlays(
      document,
      (rects) => {
        // The stop's last empty report still goes, so the App drops its cut-outs with the panel.
        void postNative("pane.sessionInfo.overlays", { rects }).catch(end);
      },
      selector,
      still,
    );
    return end;
  }, [shown, selector, still]);
}
