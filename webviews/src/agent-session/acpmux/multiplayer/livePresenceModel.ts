import type { ChatPresence } from "./participants";

type Shown = { sessionId: string | undefined; presence: ChatPresence | undefined };
let current: Shown | undefined;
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

export const shownPresence = {
  subscribe(listener: () => void): () => void {
    listeners.add(listener);
    listenersSnapshot = null;
    return () => {
      if (listeners.delete(listener)) listenersSnapshot = null;
    };
  },
  get: (): Shown | undefined => current,
  set(sessionId: string | undefined, presence: ChatPresence | undefined): void {
    if (current?.sessionId === sessionId && current?.presence === presence) return;
    current = presence === undefined && sessionId === undefined ? undefined : { sessionId, presence };
    notifyListeners();
  },
};
