// Retired: the composer hint pitching Non-ZDR for more usage was removed (zero data retention stays on without
// nagging to turn it off). The storage key is kept registered for persisted-formats compatibility.
import { useSyncExternalStore } from "react";
import type { InferenceTiers } from "./inferenceConsent";

export type IncludedZdrHintFacts = {
  /// The composer is a Cloud v2 chat's, or a new chat's with Cloud picked. Never a local chat.
  cloud: boolean;
  /// The backend's included-inference answer; undefined until it says.
  tiers: InferenceTiers | undefined;
  /// The model the chat runs or will start on, as the bridge names it (`<agent>/<model>`); undefined when unknown.
  model: string | undefined;
  /// The person closed the hint on this install.
  dismissed: boolean;
};

/// Always undefined: the composer never pitches turning off zero data retention for more usage.
export function includedZdrHintTimes(_facts: IncludedZdrHintFacts): number | undefined {
  return undefined;
}

/// The install's record that the hint was closed: one key in the page's storage, read by every pane.
const KEY = "cmux.cloudIncluded.zdrHint.closed";
const listeners = new Set<() => void>();
let closedHere = false;
function closed(): boolean {
  if (closedHere) return true;
  try {
    return globalThis.localStorage?.getItem(KEY) === "1";
  } catch {
    return false;
  }
}
export const includedZdrHint = {
  closed,
  /// The X: closed for good on this install (and for this page even when its storage refuses the write).
  close() {
    closedHere = true;
    try {
      globalThis.localStorage?.setItem(KEY, "1");
    } catch {
      // The page keeps `closedHere`.
    }
    for (const listener of listeners) listener();
  },
  subscribe(listener: () => void) {
    listeners.add(listener);
    return () => listeners.delete(listener);
  },
  /// A test's clean slate.
  reset() {
    closedHere = false;
    try {
      globalThis.localStorage?.removeItem(KEY);
    } catch {
      // Nothing was kept.
    }
    for (const listener of listeners) listener();
  },
};
export function useIncludedZdrHintClosed(): boolean {
  return useSyncExternalStore(includedZdrHint.subscribe, includedZdrHint.closed, includedZdrHint.closed);
}
