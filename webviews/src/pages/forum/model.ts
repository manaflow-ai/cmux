// Pure filtering, sorting, and lookup helpers for the Forum page.
// Pre-sorts threads once per snapshot array reference and caches lowercased thread fields in flat
// self-validating parallel arrays so typing into search never re-sorts, allocates, or hashes WeakMaps.
import type { ForumThread } from "./types";

interface SortedThreadsCache {
  readonly length: number;
  readonly first: ForumThread | undefined;
  readonly last: ForumThread | undefined;
  readonly sorted: readonly ForumThread[];
  readonly rawTitles: string[];
  readonly rawBodies: string[];
  readonly lowerTitles: string[];
  readonly lowerBodies: (string | undefined)[];
}

interface ThreadIndexCache {
  readonly length: number;
  readonly first: ForumThread | undefined;
  readonly last: ForumThread | undefined;
  readonly byNumber: ReadonlyMap<number, ForumThread>;
}

const sortedCache = new WeakMap<readonly ForumThread[], SortedThreadsCache>();
const indexCache = new WeakMap<readonly ForumThread[], ThreadIndexCache>();

function getSortedCache(threads: readonly ForumThread[]): SortedThreadsCache {
  const len = threads.length;
  const first = len > 0 ? threads[0] : undefined;
  const last = len > 0 ? threads[len - 1] : undefined;
  const cached = sortedCache.get(threads);
  if (cached !== undefined && cached.length === len && cached.first === first && cached.last === last) {
    return cached;
  }
  let alreadyDescending = true;
  for (let i = 1; i < len; i += 1) {
    if (threads[i]!.updated_at > threads[i - 1]!.updated_at) {
      alreadyDescending = false;
      break;
    }
  }
  const sorted = alreadyDescending ? threads : threads.slice().sort((a, b) => b.updated_at - a.updated_at);
  const rawTitles: string[] = [];
  const rawBodies: string[] = [];
  const lowerTitles: string[] = [];
  const lowerBodies: (string | undefined)[] = [];
  for (let i = 0; i < len; i += 1) {
    const t = sorted[i]!;
    rawTitles.push(t.title);
    rawBodies.push(t.body);
    lowerTitles.push(t.title.toLowerCase());
    lowerBodies.push(undefined);
  }
  const entry: SortedThreadsCache = {
    length: len,
    first,
    last,
    sorted,
    rawTitles,
    rawBodies,
    lowerTitles,
    lowerBodies,
  };
  sortedCache.set(threads, entry);
  return entry;
}

/**
 * Threads filtered by optional `space` and case-insensitive substring `query` (matching title or
 * body), ordered newest `updated_at` first (stable on ties).
 */
export function filterForumThreads(
  threads: readonly ForumThread[],
  space: string | null,
  query: string,
): ForumThread[] {
  const len = threads.length;
  if (len === 0) return [];
  const cache = getSortedCache(threads);
  const ordered = cache.sorted;
  const q = query.trim().toLowerCase();
  if (!space && !q) return ordered.slice();
  const out: ForumThread[] = [];
  const rawTitles = cache.rawTitles;
  const rawBodies = cache.rawBodies;
  const lowerTitles = cache.lowerTitles;
  const lowerBodies = cache.lowerBodies;
  for (let i = 0; i < len; i += 1) {
    const thread = ordered[i]!;
    if (space && thread.space !== space) continue;
    if (q) {
      let lowerTitle = lowerTitles[i]!;
      if (rawTitles[i] !== thread.title) {
        rawTitles[i] = thread.title;
        lowerTitle = thread.title.toLowerCase();
        lowerTitles[i] = lowerTitle;
      }
      if (!lowerTitle.includes(q)) {
        let lowerBody = lowerBodies[i];
        if (lowerBody === undefined || rawBodies[i] !== thread.body) {
          rawBodies[i] = thread.body;
          lowerBody = thread.body.toLowerCase();
          lowerBodies[i] = lowerBody;
        }
        if (!lowerBody.includes(q)) continue;
      }
    }
    out.push(thread);
  }
  return out;
}

/** O(1) lookup of a thread by `number` (preserving first-match semantics of `Array.prototype.find`). */
export function findForumThread(threads: readonly ForumThread[], number: number | null): ForumThread | null {
  const len = threads.length;
  if (number === null || len === 0) return null;
  const first = threads[0];
  const last = threads[len - 1];
  let cached = indexCache.get(threads);
  if (cached === undefined || cached.length !== len || cached.first !== first || cached.last !== last) {
    const byNumber = new Map<number, ForumThread>();
    for (let i = 0; i < len; i += 1) {
      const thread = threads[i]!;
      if (!byNumber.has(thread.number)) byNumber.set(thread.number, thread);
    }
    cached = { length: len, first, last, byNumber };
    indexCache.set(threads, cached);
  }
  return cached.byNumber.get(number) ?? null;
}
