// Shared WeakMap-cached MediaQueryList lookup per (target, query) so hot 120Hz motion, scroll,
// contrast, and useSyncExternalStore checks reuse one MediaQueryList instead of allocating a new
// one on every call. Automatically invalidates whenever `target.matchMedia` is replaced (e.g., in
// tests) and preserves receiver binding (`matchMedia.call(target, query)`).

type MediaTarget = {
  matchMedia?: (query: string) => MediaQueryList;
};

type CachedTarget = {
  matchMedia: (query: string) => MediaQueryList;
  queries: Map<string, MediaQueryList>;
};

const MAX_QUERIES_PER_TARGET = 32;
const cache = new WeakMap<object, CachedTarget>();

export const REDUCED_MOTION_QUERY = "(prefers-reduced-motion: reduce)";
export const DARK_SCHEME_QUERY = "(prefers-color-scheme: dark)";
export const REDUCED_TRANSPARENCY_QUERY = "(prefers-reduced-transparency: reduce)";

type MediaListenerEntry = { fn: () => void };

type MediaHub = {
  entries: Set<MediaListenerEntry>;
  dispatch: () => void;
};

const mediaHubs = new WeakMap<MediaQueryList, MediaHub>();

function defaultTarget(): MediaTarget | undefined {
  if (typeof globalThis !== "undefined" && typeof (globalThis as unknown as MediaTarget).matchMedia === "function") {
    return globalThis as unknown as MediaTarget;
  }
  if (typeof window !== "undefined" && typeof window.matchMedia === "function") {
    return window;
  }
  return undefined;
}

/** Returns a cached MediaQueryList for `query` on `target`, or `undefined` when unavailable. */
export function getMediaQuery(
  query: string,
  target: MediaTarget | null | undefined = defaultTarget(),
): MediaQueryList | undefined {
  if (!target) return undefined;
  const matchMedia = target.matchMedia;
  if (typeof matchMedia !== "function") return undefined;
  let entry = cache.get(target);
  if (!entry || entry.matchMedia !== matchMedia) {
    entry = { matchMedia, queries: new Map() };
    cache.set(target, entry);
  }
  const existing = entry.queries.get(query);
  if (existing) return existing;
  let mql: MediaQueryList | undefined;
  try {
    mql = matchMedia.call(target, query);
  } catch {
    return undefined;
  }
  if (!mql) return undefined;
  if (entry.queries.size >= MAX_QUERIES_PER_TARGET) {
    const oldest = entry.queries.keys().next().value;
    if (oldest !== undefined) entry.queries.delete(oldest);
  }
  entry.queries.set(query, mql);
  return mql;
}

/** Whether `query` currently matches on `target` (false when `matchMedia` is unavailable). */
export function matchesMedia(query: string, target: MediaTarget | null | undefined = defaultTarget()): boolean {
  return getMediaQuery(query, target)?.matches === true;
}

/** Whether `(prefers-reduced-motion: reduce)` matches on `target`. */
export function prefersReducedMotion(target: MediaTarget | null | undefined = defaultTarget()): boolean {
  return matchesMedia(REDUCED_MOTION_QUERY, target);
}

/** Subscribes `listener` to `query` changes on `target` via one shared `change` listener per
 *  cached MediaQueryList (0->1 attach, 1->0 detach), with error-isolated dispatch. */
export function onMediaQueryChange(
  query: string,
  listener: () => void,
  target: MediaTarget | null | undefined = defaultTarget(),
): () => void {
  const mql = getMediaQuery(query, target);
  if (!mql || typeof mql.addEventListener !== "function") return () => {};
  let hub = mediaHubs.get(mql);
  if (!hub) {
    const entries = new Set<MediaListenerEntry>();
    const dispatch = () => {
      for (const entry of Array.from(entries)) {
        if (!entries.has(entry)) continue;
        try {
          entry.fn();
        } catch (error) {
          console.error("[mediaQuery] change listener failed:", error);
        }
      }
    };
    hub = { entries, dispatch };
    mediaHubs.set(mql, hub);
    mql.addEventListener("change", dispatch);
  }
  const current = hub;
  const entry: MediaListenerEntry = { fn: listener };
  current.entries.add(entry);
  let active = true;
  return () => {
    if (!active) return;
    active = false;
    current.entries.delete(entry);
    if (current.entries.size === 0 && mediaHubs.get(mql) === current) {
      mediaHubs.delete(mql);
      mql.removeEventListener?.("change", current.dispatch);
    }
  };
}
