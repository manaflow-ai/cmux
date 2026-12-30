// The device chats the host pushes (`deviceChats`, CmuxNextAgentPane AgentPaneDeviceChat): the
// acpmux chat index's newest chats, the same source as the sidebar's All chats. A module store,
// so a push that arrives before the New Tab screen mounts is kept; the screen reads it with
// `useDeviceChats` (no effect).
import { useSyncExternalStore } from "react";

/// `parent`: the chat whose agent started this one; such a chat folds under it, never on its own.
export type DeviceChat = { key: string; harness: string; title?: string; updatedAt: number; parent?: string };

const EMPTY_CHATS: DeviceChat[] = [];
let chats: DeviceChat[] = EMPTY_CHATS;
let pushes = 0;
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

/// Replaces the list from a host push; anything malformed is dropped.
export function setDeviceChats(value: unknown): void {
  if (!Array.isArray(value) || value.length === 0) {
    chats = EMPTY_CHATS;
  } else {
    const out: DeviceChat[] = [];
    for (let i = 0; i < value.length; i += 1) {
      const chat = value[i] as Partial<DeviceChat> | null;
      if (!chat || typeof chat.key !== "string" || typeof chat.harness !== "string") continue;
      const next: DeviceChat = {
        key: chat.key,
        harness: chat.harness,
        updatedAt: typeof chat.updatedAt === "number" ? chat.updatedAt : 0,
      };
      if (typeof chat.title === "string" && chat.title) next.title = chat.title;
      if (typeof chat.parent === "string" && chat.parent) next.parent = chat.parent;
      out.push(next);
    }
    chats = out.length > 0 ? out : EMPTY_CHATS;
  }
  pushes += 1;
  notifyListeners();
}

/// A new page's start (tests): no chats pushed yet. A test that pushes the list calls this in its
/// teardown, so a later file's New Tab is not drawn as a Mac that already has chats.
export function resetDeviceChatsForTests(): void {
  chats = EMPTY_CHATS;
  pushes = 0;
}

/// How many pushes this page received: a list compares it with the one its rows answer
/// (settledCache.ts) to tell a change it has not read from a mount.
export function devicePushCount(): number {
  return pushes;
}

export function deviceChats(): DeviceChat[] {
  return chats;
}

/// Runs `listener` after every host push (the All chats list reloads its first page when the index
/// arrives after it mounted, cx-ztlw).
export function subscribeDeviceChats(listener: () => void): () => void {
  return subscribe(listener);
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

export function useDeviceChats(): DeviceChat[] {
  return useSyncExternalStore(subscribe, deviceChats, deviceChats);
}
