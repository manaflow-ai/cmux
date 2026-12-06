// A caret that blinks on a shown, idle page keeps Chromium drawing: each blink is a frame, and on
// macOS the GPU process's display link runs at the screen's refresh rate between them. The idle
// bench caught it (cmux36, 2026-12-06): with the agent pane shown and its composer focused, the
// GPU process woke 62.8 times a second, against 0.8 with the pane hidden.

/// The class on `<html>` that stops the caret's blink (`caret-animation: manual`, idleCaret.css):
/// the caret stays drawn, it only no longer blinks.
export const CARET_STILL_CLASS = "caret-still";

/// How long the page goes with no key, input, press or focus change before its caret stops
/// blinking. Tests shorten it.
export const caretStill = { ms: 10_000 };

/// Stops the caret's blink after `caretStill.ms` of no activity in `doc`, and starts it again at
/// the next key, input, press or focus change. Returns the uninstall.
export function stillCaretWhenIdle(doc: Document): () => void {
  const html = doc.documentElement;
  const view = doc.defaultView ?? window;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const still = () => {
    timer = undefined;
    html.classList.add(CARET_STILL_CLASS);
  };
  const active = () => {
    html.classList.remove(CARET_STILL_CLASS);
    if (timer !== undefined) view.clearTimeout(timer);
    timer = view.setTimeout(still, caretStill.ms);
  };
  const events = ["keydown", "input", "pointerdown", "focusin", "selectionchange"] as const;
  for (const name of events) doc.addEventListener(name, active, true);
  active();
  return () => {
    for (const name of events) doc.removeEventListener(name, active, true);
    if (timer !== undefined) view.clearTimeout(timer);
    html.classList.remove(CARET_STILL_CLASS);
  };
}
