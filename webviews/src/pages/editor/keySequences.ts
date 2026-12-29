import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

/**
 * Watches Monaco's chord mode (e.g. Cmd-K waiting for Cmd-0) after keydown/focusout and notifies
 * the host whenever chord mode enters or leaves. Cancels pending checks on dispose, hibernates
 * listeners and pending checks while the page is hidden, and clears an active chord notification
 * so the host never stays stuck in chord mode after the editor closes.
 */
export function watchEditorKeySequences(
  container: HTMLElement,
  isInChordMode: () => boolean,
  onKeySequence?: (pending: boolean) => void,
): { dispose(): void } {
  const doc = container.ownerDocument;
  let pending = false;
  let disposed = false;
  let attached = false;
  let deferredCheck = false;
  let timer: ReturnType<typeof setTimeout> | undefined;

  const clearTimer = () => {
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  };

  const check = () => {
    if (disposed) return;
    deferredCheck = false;
    const now = isInChordMode();
    if (now === pending) return;
    pending = now;
    onKeySequence?.(now);
  };

  const scheduleCheck = () => {
    if (disposed) return;
    if (isPageHidden(doc)) {
      clearTimer();
      deferredCheck = true;
      return;
    }
    clearTimer();
    // timeout: read Monaco chord state after keydown/focusout dispatch; hibernates while hidden.
    timer = setTimeout(() => {
      timer = undefined;
      check();
    }, 0);
  };

  const attach = () => {
    if (attached || disposed) return;
    attached = true;
    // ui-allow: reads Monaco's chord state after its keydown; Monaco owns the keys.
    container.addEventListener("keydown", scheduleCheck);
    container.addEventListener("focusout", scheduleCheck);
  };

  const detach = () => {
    if (!attached) return;
    attached = false;
    container.removeEventListener("keydown", scheduleCheck);
    container.removeEventListener("focusout", scheduleCheck);
  };

  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (disposed) return;
    if (hidden) {
      if (timer !== undefined) deferredCheck = true;
      clearTimer();
      detach();
    } else {
      attach();
      if (deferredCheck || pending) check();
    }
  }, doc);

  if (!isPageHidden(doc)) attach();

  return {
    dispose: () => {
      disposed = true;
      stopVisibility();
      clearTimer();
      detach();
      if (pending) {
        pending = false;
        onKeySequence?.(false);
      }
    },
  };
}
