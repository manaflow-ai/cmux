import { useSyncExternalStore } from "react";

/// How an inbox notice of two or more threads draws (InboxNoticeCard.tsx). `group`, the default: one
/// tool row, the sender's mark, "N messages from M sessions" and the senders muted, its chevron shown
/// on hover, that opens to a received line per thread. The others are gallery versions kept beside
/// it (InboxNotice.gallery.ts): `group-chevron`, the same row with its chevron always shown;
/// `group-count`, the same row with the count alone (the senders in its tooltip); `lines`, a
/// received line per thread with no head; `card`, the threads' lines always shown in one quiet
/// bordered card. A notice of one thread is its line alone
/// in every look. The native host sends no value, so the default holds there.
export type InboxNoticeLook = "group" | "group-chevron" | "group-count" | "lines" | "card";

/// Whether a look folds the threads under one head row.
export const foldsThreads = (look: InboxNoticeLook): boolean =>
  look === "group" || look === "group-chevron" || look === "group-count";
let current: InboxNoticeLook = "group";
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
export function configureInboxNoticeLook(value: unknown): void {
  const next: InboxNoticeLook =
    value === "group-chevron" || value === "group-count" || value === "lines" || value === "card" ? value : "group";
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
export const useInboxNoticeLook = (): InboxNoticeLook => useSyncExternalStore(subscribe, snapshot, snapshot);

/// The look now, outside React (the row estimator, model.ts).
export const inboxNoticeLook = (): InboxNoticeLook => current;
