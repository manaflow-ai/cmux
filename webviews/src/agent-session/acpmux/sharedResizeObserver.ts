// Shared per-window ResizeObserver registry for conversation and chat items.
// Mounted rows share a single ResizeObserver per Window (keyed weakly by window/document and
// constructor identity so test mocks swapping ResizeObserver across cases never hit a stale
// instance). Each delivery batches all listener reads (Phase 1) before running any returned
// DOM-write thunks (Phase 2), preventing interleaved read/write layout thrashing across rows.

export type SharedResizeListener = (entries: readonly ResizeObserverEntry[]) => void | (() => void);

type SharedObserver = {
  ctor: typeof ResizeObserver;
  observer: ResizeObserver;
  byTarget: Map<Element, Set<SharedResizeListener>>;
  liveCounts: Map<SharedResizeListener, number>;
  observing: { target: Element; listener: SharedResizeListener } | null;
};

const sharedObservers = new WeakMap<object, SharedObserver>();

export function resolveResizeObserver(target?: Element | null): typeof ResizeObserver | undefined {
  const view = target?.ownerDocument?.defaultView as (Window & typeof globalThis) | null | undefined;
  const ctor =
    view?.ResizeObserver ?? (typeof globalThis.ResizeObserver === "function" ? globalThis.ResizeObserver : undefined);
  return typeof ctor === "function" ? ctor : undefined;
}

export function hasResizeObserver(target?: Element | null): boolean {
  return resolveResizeObserver(target) !== undefined;
}

function getSharedObserver(key: object, ctor: typeof ResizeObserver): SharedObserver {
  const existing = sharedObservers.get(key);
  if (existing && existing.ctor === ctor) return existing;
  const byTarget = new Map<Element, Set<SharedResizeListener>>();
  const liveCounts = new Map<SharedResizeListener, number>();
  const state: SharedObserver = {
    ctor,
    observer: null as unknown as ResizeObserver,
    byTarget,
    liveCounts,
    observing: null,
  };
  state.observer = new ctor((entries?: ResizeObserverEntry[]) => {
    const batched = new Map<SharedResizeListener, ResizeObserverEntry[]>();
    const add = (listener: SharedResizeListener, entry?: ResizeObserverEntry) => {
      let list = batched.get(listener);
      if (!list) {
        list = [];
        batched.set(listener, list);
      }
      if (entry) list.push(entry);
    };

    if (!entries || entries.length === 0) {
      if (state.observing) {
        add(state.observing.listener);
      } else {
        for (const listeners of byTarget.values()) {
          for (const listener of listeners) add(listener);
        }
      }
    } else {
      let hasUntargeted = false;
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        if (entry.target) {
          const listeners = byTarget.get(entry.target);
          if (!listeners) continue;
          for (const listener of listeners) add(listener, entry);
        } else {
          hasUntargeted = true;
        }
      }
      if (hasUntargeted) {
        if (state.observing) {
          add(state.observing.listener);
        } else {
          for (const listeners of byTarget.values()) {
            for (const listener of listeners) add(listener);
          }
        }
      }
    }

    if (batched.size === 0) return;

    // Phase 1: pure batched reads across all notified listeners.
    const writes: Array<[SharedResizeListener, () => void]> = [];
    for (const [listener, matched] of batched) {
      if (!liveCounts.has(listener)) continue;
      const write = listener(matched);
      if (typeof write === "function") writes.push([listener, write]);
    }

    // Phase 2: apply deferred DOM writes together after all reads finish.
    for (let i = 0; i < writes.length; i += 1) {
      const [listener, write] = writes[i]!;
      if (!liveCounts.has(listener)) continue;
      write();
    }
  });
  sharedObservers.set(key, state);
  return state;
}

function observeOne(target: Element, listener: SharedResizeListener): (() => void) | undefined {
  const ctor = resolveResizeObserver(target);
  if (!ctor) return undefined;
  const key: object = target.ownerDocument.defaultView ?? target.ownerDocument;
  const shared = getSharedObserver(key, ctor);
  let set = shared.byTarget.get(target);
  const alreadyObserved = set !== undefined && set.size > 0;
  if (!set) {
    set = new Set();
    shared.byTarget.set(target, set);
  }
  if (set.has(listener)) return undefined;
  set.add(listener);
  shared.liveCounts.set(listener, (shared.liveCounts.get(listener) ?? 0) + 1);
  if (!alreadyObserved) {
    shared.observing = { target, listener };
    try {
      shared.observer.observe(target);
    } finally {
      shared.observing = null;
    }
  }
  let stopped = false;
  return () => {
    if (stopped) return;
    stopped = true;
    const current = shared.byTarget.get(target);
    if (!current || !current.delete(listener)) return;
    const nextCount = (shared.liveCounts.get(listener) ?? 1) - 1;
    if (nextCount <= 0) shared.liveCounts.delete(listener);
    else shared.liveCounts.set(listener, nextCount);
    if (current.size === 0) {
      shared.byTarget.delete(target);
      if (typeof shared.observer.unobserve === "function") {
        shared.observer.unobserve(target);
      } else if (shared.byTarget.size === 0 && typeof shared.observer.disconnect === "function") {
        shared.observer.disconnect();
      }
    }
  };
}

const noop = () => {};

/**
 * Observes one or more elements with the shared per-window ResizeObserver.
 * Returns an idempotent cleanup function that unregisters all observed targets.
 */
export function observeResize(
  targets: Element | null | undefined | readonly (Element | null | undefined)[],
  listener: SharedResizeListener,
): () => void {
  if (!targets) return noop;
  if (!Array.isArray(targets)) {
    return observeOne(targets as Element, listener) ?? noop;
  }
  const stops: Array<() => void> = [];
  for (let i = 0; i < targets.length; i += 1) {
    const target = targets[i];
    if (!target) continue;
    const stop = observeOne(target, listener);
    if (stop) stops.push(stop);
  }
  if (stops.length === 0) return noop;
  if (stops.length === 1) return stops[0]!;
  let stopped = false;
  return () => {
    if (stopped) return;
    stopped = true;
    for (let i = 0; i < stops.length; i += 1) {
      stops[i]!();
    }
  };
}
