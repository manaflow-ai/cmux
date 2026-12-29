// A notched wheel eases its distance; precise trackpads and Mos stay native (Leo, 2026-10-22).
import { MOTION_MS } from "../../motion/scale.generated";
import { motionToken } from "../../ui/motion/motionTokens";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import { wheelTarget } from "../../scrollers";
import { isAgentMotionOff } from "../shared/motion";
import type { CubicBezier } from "../../ui/cubicBezier";
import { animateScrollBy, reducedMotion, stopScroll } from "./threadMinimap/scrollMotion";
import { wheelPixels } from "./wheelPassThrough";

// WebKit's mouse-wheel lines use 16.16 fixed point and 40 px per line; precise input uses points.
// Ambiguous input stays native. Chromium distinguishes notches with legacy 120-unit wheel ticks.
export function isWheelNotch(event: Pick<WheelEvent, "deltaY" | "deltaMode"> & { wheelDeltaY?: number }): boolean {
  if (!event.deltaY) return false;
  if (event.deltaMode !== 0) return true;
  const legacy = event.wheelDeltaY;
  if (!legacy) return false;
  if (Math.abs(Math.abs(legacy) - 3 * Math.abs(event.deltaY)) < 1) {
    if (Number.isInteger(event.deltaY * 64)) return false;
    if (legacy % 12 !== 0 || Math.abs(Math.abs(legacy) - 3 * Math.abs(event.deltaY)) >= 0.05) return false;
    const fixed = (Math.abs(event.deltaY) / 40) * 65536;
    return Math.abs(fixed - Math.round(fixed)) < 1e-5;
  }
  return legacy % 120 === 0 && Number.isInteger(event.deltaY);
}

/// Sent (not bubbling) on the scroller when a notch's glide starts, from the wheel's own handler, and
/// when it ends: on its last step, or when anything cancels it (another input, a jump, a hidden page,
/// removal). A notch is the reader's own distance eased over a motion step: the reader's scroll is
/// under way until the end event, whatever `scrollend` events its writes fire meanwhile (Chromium
/// fires one after each). A notch that lands on a glide still easing continues it: no end between.
export const WHEEL_GLIDE_START_EVENT = "acpmux-wheel-glide-start";
export const WHEEL_GLIDE_END_EVENT = "acpmux-wheel-glide-end";

/// Whether the most recent wheel input in this document came from a notched mouse wheel.
/// Starts `false` so fresh opens, restarts, and trackpad/Mos sessions mount with zero blocking
/// (`{ passive: false }`) wheel listeners and get immediate compositor-threaded scrolling from frame 0.
/// Once a notched mouse-wheel tick is seen, subsequent pane mounts stay armed for mouse-wheel users
/// until a precise (trackpad/Mos) wheel event arrives.
let preferNotchedWheel = false;

/// Resets the cross-mount notched-wheel preference (tests).
export function resetWheelGlidePreference(): void {
  preferNotchedWheel = false;
}

function announce(node: HTMLElement, type: string): void {
  // A stand-in scroller (a unit test's) may have no document or events of its own.
  if (typeof node.dispatchEvent !== "function") return;
  const Event_ = node.ownerDocument?.defaultView?.Event ?? globalThis.Event;
  if (Event_) node.dispatchEvent(new Event_(type));
}

/// What eases a notch's distance. `by`: the view goes `distance` px over `duration` ms on `curve`
/// (`toEnd`: it is headed to the content's end, and follows it); `finished` is called once, when the
/// ride lands or is replaced or cancelled; it returns what is left of the way. `stop`: ends the ride
/// where it is. The default writes the scroller on the shared scroll clock (scrollMotion.ts); a list
/// whose scroller only its engine writes gives its own (list/useListInput.ts).
export type WheelMover = {
  by(
    distance: number,
    duration: number,
    curve: CubicBezier,
    toEnd: boolean,
    finished: () => void,
  ): { remaining(): number };
  stop(): void;
};

/// Owns only notch input, on the existing single scroll clock. No anchor or follow-state writes.
/// A replacement jump, native wheel, other input, hidden page/pane, session switch or removal ends
/// the glide; the shared runner cancels its frame and listeners. The installer removes its wheel
/// listeners on unmount. Completed notches leave no timer or listener behind.
///
/// Only a notched wheel needs to cancel the browser's scroll, and a wheel listener that may cancel
/// makes Chromium and WebKit register a main-thread-blocking wheel hit-test rect over the entire
/// scroller: a trackpad's scroll then waits for whatever the main thread is doing (initial hydration,
/// an older page of history landing) instead of scrolling on the compositor thread (Leo 2026-10-29:
/// "why is it sometimes blocking me from scrolling up further?"). So fresh panes mount passive-only
/// (`watch` with `{ passive: true }`), giving trackpads and Mos compositor-threaded scrolling from
/// frame 0; the first notched mouse-wheel tick scrolls natively and arms the cancelling listener
/// (and keeps subsequent pane mounts armed until precise input returns).
export function installWheelGlide(node: HTMLElement, mover?: WheelMover): { stop(): void; remove(): void } {
  const move: WheelMover = mover ?? {
    by: (distance, duration, curve, toEnd, finished) =>
      animateScrollBy(node, distance, duration, curve, toEnd, finished),
    stop: () => stopScroll(node),
  };
  let ride: { remaining(): number } | undefined;
  /// The glide that announced its start and has not announced its end.
  let gliding: object | undefined;
  /// Timestamp of the last non-notch (precise/trackpad/Mos) wheel event: prevents a single pixel-mode
  /// event that happens to land on a 120-unit legacy multiple from hijacking an active smooth gesture.
  let lastPreciseAt = Number.NEGATIVE_INFINITY;
  const stop = () => {
    if (ride) move.stop();
    ride = undefined;
  };
  const onWheel = (event: WheelEvent) => {
    const now = performance.now();
    const inPreciseGesture = event.deltaMode === 0 && now - lastPreciseAt < 200;
    if (
      event.defaultPrevented ||
      !event.cancelable ||
      event.ctrlKey ||
      event.metaKey ||
      event.shiftKey ||
      event.altKey ||
      Math.abs(event.deltaY) <= Math.abs(event.deltaX) ||
      inPreciseGesture ||
      !isWheelNotch(event) ||
      wheelTarget(event) !== node ||
      isAgentMotionOff() ||
      reducedMotion()
    ) {
      stop();
      return;
    }
    const token = motionToken(node, "--agent-motion-move");
    const number = Number.parseFloat(token);
    const duration = Number.isFinite(number) ? number * (token.endsWith("ms") ? 1 : 1000) : MOTION_MS.standard;
    if (duration <= 0) {
      stop();
      return;
    }
    const max = Math.max(0, node.scrollHeight - node.clientHeight);
    const wanted = node.scrollTop + (ride?.remaining() ?? 0) + wheelPixels(event, node.clientHeight);
    const distance = Math.max(0, Math.min(max, wanted)) - node.scrollTop;
    // Equal reverse notches cancel the pending motion, rather than falling through to the browser.
    if (Math.abs(distance) < 0.5) {
      if (ride) {
        event.preventDefault();
        stop();
      }
      return;
    }
    event.preventDefault();
    // One glide from the first notch to the last: a notch that replaces the ride in flight ends that
    // ride (its `finished` runs inside animateScrollBy) without announcing an end in between.
    const continues = gliding !== undefined;
    const mine = {};
    gliding = mine;
    if (!continues) announce(node, WHEEL_GLIDE_START_EVENT);
    const finished = () => {
      if (gliding !== mine) return;
      gliding = undefined;
      ride = undefined;
      announce(node, WHEEL_GLIDE_END_EVENT);
    };
    // Single clicks use a crisp ease-out; continuing notches in a wheel spin use a gentler cubic
    // ease-out so velocity stays continuous instead of spiking on every click.
    const curve: CubicBezier = continues ? [0.33, 1, 0.68, 1] : [0.22, 1, 0.36, 1];
    ride = move.by(distance, duration, curve, wanted >= max, finished);
    if (gliding !== mine) ride = undefined;
  };
  const doc = node.ownerDocument;
  let armed = preferNotchedWheel;
  let attached = false;
  let wheelAttached = false;
  const syncWheelListener = () => {
    const want = attached && armed;
    if (want === wheelAttached) return;
    wheelAttached = want;
    if (want) node.addEventListener("wheel", onWheel, { passive: false });
    else node.removeEventListener("wheel", onWheel);
  };
  const watch = (event: WheelEvent) => {
    if (!event.deltaY || Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
    const now = performance.now();
    const notch = isWheelNotch(event);
    if (!notch) {
      lastPreciseAt = now;
      preferNotchedWheel = false;
      stop();
    }
    const shouldArm = notch && (event.deltaMode !== 0 || now - lastPreciseAt >= 200);
    if (shouldArm) preferNotchedWheel = true;
    if (shouldArm === armed) return;
    armed = shouldArm;
    syncWheelListener();
  };
  const attach = () => {
    if (attached) return;
    attached = true;
    node.addEventListener("wheel", watch, { passive: true });
    syncWheelListener();
  };
  const detach = () => {
    stop();
    if (!attached) return;
    attached = false;
    node.removeEventListener("wheel", watch);
    syncWheelListener();
  };
  if (!isPageHidden(doc)) attach();
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
  return {
    stop,
    remove: () => {
      unsubscribe();
      detach();
      armed = false;
    },
  };
}
