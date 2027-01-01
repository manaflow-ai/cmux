// Shared per-document MutationObserver for `document.documentElement` attributes.
// Multiple cards/components watching `data-theme`, `style`, `class`, or motion/status flags
// share a single MutationObserver per document with the narrow union of watched attribute names,
// dispatching only to listeners subscribed to an attribute that actually mutated.

type ListenerBucket = {
  set: Set<() => void>;
  snapshot: (() => void)[] | null;
};

type RootWatcher = {
  observer: MutationObserver;
  root: Element;
  listeners: Map<string, ListenerBucket>;
};

const NOOP = () => {};
const watchers = new WeakMap<Document, RootWatcher>();

function reconnect(state: RootWatcher): void {
  if (state.listeners.size > 0) {
    // Re-calling observe() on the same target updates attributeFilter in place without clearing
    // already-queued MutationRecords for existing subscribers (WHATWG DOM MutationObserver spec).
    state.observer.observe(state.root, {
      attributes: true,
      attributeFilter: [...state.listeners.keys()],
    });
  } else {
    state.observer.disconnect();
  }
}

/**
 * Calls `listener` whenever any attribute in `attributes` mutates on `doc.documentElement`.
 * Shares a single MutationObserver per document across all callers and disconnects when the last
 * subscriber leaves. Returns the unsubscribe function.
 */
export function observeRootAttributes(
  doc: Document | null | undefined,
  attributes: readonly string[],
  listener: () => void,
): () => void {
  const root = doc?.documentElement;
  if (!doc || !root || attributes.length === 0) return NOOP;
  const Observer =
    doc.defaultView?.MutationObserver ?? (typeof MutationObserver === "function" ? MutationObserver : undefined);
  if (!Observer) return NOOP;

  const watched = attributes.length === 1 ? attributes : [...new Set(attributes)];
  let state = watchers.get(doc);
  let created = false;
  if (state && state.root !== root) {
    state.observer.disconnect();
    watchers.delete(doc);
    state = undefined;
  }
  if (!state) {
    const listeners = new Map<string, ListenerBucket>();
    const observer = new Observer((records) => {
      if (records.length === 1) {
        const name = records[0]!.attributeName;
        if (!name) return;
        const bucket = listeners.get(name);
        if (!bucket || bucket.set.size === 0) return;
        if (bucket.set.size === 1) {
          bucket.set.values().next().value!();
          return;
        }
        let snapshot = bucket.snapshot;
        if (snapshot === null) {
          snapshot = Array.from(bucket.set);
          bucket.snapshot = snapshot;
        }
        for (let i = 0; i < snapshot.length; i += 1) {
          const fn = snapshot[i]!;
          if (bucket.set.has(fn)) fn();
        }
        return;
      }
      const pending = new Set<() => void>();
      for (let i = 0; i < records.length; i += 1) {
        const name = records[i]!.attributeName;
        if (!name) continue;
        const bucket = listeners.get(name);
        if (bucket) for (const fn of bucket.set) pending.add(fn);
      }
      for (const fn of pending) fn();
    });
    state = { observer, root, listeners };
    watchers.set(doc, state);
    created = true;
  }

  let filterChanged = false;
  for (let i = 0; i < watched.length; i += 1) {
    const attr = watched[i]!;
    let bucket = state.listeners.get(attr);
    if (!bucket) {
      bucket = { set: new Set(), snapshot: null };
      state.listeners.set(attr, bucket);
      filterChanged = true;
    }
    bucket.set.add(listener);
    bucket.snapshot = null;
  }
  if (created || filterChanged) reconnect(state);

  let active = true;
  return () => {
    if (!active) return;
    active = false;
    let narrowed = false;
    for (let i = 0; i < watched.length; i += 1) {
      const attr = watched[i]!;
      const bucket = state.listeners.get(attr);
      if (!bucket) continue;
      if (bucket.set.delete(listener)) bucket.snapshot = null;
      if (bucket.set.size === 0) {
        state.listeners.delete(attr);
        narrowed = true;
      }
    }
    if (state.listeners.size === 0) {
      state.observer.disconnect();
      if (watchers.get(doc) === state) watchers.delete(doc);
    } else if (narrowed) {
      reconnect(state);
    }
  };
}
