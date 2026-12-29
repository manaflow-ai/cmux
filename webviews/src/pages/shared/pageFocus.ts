// The DOM half of pane focus (plans/cmux-next/pane-focus-DESIGN.md): the app makes the page's web
// view first responder and sends `focusContent`; WebKit then restores the element that had focus in
// this document, or none. With none, keys reach the body and typing goes nowhere. `contentFocus`
// focuses the page's primary input at that moment, only when nothing else in the page has focus, so
// a clicked field, an open find widget or a restored element keeps the keyboard. A request that
// comes before the input exists (a lazy editor) is kept until focus takes: at mount, on the next
// frame, and on each `retry()` (the page shows its document).

import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/** Something that takes the keyboard: the page's primary input (`MonacoView`, a text field). */
export interface Focusable {
  focus(): void;
}

/** The page command the host sends each time the page's web view gets the keyboard. */
export const FOCUS_CONTENT_COMMAND = "focusContent";

export interface ContentFocus {
  /** The host gave the page the keyboard (`focusContent`, the window's `focus` event). */
  request(): void;
  /** The primary input exists now (or went away: null); a kept request applies to it. */
  mount(target: Focusable | null): void;
  /** The input can take focus now (its document is shown): a kept request applies again. */
  retry(): void;
  /** Stops listening to the window. */
  dispose(): void;
}

/** Whether no element in `doc` has the keyboard (only the body or the root does). */
export function nothingFocused(doc: Document): boolean {
  const active = doc.activeElement;
  return active == null || active === doc.body || active === doc.documentElement;
}

/**
 * Focuses `target` whenever the page gets the keyboard and nothing in it has focus. Listens to
 * `win`'s `focus` event (WebKit's signal for the web view becoming first responder in a key
 * window); call `request()` for the host's `focusContent` command.
 */
export function contentFocus(
  win: Window = window,
  doc: Document = document,
  nextFrame?: (run: () => void) => void,
): ContentFocus {
  let target: Focusable | null = null;
  let pending = false;
  let disposed = false;
  let frameId: number | undefined;
  let deferredFrame = false;
  const cancelQueued = () => {
    deferredFrame = false;
    if (frameId !== undefined) {
      win.cancelAnimationFrame?.(frameId);
      frameId = undefined;
    }
  };
  const request = () => {
    if (disposed) return;
    if (!nothingFocused(doc)) {
      pending = false;
      cancelQueued();
      return;
    }
    target?.focus();
    // Kept until it takes: an input still loading its document (Monaco before its model) takes no
    // focus yet; `retry` and the next frame try again, and any focus in the page ends the request.
    pending = nothingFocused(doc);
  };
  const retry = () => {
    if (!disposed && target && pending) request();
  };
  const onFrame = () => {
    frameId = undefined;
    retry();
  };
  const scheduleRetryFrame = () => {
    if (nextFrame) {
      nextFrame(retry);
      return;
    }
    if (isPageHidden(doc)) {
      deferredFrame = true;
      return;
    }
    deferredFrame = false;
    frameId = win.requestAnimationFrame?.(onFrame);
  };
  const stopVisibility =
    typeof doc?.addEventListener === "function"
      ? onPageVisibilityChange((hidden) => {
          if (disposed) return;
          if (hidden) {
            if (frameId !== undefined) {
              win.cancelAnimationFrame?.(frameId);
              frameId = undefined;
              deferredFrame = true;
            }
            return;
          }
          if (deferredFrame && pending && target) {
            deferredFrame = false;
            retry();
            if (pending && !disposed && frameId === undefined) scheduleRetryFrame();
          }
        }, doc)
      : () => {};
  const onFocus = () => request();
  win.addEventListener("focus", onFocus);
  return {
    request,
    mount(next) {
      if (disposed) return;
      target = next;
      cancelQueued();
      if (!next) return;
      retry();
      if (pending) scheduleRetryFrame();
    },
    retry,
    dispose() {
      disposed = true;
      target = null;
      pending = false;
      cancelQueued();
      stopVisibility();
      win.removeEventListener("focus", onFocus);
    },
  };
}
