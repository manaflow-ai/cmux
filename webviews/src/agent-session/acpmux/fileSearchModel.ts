// `file.search {path, query, limit}`, answered by the session host's shared git and
// file-search service in the cmux binary (spec S8; the host runs it as `git.files.search`):
// files under the session's folder whose path matches a query, best first. The pane only
// renders what comes back; ranking is the service's. A folder outside a repository fails with
// `operation.failed` and `details.extra.code` `not_a_repository`.

/// One match: a path relative to the folder searched (`searchRoot`, else `root`), '/'-separated,
/// and the indexes into it of the characters the query matched, for highlighting.
export type FileMatch = { path: string; matches?: number[] };
/// `root` is the repository's top level; `searchRoot` (`search_root`) is the folder searched.
export type FileSearchResult = { root: string; searchRoot?: string; results: FileMatch[]; truncated?: boolean };

export type FileSearchSource = (query: string) => Promise<unknown>;

/// How many results the palette asks for (the service's default; it allows up to 200).
export const FILE_SEARCH_LIMIT = 50;

/// The machine reason (`details.extra.code`) for a folder the service can't search: not in a repository.
export const OUTSIDE_REPOSITORY = "not_a_repository";

/// The failure's machine reason, when the reply carried one (`details.extra.code` of an
/// `operation.failed`).
export function failureReason(error: unknown): string | undefined {
  const details = (error as { details?: unknown } | null)?.details as { extra?: { code?: unknown } } | undefined;
  const code = details?.extra?.code;
  return typeof code === "string" ? code : undefined;
}

/// A reply in the shape above, or undefined for anything else; malformed entries are dropped.
export function readFileSearch(value: unknown): FileSearchResult | undefined {
  const reply = value as (Partial<FileSearchResult> & { search_root?: unknown }) | null;
  if (!reply || typeof reply.root !== "string" || !Array.isArray(reply.results)) return undefined;
  const results: FileMatch[] = [];
  for (const entry of reply.results as unknown[]) {
    const match = entry as Partial<FileMatch> | null;
    if (!match || typeof match.path !== "string" || !match.path) continue;
    const matches = Array.isArray(match.matches)
      ? match.matches.filter(
          (index): index is number => Number.isInteger(index) && index >= 0 && index < match.path!.length,
        )
      : undefined;
    results.push(matches?.length ? { path: match.path, matches } : { path: match.path });
  }
  const searchRoot = typeof reply.search_root === "string" ? { searchRoot: reply.search_root } : {};
  return { root: reply.root, ...searchRoot, results, truncated: reply.truncated === true };
}

function runsFromSorted(path: string, from: number, to: number, matches: readonly number[]): Run[] {
  if (from >= to) return [];
  const out: Run[] = [];
  let cursor = from;
  let i = 0;
  while (i < matches.length && matches[i]! < from) i += 1;
  while (i < matches.length) {
    const start = matches[i]!;
    if (start >= to) break;
    if (start > cursor) out.push({ text: path.slice(cursor, start), matched: false });
    let end = start + 1;
    i += 1;
    while (i < matches.length) {
      const next = matches[i]!;
      if (next >= to || next > end) break;
      if (next === end) end += 1;
      i += 1;
    }
    out.push({ text: path.slice(start, end), matched: true });
    cursor = end;
  }
  if (cursor < to) out.push({ text: path.slice(cursor, to), matched: false });
  return out;
}

function runsFromUnsorted(
  path: string,
  from: number,
  to: number,
  matches: readonly number[],
  hit?: ReadonlySet<number>,
): Run[] {
  if (from >= to) return [];
  const has = (index: number): boolean => (hit ? hit.has(index) : matches.includes(index));
  const out: Run[] = [];
  let runStart = from;
  let runMatched = has(from);
  for (let index = from + 1; index < to; index += 1) {
    const matched = has(index);
    if (matched !== runMatched) {
      out.push({ text: path.slice(runStart, index), matched: runMatched });
      runStart = index;
      runMatched = matched;
    }
  }
  out.push({ text: path.slice(runStart, to), matched: runMatched });
  return out;
}

/// A path split for display: its folder (no trailing slash), then its name, each as runs marked matched or not.
export function matchRuns(path: string, matches: number[] = []): { dir: Run[]; name: Run[] } {
  const slash = path.lastIndexOf("/");
  const dirEnd = slash > 0 ? slash : 0;
  const nameStart = slash + 1;
  if (matches.length === 0) {
    return {
      dir: dirEnd > 0 ? [{ text: path.slice(0, dirEnd), matched: false }] : [],
      name: nameStart < path.length ? [{ text: path.slice(nameStart), matched: false }] : [],
    };
  }
  let sorted = true;
  for (let i = 0; i < matches.length; i += 1) {
    const m = matches[i]!;
    if (!Number.isInteger(m) || (i > 0 && m < matches[i - 1]!)) {
      sorted = false;
      break;
    }
  }
  if (sorted) {
    // The folder shows without its trailing slash; the name sits beside it.
    return {
      dir: runsFromSorted(path, 0, dirEnd, matches),
      name: runsFromSorted(path, nameStart, path.length, matches),
    };
  }
  const hit = matches.length > 8 ? new Set(matches) : undefined;
  return {
    dir: runsFromUnsorted(path, 0, dirEnd, matches, hit),
    name: runsFromUnsorted(path, nameStart, path.length, matches, hit),
  };
}

export type Run = { text: string; matched: boolean };
