// Which scroller a wheel moves, for the transcript's follow rule (VirtualTranscript.tsx
// `readerDown`, TanStackTranscript.tsx `onNativeWheel`): only the reader's own scroll of the
// transcript releases or restores following (Leo, 2026-11-07: "Like I can just click the jump
// to bottom button if I want").

const SCROLLABLE = new Set(["auto", "scroll", "overlay"]);

function wheelScrolls(
  event: Pick<WheelEvent, "composedPath" | "deltaY">,
  scroller: Element,
  direction: "down" | "up",
): boolean {
  if (direction === "down" ? event.deltaY <= 0 : event.deltaY >= 0) return false;
  for (const node of event.composedPath()) {
    if (node === scroller) return true;
    const element = node as Element;
    // Check property presence (`in`) and computed overflow BEFORE scrollHeight/clientHeight:
    // reading layout geometry first forces synchronous layout on every non-scrolling ancestor
    // in `composedPath()` (20-40 nodes per 120Hz wheel tick).
    if (!element || typeof element.getAttribute !== "function" || !("scrollHeight" in element)) continue;
    const style = element.ownerDocument?.defaultView?.getComputedStyle(element);
    if (!style || !SCROLLABLE.has(style.overflowY)) continue;
    // A scroll container with contained overscroll keeps the wheel even when its content fits
    // (e.g. a short .cv-filepeek__body), without needing a layout read.
    if (style.overscrollBehaviorY === "contain" || style.overscrollBehaviorY === "none") return false;
    const scrollHeight = element.scrollHeight;
    const clientHeight = element.clientHeight;
    if (typeof scrollHeight !== "number" || scrollHeight <= clientHeight + 0.5) continue;
    // Room left in this direction: the wheel scrolls this element, not the transcript.
    if (direction === "down" ? element.scrollTop + clientHeight < scrollHeight - 1 : element.scrollTop > 1)
      return false;
  }
  return false;
}

/// Whether a wheel down over `event`'s target scrolls `scroller` itself. The browser hands the wheel
/// to the innermost element on its path that can still scroll down; one at its bottom passes it on
/// to the next, unless its `overscroll-behavior` (contain or none) keeps the wheel. A tool's output
/// at its end therefore moves the transcript, and one with room left moves only itself. O(depth of
/// the path), a few style reads per wheel event.
export function wheelScrollsDown(event: Pick<WheelEvent, "composedPath" | "deltaY">, scroller: Element): boolean {
  return wheelScrolls(event, scroller, "down");
}

/// Symmetric upward check: whether a wheel up over `event`'s target scrolls `scroller` itself.
/// An inner scrollable tool output or code block with `scrollTop > 1` (or `overscroll-behavior-y`
/// contain/none at its top) keeps the wheel instead of detaching transcript follow.
export function wheelScrollsUp(event: Pick<WheelEvent, "composedPath" | "deltaY">, scroller: Element): boolean {
  return wheelScrolls(event, scroller, "up");
}

/// A text field (input, textarea, select, contenteditable): its keys move its own caret.
export function editableTarget(target: EventTarget | null): boolean {
  const element = target as Element | null;
  return (
    typeof element?.closest === "function" &&
    element.closest("input, textarea, select, [contenteditable]:not([contenteditable=false])") !== null
  );
}
