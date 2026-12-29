// Hover cards and scrolling (Leo, 2026-11-10: "just tried this touchpad scrolling the github preview
// is kinda bad"). While he scrolled the transcript with the touchpad and the pointer still, a pull
// request's card kept opening for whichever chip slid under the pointer, and an open card rode along
// with its link. Two rules, for every hover card:
//
// - A wheel or touchpad scroll (any momentum) puts an open card away at once, as a macOS hover card
//   or popover goes when its content scrolls; a scroll inside the card itself keeps it.
// - Content moving under a pointer that did not move is no hover: the browser sends pointerover and
//   pointerenter when a link scrolls (or is laid out) under a still pointer, at the point of the last
//   real pointermove. Such an enter waits until the pointer itself moves on its target.
//
// One document listener pair serves every card on the page.
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

export type PointerPlace = { x: number; y: number };

let hasLast = false;
let lastX = 0;
let lastY = 0;
let installedOn: Document | undefined;
let stopInstalled: (() => void) | undefined;
const wheelListeners = new Set<(target: EventTarget | null) => void>();
let wheelSnapshot: ((target: EventTarget | null) => void)[] | null = null;

function onPointerMove(event: PointerEvent) {
  if (event.pointerType === "touch") return;
  hasLast = true;
  lastX = event.clientX;
  lastY = event.clientY;
}

function onWheelEvent(event: WheelEvent) {
  const size = wheelListeners.size;
  if (size === 0) return;
  if (size === 1) {
    wheelListeners.values().next().value!(event.target);
    return;
  }
  // Cached snapshot: a card's listener may unsubscribe (unmount) while the wheel is handled.
  if (wheelSnapshot === null) {
    wheelSnapshot = [];
    for (const listener of wheelListeners) wheelSnapshot.push(listener);
  }
  const snapshot = wheelSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!(event.target);
}

function install(doc: Document) {
  if (installedOn === doc) return;
  stopInstalled?.();
  installedOn = doc;
  hasLast = false;
  let attached = false;
  const attach = () => {
    if (attached) return;
    // Capture, so the place is current before any element's own handler reads it.
    doc.addEventListener("pointermove", onPointerMove, true);
    doc.addEventListener("wheel", onWheelEvent, { capture: true, passive: true });
    attached = true;
  };
  const detach = () => {
    if (!attached) return;
    doc.removeEventListener("pointermove", onPointerMove, true);
    doc.removeEventListener("wheel", onWheelEvent, { capture: true });
    attached = false;
  };
  if (!isPageHidden(doc)) attach();
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
      hasLast = false;
    } else {
      attach();
    }
  }, doc);
  stopInstalled = () => {
    stopVisibility();
    detach();
  };
}

/** Starts tracking the pointer on `doc` (once per document); a hover card's hook calls it on mount. */
export function trackPointerRest(doc: Document | undefined = typeof document === "undefined" ? undefined : document) {
  if (doc) install(doc);
}

/**
 * Whether a pointerenter or pointerover at `event` came from content moving under a still pointer:
 * it lands exactly where the last real pointermove was. A real move into a target sends its enter
 * before its move, so a real enter is at a new place.
 */
export function slidUnderStillPointer(event: { clientX: number; clientY: number; pointerType?: string }): boolean {
  if (event.pointerType === "touch" || !hasLast) return false;
  return event.clientX === lastX && event.clientY === lastY;
}

/** The pointer's place now (the last real pointermove), for a parked hover to compare against. */
export function pointerPlace(): PointerPlace | undefined {
  return hasLast ? { x: lastX, y: lastY } : undefined;
}

/** Whether a pointer event is at a place other than `from`: the pointer itself moved. */
export function movedFrom(from: PointerPlace | undefined, event: { clientX: number; clientY: number }): boolean {
  return !from || event.clientX !== from.x || event.clientY !== from.y;
}

/** Calls `listener` with the target of every wheel event on the page (a touchpad's momentum too). */
export function onWheel(listener: (target: EventTarget | null) => void): () => void {
  trackPointerRest();
  wheelListeners.add(listener);
  wheelSnapshot = null;
  return () => {
    if (wheelListeners.delete(listener)) wheelSnapshot = null;
  };
}

/** @internal Tests: forget the pointer and the document. */
export function resetPointerRestForTests() {
  stopInstalled?.();
  stopInstalled = undefined;
  hasLast = false;
  installedOn = undefined;
  wheelListeners.clear();
  wheelSnapshot = null;
}
