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
// `data-native-overlay`. They are found as they mount (a mutation observer that reads only the added
// nodes, so a streaming transcript costs nothing more than the nodes it adds) and measured each frame
// while any is mounted, as they place and animate. The frame loop stops when the last one unmounts.
import { useEffect } from "react";
import { onVisualViewport, visualViewportScale } from "../../../../ui/visualViewportBox";
import { hostGlassPageZoom } from "../../../../ui/glass/hostGlass";
import { postNative } from "../../native";

export const OVERLAY_SELECTOR = ".ui-popup, .ui-tooltip, [data-native-overlay]";

/// A popup's box in the page's viewport, CSS pixels (where it shows under a pinch zoom), with its corner radius
/// and the page zoom it was measured at (ui/glass/hostGlass.ts `hostGlassPageZoom`).
export type OverlayRect = { left: number; top: number; right: number; bottom: number; radius: number; zoom: number };

/// The most rects one report carries (the App refuses more).
export const OVERLAY_RECTS_MAX = 16;

/// The box of a shown popup, or none: unmounted, hidden, drawn by the App past the window's edge
/// (`data-escaped`, ui/popupHost.ts), or empty.
export function overlayRect(element: Element): OverlayRect | undefined {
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
    zoom: hostGlassPageZoom(element.ownerDocument),
  };
}

/// Elements that stay where they are while they show, so a frame loop for them would never stop: found as popups are, and
/// measured when one's box, its scroller's or an attribute of its own changes. `rects` gives their boxes, and whether those
/// move now, in which case the next frame reads them again.
export type StillOverlays = {
  selector: string;
  rects(elements: Iterable<Element>): { rects: OverlayRect[]; moving: boolean };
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
  const view = doc.defaultView;
  if (!view) return () => undefined;
  const mounted = new Set<Element>();
  const fixed = new Set<Element>();
  let frame = 0;
  let sent = "[]";
  const send = (rects: OverlayRect[]) => {
    const text = JSON.stringify(rects);
    if (text === sent) return;
    sent = text;
    post(rects);
  };
  const measure = () => {
    frame = 0;
    const rects: OverlayRect[] = [];
    for (const element of mounted) {
      if (!element.isConnected) {
        mounted.delete(element);
        continue;
      }
      const rect = overlayRect(element);
      if (rect && rects.length < OVERLAY_RECTS_MAX) rects.push(rect);
    }
    for (const element of fixed) if (!element.isConnected) letGo(element);
    const kept = fixed.size > 0 ? still?.rects(fixed) : undefined;
    if (kept) rects.push(...kept.rects.slice(0, OVERLAY_RECTS_MAX - rects.length));
    send(rects);
    // Placed and animated by their own code: read again next frame while any is mounted.
    if (mounted.size > 0 || kept?.moving) frame = view.requestAnimationFrame(measure);
  };
  const schedule = () => {
    if (!frame) frame = view.requestAnimationFrame(measure);
  };
  const sizes = still && view.ResizeObserver ? new view.ResizeObserver(schedule) : undefined;
  const changes = still && new view.MutationObserver(schedule);
  const hold = (element: Element) => {
    if (fixed.has(element)) return;
    fixed.add(element);
    sizes?.observe(element);
    const scroller = element.closest(".acpmux-scroll");
    if (scroller) sizes?.observe(scroller);
    changes?.observe(element, { attributes: true });
  };
  // Its attributes are no longer looked at once it is collected; its scroller may hold another.
  const letGo = (element: Element) => {
    fixed.delete(element);
    sizes?.unobserve(element);
  };
  const collect = (node: Node) => {
    if (node.nodeType !== 1) return;
    const element = node as Element;
    if (element.matches(selector)) mounted.add(element);
    if (still && element.matches(still.selector)) hold(element);
    if (!element.firstElementChild) return;
    // A portal mounts its positioner with the popup inside.
    for (const inner of element.querySelectorAll(selector)) mounted.add(inner);
    if (still) for (const inner of element.querySelectorAll(still.selector)) hold(inner);
  };
  const found = () => mounted.size + fixed.size;
  const observer = new view.MutationObserver((records) => {
    const before = found();
    let removed = false;
    for (const record of records) {
      for (const node of record.addedNodes) collect(node);
      if (record.removedNodes.length > 0 && before > 0) removed ||= mounted.size > 0 || goes(fixed);
    }
    if (found() !== before || removed) schedule();
  });
  observer.observe(doc.body ?? doc.documentElement, { childList: true, subtree: true });
  collect(doc.documentElement);
  if (found() > 0) schedule();
  return () => {
    observer.disconnect();
    sizes?.disconnect();
    changes?.disconnect();
    if (frame) view.cancelAnimationFrame(frame);
    frame = 0;
    mounted.clear();
    fixed.clear();
    send([]);
  };
}

const goes = (elements: Iterable<Element>): boolean => {
  for (const element of elements) if (!element.isConnected) return true;
  return false;
};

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
