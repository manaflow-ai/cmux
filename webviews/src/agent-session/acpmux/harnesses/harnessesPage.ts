// Opens the pane's Harnesses page from a control the pane does not own (the model picker's +).
// The pane registers the one opener while it is mounted; the Quick Composer, which cannot show
// the page, registers none, so its + is hidden.
import { useSyncExternalStore } from "react";

let opener: (() => void) | undefined;
const listeners = new Set<() => void>();
const changed = () => {
  for (const listener of listeners) listener();
};

/// Registers `open`; returns the unregister function.
export function registerHarnessesPage(open: () => void): () => void {
  opener = open;
  changed();
  return () => {
    if (opener !== open) return;
    opener = undefined;
    changed();
  };
}

/// Menus open over the page (the model picker): each closes as the page opens, so an Install…
/// that sent the person there never leaves the menu floating over it (Leo 2026-11-30: "the context
/// menu didn't disappear when i went to the harnesses area thing").
const openings = new Set<() => void>();

/// Runs `close` each time the Harnesses page opens; returns the unregister function.
export function onHarnessesPageOpen(close: () => void): () => void {
  openings.add(close);
  return () => openings.delete(close);
}

/// Shows the Harnesses page; false when no pane is mounted.
export function openHarnessesPage(): boolean {
  for (const close of [...openings]) close();
  opener?.();
  return opener !== undefined;
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};

/// `openHarnessesPage` while a pane that can show the page is mounted, else undefined.
export function useHarnessesPage(): (() => void) | undefined {
  return useSyncExternalStore(subscribe, () => (opener ? openHarnessesPage : undefined));
}
