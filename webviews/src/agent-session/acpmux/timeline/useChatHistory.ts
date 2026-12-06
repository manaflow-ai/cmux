// TanStack Query bounded sliding-window history cache for immutable settled chat pages + O(log P) indexing.
//
// First-principles memory & ownership model:
// - The backing daemon (Rust acpmux) owns the canonical full timeline durably on disk.
// - The WebView holds ONLY a bounded sliding window (`maxPages`, default 8 -> ~640 rows max in JS heap)
//   of immutable settled pages (`staleTime: Infinity`, `structuralSharing: false`, `gcTime: 2m`), evicting
//   the far end automatically as the user scrolls through a 100k-row chat and reloading bidirectionally
//   (`fetchPreviousPage` / `fetchNextPage`) or jumping straight back to the tail (`returnToLatest`).
// - Upward and downward pagination are triggered directly from viewport `onScroll` (zero useEffect).
// - Live turns commit into the newest page via `commitSettledRowsToCache` once per turn end (upserting
//   existing row IDs in place, and refusing to splice into an evicted older window where `hasAfter` is true).
import { useCallback } from "react";
import { useInfiniteQuery, useQueryClient, type InfiniteData, type QueryClient } from "@tanstack/react-query";
import type { AcpmuxRow } from "../model";
import type { ChatSessionTransport, PageCursor, RowPage, SessionRef } from "./transport";

/** Default bounded sliding-window size in pages (~640 rows at 80 rows/page -> flat O(window) JS heap). */
export const DEFAULT_HISTORY_MAX_PAGES = 8;

export type HistoryPageParam =
  | Readonly<{ direction: "latest" }>
  | Readonly<{ direction: "before"; cursor: PageCursor }>
  | Readonly<{ direction: "after"; cursor: PageCursor }>;

const INITIAL_PAGE_PARAM: HistoryPageParam = Object.freeze({ direction: "latest" });

export function chatHistoryQueryKey(ref: SessionRef, journalEpoch = 0) {
  return ["acpmux", "history", ref.hostId, ref.sessionId, journalEpoch] as const;
}

export type PageIndex = Readonly<{
  totalCount: number;
  getAt: (index: number) => AcpmuxRow | undefined;
  indexOf: (rowId: string) => number;
  hasId: (rowId: string) => boolean;
}>;

const EMPTY_INDEX: PageIndex = Object.freeze({
  totalCount: 0,
  getAt: () => undefined,
  indexOf: () => -1,
  hasId: () => false,
});

/** Builds an O(log P) random-access index over bounded immutable pages without flattening into a cloned array. */
export function buildPageIndex(pages: readonly RowPage[] | undefined): PageIndex {
  if (!pages || pages.length === 0) return EMPTY_INDEX;
  const starts: number[] = [];
  const byId = new Map<string, number>();
  let total = 0;
  for (let p = 0; p < pages.length; p += 1) {
    starts.push(total);
    const rows = pages[p]!.rows;
    for (let r = 0; r < rows.length; r += 1) {
      byId.set(rows[r]!.id, total + r);
    }
    total += rows.length;
  }
  if (total === 0) return EMPTY_INDEX;

  return {
    totalCount: total,
    getAt(index: number): AcpmuxRow | undefined {
      if (index < 0 || index >= total) return undefined;
      let lo = 0;
      let hi = starts.length - 1;
      while (lo < hi) {
        const mid = (lo + hi + 1) >> 1;
        if (starts[mid]! <= index) lo = mid;
        else hi = mid - 1;
      }
      return pages[lo]!.rows[index - starts[lo]!];
    },
    indexOf(rowId: string): number {
      return byId.get(rowId) ?? -1;
    },
    hasId(rowId: string): boolean {
      return byId.has(rowId);
    },
  };
}

/**
 * Upserts finalized turn rows into the newest Query page without deep-cloning older immutable pages.
 * Existing row IDs in the tail page are replaced in place (e.g. a streaming row settling into its final
 * snapshot); new IDs are appended. If the active sliding window is scrolled back in history (`hasAfter`),
 * settled live rows are intentionally NOT spliced onto the older slice — returning to latest re-anchors cleanly.
 */
export function commitSettledRowsToCache(
  queryClient: QueryClient,
  ref: SessionRef,
  rows: readonly AcpmuxRow[],
  journalEpoch = 0,
): void {
  if (rows.length === 0) return;
  const key = chatHistoryQueryKey(ref, journalEpoch);
  queryClient.setQueryData<InfiniteData<RowPage, HistoryPageParam>>(key, (existing) => {
    if (!existing || existing.pages.length === 0) {
      return {
        pageParams: [INITIAL_PAGE_PARAM],
        pages: [
          Object.freeze({
            rows: Object.freeze([...rows]),
            hasBefore: false,
            hasAfter: false,
            cursorSeq: 0,
            edition: journalEpoch,
          }),
        ],
      };
    }
    const lastIdx = existing.pages.length - 1;
    const lastPage = existing.pages[lastIdx]!;
    if (lastPage.hasAfter) return existing;

    const incomingById = new Map<string, AcpmuxRow>();
    for (const row of rows) incomingById.set(row.id, row);

    let changed = false;
    const merged: AcpmuxRow[] = [];
    for (const row of lastPage.rows) {
      const replacement = incomingById.get(row.id);
      if (replacement) {
        incomingById.delete(row.id);
        if (replacement !== row) changed = true;
        merged.push(replacement);
      } else {
        merged.push(row);
      }
    }
    for (const row of rows) {
      if (incomingById.has(row.id)) {
        incomingById.delete(row.id);
        merged.push(row);
        changed = true;
      }
    }
    if (!changed) return existing;
    const nextPages = existing.pages.slice();
    nextPages[lastIdx] = Object.freeze({
      ...lastPage,
      rows: Object.freeze(merged),
    });
    return {
      pageParams: existing.pageParams,
      pages: nextPages,
    };
  });
}

export type UseChatHistoryOptions = {
  ref: SessionRef;
  transport: ChatSessionTransport;
  journalEpoch?: number;
  pageLimit?: number;
  maxPages?: number;
  enabled?: boolean;
};

export function useChatHistory({
  ref,
  transport,
  journalEpoch = 0,
  pageLimit = 80,
  maxPages = DEFAULT_HISTORY_MAX_PAGES,
  enabled = true,
}: UseChatHistoryOptions) {
  const queryClient = useQueryClient();
  const queryKey = chatHistoryQueryKey(ref, journalEpoch);

  const query = useInfiniteQuery<
    RowPage,
    Error,
    InfiniteData<RowPage, HistoryPageParam>,
    ReturnType<typeof chatHistoryQueryKey>,
    HistoryPageParam
  >({
    queryKey,
    enabled,
    initialPageParam: INITIAL_PAGE_PARAM,
    maxPages,
    queryFn: ({ pageParam, signal }) => {
      if (pageParam.direction === "before") {
        return transport.fetchPage(ref, { beforeCursor: pageParam.cursor, limit: pageLimit }, signal);
      }
      if (pageParam.direction === "after") {
        return transport.fetchPage(ref, { afterCursor: pageParam.cursor, limit: pageLimit }, signal);
      }
      return transport.fetchPage(ref, { limit: pageLimit }, signal);
    },
    getPreviousPageParam: (firstPage) =>
      firstPage.hasBefore && firstPage.beforeCursor !== undefined
        ? { direction: "before", cursor: firstPage.beforeCursor }
        : undefined,
    getNextPageParam: (lastPage) =>
      lastPage.hasAfter && lastPage.afterCursor !== undefined
        ? { direction: "after", cursor: lastPage.afterCursor }
        : undefined,
    staleTime: Number.POSITIVE_INFINITY,
    gcTime: 2 * 60_000,
    refetchOnWindowFocus: false,
    refetchOnReconnect: false,
    structuralSharing: false,
  });

  const pageIndex = buildPageIndex(query.data?.pages);

  const commitSettled = useCallback(
    (rows: readonly AcpmuxRow[]) => {
      commitSettledRowsToCache(queryClient, ref, rows, journalEpoch);
    },
    [queryClient, ref, journalEpoch],
  );

  const returnToLatest = useCallback(async () => {
    await queryClient.resetQueries({ queryKey, exact: true });
  }, [queryClient, queryKey]);

  return {
    pageIndex,
    pages: query.data?.pages,
    hasPreviousPage: query.hasPreviousPage,
    isFetchingPreviousPage: query.isFetchingPreviousPage,
    hasNextPage: query.hasNextPage,
    isFetchingNextPage: query.isFetchingNextPage,
    isPending: query.isPending,
    fetchPreviousPage: query.fetchPreviousPage,
    fetchNextPage: query.fetchNextPage,
    returnToLatest,
    commitSettled,
  };
}
