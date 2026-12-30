/** Bounded LRU cache for parsed read-only tool `inputSummary` JSON objects shared across
 *  `toolNames.ts`, `toolPaths.ts`, and `harnessToolLabels.ts`. */
export const MAX_TOOL_INPUT_CACHE = 512;
const MAX_CACHED_SUMMARY_LENGTH = 4096;

const cache = new Map<string, Readonly<Record<string, unknown>> | undefined>();

export function toolInputCacheSizeForTests(): number {
  return cache.size;
}

export function resetToolInputCacheForTests(): void {
  cache.clear();
}

/** Parses a tool `inputSummary` JSON object, skipping non-`{` strings in O(1) and caching
 *  results (including malformed-object misses) in a bounded 512-entry LRU. */
export function parseToolInputObject(summary: string | undefined): Readonly<Record<string, unknown>> | undefined {
  if (!summary) return undefined;
  let i = 0;
  while (i < summary.length) {
    const c = summary.charCodeAt(i);
    if (c !== 32 && c !== 9 && c !== 10 && c !== 13) {
      if (c !== 123) return undefined;
      break;
    }
    i += 1;
  }
  if (i >= summary.length) return undefined;
  const cacheable = summary.length <= MAX_CACHED_SUMMARY_LENGTH;
  if (cacheable && cache.has(summary)) {
    const hit = cache.get(summary);
    cache.delete(summary);
    cache.set(summary, hit);
    return hit;
  }
  let parsed: Readonly<Record<string, unknown>> | undefined;
  try {
    const value: unknown = JSON.parse(summary);
    parsed =
      value && typeof value === "object" && !Array.isArray(value)
        ? (value as Readonly<Record<string, unknown>>)
        : undefined;
  } catch {
    parsed = undefined;
  }
  if (cacheable) {
    cache.set(summary, parsed);
    while (cache.size > MAX_TOOL_INPUT_CACHE) {
      const oldest = cache.keys().next().value;
      if (oldest === undefined) break;
      cache.delete(oldest);
    }
  }
  return parsed;
}
