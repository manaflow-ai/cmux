/**
 * Shared per-(window, root, rootMargin, threshold) IntersectionObserver hub so mounted transcript
 * media cards, gallery tiles, animated glyphs, and lazy sections do not each allocate their own
 * native IntersectionObserver instance (O(N) observers -> 1 per distinct observer config).
 *
 * Keying by the resolved IntersectionObserver constructor (WeakMap) and root Element/Document
 * (WeakMap):
 * - Shares one native IntersectionObserver across every element using the same root & options.
 * - Keeps separate Windows / iframes and test stubs isolated.
 * - Automatically unobserves elements and disconnects the native observer when the last listener
 *   leaves, holding zero strong references to detached roots or elements.
 */

export type IntersectionListener = (entry: IntersectionObserverEntry, stop: () => void) => void;

type ListenerRecord = {
  fn: IntersectionListener;
  stop: () => void;
  active: boolean;
  delivered: boolean;
};

type TargetSlot = {
  listeners: Set<ListenerRecord>;
  snapshot?: readonly ListenerRecord[];
  lastEntry?: IntersectionObserverEntry;
};

type IntersectionHub = {
  observer: IntersectionObserver;
  byTarget: Map<Element, TargetSlot>;
  slotSnapshot?: readonly TargetSlot[];
  observingTarget: Element | null;
};

type RootBuckets = {
  nullRoot: Map<string, IntersectionHub>;
  byRoot: WeakMap<Element | Document, Map<string, IntersectionHub>>;
};

const bucketsByCtor = new WeakMap<typeof IntersectionObserver, RootBuckets>();
const NOOP = () => {};

function resolveIntersectionObserverCtor(element?: Element | null): typeof IntersectionObserver | undefined {
  const view = element?.ownerDocument?.defaultView;
  const ctor =
    view?.IntersectionObserver ?? (typeof IntersectionObserver === "function" ? IntersectionObserver : undefined);
  return typeof ctor === "function" ? ctor : undefined;
}

export function hasIntersectionObserver(element?: Element | null): boolean {
  return resolveIntersectionObserverCtor(element) !== undefined;
}

function normalizeThresholdKey(threshold: number | number[] | undefined): string {
  if (threshold === undefined) return "0";
  if (Array.isArray(threshold)) {
    if (threshold.length === 0) return "0";
    if (threshold.length === 1) return String(threshold[0]);
    if (threshold.length === 2) {
      const a = threshold[0]!;
      const b = threshold[1]!;
      return a <= b ? `${a},${b}` : `${b},${a}`;
    }
    return threshold
      .slice()
      .sort((a, b) => a - b)
      .join(",");
  }
  return String(threshold);
}

function optionsKeyFor(options?: IntersectionObserverInit): string {
  const margin = options?.rootMargin ?? "";
  const threshold = normalizeThresholdKey(options?.threshold);
  return `${margin}\0${threshold}`;
}

function buildObserverInit(options?: IntersectionObserverInit): IntersectionObserverInit | undefined {
  if (!options) return undefined;
  const init: IntersectionObserverInit = {};
  let hasField = false;
  if (options.root !== undefined && options.root !== null) {
    init.root = options.root;
    hasField = true;
  }
  if (options.rootMargin !== undefined) {
    init.rootMargin = options.rootMargin;
    hasField = true;
  }
  if (options.threshold !== undefined) {
    init.threshold = options.threshold;
    hasField = true;
  }
  return hasField ? init : undefined;
}

function getBucketMap(
  ctor: typeof IntersectionObserver,
  root: Element | Document | null,
): Map<string, IntersectionHub> {
  let buckets = bucketsByCtor.get(ctor);
  if (!buckets) {
    buckets = { nullRoot: new Map(), byRoot: new WeakMap() };
    bucketsByCtor.set(ctor, buckets);
  }
  if (root === null) return buckets.nullRoot;
  let map = buckets.byRoot.get(root);
  if (!map) {
    map = new Map();
    buckets.byRoot.set(root, map);
  }
  return map;
}

function removeHubIfEmpty(
  ctor: typeof IntersectionObserver,
  root: Element | Document | null,
  key: string,
  hub: IntersectionHub,
): void {
  if (hub.byTarget.size > 0) return;
  hub.observer.disconnect();
  const buckets = bucketsByCtor.get(ctor);
  if (!buckets) return;
  const map = root === null ? buckets.nullRoot : buckets.byRoot.get(root);
  if (map?.get(key) === hub) {
    map.delete(key);
    if (root !== null && map.size === 0) buckets.byRoot.delete(root);
  }
}

function getHub(
  ctor: typeof IntersectionObserver,
  root: Element | Document | null,
  key: string,
  options?: IntersectionObserverInit,
): IntersectionHub {
  const map = getBucketMap(ctor, root);
  const existing = map.get(key);
  if (existing) return existing;

  const byTarget = new Map<Element, TargetSlot>();
  const hub: IntersectionHub = {
    observer: null as unknown as IntersectionObserver,
    byTarget,
    observingTarget: null,
  };

  hub.observer = new ctor((entries?: IntersectionObserverEntry[]) => {
    if (!entries || entries.length === 0) return;
    let firstError: unknown;
    let hasError = false;

    const callRecord = (rec: ListenerRecord, entry: IntersectionObserverEntry) => {
      if (!rec.active) return;
      rec.delivered = true;
      try {
        rec.fn(entry, rec.stop);
      } catch (error) {
        if (!hasError) {
          firstError = error;
          hasError = true;
        }
      }
    };

    const deliver = (slot: TargetSlot | undefined, entry: IntersectionObserverEntry) => {
      if (!slot) return;
      slot.lastEntry = entry;
      const size = slot.listeners.size;
      if (size === 0) return;
      if (size === 1) {
        callRecord(slot.listeners.values().next().value!, entry);
        return;
      }
      let snap = slot.snapshot;
      if (!snap) {
        snap = Array.from(slot.listeners);
        slot.snapshot = snap;
      }
      for (let j = 0; j < snap.length; j += 1) callRecord(snap[j]!, entry);
    };

    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i];
      if (!entry) continue;
      if (entry.target) {
        deliver(byTarget.get(entry.target), entry);
      } else if (hub.observingTarget !== null) {
        deliver(byTarget.get(hub.observingTarget), entry);
      } else if (byTarget.size === 1) {
        deliver(byTarget.values().next().value, entry);
      } else if (byTarget.size > 1) {
        let slots = hub.slotSnapshot;
        if (!slots) {
          slots = Array.from(byTarget.values());
          hub.slotSnapshot = slots;
        }
        for (let j = 0; j < slots.length; j += 1) deliver(slots[j], entry);
      }
    }

    if (hasError) throw firstError;
  }, buildObserverInit(options));

  map.set(key, hub);
  return hub;
}

/**
 * Observes `element` via the shared IntersectionObserver for its `(window, root, rootMargin,
 * threshold)` configuration and returns an idempotent cleanup function. The listener receives
 * `(entry, stop)` so one-shot callers can safely unsubscribe even if a mock delivers synchronously.
 * Returns a no-op when `IntersectionObserver` is unavailable.
 */
export function observeElementIntersection(
  element: Element,
  listener: IntersectionListener,
  options?: IntersectionObserverInit,
): () => void {
  const ctor = resolveIntersectionObserverCtor(element);
  if (!ctor) return NOOP;
  const root = options?.root ?? null;
  const key = optionsKeyFor(options);
  const hub = getHub(ctor, root, key, options);

  let slot = hub.byTarget.get(element);
  const needsObserve = slot === undefined;
  if (!slot) {
    slot = { listeners: new Set() };
    hub.byTarget.set(element, slot);
    if (hub.slotSnapshot !== undefined) hub.slotSnapshot = undefined;
  }

  const rec: ListenerRecord = {
    fn: listener,
    stop: NOOP,
    active: true,
    delivered: false,
  };

  const stop = () => {
    if (!rec.active) return;
    rec.active = false;
    const current = hub.byTarget.get(element);
    if (!current || !current.listeners.delete(rec)) return;
    if (current.snapshot !== undefined) current.snapshot = undefined;
    if (current.listeners.size > 0) return;
    hub.byTarget.delete(element);
    if (hub.slotSnapshot !== undefined) hub.slotSnapshot = undefined;
    if (hub.byTarget.size === 0) {
      removeHubIfEmpty(ctor, root, key, hub);
    } else {
      hub.observer.unobserve?.(element);
    }
  };
  rec.stop = stop;

  slot.listeners.add(rec);
  if (slot.snapshot !== undefined) slot.snapshot = undefined;

  if (needsObserve) {
    try {
      hub.observingTarget = element;
      hub.observer.observe(element);
    } catch (error) {
      stop();
      throw error;
    } finally {
      hub.observingTarget = null;
    }
  } else if (slot.lastEntry !== undefined) {
    const replay = slot.lastEntry;
    queueMicrotask(() => {
      if (rec.active && !rec.delivered) {
        rec.delivered = true;
        rec.fn(slot.lastEntry ?? replay, rec.stop);
      }
    });
  }

  return stop;
}

/** Active observed target count for `(ctor, options)`, for unit tests. */
export function sharedIntersectionObserverTargetCount(
  ctor: typeof IntersectionObserver,
  options?: IntersectionObserverInit,
): number {
  const buckets = bucketsByCtor.get(ctor);
  if (!buckets) return 0;
  const root = options?.root ?? null;
  const map = root === null ? buckets.nullRoot : buckets.byRoot.get(root);
  return map?.get(optionsKeyFor(options))?.byTarget.size ?? 0;
}
