// Shared two-generation bounded string cache for pure conversation parsing/formatting helpers.
// Every instance registers itself so hidden chat tabs can release V8 string memory in one pass
// (`direct.ts` `trimHiddenMemory`) and recompute lazily if the tab is ever shown again.

import { trimGithubReferencesForHidden } from "../../../githubReferences";

const registered = new Set<() => number>();

export type TwoGenCache<V> = {
  get(key: string): V | undefined;
  set(key: string, value: V): void;
  trim(): number;
};

/**
 * Creates a bounded two-generation string-keyed cache that drops both generations when a tab hides.
 * `undefined` denotes a cache miss (store `null` for negative hits).
 */
export function createTwoGenCache<V>(genLimit: number, maxKeyLen?: number): TwoGenCache<V> {
  let curr = new Map<string, V>();
  let prev = new Map<string, V>();

  const set = (key: string, value: V): void => {
    if (maxKeyLen !== undefined && key.length > maxKeyLen) return;
    if (curr.size >= genLimit) {
      prev = curr;
      curr = new Map();
    }
    curr.set(key, value);
  };

  const get = (key: string): V | undefined => {
    const hit = curr.get(key);
    if (hit !== undefined) return hit;
    const old = prev.get(key);
    if (old !== undefined) set(key, old);
    return old;
  };

  const trim = (): number => {
    const dropped = curr.size + prev.size;
    if (dropped === 0) return 0;
    curr = new Map();
    prev = new Map();
    return dropped;
  };

  registered.add(trim);
  return { get, set, trim };
}

/** Drops all registered pure conversation string caches when a chat page stays hidden. */
export function trimConversationCachesForHidden(): number {
  let dropped = trimGithubReferencesForHidden();
  for (const trim of registered) dropped += trim();
  return dropped;
}
