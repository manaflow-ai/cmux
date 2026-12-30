import { useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { devicePushCount, subscribeDeviceChats } from "./deviceChats";
import { chatsChangedSinceSettled, rememberChats, settledChats } from "./settledCache";
import { recencyOnly } from "./chatQueryTerms";
import { useT } from "../i18n";
import { errorMessage } from "../transportErrors";

export type AllChatsRow = { key: string; harness: string; title?: string; cwd?: string; updatedAt: number };
export type AllChatsDesign = "quiet" | "age" | "project";
export type AllChatsPage = {
  chats: AllChatsRow[];
  nextCursor?: string;
  ready?: boolean;
  enabled?: boolean;
  design?: string;
};

/// The host's `chats.page`; rejects or resolves undefined when the daemon cannot answer.
export type LoadChatsPage = (params: {
  query?: string;
  cursor?: string;
  limit: number;
}) => Promise<AllChatsPage | undefined>;

const PAGE = 100;
/// How long the search field stays still before its query is read: one read per settled query,
/// not one per key (each read ranks every chat).
export const SEARCH_SETTLE_MS = 150;
/// How long a first read may go unanswered before the list asks again on its own (AllChatsList,
/// autoRetry.ts): a read that never answers (a stuck daemon) otherwise keeps the skeleton up for good.
export const CHATS_READ_CEILING_MS = 15_000;
type State = {
  query: string;
  rows: AllChatsRow[];
  nextCursor?: string;
  loading: boolean;
  loaded: boolean;
  /// The daemon's index has finished its first scan (`ready`); before that an empty page is not "No chats".
  ready: boolean;
  /// The last first-page read failed (the daemon did not answer): the list asks again on its own.
  failed: boolean;
  /// The cursor page that last failed. The loader stays in place, so the list asks for it again itself.
  failedCursor?: string;
  /// The query `rows` answer; a failed read for another query drops them rather than show them under it.
  rowsQuery: string;
  design: AllChatsDesign;
};

const initial: State = {
  query: "",
  rows: [],
  loading: false,
  loaded: false,
  ready: false,
  failed: false,
  rowsQuery: "",
  design: "age",
};

/// The list a page starts with: the first page the last page read (settledCache.ts), drawn on the
/// first frame, else empty until its read lands.
function initialState(): State {
  const settled = settledChats();
  if (!settled) return initial;
  return {
    ...initial,
    rows: settled.rows,
    ...(settled.nextCursor ? { nextCursor: settled.nextCursor } : {}),
    loaded: true,
    ready: settled.ready,
    design: settled.design ?? initial.design,
  };
}

export function design(value: unknown): AllChatsDesign | undefined {
  return value === "quiet" || value === "age" || value === "project" ? value : undefined;
}

const WATCHABLE_RE = /^(claude-code|codex):./;

function rowsOf(page: AllChatsPage | undefined): AllChatsRow[] {
  if (!page || !Array.isArray(page.chats)) return [];
  const chats = page.chats;
  let firstInvalid = -1;
  for (let i = 0; i < chats.length; i += 1) {
    const row = chats[i];
    if (!row || typeof row.key !== "string" || typeof row.harness !== "string") {
      firstInvalid = i;
      break;
    }
  }
  if (firstInvalid < 0) return chats;
  const out = chats.slice(0, firstInvalid);
  for (let i = firstInvalid + 1; i < chats.length; i += 1) {
    const row = chats[i];
    if (row && typeof row.key === "string" && typeof row.harness === "string") out.push(row);
  }
  return out;
}

function lastPathSegment(cwd: string): string {
  let end = cwd.length;
  while (end > 0 && cwd.charCodeAt(end - 1) === 47) end -= 1;
  if (end === 0) return cwd;
  const slash = cwd.lastIndexOf("/", end - 1);
  return slash < 0 ? (end === cwd.length ? cwd : cwd.slice(0, end)) : cwd.slice(slash + 1, end);
}

function sameRows(a: readonly AllChatsRow[], b: readonly AllChatsRow[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i]!;
    const right = b[i]!;
    if (
      left !== right &&
      (left.key !== right.key ||
        left.updatedAt !== right.updatedAt ||
        left.title !== right.title ||
        left.cwd !== right.cwd)
    ) {
      return false;
    }
  }
  return true;
}

/// A first page read again (a push from the chat index) over the loaded rows: its rows lead, and
/// the loaded rows it does not name keep their order below (they are older than all of it).
export function mergeFirstPage(fresh: AllChatsRow[], rows: AllChatsRow[]): AllChatsRow[] {
  if (rows.length === 0) return fresh.slice();
  if (fresh.length === 0) return rows.slice();
  const named = new Set<string>();
  const out = fresh.slice();
  for (let i = 0; i < fresh.length; i += 1) named.add(fresh[i]!.key);
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (!named.has(row.key)) out.push(row);
  }
  return out;
}

/// A project of the Projects view: the chats of one folder (`cwd` unset: chats in no project).
export type ChatProject = { key: string; cwd?: string; label?: string; rows: AllChatsRow[] };

/// The loaded chats by folder, each project where its newest chat stands (the rows come newest
/// first), its chats in their own order.
export function projectGroups(rows: AllChatsRow[]): ChatProject[] {
  const groups = new Map<string, ChatProject>();
  const result: ChatProject[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    const key = row.cwd ?? "";
    let group = groups.get(key);
    if (!group) {
      group = {
        key,
        rows: [],
        ...(row.cwd ? { cwd: row.cwd, label: lastPathSegment(row.cwd) } : {}),
      };
      groups.set(key, group);
      result.push(group);
    }
    group.rows.push(row);
  }
  return result;
}

/// The pages of one query: a new query starts over at the first page (its old cursor is dropped
/// at once, so no page of the old query is asked for again); a reply for an older query is
/// dropped (latest wins). `load` may change identity on every parent render: the list keeps the
/// latest one in a ref, so a parent render never restarts the list.
export function useChatPages(load: LoadChatsPage) {
  const [state, setState] = useState<State>(initialState);
  // Rows from the settled first page: the mount reads only a change pushed since (see below).
  const [seeded] = useState(() => state.loaded);
  // A list drawn from a saved first page that mounts to a changed index takes that first read
  // whole: a chat deleted or archived since must not stay listed (merging keeps every row the
  // fresh page does not name). Pages read past the saved one meanwhile stay; only saved rows go.
  const replaceSaved = useRef(false);
  const [savedKeys] = useState(() => {
    const keys = new Set<string>();
    for (let i = 0; i < state.rows.length; i += 1) keys.add(state.rows[i]!.key);
    return keys;
  });
  const pagedPastSaved = useRef(false);
  const latestLoad = useRef(load);
  useLayoutEffect(() => {
    latestLoad.current = load;
  });
  const generation = useRef(0);
  const inFlight = useRef<string | undefined>(undefined);
  const fetchPage = useCallback((query: string, cursor: string | undefined) => {
    const ticket = cursor ? generation.current : ++generation.current;
    const marker = `${ticket}:${cursor ?? ""}`;
    if (inFlight.current === marker) return;
    inFlight.current = marker;
    const atPush = devicePushCount();
    setState((s) =>
      cursor
        ? { ...s, loading: true, failedCursor: undefined }
        : { ...s, query, nextCursor: undefined, loading: true, failedCursor: undefined },
    );
    void latestLoad
      .current({ ...(query ? { query } : {}), ...(cursor ? { cursor } : {}), limit: PAGE })
      .catch(() => undefined)
      .then((page) => {
        if (ticket !== generation.current) return;
        if (inFlight.current === marker) inFlight.current = undefined;
        setState((s) => {
          // A failed page keeps the cursor. The loader may still be in view, so the list asks again.
          if (!page)
            return {
              ...s,
              loading: false,
              loaded: true,
              ...(cursor
                ? { nextCursor: cursor, failedCursor: cursor }
                : { failed: true, rows: s.rowsQuery === query ? s.rows : [], nextCursor: undefined }),
            };
          const fresh = rowsOf(page);
          const nextCursor = page.nextCursor && fresh.length > 0 ? page.nextCursor : undefined;
          if (!cursor && !query)
            rememberChats(
              {
                rows: fresh,
                ready: page.ready !== false,
                ...(nextCursor ? { nextCursor } : {}),
                ...(design(page.design) ? { design: design(page.design) } : {}),
              },
              atPush,
            );
          if (cursor) pagedPastSaved.current = true;
          else replaceSaved.current = false;
          let rows: AllChatsRow[];
          if (cursor) {
            const known = new Set<string>();
            for (let i = 0; i < s.rows.length; i += 1) known.add(s.rows[i]!.key);
            rows = s.rows.slice();
            for (let i = 0; i < fresh.length; i += 1) {
              const row = fresh[i]!;
              if (!known.has(row.key)) rows.push(row);
            }
          } else {
            rows = fresh;
          }
          return {
            ...s,
            rows,
            nextCursor,
            loading: false,
            loaded: true,
            ready: page.ready !== false,
            failed: false,
            failedCursor: undefined,
            rowsQuery: query,
            design: design(page.design) ?? s.design,
          };
        });
      });
  }, []);
  // A loaded list reads its first page again when the index pushes a change and puts it on top of
  // its rows, keeping the later pages and the cursor (cx-heu). One read at a time: a push during
  // one reads once more after it. A query's list, or a new query meanwhile, is left alone; When's
  // `since:` alone (chatQueryTerms.ts) reads its own first page.
  const refreshing = useRef<"idle" | "busy" | "again">("idle");
  const refreshFirstPage = useCallback(
    (initialQuery = "") => {
      const run = (query: string) => {
        if (refreshing.current !== "idle") {
          refreshing.current = "again";
          return;
        }
        refreshing.current = "busy";
        const ticket = generation.current;
        const atPush = devicePushCount();
        void latestLoad
          .current({ ...(query ? { query } : {}), limit: PAGE })
          .catch(() => undefined)
          .then((page) => {
            const fresh = page ? rowsOf(page) : undefined;
            if (page && fresh && !query) {
              const nextCursor = page.nextCursor && fresh.length > 0 ? page.nextCursor : undefined;
              const pageDesign = design(page.design);
              rememberChats(
                {
                  rows: fresh,
                  ready: page.ready !== false,
                  ...(nextCursor ? { nextCursor } : {}),
                  ...(pageDesign ? { design: pageDesign } : {}),
                },
                atPush,
              );
            }
            if (page && fresh && ticket === generation.current) {
              const complete = page.ready !== false && !page.nextCursor;
              // A complete refresh is authoritative over any older page still in flight.
              const pending = inFlight.current;
              const supersedesPage =
                complete && pending !== undefined && pending.startsWith(`${ticket}:`) && pending !== `${ticket}:`;
              if (supersedesPage) {
                generation.current++;
                inFlight.current = undefined;
              }
              const replace = replaceSaved.current;
              replaceSaved.current = false;
              setState((s) => {
                if (s.query !== query) return s;
                const loading = supersedesPage ? false : s.loading;
                const failedCursor = complete ? undefined : s.failedCursor;
                if (replace && !pagedPastSaved.current) {
                  const nextCursor = page.nextCursor && fresh.length > 0 ? page.nextCursor : undefined;
                  return { ...s, rows: fresh, nextCursor, ready: page.ready !== false, loading, failedCursor };
                }
                // An index-ready first page without a cursor is the whole list: rows omitted from it
                // were deleted or archived. A paged first page cannot distinguish those from rows
                // that merely moved to a later page, so retain older fetched rows in that case.
                let rows: AllChatsRow[];
                if (complete) {
                  rows = fresh;
                } else if (replace) {
                  const named = new Set<string>();
                  rows = fresh.slice();
                  for (let i = 0; i < fresh.length; i += 1) named.add(fresh[i]!.key);
                  for (let i = 0; i < s.rows.length; i += 1) {
                    const row = s.rows[i]!;
                    if (!savedKeys.has(row.key) && !named.has(row.key)) rows.push(row);
                  }
                } else {
                  rows = mergeFirstPage(fresh, s.rows);
                }
                // A formerly complete list can gain a later page even if its first rows are identical.
                // Preserve an outstanding later-page cursor; otherwise use the new first-page boundary.
                const nextCursor = complete
                  ? undefined
                  : (s.nextCursor ?? (fresh.length > 0 ? page.nextCursor : undefined));
                const ready = complete || s.ready;
                // Most pushes change nothing on the first page: the list keeps its rows (no re-render).
                const same =
                  nextCursor === s.nextCursor &&
                  ready === s.ready &&
                  loading === s.loading &&
                  failedCursor === s.failedCursor &&
                  sameRows(rows, s.rows);
                return same ? s : { ...s, rows, nextCursor, ready, loading, failedCursor };
              });
            }
            const again = refreshing.current === "again";
            refreshing.current = "idle";
            if (again) run(query);
          });
      };
      run(initialQuery);
    },
    [savedKeys],
  );
  // The first page when the list mounts. A list that drew the settled first page (a workspace
  // closed or opened and its page mounted again) reads it only for a change the chat index pushed
  // since; a later push reads it as on any loaded list (Leo 2026-10-18: the list emptied and refilled).
  useEffect(() => {
    if (!seeded) fetchPage("", undefined);
    else if (chatsChangedSinceSettled()) {
      replaceSaved.current = true;
      refreshFirstPage();
    }
  }, [seeded, fetchPage, refreshFirstPage]);
  // A page opened before the chat index finished its first scan (`ready: false`, or no rows yet)
  // reads its first page from the start when the host pushes the index's chats (cx-ztlw: the first
  // Cmd-T page stayed empty for good); a loaded one refreshes it. A search is left alone; When alone is
  // not a search.
  const latest = useRef(state);
  useLayoutEffect(() => {
    latest.current = state;
  });
  useEffect(
    () =>
      subscribeDeviceChats(() => {
        const current = latest.current;
        if (current.query && !recencyOnly(current.query)) return;
        if (!current.ready || current.rows.length === 0) fetchPage(current.query, undefined);
        else refreshFirstPage(current.query);
      }),
    [fetchPage, refreshFirstPage],
  );
  // The search field: the query shows at once and its page is read once the field stays still
  // for SEARCH_SETTLE_MS, so a word typed is one read, not one per key. A key drops any reply still
  // out for the query before it; clearing the field reads the list at once.
  const settleTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const search = useCallback(
    (query: string) => {
      clearTimeout(settleTimer.current);
      settleTimer.current = undefined;
      if (!query) {
        fetchPage("", undefined);
        return;
      }
      generation.current++;
      inFlight.current = undefined;
      setState((s) => ({ ...s, query, nextCursor: undefined, loading: true, failedCursor: undefined }));
      settleTimer.current = setTimeout(() => {
        settleTimer.current = undefined;
        fetchPage(query, undefined);
      }, SEARCH_SETTLE_MS);
    },
    [fetchPage],
  );
  useEffect(() => () => clearTimeout(settleTimer.current), []);
  return { state, fetchPage, search };
}

/** A chat-open request keeps its originating row through host acceptance or refusal.
 * One click creates one request; a late refusal cannot overwrite a newer row's status.
 * A bulk History open reports failure without offering an unsafe all-rows replay.
 */
export function useChatOpenFeedback(onOpen: (key: string) => unknown, onBring?: (keys: string[]) => unknown) {
  const t = useT();
  const [opening, setOpening] = useState<string>();
  const [failure, setFailure] = useState<{ key?: string; message: string }>();
  const pending = useRef(new Set<string>());
  const newest = useRef(0);
  const message = (error: unknown) => errorMessage(error) || t("transport.refused");
  const open = (key: string) => {
    if (pending.current.has(key)) return;
    pending.current.add(key);
    const ticket = ++newest.current;
    setOpening(key);
    setFailure(undefined);
    // The call begins on this person gesture; the host requires that for some actions.
    let request: unknown;
    try {
      request = onOpen(key);
    } catch (error) {
      request = Promise.reject(error);
    }
    void Promise.resolve(request).then(
      () => {
        pending.current.delete(key);
        if (ticket === newest.current) setOpening(undefined);
      },
      (error: unknown) => {
        pending.current.delete(key);
        if (ticket !== newest.current) return;
        setOpening(undefined);
        setFailure({ key, message: message(error) });
      },
    );
  };
  const bring = (keys: string[]) => {
    if (!onBring) return;
    const ticket = ++newest.current;
    setOpening(undefined);
    setFailure(undefined);
    let request: unknown;
    try {
      request = onBring(keys);
    } catch (error) {
      request = Promise.reject(error);
    }
    // Some rows in a multi-open may have succeeded. Report the refusal without replaying them.
    void Promise.resolve(request).catch((error: unknown) => {
      if (ticket === newest.current) setFailure({ message: message(error) });
    });
  };
  return { opening, failure, open, bring };
}

/// A chat acpmux can show without running it: Claude Code and Codex (acpmux `hub/watch.rs`).
export const watchable = (key: string) => WATCHABLE_RE.test(key);
