import { useSyncExternalStore } from "react";

/// How an inbox thread's line opens to its whole thread (InboxNoticeCard.tsx). Shut, every look shows
/// the newest message's text under the line. `inline`, the default: opened, the card holds every
/// message of the thread, oldest first, each under its sender and time. `drill`, a gallery version
/// kept beside it (InboxNotice.gallery.ts), as the Background tasks panel drills in: opened, the card
/// holds a row per message (sender, time, first line) under a back control, and a row opens that
/// message whole under its own back control. The native host sends no value, so the default holds.
export type InboxThreadLook = "inline" | "drill";

let current: InboxThreadLook = "inline";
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
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

/// The theme carried a look: the transcript follows at once. Anything else keeps the default.
export function configureInboxThreadLook(value: unknown): void {
  const next: InboxThreadLook = value === "drill" ? "drill" : "inline";
  if (next === current) return;
  current = next;
  notifyListeners();
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};
const snapshot = () => current;

/// The look now.
export const useInboxThreadLook = (): InboxThreadLook => useSyncExternalStore(subscribe, snapshot, snapshot);

/// The look now, outside React (the row estimator, model.ts).
export const inboxThreadLook = (): InboxThreadLook => current;
