// What Cloud options > MCP servers' "Add in Settings" runs: the composer wires it to Settings > Integrations >
// Connections (where a server is connected); unset, the section shows no link.
import { useSyncExternalStore } from "react";

type Opener = (() => void) | undefined;
let opener: Opener;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

const subscribeOpener = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};

const readOpener = (): Opener => opener;

/** Sets (or, with `undefined`, clears) the opener; every shown section follows. */
export function setMcpSettingsOpener(open: Opener): void {
  if (opener === open) return;
  opener = open;
  notifyListeners();
}

export function useMcpSettingsOpener(): Opener {
  return useSyncExternalStore(subscribeOpener, readOpener);
}
