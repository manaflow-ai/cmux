// The failed turns whose error card the person closed with its × (cmux#48434: "there should also be a
// place where i can dismiss this"). Kept by chat and turn summary row id (`<chat>:<row>`; a row id is
// only unique within its chat) in the page's storage, so a closed card stays closed when the chat is
// opened again; the newest DISMISSED_LIMIT ids are kept.
import { useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

const KEY = "cmux.agent.dismissedFailures";
export const DISMISSED_LIMIT = 500;

let cachedRaw: string | null | undefined;

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(KEY) ?? null;
  } catch {
    return null;
  }
}

function parseIds(raw: string | null): Set<string> {
  const out = new Set<string>();
  if (!raw) return out;
  try {
    const parsed: unknown = JSON.parse(raw);
    if (Array.isArray(parsed)) {
      const start = Math.max(0, parsed.length - DISMISSED_LIMIT);
      for (let i = start; i < parsed.length; i += 1) {
        const id = parsed[i];
        if (typeof id === "string") out.add(id);
      }
    }
  } catch {
    // Corrupt storage falls back to empty.
  }
  return out;
}

cachedRaw = readRaw();
let ids = parseIds(cachedRaw);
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
  const snap = listenersSnapshot;
  for (let i = 0; i < snap.length; i += 1) snap[i]!();
}

const keyOf = (chat: string, rowId: string) => `${chat}:${rowId}`;

export function isFailureDismissed(chat: string, rowId: string): boolean {
  return ids.has(keyOf(chat, rowId));
}

export function dismissFailure(chat: string, rowId: string): void {
  const key = keyOf(chat, rowId);
  if (ids.has(key)) return;
  ids.add(key);
  while (ids.size > DISMISSED_LIMIT) {
    const oldest = ids.values().next().value;
    if (oldest === undefined) break;
    ids.delete(oldest);
  }
  try {
    const store = globalThis.localStorage;
    if (store) {
      const list: string[] = [];
      for (const item of ids) list.push(item);
      const raw = JSON.stringify(list);
      if (store.getItem(KEY) !== raw) store.setItem(KEY, raw);
      cachedRaw = raw;
    }
  } catch {
    // A blocked store keeps the card closed for this page only.
  }
  notifyListeners();
}

// Another page (the same chat in another tab) closed a card: one listener for the page, which reads
// the key once and tells every footer.
const changed = (event: StorageEvent) => {
  if (event.key !== KEY && event.key !== null) return;
  const raw = readRaw();
  if (raw === cachedRaw) return;
  cachedRaw = raw;
  ids = parseIds(raw);
  notifyListeners();
};

let storageAttached = false;
let stopStorageVisibility: (() => void) | undefined;

function attachStorage() {
  if (storageAttached) return;
  storageAttached = true;
  globalThis.addEventListener?.("storage", changed);
}

function detachStorage() {
  if (!storageAttached) return;
  storageAttached = false;
  globalThis.removeEventListener?.("storage", changed);
}

function startStorageWatch() {
  if (stopStorageVisibility) return;
  if (!isPageHidden()) attachStorage();
  stopStorageVisibility = onPageVisibilityChange((hidden) => {
    if (hidden) {
      detachStorage();
      return;
    }
    attachStorage();
    const raw = readRaw();
    if (raw !== cachedRaw) {
      cachedRaw = raw;
      ids = parseIds(raw);
      notifyListeners();
    }
  });
}

function stopStorageWatch() {
  stopStorageVisibility?.();
  stopStorageVisibility = undefined;
  detachStorage();
}

function subscribe(listener: () => void) {
  if (listeners.size === 0) startStorageWatch();
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size === 0) stopStorageWatch();
  };
}

/// Whether the person closed this failed turn's card in `chat`.
export function useFailureDismissed(chat: string, rowId: string): boolean {
  const key = keyOf(chat, rowId);
  return useSyncExternalStore(
    subscribe,
    () => ids.has(key),
    () => ids.has(key),
  );
}
