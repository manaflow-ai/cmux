// A caret that blinks on a shown, idle page keeps Chromium drawing: each blink is a frame, and on
// macOS the GPU process's display link runs at the screen's refresh rate between them. The idle
// bench caught it (cmux36, 2026-12-06): with the agent pane shown and its composer focused, the
// GPU process woke 62.8 times a second, against 0.8 with the pane hidden.
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/// The class on `<html>` that stops the caret's blink (`caret-animation: manual`, idleCaret.css):
/// the caret stays drawn, it only no longer blinks.
export const CARET_STILL_CLASS = "caret-still";

/// How long the page goes with no key, input, press or focus change before its caret stops
/// blinking. Tests shorten it.
export const caretStill = { ms: 10_000 };

const EVENTS = ["keydown", "input", "pointerdown", "focusin", "selectionchange"] as const;

/// Stops the caret's blink after `caretStill.ms` of no activity in `doc`, and starts it again at
/// the next key, input, press or focus change. Hibernates its timer while `doc` is parked/hidden
/// (keeping the caret still with zero timer wakeups) and uses a trailing deadline so rapid typing
/// never churns clearTimeout/setTimeout per keystroke. Returns the uninstall.
export function stillCaretWhenIdle(doc: Document): () => void {
  const html = doc.documentElement;
  const view = doc.defaultView ?? window;
  let timer: number | undefined;
  let isStill = html.classList.contains(CARET_STILL_CLASS);
  let dueAt = 0;
  let armedFor = Number.POSITIVE_INFINITY;
  let stopped = false;

  const applyStill = () => {
    if (!isStill) {
      isStill = true;
      html.classList.add(CARET_STILL_CLASS);
    }
  };
  const clearStill = () => {
    if (isStill) {
      isStill = false;
      html.classList.remove(CARET_STILL_CLASS);
    }
  };
  const clearTimer = () => {
    if (timer !== undefined) {
      view.clearTimeout(timer);
      timer = undefined;
    }
    armedFor = Number.POSITIVE_INFINITY;
  };
  const arm = (delayMs: number, now: number) => {
    const wait = Math.max(0, delayMs);
    armedFor = now + wait;
    // timeout: idle caret blink-freeze delay; cleared on hide or uninstall.
    timer = view.setTimeout(still, wait);
  };
  const still = () => {
    timer = undefined;
    armedFor = Number.POSITIVE_INFINITY;
    if (stopped) return;
    if (isPageHidden(doc)) {
      applyStill();
      return;
    }
    const now = Date.now();
    const left = dueAt - now;
    if (left > 0) {
      arm(left, now);
      return;
    }
    applyStill();
  };
  const active = () => {
    if (stopped) return;
    if (isPageHidden(doc)) {
      clearTimer();
      applyStill();
      return;
    }
    clearStill();
    const now = Date.now();
    const wait = caretStill.ms;
    dueAt = now + wait;
    if (timer !== undefined && armedFor <= dueAt) return;
    clearTimer();
    arm(wait, now);
  };

  for (let i = 0; i < EVENTS.length; i += 1) doc.addEventListener(EVENTS[i]!, active, true);
  const unsubscribe = onPageVisibilityChange((hidden) => {
    if (stopped) return;
    if (hidden) {
      clearTimer();
      applyStill();
    } else {
      active();
    }
  }, doc);

  if (isPageHidden(doc)) applyStill();
  else active();

  return () => {
    stopped = true;
    unsubscribe();
    for (let i = 0; i < EVENTS.length; i += 1) doc.removeEventListener(EVENTS[i]!, active, true);
    clearTimer();
    isStill = false;
    html.classList.remove(CARET_STILL_CLASS);
  };
}
