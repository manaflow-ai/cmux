/**
 * Shared per-window ResizeObserver hub so mounted transcript rows and cards do not each allocate
 * their own native ResizeObserver instance (O(N) observers -> 1 per ResizeObserver constructor).
 *
 * Keying by the resolved ResizeObserver constructor function (rather than a module singleton):
 * - Shares one native ResizeObserver across every element in the same Window.
 * - Keeps separate Windows / iframes isolated.
 * - Isolates tests that stub `window.ResizeObserver` or `globalThis.ResizeObserver`, disconnecting
 *   automatically when the last subscriber leaves.
 *
 * Two-phase delivery:
 * - Phase 1 runs every notified listener (pure DOM reads across all rows while layout is clean).
 * - Phase 2 runs any deferred DOM-write thunks returned by Phase 1 listeners, preventing
 *   interleaved write -> read forced synchronous layouts across sibling rows during resize waves.
 */

export type ElementResizeListener = (entry: ResizeObserverEntry | undefined) => void | (() => void);
export type BatchResizeListener = (entries: readonly ResizeObserverEntry[]) => void | (() => void);

type ListenerRecord = { kind: "single"; fn: ElementResizeListener } | { kind: "batch"; fn: BatchResizeListener };

type ResizeHub = {
  observer: ResizeObserver;
  byTarget: Map<Element, Set<ListenerRecord>>;
  liveCounts: Map<ElementResizeListener | BatchResizeListener, number>;
  deliveredTargets: Set<Element>;
  observingTarget: Element | null;
};

export interface SharedResizeObserverHandle {
  observe(element: Element): void;
  unobserve(element: Element): void;
  disconnect(): void;
}

const hubs = new WeakMap<typeof ResizeObserver, ResizeHub>();
const NOOP = () => {};

function resolveResizeObserverCtor(element?: Element | null): typeof ResizeObserver | undefined {
  const view = element?.ownerDocument?.defaultView;
  const ctor = view?.ResizeObserver ?? (typeof ResizeObserver === "function" ? ResizeObserver : undefined);
  return typeof ctor === "function" ? ctor : undefined;
}

export function hasResizeObserver(element?: Element | null): boolean {
  return resolveResizeObserverCtor(element) !== undefined;
}

function getHub(ctor: typeof ResizeObserver): ResizeHub {
  const existing = hubs.get(ctor);
  if (existing) return existing;
  const byTarget = new Map<Element, Set<ListenerRecord>>();
  const liveCounts = new Map<ElementResizeListener | BatchResizeListener, number>();
  const deliveredTargets = new Set<Element>();
  const hub: ResizeHub = {
    observer: null as unknown as ResizeObserver,
    byTarget,
    liveCounts,
    deliveredTargets,
    observingTarget: null,
  };
  hub.observer = new ctor((entries?: ResizeObserverEntry[]) => {
    let firstSingleSet: Set<ListenerRecord> | undefined;
    let firstSingleRec: Extract<ListenerRecord, { kind: "single" }> | undefined;
    let firstSingleEntry: ResizeObserverEntry | undefined;
    let singleCalls:
      | Array<{
          set: Set<ListenerRecord>;
          rec: Extract<ListenerRecord, { kind: "single" }>;
          entry: ResizeObserverEntry | undefined;
        }>
      | undefined;
    let seenSingle: Set<ElementResizeListener> | undefined;
    let batchEntries: Map<BatchResizeListener, ResizeObserverEntry[]> | undefined;

    const recordOne = (set: Set<ListenerRecord>, rec: ListenerRecord, entry: ResizeObserverEntry | undefined) => {
      if (rec.kind === "single") {
        if (firstSingleRec === undefined) {
          firstSingleSet = set;
          firstSingleRec = rec;
          firstSingleEntry = entry;
          return;
        }
        if (seenSingle === undefined) {
          if (rec.fn === firstSingleRec.fn) return;
          seenSingle = new Set([firstSingleRec.fn, rec.fn]);
          singleCalls = [
            { set: firstSingleSet!, rec: firstSingleRec, entry: firstSingleEntry },
            { set, rec, entry },
          ];
          return;
        }
        if (seenSingle.has(rec.fn)) return;
        seenSingle.add(rec.fn);
        singleCalls!.push({ set, rec, entry });
      } else {
        if (batchEntries === undefined) batchEntries = new Map();
        let list = batchEntries.get(rec.fn);
        if (!list) {
          list = [];
          batchEntries.set(rec.fn, list);
        }
        if (entry) list.push(entry);
      }
    };

    // During collection no user callback executes, so `set` and `byTarget` cannot mutate.
    const collect = (set: Set<ListenerRecord> | undefined, entry: ResizeObserverEntry | undefined) => {
      if (!set || set.size === 0) return;
      for (const rec of set) recordOne(set, rec, entry);
    };

    if (!entries || entries.length === 0) {
      if (hub.observingTarget !== null) {
        deliveredTargets.add(hub.observingTarget);
        collect(byTarget.get(hub.observingTarget), undefined);
      } else {
        for (const [target, set] of byTarget) {
          deliveredTargets.add(target);
          collect(set, undefined);
        }
      }
    } else if (entries.length === 1) {
      const entry = entries[0];
      if (entry) {
        if (entry.target) {
          deliveredTargets.add(entry.target);
          collect(byTarget.get(entry.target), entry);
        } else {
          for (const [target, set] of byTarget) {
            deliveredTargets.add(target);
            collect(set, entry);
          }
        }
      }
    } else {
      const latestByTarget = new Map<Element, ResizeObserverEntry>();
      let untargetedEntry: ResizeObserverEntry | undefined;
      let hasUntargeted = false;
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i];
        if (!entry) continue;
        if (entry.target) latestByTarget.set(entry.target, entry);
        else {
          untargetedEntry = entry;
          hasUntargeted = true;
        }
      }

      for (const [target, entry] of latestByTarget) {
        deliveredTargets.add(target);
        collect(byTarget.get(target), entry);
      }
      if (hasUntargeted) {
        for (const [target, set] of byTarget) {
          deliveredTargets.add(target);
          collect(set, untargetedEntry);
        }
      }
    }

    let firstError: unknown;
    let hasError = false;
    let writes: Array<[ElementResizeListener | BatchResizeListener, () => void]> | undefined;

    // Phase 1: run all listener reads before applying any deferred DOM writes.
    if (singleCalls !== undefined) {
      for (let i = 0; i < singleCalls.length; i += 1) {
        const { set, rec, entry } = singleCalls[i]!;
        if (!set.has(rec)) continue;
        try {
          const write = rec.fn(entry);
          if (typeof write === "function") {
            if (writes === undefined) writes = [];
            writes.push([rec.fn, write]);
          }
        } catch (error) {
          if (!hasError) {
            firstError = error;
            hasError = true;
          }
        }
      }
    } else if (firstSingleRec !== undefined && firstSingleSet!.has(firstSingleRec)) {
      try {
        const write = firstSingleRec.fn(firstSingleEntry);
        if (typeof write === "function") {
          if (writes === undefined) writes = [];
          writes.push([firstSingleRec.fn, write]);
        }
      } catch (error) {
        if (!hasError) {
          firstError = error;
          hasError = true;
        }
      }
    }

    if (batchEntries !== undefined) {
      for (const [fn, matched] of batchEntries) {
        if (!liveCounts.has(fn)) continue;
        try {
          const write = fn(matched);
          if (typeof write === "function") {
            if (writes === undefined) writes = [];
            writes.push([fn, write]);
          }
        } catch (error) {
          if (!hasError) {
            firstError = error;
            hasError = true;
          }
        }
      }
    }

    // Phase 2: apply all deferred DOM writes in one batch after reads complete.
    if (writes !== undefined) {
      for (let i = 0; i < writes.length; i += 1) {
        const [owner, write] = writes[i]!;
        if (!liveCounts.has(owner)) continue;
        try {
          write();
        } catch (error) {
          if (!hasError) {
            firstError = error;
            hasError = true;
          }
        }
      }
    }

    if (hasError) throw firstError;
  });
  hubs.set(ctor, hub);
  return hub;
}

function subscribe(element: Element, rec: ListenerRecord): () => void {
  const ctor = resolveResizeObserverCtor(element);
  if (!ctor) return NOOP;
  const hub = getHub(ctor);
  let set = hub.byTarget.get(element);
  const needsObserve = set === undefined || set.size === 0;
  if (!set) {
    set = new Set();
    hub.byTarget.set(element, set);
  }
  set.add(rec);
  hub.liveCounts.set(rec.fn, (hub.liveCounts.get(rec.fn) ?? 0) + 1);
  if (needsObserve) {
    try {
      hub.observingTarget = element;
      hub.observer.observe(element);
    } catch (error) {
      set.delete(rec);
      const nextCount = (hub.liveCounts.get(rec.fn) ?? 1) - 1;
      if (nextCount <= 0) hub.liveCounts.delete(rec.fn);
      else hub.liveCounts.set(rec.fn, nextCount);
      if (set.size === 0) {
        hub.byTarget.delete(element);
        hub.deliveredTargets.delete(element);
        if (hub.byTarget.size === 0) {
          hub.observer.disconnect();
          hubs.delete(ctor);
        }
      }
      throw error;
    } finally {
      hub.observingTarget = null;
    }
  }

  let active = true;
  return () => {
    if (!active) return;
    active = false;
    const current = hub.byTarget.get(element);
    if (!current || !current.delete(rec)) return;
    const nextCount = (hub.liveCounts.get(rec.fn) ?? 1) - 1;
    if (nextCount <= 0) hub.liveCounts.delete(rec.fn);
    else hub.liveCounts.set(rec.fn, nextCount);
    if (current.size > 0) return;
    hub.byTarget.delete(element);
    hub.deliveredTargets.delete(element);
    if (hub.byTarget.size === 0) {
      hub.observer.disconnect();
      hubs.delete(ctor);
    } else {
      hub.observer.unobserve?.(element);
    }
  };
}

/**
 * Observes `element` via the shared ResizeObserver for its window and returns an idempotent
 * cleanup function. Returns a no-op when `ResizeObserver` is unavailable.
 */
export function observeElementResize(element: Element, listener: ElementResizeListener): () => void {
  return subscribe(element, { kind: "single", fn: listener });
}

/**
 * Observes `element` via the shared ResizeObserver and delivers all matching entries for
 * `listener` in a single batched callback per ResizeObserver delivery.
 */
export function observeElementResizeBatch(element: Element, listener: BatchResizeListener): () => void {
  return subscribe(element, { kind: "batch", fn: listener });
}

/**
 * Observes one or more elements with a single shared listener (deduplicating null/duplicate targets
 * and invoking `listener` at most once per ResizeObserver delivery batch).
 */
export function observeElementsResize(
  elements: Iterable<Element | null | undefined>,
  listener: ElementResizeListener,
): () => void {
  let first: Element | undefined;
  let unique: Set<Element> | undefined;
  for (const element of elements) {
    if (!element) continue;
    if (first === undefined) first = element;
    else if (element !== first) {
      if (unique === undefined) unique = new Set([first, element]);
      else unique.add(element);
    }
  }
  if (first === undefined) return NOOP;
  if (unique === undefined) return observeElementResize(first, listener);
  const stops: Array<() => void> = [];
  for (const element of unique) stops.push(observeElementResize(element, listener));
  return () => {
    for (let i = 0; i < stops.length; i += 1) stops[i]!();
  };
}

function createHandle(subscribeOne: (element: Element) => () => void): SharedResizeObserverHandle {
  const stops = new Map<Element, () => void>();
  return {
    observe(element: Element) {
      if (stops.has(element)) return;
      stops.set(element, subscribeOne(element));
    },
    unobserve(element: Element) {
      const stop = stops.get(element);
      if (!stop) return;
      stops.delete(element);
      stop();
    },
    disconnect() {
      for (const stop of stops.values()) stop();
      stops.clear();
    },
  };
}

/**
 * Creates a dynamic `observe`/`unobserve`/`disconnect` handle backed by the shared per-window
 * ResizeObserver hub, invoking `listener` at most once per delivery batch across its observed elements.
 */
export function createSharedResizeObserver(listener: ElementResizeListener): SharedResizeObserverHandle {
  return createHandle((element) => observeElementResize(element, listener));
}

/**
 * Creates a dynamic `observe`/`unobserve`/`disconnect` handle backed by the shared per-window
 * ResizeObserver hub, delivering all matching entries for its observed elements in a single batch.
 */
export function createSharedResizeBatchObserver(listener: BatchResizeListener): SharedResizeObserverHandle {
  return createHandle((element) => observeElementResizeBatch(element, listener));
}

/**
 * Whether the shared hub has already delivered at least one ResizeObserver notification for `element`.
 * Useful for subscribers that ignore a target's initial observation: if `element` is already observed
 * and has already delivered its initial entry, the next notification for it will be a real resize.
 */
export function hasDeliveredInitialResize(element: Element): boolean {
  const ctor = resolveResizeObserverCtor(element);
  if (!ctor) return false;
  return hubs.get(ctor)?.deliveredTargets.has(element) ?? false;
}

/** Active target count for the shared hub behind `ctor`, for tests. */
export function sharedResizeObserverTargetCount(ctor: typeof ResizeObserver): number {
  return hubs.get(ctor)?.byTarget.size ?? 0;
}
