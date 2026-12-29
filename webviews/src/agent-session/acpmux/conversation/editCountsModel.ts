import { toolFiles } from "../diff";
import type { AcpmuxActivity } from "../model";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

export type EditTotals = { additions: number; deletions: number };

/// Test probe: how many times a group counted its edits' lines. Unset in the app.
export const editTotalsProbe: { count?: () => void } = {};

/// The lines a group's calls added and removed, counted as the edited-files card counts them
/// (`toolFiles` with `known`: a Write over a file whose old contents are unknown adds nothing).
/// Undefined when no call carried a diff, so a group without edits draws no count.
export function editTotals(tools: readonly Tool[]): EditTotals | undefined {
  if (tools.length === 0) return undefined;
  const files = toolFiles(tools, { known: true });
  const len = files.length;
  if (len === 0) return undefined;
  let additions = 0;
  let deletions = 0;
  for (let i = 0; i < len; i += 1) {
    const file = files[i]!;
    additions += file.additions;
    deletions += file.deletions;
  }
  return { additions, deletions };
}

/// The groups' last counts, under each group's first edit snapshot. A folded run and an edits
/// group inside it can start or end on one edit, so a first edit holds a few entries (one per
/// group drawn from it), matched by their whole edit list (Codex review of #29183). A group that
/// grows replaces its own shorter entry, and a first edit holds at most `ENTRIES`, so a long run
/// keeps its latest count only, never every earlier prefix (Codex review of #29183: 1,000 appended
/// edits had kept 1,000 arrays). Entries live as long as their first edit (a WeakMap, no cleanup).
type Entry = { edits: Tool[]; totals: EditTotals | undefined };
const ENTRIES = 4;
const totalsCache = new WeakMap<Tool, Entry[]>();
const itemsTotalsCache = new WeakMap<readonly AcpmuxActivity[], EditTotals | null>();

function matchesItemsAfterFirst(
  entryEdits: readonly Tool[],
  items: readonly AcpmuxActivity[],
  startIdx: number,
): boolean {
  const expected = entryEdits.length;
  let matched = 1;
  for (let i = startIdx; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (tool && tool.diffs && tool.diffs.length > 0) {
      if (matched >= expected || entryEdits[matched] !== tool) return false;
      matched += 1;
    }
  }
  return matched === expected;
}

/// `shorter` is where `longer` came from: the same edits, with more after them (a group that grew),
/// or with its last one replaced by a newer snapshot of that call (an edit that changed).
function grewFrom(shorter: readonly Tool[], longer: readonly Tool[]): boolean {
  const len = shorter.length;
  if (len > longer.length) return false;
  const last = len - 1;
  for (let at = 0; at < len; at += 1) {
    const tool = shorter[at]!;
    const next = longer[at]!;
    if (tool !== next && (at !== last || tool.id !== next.id)) return false;
  }
  return true;
}

/// A group's totals, counted again only when one of its edits changes. Items are immutable
/// snapshots (direct.ts replaces only the call a chunk changed), so a call streaming its output, a
/// command or a thought, leaves every edit as it was and the totals are reused: the per-render work
/// is an identity check per item, with no diff parsed again. A pure read of a module cache, so the
/// React Compiler still optimizes the rows that call it.
export function useEditTotals(items: readonly AcpmuxActivity[]): EditTotals | undefined {
  const cachedByItems = itemsTotalsCache.get(items);
  if (cachedByItems !== undefined) return cachedByItems === null ? undefined : cachedByItems;
  const len = items.length;
  let firstIdx = -1;
  let first: Tool | undefined;
  for (let i = 0; i < len; i += 1) {
    const tool = items[i]!.tool;
    if (tool && tool.diffs && tool.diffs.length > 0) {
      firstIdx = i;
      first = tool;
      break;
    }
  }
  if (!first) {
    itemsTotalsCache.set(items, null);
    return undefined;
  }
  const entries = totalsCache.get(first);
  if (entries !== undefined) {
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      if (matchesItemsAfterFirst(entry.edits, items, firstIdx + 1)) {
        itemsTotalsCache.set(items, entry.totals ?? null);
        return entry.totals;
      }
    }
  }
  const edits: Tool[] = [first];
  for (let i = firstIdx + 1; i < len; i += 1) {
    const tool = items[i]!.tool;
    if (tool && tool.diffs && tool.diffs.length > 0) edits.push(tool);
  }
  editTotalsProbe.count?.();
  const totals = editTotals(edits);
  const next: Entry[] = [{ edits, totals }];
  if (entries !== undefined) {
    for (let i = 0; i < entries.length && next.length < ENTRIES; i += 1) {
      const entry = entries[i]!;
      if (!grewFrom(entry.edits, edits)) next.push(entry);
    }
  }
  totalsCache.set(first, next);
  itemsTotalsCache.set(items, totals ?? null);
  return totals;
}

/// Test probe: how many edit lists the cache holds under one first edit.
export const editTotalsEntries = (first: Tool): number => totalsCache.get(first)?.length ?? 0;
