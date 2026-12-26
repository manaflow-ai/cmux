// Bounded string-keyed LRU memoization for streaming tool-call and chart JSON parsers.
// Keeps repeated renders over unchanged immutable tool summaries / specs O(1) without pinning huge
// multi-megabyte payloads or growing unbounded over long sessions.

export const MAX_CACHED_JSON_LENGTH = 65_536;

export interface StringLru<T> {
  getOrCompute(key: string, compute: (key: string) => T): T;
  readonly size: number;
  clear(): void;
}

export function createStringLru<T>(limit: number, maxKeyLength = MAX_CACHED_JSON_LENGTH): StringLru<T> {
  const entries = new Map<string, T>();
  return {
    getOrCompute(key: string, compute: (key: string) => T): T {
      if (key.length > maxKeyLength) return compute(key);
      if (entries.has(key)) {
        const hit = entries.get(key) as T;
        entries.delete(key);
        entries.set(key, hit);
        return hit;
      }
      const value = compute(key);
      entries.set(key, value);
      if (entries.size > limit) {
        const oldest = entries.keys().next().value;
        if (oldest !== undefined) entries.delete(oldest);
      }
      return value;
    },
    get size() {
      return entries.size;
    },
    clear() {
      entries.clear();
    },
  };
}
