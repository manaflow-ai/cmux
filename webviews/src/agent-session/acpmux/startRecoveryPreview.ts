// Presentation-only Labs state. The existing host setting owns persistence and defaults.
import { useSyncExternalStore } from "react";

let enabled = false;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

export function setStartRecoveryPreview(on: boolean): void {
  if (enabled === on) return;
  enabled = on;
  notifyListeners();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  if (listenersSnapshot !== null) listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

const getSnapshot = (): boolean => enabled;
const getServerSnapshot = (): boolean => false;

export function useStartRecoveryPreview(): boolean {
  return useSyncExternalStore(subscribe, getSnapshot, getServerSnapshot);
}
