// When the "zero data retention is on" hint shows over a Cloud chat's composer (IncludedZdrHint.tsx). It tells a
// person on a plan's included model, in zero data retention, that shared-data mode gives more included usage, and
// opens the consent sheet that explains it. Nothing here is a number of the page's: the multiplier, the tier and
// whether the mode is offered are the backend's (inferenceConsent.ts `consentView`).
import { useSyncExternalStore } from "react";
import { consentView, type InferenceTiers } from "./inferenceConsent";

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

/// How many times more included usage shared-data mode gives, when the hint shows; undefined when it does not.
/// It shows only to a person in zero data retention whose plan includes the model the chat is on, who is offered
/// shared-data mode and may agree to it themselves, and only when the backend says how much more.
export function includedZdrHintTimes(facts: IncludedZdrHintFacts): number | undefined {
  const { tiers } = facts;
  if (!facts.cloud || facts.dismissed || !tiers) return undefined;
  if (tiers.state !== "included" || tiers.tier !== "zdr") return undefined;
  const view = consentView(tiers);
  if (!view.show || !view.canAgree || view.multiplier === null) return undefined;
  // Any model the plan includes, not only the one the picker lists first.
  const model = facts.model;
  const offer = tiers.offer;
  if (!model || !offer || offer.length === 0) return undefined;
  const modelLen = model.length;
  let included = false;
  for (let i = 0; i < offer.length; i += 1) {
    const entry = offer[i]!;
    const agent = entry.agent;
    const entryModel = entry.model;
    if (
      agent &&
      entryModel &&
      agent.length + 1 + entryModel.length === modelLen &&
      model.charCodeAt(agent.length) === 47 &&
      model.startsWith(agent) &&
      model.endsWith(entryModel)
    ) {
      included = true;
      break;
    }
  }
  if (!included) return undefined;
  return view.multiplier;
}

/// The install's record that the hint was closed: one key in the page's storage, read by every pane.
const KEY = "cmux.cloudIncluded.zdrHint.closed";
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
let closedHere = false;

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
      const store = globalThis.localStorage;
      if (store && store.getItem(KEY) !== "1") store.setItem(KEY, "1");
    } catch {
      // The page keeps `closedHere`.
    }
    notifyListeners();
  },
  subscribe(listener: () => void) {
    listeners.add(listener);
    listenersSnapshot = null;
    return () => {
      if (listeners.delete(listener)) listenersSnapshot = null;
    };
  },
  /// A test's clean slate.
  reset() {
    closedHere = false;
    try {
      globalThis.localStorage?.removeItem(KEY);
    } catch {
      // Nothing was kept.
    }
    notifyListeners();
  },
};
export function useIncludedZdrHintClosed(): boolean {
  return useSyncExternalStore(includedZdrHint.subscribe, includedZdrHint.closed, includedZdrHint.closed);
}
