// The theme's personality decorations (ThemeDecorations.swift): named slots a look fills with something
// playful, the first step toward ricing. The host sends the filled ones with the theme
// (WebTheme `decorations`), which the bootstrap writes as `data-cmux-decoration-<slot>="<name>"` on
// <html>; an empty slot has no attribute, and the page draws what it drew before slots. An external
// store, read with useSyncExternalStore (no effects), hibernating the theme listener while hidden.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";

/** A place a decoration can fill (ThemeDecorations.Slot). `updated-notes-look` carries how the
    Updated card's changes stand in their popover (UpdatedNotesLook), only when not `sections`.
    `updated-card-preview` carries the
    Updated card's Debug look for its changes (UpdatedCardPreviewMode), only when not the shipped one. */
export type DecorationSlot = "updated-card" | "updated-card-preview" | "updated-notes-look";

/** The decoration filling `slot` now, or null. */
export function readDecoration(slot: DecorationSlot): string | null {
  return globalThis.document?.documentElement.getAttribute(`data-cmux-decoration-${slot}`) ?? null;
}

function subscribe(listener: () => void): () => void {
  const win = globalThis.window;
  if (!win) return () => undefined;
  const doc = win.document;
  let attached = false;
  const attach = () => {
    if (attached) return;
    attached = true;
    win.addEventListener("cmux-theme", listener);
  };
  const detach = () => {
    if (!attached) return;
    attached = false;
    win.removeEventListener("cmux-theme", listener);
  };
  if (!isPageHidden(doc)) attach();
  const stopVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detach();
    } else {
      attach();
      listener();
    }
  }, doc);
  return () => {
    stopVisibility();
    detach();
  };
}

/** The decoration filling `slot`, following theme pushes. */
export function useDecoration(slot: DecorationSlot): string | null {
  return useSyncExternalStore(
    subscribe,
    () => readDecoration(slot),
    () => null,
  );
}
