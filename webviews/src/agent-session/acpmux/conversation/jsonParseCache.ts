// Bounded string-keyed LRU memoization for streaming tool-call and chart JSON parsers.
// Keeps repeated renders over unchanged immutable tool summaries / specs O(1) without pinning huge
// multi-megabyte payloads or growing unbounded over long sessions.
import { registerHiddenCacheTrimmer } from "./hiddenStringCache";

export const MAX_CACHED_JSON_LENGTH = 65_536;
/// Default total character budget per string-keyed LRU (~1M key/string chars; parsed objects add ~3-4x).
export const DEFAULT_MAX_TOTAL_CHARS = 1_000_000;

export interface StringLru<T> {
  getOrCompute(key: string, compute: (key: string) => T): T;
  readonly size: number;
  readonly totalChars: number;
  clear(): void;
}

function estimateStringLruEntryChars(key: string, value: unknown): number {
  let chars = key.length;
  if (typeof value === "string") {
    chars += value.length;
  } else if (Array.isArray(value)) {
    for (let i = 0; i < value.length; i += 1) {
      const item = value[i];
      if (typeof item === "string") chars += item.length;
    }
  }
  return chars;
}

export function createStringLru<T>(
  limit: number,
  maxKeyLength = MAX_CACHED_JSON_LENGTH,
  maxTotalChars = DEFAULT_MAX_TOTAL_CHARS,
): StringLru<T> {
  const entries = new Map<string, { value: T; chars: number }>();
  let totalChars = 0;

  const clear = (): void => {
    entries.clear();
    totalChars = 0;
  };

  registerHiddenCacheTrimmer(() => {
    const dropped = entries.size;
    if (dropped === 0) return 0;
    clear();
    return dropped;
  });

  return {
    getOrCompute(key: string, compute: (key: string) => T): T {
      if (key.length > maxKeyLength) return compute(key);
      const hit = entries.get(key);
      if (hit !== undefined) {
        entries.delete(key);
        entries.set(key, hit);
        return hit.value;
      }
      const value = compute(key);
      const chars = estimateStringLruEntryChars(key, value);
      if (chars <= maxTotalChars) {
        entries.set(key, { value, chars });
        totalChars += chars;
        while (entries.size > limit || (entries.size > 1 && totalChars > maxTotalChars)) {
          const oldest = entries.entries().next().value;
          if (oldest === undefined) break;
          entries.delete(oldest[0]);
          totalChars = Math.max(0, totalChars - oldest[1].chars);
        }
      }
      return value;
    },
    get size() {
      return entries.size;
    },
    get totalChars() {
      return totalChars;
    },
    clear,
  };
}
