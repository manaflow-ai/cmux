/**
 * Shared per-window ResizeObserver hub so mounted transcript rows and cards do not each allocate
 * their own native ResizeObserver instance (O(N) observers -> 1 per ResizeObserver constructor).
 *
 * Keying by the resolved ResizeObserver constructor function (rather than a module singleton):
 * - Shares one native ResizeObserver across every element in the same Window.
 * - Keeps separate Windows / iframes isolated.
 * - Isolates tests that stub `window.ResizeObserver` or `globalThis.ResizeObserver`, disconnecting
 *   automatically when the last subscriber leaves.
 */

export type ElementResizeListener = (entry: ResizeObserverEntry | undefined) => void;

type ResizeHub = {
  observer: ResizeObserver;
  byTarget: Map<Element, Set<ElementResizeListener>>;
  observingTarget: Element | null;
};

const hubs = new WeakMap<typeof ResizeObserver, ResizeHub>();

function resolveResizeObserverCtor(element: Element): typeof ResizeObserver | undefined {
  const view = element.ownerDocument?.defaultView;
  const ctor = view?.ResizeObserver ?? (typeof ResizeObserver === "function" ? ResizeObserver : undefined);
  return typeof ctor === "function" ? ctor : undefined;
}

function getHub(ctor: typeof ResizeObserver): ResizeHub {
  const existing = hubs.get(ctor);
  if (existing) return existing;
  const byTarget = new Map<Element, Set<ElementResizeListener>>();
  const hub: ResizeHub = {
    observer: null as unknown as ResizeObserver,
    byTarget,
    observingTarget: null,
  };
  hub.observer = new ctor((entries?: ResizeObserverEntry[]) => {
    const called = new Set<ElementResizeListener>();
    let firstError: unknown;
    let hasError = false;
    const invoke = (set: Set<ElementResizeListener> | undefined, entry: ResizeObserverEntry | undefined) => {
      if (!set || set.size === 0) return;
      for (const listener of Array.from(set)) {
        if (called.has(listener) || !set.has(listener)) continue;
        called.add(listener);
        try {
          listener(entry);
        } catch (error) {
          if (!hasError) {
            firstError = error;
            hasError = true;
          }
        }
      }
    };

    if (!entries || entries.length === 0) {
      if (hub.observingTarget !== null) {
        invoke(byTarget.get(hub.observingTarget), undefined);
      } else {
        for (const set of Array.from(byTarget.values())) invoke(set, undefined);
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
        invoke(byTarget.get(target), entry);
      }
      if (hasUntargeted) {
        for (const set of Array.from(byTarget.values())) invoke(set, untargetedEntry);
      }
    }

    if (hasError) throw firstError;
  });
  hubs.set(ctor, hub);
  return hub;
}

/**
 * Observes `element` via the shared ResizeObserver for its window and returns an idempotent
 * cleanup function. Returns a no-op when `ResizeObserver` is unavailable.
 */
export function observeElementResize(element: Element, listener: ElementResizeListener): () => void {
  const ctor = resolveResizeObserverCtor(element);
  if (!ctor) return () => {};
  const hub = getHub(ctor);
  let set = hub.byTarget.get(element);
  const needsObserve = set === undefined || set.size === 0;
  if (!set) {
    set = new Set();
    hub.byTarget.set(element, set);
  }
  set.add(listener);
  if (needsObserve) {
    try {
      hub.observingTarget = element;
      hub.observer.observe(element);
    } catch (error) {
      set.delete(listener);
      if (set.size === 0) {
        hub.byTarget.delete(element);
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
    if (!current) return;
    current.delete(listener);
    if (current.size > 0) return;
    hub.byTarget.delete(element);
    if (hub.byTarget.size === 0) {
      hub.observer.disconnect();
      hubs.delete(ctor);
    } else {
      hub.observer.unobserve?.(element);
    }
  };
}

/**
 * Observes one or more elements with a single shared listener (deduplicating null/duplicate targets
 * and invoking `listener` at most once per ResizeObserver delivery batch).
 */
export function observeElementsResize(
  elements: Iterable<Element | null | undefined>,
  listener: ElementResizeListener,
): () => void {
  const unique = new Set<Element>();
  for (const element of elements) {
    if (element) unique.add(element);
  }
  if (unique.size === 0) return () => {};
  const stops: Array<() => void> = [];
  for (const element of unique) {
    stops.push(observeElementResize(element, listener));
  }
  return () => {
    for (let i = 0; i < stops.length; i += 1) stops[i]!();
  };
}

/** Active target count for the shared hub behind `ctor`, for tests. */
export function sharedResizeObserverTargetCount(ctor: typeof ResizeObserver): number {
  return hubs.get(ctor)?.byTarget.size ?? 0;
}
