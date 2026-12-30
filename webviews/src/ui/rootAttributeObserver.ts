// Shared per-document MutationObserver for `document.documentElement` attributes.
// Multiple cards/components watching `data-theme`, `style`, `class`, or motion/status flags
// share a single MutationObserver per document with the narrow union of watched attribute names,
// dispatching only to listeners subscribed to an attribute that actually mutated.

type RootWatcher = {
  observer: MutationObserver;
  root: Element;
  listeners: Map<string, Set<() => void>>;
};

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
  if (!doc || !root || attributes.length === 0) return () => {};
  const Observer =
    doc.defaultView?.MutationObserver ?? (typeof MutationObserver === "function" ? MutationObserver : undefined);
  if (!Observer) return () => {};

  const watched = attributes.length === 1 ? attributes : [...new Set(attributes)];
  let state = watchers.get(doc);
  let created = false;
  if (state && state.root !== root) {
    state.observer.disconnect();
    watchers.delete(doc);
    state = undefined;
  }
  if (!state) {
    const listeners = new Map<string, Set<() => void>>();
    const observer = new Observer((records) => {
      if (records.length === 1) {
        const name = records[0]!.attributeName;
        if (!name) return;
        const subscribers = listeners.get(name);
        if (!subscribers || subscribers.size === 0) return;
        if (subscribers.size === 1) {
          subscribers.values().next().value!();
          return;
        }
        const snapshot = Array.from(subscribers);
        for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
        return;
      }
      const pending = new Set<() => void>();
      for (let i = 0; i < records.length; i += 1) {
        const name = records[i]!.attributeName;
        if (!name) continue;
        const subscribers = listeners.get(name);
        if (subscribers) for (const fn of subscribers) pending.add(fn);
      }
      for (const fn of pending) fn();
    });
    state = { observer, root, listeners };
    watchers.set(doc, state);
    created = true;
  }

  let filterChanged = false;
  for (const attr of watched) {
    let subscribers = state.listeners.get(attr);
    if (!subscribers) {
      subscribers = new Set();
      state.listeners.set(attr, subscribers);
      filterChanged = true;
    }
    subscribers.add(listener);
  }
  if (created || filterChanged) reconnect(state);

  let active = true;
  return () => {
    if (!active) return;
    active = false;
    let narrowed = false;
    for (const attr of watched) {
      const subscribers = state.listeners.get(attr);
      if (!subscribers) continue;
      subscribers.delete(listener);
      if (subscribers.size === 0) {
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
