import { experimentArm } from "../../../experiments/experiment";
import { sessionOffer } from "./sessionOffer.experiment";

/// Whether suggested tasks are on, as the host last said (`applySuggestedTasks` or the page host's
/// `suggestedTasks` event): the `sessions.promptSuggestions` setting, or the Debug tunable
/// `agent.suggestedTasks` forcing them on.
let toggle = false;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

/// Subscribes a pane client to `offersShown()` changes so every mounted view redraws when the host
/// pushes or toggles `suggestedTasks`.
export function subscribeSuggestedTasks(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// Records the host's suggested tasks toggle; true when it changed what draws.
export function setSuggestedTasks(on: boolean): boolean {
  const before = offersShown();
  toggle = on;
  const changed = offersShown() !== before;
  if (changed) {
    const size = listeners.size;
    if (size === 1) {
      for (const listener of listeners) {
        listener();
        break;
      }
    } else if (size > 1) {
      if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
      const snapshot = listenersSnapshot;
      for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
    }
  }
  return changed;
}

/// Whether an agent's offers draw (cx-lo9yf): with the host's suggested tasks on, or the
/// `session-offer` experiment's `on` arm. The host's value is Settings > Suggest Follow-Up Tasks (on by
/// default) or the `agent.suggestedTasks` Debug toggle forcing it on; off, offers draw nothing.
export function offersShown(): boolean {
  return toggle || experimentArm(sessionOffer) === "on";
}

/// The row kind of a task's result while its prompt waits in the chat's queue: its received line
/// (SuggestedTasks.tsx `ReceivedResult`), drawn before the prompt itself lands.
export const OFFER_RESULT = "offerResult";
