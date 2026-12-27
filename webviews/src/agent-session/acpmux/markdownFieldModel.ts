/// The soft band at a long draft's scrolled edges (markdownField.css reads it as
/// `--acpmux-md-fade-band`). The caret reveal keeps the caret this far from the field's edge, so the
/// caret's line never sits in the fade. The attachment row above the prompt fades its scrolled sides
/// by the same band (composer/attachmentIntake.tsx).
export const FADE_BAND_PX = 18;

type ProseDomObserver = {
  flushingSoon?: number;
  queue?: readonly unknown[];
  currentSelection?: { eq(sel: unknown): boolean };
  forceFlush?(): void;
  flush?(): void;
};

/** Brings a browser-moved selection into ProseMirror state before keydown without forcing a redundant
 *  DOMObserver flush when no flush or queued mutation is pending and the DOM selection already matches `currentSelection`. */
export function readDomSelection(view: unknown): void {
  const observer = (view as { domObserver?: ProseDomObserver } | null | undefined)?.domObserver;
  if (!observer) return;
  if (observer.flushingSoon !== undefined && observer.flushingSoon > -1) {
    observer.forceFlush?.();
    return;
  }
  const range = (view as { domSelectionRange?: () => unknown }).domSelectionRange?.();
  if (range && observer.currentSelection && observer.currentSelection.eq(range) && !observer.queue?.length) return;
  observer.flush?.();
}
