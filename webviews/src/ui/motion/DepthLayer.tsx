// A layer of soft light behind a surface's content (Home, New Tab), for depth: two blurred washes of
// the accent that sit at different depths. Not yet used by a surface; Home and New Tab adopt it after
// their migration lands.
//
// Looks (the gallery `ui.motion-depth-layer` compares them):
// - `still`: the washes, nothing moves.
// - `drift`: the washes drift once, slowly, after the surface shows, then rest. One CSS animation the
//   compositor runs, `iteration-count: 1`, DRIFT_S long; it does not loop.
// - `parallax`: the washes lean a few px toward the pointer, the far one less than the near one. Event
//   driven: each pointermove writes two custom properties and a transform transition (at most
//   --cmux-motion-large) carries the washes there; nothing runs while the pointer is still.
// - `drift-parallax`: both.
//
// Stop conditions: no timer and no frame loop. The drift ends after DRIFT_S and is paused while the
// page is hidden (one visibilitychange listener). The parallax runs only on pointer events over the
// surface and settles within 240 ms of the last one. Both listeners are removed on unmount. Motion off
// or Reduce Motion: still, and no pointer listener; the pointer listener is added when the reading
// turns full (a layer that mounted while the page was hidden, once it shows) and removed, with the
// washes back at rest, when it leaves. The drift runs only while the layer's `data-motion` reads
// "full": `motionMode()`, the one reading every primitive here shares (so a zero `--agent-motion-in`
// stills it too), taken at mount and each time the page shows; the root's motion attributes and
// `prefers-reduced-motion` also still it in CSS, as they change.
import { type RefObject, useEffect, useRef, useState } from "react";
import { cx } from "../cx";
import { observeElementResize } from "../sharedResizeObserver";
import { type MotionMode, motionMode } from "./motionMode";
import "./motion.css";

export type DepthLook = "still" | "drift" | "parallax" | "drift-parallax";

/** How long the one drift lasts (s): a loop by the motion scale's reading, so it is off the scale. */
export const DRIFT_S = 24;
/** The most the near wash leans toward the pointer (px); the far one leans half as far. */
export const PARALLAX_PX = 10;

export type DepthLayerProps = {
  look?: DepthLook;
  /** The surface whose pointer moves lean the washes; the layer's parent by default. */
  surface?: RefObject<HTMLElement | null>;
  className?: string;
};

export function DepthLayer({ look = "parallax", surface, className }: DepthLayerProps) {
  const layer = useRef<HTMLDivElement>(null);

  // The shared motion reading, taken at mount and each time the page shows (null until the layer has
  // been shown once). The drift runs and the parallax listens only while it is "full"; while the page
  // is hidden the drift is paused. A layer that mounts hidden starts both when the page shows.
  const [mode, setMode] = useState<MotionMode | null>(null);
  useEffect(() => {
    const element = layer.current;
    if (!element || look === "still") return;
    const doc = element.ownerDocument;
    const sync = () => {
      if (doc.visibilityState === "hidden") {
        element.dataset.paused = "";
        return;
      }
      delete element.dataset.paused;
      setMode(motionMode(doc));
    };
    sync();
    doc.addEventListener("visibilitychange", sync);
    return () => doc.removeEventListener("visibilitychange", sync);
  }, [look]);

  // Lean toward the pointer, on its events only. Coalesced to at most one rAF write per frame
  // with a cached target rect (invalidated on resize / ancestor scroll) so 120-1000Hz pointer
  // sweeps avoid forced synchronous layout reads and redundant style mutations.
  useEffect(() => {
    const element = layer.current;
    const target = surface?.current ?? element?.parentElement;
    if (!element || !target || (look !== "parallax" && look !== "drift-parallax")) return;
    if (mode !== "full") return;
    const view = element.ownerDocument.defaultView;
    const framed =
      typeof view?.requestAnimationFrame === "function" && typeof view?.cancelAnimationFrame === "function";
    const NodeCtor = view?.Node ?? (typeof Node === "function" ? Node : undefined);
    let cachedRect: DOMRect | null = null;
    let raf = 0;
    let pendingX = 0;
    let pendingY = 0;
    let hasPending = false;
    let lastX = "";
    let lastY = "";

    const invalidateRect = () => {
      cachedRect = null;
    };
    const onScroll = (event: Event) => {
      const source = event.target;
      if (NodeCtor && source instanceof NodeCtor && !source.contains(target)) return;
      cachedRect = null;
    };
    const writeProp = (name: string, next: string, prev: string): string => {
      if (next === prev) return prev;
      element.style.setProperty(name, next);
      return next;
    };
    const apply = (clientX: number, clientY: number) => {
      let box = cachedRect;
      if (!box) {
        const measured = target.getBoundingClientRect();
        if (measured.width <= 0 || measured.height <= 0) return;
        cachedRect = box = measured;
      }
      const x = ((clientX - box.left) / box.width) * 2 - 1;
      const y = ((clientY - box.top) / box.height) * 2 - 1;
      lastX = writeProp("--ui-depth-x", Math.max(-1, Math.min(1, x)).toFixed(3), lastX);
      lastY = writeProp("--ui-depth-y", Math.max(-1, Math.min(1, y)).toFixed(3), lastY);
    };
    const flush = () => {
      raf = 0;
      if (!hasPending) return;
      hasPending = false;
      apply(pendingX, pendingY);
    };
    const lean = (event: PointerEvent) => {
      if (!framed) {
        apply(event.clientX, event.clientY);
        return;
      }
      pendingX = event.clientX;
      pendingY = event.clientY;
      hasPending = true;
      if (!raf) raf = view.requestAnimationFrame(flush);
    };
    const rest = () => {
      hasPending = false;
      if (raf && framed) {
        view.cancelAnimationFrame(raf);
        raf = 0;
      }
      lastX = writeProp("--ui-depth-x", "0", lastX);
      lastY = writeProp("--ui-depth-y", "0", lastY);
    };
    const stopResize = observeElementResize(target, invalidateRect);
    target.addEventListener("pointermove", lean, { passive: true });
    target.addEventListener("pointerleave", rest, { passive: true });
    view?.addEventListener("resize", invalidateRect, { passive: true });
    view?.addEventListener("scroll", onScroll, { capture: true, passive: true });
    return () => {
      stopResize();
      target.removeEventListener("pointermove", lean);
      target.removeEventListener("pointerleave", rest);
      view?.removeEventListener("resize", invalidateRect);
      view?.removeEventListener("scroll", onScroll, true);
      rest();
    };
  }, [look, surface, mode]);

  return (
    <div
      ref={layer}
      className={cx("ui-depth", className)}
      data-look={look}
      data-motion={mode ?? undefined}
      style={{ ["--ui-depth-drift" as string]: `${DRIFT_S}s`, ["--ui-depth-lean" as string]: `${PARALLAX_PX}px` }}
      aria-hidden="true"
    >
      <span className="ui-depth__wash" data-depth="far" />
      <span className="ui-depth__wash" data-depth="near" />
    </div>
  );
}
