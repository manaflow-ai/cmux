import { fileName } from "./diff-stream";
import type { ViewedFileState } from "./viewed-files";

/**
 * File tree filter (GitHub "Files changed" parity): a path query, a status
 * subset, and "hide viewed". The filter hides diff sections as well as tree
 * rows, so `filterDiffItems` is the single source of the visible item list.
 */
export type DiffFileStatus = "added" | "modified" | "deleted" | "renamed";

export const allDiffFileStatuses: readonly DiffFileStatus[] = ["added", "modified", "deleted", "renamed"];

export type DiffFileFilter = {
  query: string;
  statuses: readonly DiffFileStatus[];
  hideViewed: boolean;
};

type FilterableItem = { id: string; fileDiff?: any };

export function defaultDiffFileFilter(): DiffFileFilter {
  return { query: "", statuses: allDiffFileStatuses, hideViewed: false };
}

export function isDiffFileFilterActive(filter: DiffFileFilter): boolean {
  return filter.query.trim() !== "" || filter.hideViewed || filter.statuses.length !== allDiffFileStatuses.length;
}

export function diffFileStatus(fileDiff: any): DiffFileStatus {
  switch (fileDiff?.type) {
    case "new":
      return "added";
    case "deleted":
      return "deleted";
    case "rename-pure":
    case "rename-changed":
      return "renamed";
    default:
      return "modified";
  }
}

const WHITESPACE_RE = /\s+/;

function parseQueryTerms(query: string): string[] {
  const trimmed = query.trim();
  if (trimmed === "") return [];
  return trimmed.toLowerCase().split(WHITESPACE_RE);
}

function matchesParsedTerms(path: string, terms: readonly string[]): boolean {
  const haystack = path.toLowerCase();
  if (terms.length === 1) return haystack.includes(terms[0]!);
  for (let i = 0; i < terms.length; i += 1) {
    if (!haystack.includes(terms[i]!)) return false;
  }
  return true;
}

/** Every whitespace-separated term must appear in the path, case-insensitively. */
export function matchesPathQuery(path: string, query: string): boolean {
  const terms = parseQueryTerms(query);
  if (terms.length === 0) {
    return true;
  }
  return matchesParsedTerms(path, terms);
}

export function filterDiffItems<T extends FilterableItem>(
  items: readonly T[],
  filter: DiffFileFilter,
  viewedStateOf: (item: T) => ViewedFileState,
): T[] {
  if (!isDiffFileFilterActive(filter)) {
    return [...items];
  }
  const statuses = filter.statuses === allDiffFileStatuses ? null : new Set(filter.statuses);
  const terms = parseQueryTerms(filter.query);
  const hasTerms = terms.length > 0;
  const out: T[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const diff = item.fileDiff ?? {};
    if (statuses !== null && !statuses.has(diffFileStatus(diff))) {
      continue;
    }
    if (filter.hideViewed && viewedStateOf(item) === "viewed") {
      continue;
    }
    if (hasTerms) {
      const path = fileName(diff, "");
      if (!matchesParsedTerms(path, terms)) {
        const previousPath = typeof diff.prevName === "string" ? diff.prevName : "";
        if (previousPath === "" || !matchesParsedTerms(previousPath, terms)) {
          continue;
        }
      }
    }
    out.push(item);
  }
  return out;
}
