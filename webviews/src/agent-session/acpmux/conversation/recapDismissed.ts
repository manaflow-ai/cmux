// The session recaps the person dismissed on this device (RecapNote's ×). The client reads it
// before it makes a recap row and drops the row when the person dismisses it, so a dismissed
// recap leaves no row, and no empty slot, in the transcript. The × writes here even with no live
// client (a sleeping Cloud chat drawn from its saved snapshot has none), and the transcript's
// oneRecap pass (App.tsx) reads the list again on `subscribeRecapDismissed`.
const DISMISSED = "cmux.agentPane.recapDismissed";
const MAX_DISMISSED = 200;

/// Told on each dismissal on this page: the transcript's recap pass reads the list again
/// (App.tsx, useSyncExternalStore over `dismissedRecapKeys`).
const listeners = new Set<() => void>();
const NONE: readonly string[] = [];

export function subscribeRecapDismissed(listener: () => void): () => void {
  listeners.add(listener);
  return () => void listeners.delete(listener);
}

/// The last list read, by the text it was read from: a transcript reads it on each change.
let cache: { raw: string; keys: string[] } | undefined;

function read(): readonly string[] {
  try {
    const raw = globalThis.localStorage?.getItem(DISMISSED) ?? "[]";
    if (cache?.raw === raw) return cache.keys;
    const value: unknown = JSON.parse(raw);
    const keys = Array.isArray(value) ? value.filter((key): key is string => typeof key === "string") : [];
    cache = { raw, keys };
    return keys;
  } catch {
    return NONE;
  }
}

/// Every recap key dismissed on this device (`chat:seq`), oldest first: the same array until the
/// list changes, so it is a useSyncExternalStore snapshot.
export function dismissedRecapKeys(): readonly string[] {
  return read();
}

export function recapDismissed(key: string): boolean {
  return read().includes(key);
}

export function rememberRecapDismissed(key: string): void {
  try {
    const kept = read().filter((other) => other !== key);
    const store = globalThis.localStorage;
    const raw = JSON.stringify([...kept, key].slice(-MAX_DISMISSED));
    if (store && store.getItem(DISMISSED) !== raw) store.setItem(DISMISSED, raw);
  } catch {
    // Storage refused: the recap is gone from this page only (the list read keeps it until the
    // stored text changes).
    cache = { raw: cache?.raw ?? "[]", keys: [...read().filter((other) => other !== key), key] };
  }
  for (const listener of Array.from(listeners)) listener();
}
