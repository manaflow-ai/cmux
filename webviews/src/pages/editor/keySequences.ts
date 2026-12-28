/**
 * Watches Monaco's chord mode (e.g. Cmd-K waiting for Cmd-0) after keydown/focusout and notifies
 * the host whenever chord mode enters or leaves. Cancels pending checks on dispose and clears an
 * active chord notification so the host never stays stuck in chord mode after the editor closes.
 */
export function watchEditorKeySequences(
  container: HTMLElement,
  isInChordMode: () => boolean,
  onKeySequence?: (pending: boolean) => void,
): { dispose(): void } {
  let pending = false;
  let disposed = false;
  let timer: ReturnType<typeof setTimeout> | undefined;

  const check = () => {
    if (disposed) return;
    const now = isInChordMode();
    if (now === pending) return;
    pending = now;
    onKeySequence?.(now);
  };

  const scheduleCheck = () => {
    if (disposed) return;
    if (timer !== undefined) clearTimeout(timer);
    timer = setTimeout(() => {
      timer = undefined;
      check();
    }, 0);
  };

  // ui-allow: reads Monaco's chord state after its keydown; Monaco owns the keys.
  container.addEventListener("keydown", scheduleCheck);
  container.addEventListener("focusout", scheduleCheck);

  return {
    dispose: () => {
      disposed = true;
      if (timer !== undefined) {
        clearTimeout(timer);
        timer = undefined;
      }
      container.removeEventListener("keydown", scheduleCheck);
      container.removeEventListener("focusout", scheduleCheck);
      if (pending) {
        pending = false;
        onKeySequence?.(false);
      }
    },
  };
}
