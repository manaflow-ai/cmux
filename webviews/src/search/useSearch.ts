// The React side of the shared list search (engine.ts). Two rules keep a key cheap:
//   - the index is made when the list changes, not when the component renders: a parent that builds
//     the same list again each render (a new array of the same items) keeps its index, and new item
//     objects that say the same reuse every prepared field (`SearchIndex.build` `previous`);
//   - the field shows each key at once and the results follow at a lower priority
//     (`useDeferredValue`): a key typed while the list draws is not held behind the draw.
import { useDeferredValue, useMemo, useState } from "react";
import { SearchIndex, type SearchConfig, type SearchHit } from "./engine";

type Held<T> = { items: readonly T[]; config: SearchConfig<T>; index: SearchIndex<T> };

/** The index of `items`, made again only when an item's key or fields changed (or one came or went).
 * `config` is read when the index is made; pass a module constant or a memoized value. The index is
 * state set during render (React's "information from previous renders"), not a ref, so the React
 * Compiler still compiles the component. */
export function useSearchIndex<T>(items: readonly T[], config: SearchConfig<T>): SearchIndex<T> {
  const [held, setHeld] = useState<Held<T>>(() => ({ items, config, index: SearchIndex.build(items, config) }));
  // The same items, in the same array or a new one (the usual parent render): the same index, its
  // recent answers kept. One pointer test per item.
  if (held.config === config && (held.items === items || sameItems(held.items, items))) return held.index;
  // Anything else is a new index over these items, so hits are these objects and boosts are read
  // again; it reuses the prepared fields of every item whose key and fields did not change, so new
  // objects that say the same cost one key and one join each, no folding. React renders again at
  // once with it held.
  const next = { items, config, index: SearchIndex.build(items, config, held.index) };
  setHeld(next);
  return next.index;
}

function sameItems<T>(a: readonly T[], b: readonly T[]): boolean {
  if (a.length !== b.length) return false;
  for (let at = 0; at < a.length; at += 1) if (a[at] !== b[at]) return false;
  return true;
}

/** `query`'s hits in `index`, best first, and whether they are for an older query still being caught
 * up to (`pending`: the field already shows newer text). */
export function useSearch<T>(
  index: SearchIndex<T>,
  query: string,
): { hits: readonly SearchHit<T>[]; query: string; pending: boolean } {
  const deferred = useDeferredValue(query);
  const hits = useMemo(() => index.search(deferred), [index, deferred]);
  return { hits, query: deferred, pending: deferred !== query };
}
