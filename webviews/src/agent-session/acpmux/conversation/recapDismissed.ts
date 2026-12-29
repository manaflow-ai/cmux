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
let listenersSnapshot: (() => void)[] | null = null;
const NONE: readonly string[] = [];

function notifyListeners(): void {
  if (listeners.size === 0) return;
  listenersSnapshot ??= Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

export function subscribeRecapDismissed(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

type RecapCache = { raw: string; keys: readonly string[]; set: ReadonlySet<string> };
const EMPTY_CACHE: RecapCache = { raw: "[]", keys: NONE, set: new Set() };

/// The last list read, by the text it was read from: a transcript reads it on each change.
let cache: RecapCache | undefined;

function readEntry(): RecapCache {
  try {
    const raw = globalThis.localStorage?.getItem(DISMISSED) ?? "[]";
    if (cache?.raw === raw) return cache;
    const value: unknown = JSON.parse(raw);
    let keys: readonly string[] = NONE;
    if (Array.isArray(value) && value.length > 0) {
      const parsed: string[] = [];
      for (let i = 0; i < value.length; i += 1) {
        const key = value[i];
        if (typeof key === "string") parsed.push(key);
      }
      keys = parsed.length > 0 ? parsed : NONE;
    }
    cache = keys === NONE && raw === "[]" ? EMPTY_CACHE : { raw, keys, set: new Set(keys) };
    return cache;
  } catch {
    return EMPTY_CACHE;
  }
}

/// Every recap key dismissed on this device (`chat:seq`), oldest first: the same array until the
/// list changes, so it is a useSyncExternalStore snapshot.
export function dismissedRecapKeys(): readonly string[] {
  return readEntry().keys;
}

export function recapDismissed(key: string): boolean {
  return readEntry().set.has(key);
}

export function rememberRecapDismissed(key: string): void {
  const existing = readEntry().keys;
  if (existing.length > 0 && existing[existing.length - 1] === key) return;
  const filtered: string[] = [];
  for (let i = 0; i < existing.length; i += 1) {
    const other = existing[i]!;
    if (other !== key) filtered.push(other);
  }
  filtered.push(key);
  const next = filtered.length > MAX_DISMISSED ? filtered.slice(filtered.length - MAX_DISMISSED) : filtered;
  try {
    const store = globalThis.localStorage;
    const raw = JSON.stringify(next);
    if (store) {
      const shouldWrite = cache ? cache.raw !== raw : store.getItem(DISMISSED) !== raw;
      if (shouldWrite) store.setItem(DISMISSED, raw);
    }
    cache = { raw: store ? raw : "[]", keys: next, set: new Set(next) };
  } catch {
    // Storage refused: the recap is gone from this page only (the list read keeps it until the
    // stored text changes).
    cache = { raw: cache?.raw ?? "[]", keys: next, set: new Set(next) };
  }
  notifyListeners();
}
