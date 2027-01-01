// Rule (f): what an action needs next is fetched ahead, so no network call sits on the input path.
// A bounded LRU of values by key. `prefetch` starts a fetch (deduplicated), `peek` reads a value
// synchronously in the input handler, `get` awaits one. Evicted and superseded fetches are aborted.

export interface PrefetchCacheOptions {
  /** Most entries kept (default 32). */
  limit?: number;
}

interface Entry<V> {
  value?: V;
  ready: boolean;
  promise?: Promise<V>;
  controller?: AbortController;
}

const EMPTY_OPTIONS: PrefetchCacheOptions = {};
const SWALLOW = () => undefined;

export class PrefetchCache<V> {
  private readonly entries = new Map<string, Entry<V>>();
  private readonly limit: number;
  private lastKey: string | undefined;

  constructor(options: PrefetchCacheOptions = EMPTY_OPTIONS) {
    this.limit = Math.max(1, options.limit ?? 32);
  }

  /** Starts fetching `key` unless it is cached or in flight. Never throws; a failure is forgotten. */
  prefetch(key: string, fetch: (signal: AbortSignal) => Promise<V>): Promise<V> {
    const known = this.entries.get(key);
    if (known) {
      this.touch(key, known);
      if (known.promise === undefined) known.promise = Promise.resolve(known.value as V);
      return known.promise;
    }
    const controller = new AbortController();
    const entry: Entry<V> = { ready: false, controller };
    const promise = fetch(controller.signal).then(
      (value) => {
        if (this.entries.get(key) === entry) {
          entry.value = value;
          entry.ready = true;
          entry.controller = undefined;
        }
        return value;
      },
      (error: unknown) => {
        if (this.entries.get(key) === entry) {
          this.entries.delete(key);
          if (this.lastKey === key) this.lastKey = undefined;
        }
        throw error;
      },
    );
    entry.promise = promise;
    promise.catch(SWALLOW);
    this.entries.set(key, entry);
    this.lastKey = key;
    this.evict();
    return promise;
  }

  /** The cached value, synchronously; undefined when it is not ready. For input handlers. */
  peek(key: string): V | undefined {
    const entry = this.entries.get(key);
    if (!entry?.ready) return undefined;
    this.touch(key, entry);
    return entry.value;
  }

  /** The value, fetching it when needed. */
  get(key: string, fetch: (signal: AbortSignal) => Promise<V>): Promise<V> {
    return this.prefetch(key, fetch);
  }

  /** Seeds a value (a result that arrived another way). */
  set(key: string, value: V): void {
    const existing = this.entries.get(key);
    existing?.controller?.abort();
    this.entries.set(key, { value, ready: true });
    if (existing === undefined) this.lastKey = key;
    this.evict();
  }

  /** Forgets `key` (or everything), aborting fetches in flight. */
  invalidate(key?: string): void {
    if (key !== undefined) {
      const entry = this.entries.get(key);
      if (entry) {
        entry.controller?.abort();
        this.entries.delete(key);
        if (this.lastKey === key) this.lastKey = undefined;
      }
      return;
    }
    let remaining = this.entries.size;
    if (remaining === 0) return;
    for (const [k, entry] of this.entries) {
      if (remaining <= 0) break;
      remaining -= 1;
      entry.controller?.abort();
      this.entries.delete(k);
    }
    if (this.entries.size === 0) this.lastKey = undefined;
  }

  get size(): number {
    return this.entries.size;
  }

  private touch(key: string, entry: Entry<V>): void {
    if (this.lastKey === key || this.entries.size <= 1) return;
    this.entries.delete(key);
    this.entries.set(key, entry);
    this.lastKey = key;
  }

  private evict(): void {
    while (this.entries.size > this.limit) {
      const oldest = this.entries.entries().next().value;
      if (!oldest) break;
      const [key, entry] = oldest;
      entry.controller?.abort();
      this.entries.delete(key);
      if (this.lastKey === key) this.lastKey = undefined;
    }
  }
}
