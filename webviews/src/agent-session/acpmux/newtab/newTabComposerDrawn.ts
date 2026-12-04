import { useEffect, useState } from "react";
import { COMPOSER_READY_EVENT } from "../composerFocus";

// When a New Tab page's composer is drawn, for the page's paint report (App.tsx `pane.painted`, `newTabDrawn`).
// The report came one frame after the New Tab chunk loaded, before the screen's composer existed: the host ended
// its paint hold and took its picture away over an empty page body, 4 to 33 frames before the composer drew
// (2026-12-04, build v4: the page's first-contentful-paint came 55 ms after its report). The composer is drawn
// once its field exists (MarkdownField's COMPOSER_READY_EVENT, sent when its editor's lines went in) and the
// document's fonts are ready, so its text draws in the frame the report waits for.
//
// A page whose field never comes (an error) reports through the host error it says (`hostErrorSaid`); the host's
// own bounds hold for a page that reports nothing (its paint hold's limit, its picture's limit, its give-up).

/// Whether the composer of this New Tab page is drawn. `waits`: the page shows a New Tab screen with a composer
/// (not its history screen); false answers true at once.
export function useNewTabComposerDrawn(waits: boolean): boolean {
  const [drawn, setDrawn] = useState(false);
  useEffect(() => {
    if (!waits || drawn) return;
    let live = true;
    const ready = () => {
      window.removeEventListener(COMPOSER_READY_EVENT, ready);
      const fonts = typeof document === "undefined" ? undefined : document.fonts?.ready;
      void Promise.resolve(fonts).then(
        () => live && setDrawn(true),
        () => live && setDrawn(true),
      );
    };
    window.addEventListener(COMPOSER_READY_EVENT, ready);
    // A field made before this wait began (its event already sent) counts at once.
    if (typeof document !== "undefined" && document.querySelector(".nt-field [contenteditable]")) ready();
    return () => {
      live = false;
      window.removeEventListener(COMPOSER_READY_EVENT, ready);
    };
  }, [waits, drawn]);
  return !waits || drawn;
}
