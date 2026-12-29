// The wheel over Jump to latest scrolls the transcript (Leo 2026-10-19: "can't scroll when cursor on
// the jump to bottom"), as it does in the Claude and Codex apps: the button floats over the
// transcript's foot but is not inside its scroller, so a wheel over it reached nothing. The bottom
// stack (questions, notices, the queue, the composer and its footer) is a no-scroll zone (Leo
// 2026-10-20: "all of these areas are essentially a no-scroll zone"): the wheel over its parts
// scrolls neither the transcript nor the stack, and a part that scrolls itself (a long prompt, the
// queue, a menu's list) keeps the wheel at its ends too. The gutters and empty room beside each part's
// card are not part of it (Leo 2026-10-20: "if it's not in the composer it should just scroll"): the
// composer passes the pointer through beside its card (bottomStack.css), and the other parts' bands,
// which take the pointer so nothing reaches the masked rows under them, send the wheel on here.

import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// The event's vertical distance in pixels (a line is 16px, a page the scroller's height).
export function wheelPixels(event: Pick<WheelEvent, "deltaY" | "deltaMode">, pageHeight: number): number {
  if (event.deltaMode === 1) return event.deltaY * 16;
  if (event.deltaMode === 2) return event.deltaY * pageHeight;
  return event.deltaY;
}

/// Whether the wheel over `target` goes to the transcript: over Jump to latest, or over a part of the
/// floating stack itself (its gutters and empty room, not what it holds), unless that part scrolls.
/// The composer passes the pointer through instead, and the dictation notice is a card of its own.
function passesThrough(target: Element): boolean {
  if (target.closest(".acpmux-jump-latest")) return true;
  if (!target.parentElement?.matches(".acpmux-main[data-dock=float] > .acpmux-dock")) return false;
  if (target.matches(".acpmux-composer, .acpmux-dictation-notice")) return false;
  return target.scrollHeight <= target.clientHeight;
}

/// Scrolls `scroller` by a vertical wheel that landed outside it. The scroller first gets a copy of
/// the event, so its own wheel listeners run as for a wheel over it (the scroll counts as the
/// reader's, a glide, a minimap jump or a Jump to latest in flight ends). A pinch (ctrl) or a mostly
/// sideways wheel is left alone. `scrollBy`: what moves the view instead of a write to the scroller,
/// for a list whose scroller only its engine writes (list/listEngine.ts).
export function forwardWheel(scroller: HTMLElement, event: WheelEvent, scrollBy?: (delta: number) => void): void {
  if (event.defaultPrevented || event.ctrlKey) return;
  if (Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
  const copy = new WheelEvent("wheel", {
    deltaX: event.deltaX,
    deltaY: event.deltaY,
    deltaMode: event.deltaMode,
    ctrlKey: event.ctrlKey,
    metaKey: event.metaKey,
    shiftKey: event.shiftKey,
    altKey: event.altKey,
    cancelable: true,
  });
  Object.defineProperty(copy, "wheelDeltaY", { value: (event as WheelEvent & { wheelDeltaY?: number }).wheelDeltaY });
  scroller.dispatchEvent(copy);
  if (copy.defaultPrevented) return;
  const delta = wheelPixels(event, scroller.clientHeight);
  if (scrollBy) scrollBy(delta);
  else scroller.scrollTop += delta;
}

/// Sends the wheel over Jump to latest, or over a floating stack part's empty room, in `main` to
/// `scroller` (forwardWheel). The listener is passive: a wheel over the transcript itself never
/// waits on it. `scrollBy`: as `forwardWheel`'s. Returns the remover.
export function installWheelPassThrough(
  scroller: HTMLElement,
  main: HTMLElement,
  scrollBy?: (delta: number) => void,
): () => void {
  const onWheel = (event: WheelEvent) => {
    const target = event.target instanceof Element ? event.target : null;
    if (!target || !passesThrough(target) || scroller.contains(target)) return;
    forwardWheel(scroller, event, scrollBy);
  };
  const doc = main.ownerDocument;
  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    main.addEventListener("wheel", onWheel, { passive: true });
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    main.removeEventListener("wheel", onWheel);
  };
  if (!isPageHidden(doc)) attach();
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
  return () => {
    unsubscribe();
    detach();
  };
}

/// Whether a box from `target` up to `stop` (not included) can still scroll `deltaY` its way.
function scrollsUnder(target: Element, stop: Element, deltaY: number): boolean {
  for (let at: Element | null = target; at && at !== stop; at = at.parentElement) {
    if (at.scrollHeight <= at.clientHeight) continue;
    const overflow = getComputedStyle(at).overflowY;
    if (overflow !== "auto" && overflow !== "scroll") continue;
    if (deltaY < 0 ? at.scrollTop > 0 : at.scrollTop + at.clientHeight < at.scrollHeight - 1) return true;
  }
  return false;
}

/// Holds the wheel over the stack's parts (`dock`): a wheel over a part that has nothing of its own
/// left to scroll that way scrolls nothing, rather than whatever Chromium's compositor finds under
/// the stack (the transcript, where the stack floats over its rows). A part's gutters and empty room
/// still go to the transcript (installWheelPassThrough). Not passive, so it is on the stack alone:
/// a wheel over the transcript never waits on it. Returns the remover.
export function installDockWheelHold(dock: HTMLElement): () => void {
  const onWheel = (event: WheelEvent) => {
    const target = event.target instanceof Element ? event.target : null;
    if (!target || event.ctrlKey || passesThrough(target)) return;
    if (Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
    if (!scrollsUnder(target, dock, event.deltaY)) event.preventDefault();
  };
  const doc = dock.ownerDocument;
  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    dock.addEventListener("wheel", onWheel, { passive: false });
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    dock.removeEventListener("wheel", onWheel);
  };
  if (!isPageHidden(doc)) attach();
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (hidden) detach();
    else attach();
  }, doc);
  return () => {
    unsubscribe();
    detach();
  };
}
