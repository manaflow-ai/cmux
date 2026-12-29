// A native range slider's drag, ended on every release, including one the page never hears
// (https://github.com/manaflow-ai/cmux/issues/65781: "it drags left and right even when im not mouse
// down").
//
// The engine's slider thumb holds the mouse itself for its drag and leaves drag mode only when the
// thumb gets the mouseup; until then every move over it drags it, with no button down. So:
//
// - Never call setPointerCapture on a range input (or an ancestor of one). In WebKit the capture
//   takes the mouseup from the thumb, which then never leaves drag mode and sends no `change`.
// - Without a capture, a WebKit drag that starts on the thumb reaches the input as `mouseup` (then
//   the native `change`) wherever the pointer is released, and sends no `pointerup`; a press on the
//   track sends both. A slider that tracks its own drag ends it on any of them.
// - A release can also never reach the page at all (let go over another window, or the page's window
//   moved or lost the mouse mid-drag). The page then hears its next move with no button down, or the
//   window's blur. Toggling `disabled` is the one page-side call that ends the engine's thumb drag in
//   WebKit and Chromium alike (a synthetic mouseup or a blur does not); it keeps the focus. Chromium
//   already ends a drag on its first buttonless move by itself; WebKit does not, so this does it in
//   both. Both engines read the buttons from the system's mouse state, so input posted without it
//   (a driver that sends no button state) ends a drag here as it does in Chromium.

import type { PointerEvent as ReactPointerEvent } from "react";
import { onPageVisibilityChange } from "./visibleInterval";

export interface RangeDrag {
  /** A primary press on the slider started a drag. */
  start?(): void;
  /** The drag ended: released, cancelled, blurred, or its release lost. May run more than once per drag. */
  end?(): void;
}

/** The range input's handlers for a drag that ends on every release (spread them on the input). */
export function rangeDrag({ start, end = () => {} }: RangeDrag = {}) {
  return {
    onPointerDown(event: ReactPointerEvent<HTMLInputElement>) {
      // A secondary press drags nothing (and a context menu takes its release).
      if (event.button > 0) return;
      start?.();
      // A lost release cancels the press on the input, so the handler that ends it is this render's
      // or a later one's `onPointerCancel`, never this press's (a stale `end` reads stale state).
      watchRangePress(event.currentTarget);
    },
    onMouseUp: end,
    onPointerUp: end,
    onPointerCancel: end,
    onBlur: end,
  };
}

/** The events a release the page hears sends. */
const RELEASES = ["mouseup", "pointerup", "pointercancel"] as const;

/**
 * Follows a press on `input` until its release. A release the page never hears (a move with no
 * button down, or the window's blur, first) ends the engine's thumb drag and sends the input a
 * `pointercancel`, which ends the slider's own drag. Returns a stop.
 */
export function watchRangePress(input: HTMLInputElement): () => void {
  const doc = input.ownerDocument;
  const view = doc.defaultView;
  const released = () => stop();
  const lose = () => {
    stop();
    endThumbDrag(input);
    if (view) input.dispatchEvent(new view.Event("pointercancel", { bubbles: true }));
  };
  const moved = (event: MouseEvent) => {
    if (event.buttons === 0) lose();
  };
  let stopped = false;
  let unsubscribe: () => void = () => {};
  function stop() {
    if (stopped) return;
    stopped = true;
    unsubscribe();
    for (const type of RELEASES) doc.removeEventListener(type, released, true);
    doc.removeEventListener("pointermove", moved, true);
    doc.removeEventListener("mousemove", moved, true);
    view?.removeEventListener("blur", lose);
  }
  unsubscribe = onPageVisibilityChange((hidden) => {
    if (hidden) lose();
  }, doc);
  for (const type of RELEASES) doc.addEventListener(type, released, true);
  doc.addEventListener("pointermove", moved, { capture: true, passive: true });
  doc.addEventListener("mousemove", moved, { capture: true, passive: true });
  view?.addEventListener("blur", lose);
  return stop;
}

/** Ends the engine's own thumb drag on `input`: a disabled slider leaves drag mode. */
function endThumbDrag(input: HTMLInputElement) {
  if (input.disabled) return;
  input.disabled = true;
  input.disabled = false;
}
