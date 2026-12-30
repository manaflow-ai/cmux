import type { EnvironmentOpen } from "../../pages/cloud/environmentModel";
import { releaseFlagOn } from "../../experiments/releaseFlags";

const EMPTY_OPEN: EnvironmentOpen = {};
let current: (EnvironmentOpen & { request: number }) | undefined;
let sequence = 0;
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

/** Shared entry point for the Session Info cog and startup checklist. One editor per agent page. */
/// Nothing opens while cmux Cloud is off by release flag: Environments are Cloud's.
export function openCloudEnvironment(options: EnvironmentOpen = EMPTY_OPEN) {
  if (!releaseFlagOn("cloudRelease")) return;
  current = { ...options, request: ++sequence };
  notifyListeners();
}
export const cloudEnvironmentRequest = () => current;
export function subscribeCloudEnvironment(listener: () => void) {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}
export function closeCloudEnvironmentRequest(request: number) {
  if (current?.request !== request) return;
  current = undefined;
  notifyListeners();
}
