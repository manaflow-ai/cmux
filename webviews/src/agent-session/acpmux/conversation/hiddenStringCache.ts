// Shared two-generation bounded string cache for pure conversation parsing/formatting helpers.
// Every instance registers itself so hidden chat tabs can release V8 string memory in one pass
// (`direct.ts` `trimHiddenMemory`) and recompute lazily if the tab is ever shown again.

import { trimGithubReferencesForHidden } from "../../../githubReferences";

const registered = new Set<() => number>();

/// Default per-key length cap so unguarded callers never pin multi-hundred-kilobyte tool outputs.
export const DEFAULT_TWO_GEN_MAX_KEY_LEN = 16_384;
/// Default per-generation character budget (~512K chars/gen, ~1M chars max across both generations).
export const DEFAULT_TWO_GEN_MAX_CHARS = 512_000;

/// Registers a pure/recomputable cache trimmer to run when a tab stays hidden (`trimConversationCachesForHidden`).
export function registerHiddenCacheTrimmer(trim: () => number): () => void {
  registered.add(trim);
  return () => {
    registered.delete(trim);
  };
}

function estimateTwoGenEntryChars(key: string, value: unknown): number {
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

export type TwoGenCache<V> = {
  get(key: string): V | undefined;
  set(key: string, value: V): void;
  trim(): number;
};

/**
 * Creates a bounded two-generation string-keyed cache that drops both generations when a tab hides.
 * `undefined` denotes a cache miss (store `null` for negative hits).
 */
export function createTwoGenCache<V>(
  genLimit: number,
  maxKeyLen?: number,
  maxGenChars = DEFAULT_TWO_GEN_MAX_CHARS,
): TwoGenCache<V> {
  const keyLimit = maxKeyLen ?? DEFAULT_TWO_GEN_MAX_KEY_LEN;
  let curr = new Map<string, V>();
  let prev = new Map<string, V>();
  let currChars = 0;

  const set = (key: string, value: V): void => {
    if (key.length > keyLimit) return;
    const entryChars = estimateTwoGenEntryChars(key, value);
    if (entryChars > maxGenChars) return;
    const existing = curr.get(key);
    if (existing !== undefined) {
      currChars = Math.max(0, currChars - estimateTwoGenEntryChars(key, existing));
    } else if (curr.size >= genLimit || (curr.size > 0 && currChars + entryChars > maxGenChars)) {
      prev = curr;
      curr = new Map();
      currChars = 0;
    }
    curr.set(key, value);
    currChars += entryChars;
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
    currChars = 0;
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
