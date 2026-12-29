import { type ReferenceScopeCache, type ReferenceScope } from "../conversation/bareReferences";
import { keptPrefix } from "../conversation/prefixFlatMap";

/// Where the transcript reads each row's bare `#N` scope (conversation/bareReferences.ts): the
/// reading of the client's rows and the cache it keeps. A new value only when a scope changed.
export type TranscriptReferences = {
  readonly cache: ReferenceScopeCache;
  readonly scopeOf: (opener: string) => ReferenceScope;
};

/// The list props a pane render rebuilds with the same rows in them (the pane's row shaping and
/// queue lists run again on every snapshot).
export const LIST_PROPS: ReadonlySet<string> = new Set([
  "rows",
  "sourceRows",
  "earlier",
  "later",
  "queuedTail",
  "queueIds",
  "queueWithdrawn",
]);

/// The same item: the same object, or a row the shaping made again with every field the same
/// (turns.ts builds the live line anew on each pass).
function sameItem(a: unknown, b: unknown): boolean {
  if (a === b) return true;
  if (!a || !b || typeof a !== "object" || typeof b !== "object" || Array.isArray(a) || Array.isArray(b)) return false;
  const before = a as Record<string, unknown>;
  const after = b as Record<string, unknown>;
  let afterCount = 0;
  for (const key in after) {
    if (!Object.hasOwn(after, key)) continue;
    afterCount += 1;
    if (!Object.hasOwn(before, key) || !Object.is(before[key], after[key])) return false;
  }
  let beforeCount = 0;
  for (const key in before) {
    if (Object.hasOwn(before, key)) beforeCount += 1;
  }
  return afterCount === beforeCount;
}

/// One identity compare per row; O(1) for identical references, tail-only streaming changes,
/// and `noteKeptPrefix`-annotated snapshots.
export function sameList(a: readonly unknown[], b: readonly unknown[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  const last = a.length - 1;
  if (last < 0) return true;
  if (a[last] !== b[last] && !sameItem(a[last], b[last])) return false;
  const start = keptPrefix(a, b);
  for (let index = start; index < last; index += 1)
    if (a[index] !== b[index] && !sameItem(a[index], b[index])) return false;
  return true;
}
