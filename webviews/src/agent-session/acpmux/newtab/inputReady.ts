import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// The longest a New Tab field's readiness waits for its page to get focus. The app holds every key
/// typed after Cmd-T until the readiness comes, so this wait only delays when those keys show; past
/// it the readiness goes anyway (a page the app focuses only at the readiness never waits longer).
export const INPUT_READY_FOCUS_WAIT_MS = 300;

/// Reports a New Tab field's readiness (`report`) once its page has focus: at once when `view`'s
/// document has it, else at the window's next `focus` event, or after `waitMs`. Hibernates the
/// listener and timeout while `view.document` is hidden (for example, a parked prewarmed spare).
///
/// The app replays the keys typed after Cmd-T into the page as soon as the readiness comes. A
/// Chromium page that was shown a moment ago is often not focused yet: its renderer dropped every
/// replayed key, and after a cold launch Cmd-T then "hello" left the field empty, about one try in
/// five (cmux-lawrence-2, 2026-11-11). Focused, the same page took all five keys.
///
/// Returns a cancel function; after it runs, `report` never runs.
export function reportInputReadyWhenFocused(
  view: Window | null | undefined,
  report: () => void,
  waitMs: number = INPUT_READY_FOCUS_WAIT_MS,
): () => void {
  if (!view || view.document.hasFocus()) {
    report();
    return () => {};
  }
  const doc = view.document;
  let done = false;
  let listening = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const nowAt = Date.now();
  const dueAt = nowAt + waitMs;

  const detach = () => {
    if (listening) {
      listening = false;
      view.removeEventListener("focus", fire);
    }
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };

  const fire = () => {
    if (done) return;
    done = true;
    stopVisibility();
    detach();
    report();
  };

  const armTimer = (delay: number) => {
    if (done || timer !== undefined) return;
    // timeout: bounded fallback wait for New Tab window focus before reporting input readiness
    timer = setTimeout(() => {
      timer = undefined;
      if (done || isPageHidden(doc)) return;
      const remaining = dueAt - Date.now();
      if (remaining > 0) {
        armTimer(remaining);
        return;
      }
      fire();
    }, delay);
  };

  const attach = (delay: number) => {
    if (done) return;
    if (doc.hasFocus()) {
      fire();
      return;
    }
    if (!listening) {
      listening = true;
      view.addEventListener("focus", fire);
    }
    armTimer(delay);
  };

  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (done) return;
    if (hidden) {
      detach();
      return;
    }
    const remaining = dueAt - Date.now();
    if (remaining > 0) attach(remaining);
    else fire();
  }, doc);

  if (!isPageHidden(doc)) attach(waitMs);

  return () => {
    if (done) return;
    done = true;
    stopVisibility();
    detach();
  };
}
