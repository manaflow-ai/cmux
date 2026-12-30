// Opens the pane's Harnesses page from a control the pane does not own (the model picker's +).
// The pane registers the one opener while it is mounted; the Quick Composer, which cannot show
// the page, registers none, so its + is hidden.
import { useSyncExternalStore } from "react";

let opener: (() => void) | undefined;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

const changed = () => {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
};

/// Registers `open`; returns the unregister function.
export function registerHarnessesPage(open: () => void): () => void {
  const prev = opener;
  opener = open;
  if (prev !== open) changed();
  return () => {
    if (opener !== open) return;
    opener = undefined;
    changed();
  };
}

/// Shows the Harnesses page; false when no pane is mounted.
export function openHarnessesPage(): boolean {
  opener?.();
  return opener !== undefined;
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};

const getSnapshot = (): (() => void) | undefined => (opener ? openHarnessesPage : undefined);

/// `openHarnessesPage` while a pane that can show the page is mounted, else undefined.
export function useHarnessesPage(): (() => void) | undefined {
  return useSyncExternalStore(subscribe, getSnapshot);
}
