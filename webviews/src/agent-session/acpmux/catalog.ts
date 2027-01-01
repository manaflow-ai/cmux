import { keepPreviousData, notifyManager, QueryClient, QueryClientContext, useQuery } from "@tanstack/react-query";
import { useCallback, useContext, useMemo, useSyncExternalStore, useEffect, useState } from "react";
import { HARNESS_CATALOG_STORAGE_KEY } from "./catalogKey";
import { picksOwnModel } from "./agents";
import { isDefaultChoice } from "./defaultChoice";
import { type MachineHarnesses, readMachineHarnesses } from "./machineHarnesses";
import type { AcpmuxSnapshot } from "./model";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";

// TanStack Query holds acpmux server state the pane reads on request: today the
// harness and model catalog. The transcript, session list, queue and permission
// stay in the direct client's snapshot, because acpmux streams them over the
// watch/attach subscription and the client folds every update in order; a
// query cache in front of that stream would only add a second copy to keep in
// sync. Older history pages also stay there: they merge into the same
// transcript rows rather than standing alone.

export type HarnessCatalog = AcpmuxSnapshot["catalog"];
/// `cwd`: the chat's folder; the reply then also lists that folder's profiles (`folder` entries).
export type HarnessCatalogSource = {
  harnesses(cwd?: string): Promise<HarnessCatalog>;
  /// Another machine's `_acpmux/harnesses`, as acpmux forwards it (machineHarnesses.ts).
  peerHarnesses?(peer: string): Promise<unknown>;
};

/** How long a fetched catalog counts as fresh. After that, focusing the pane refetches it. */
export const HARNESS_CATALOG_STALE_MS = 60_000;

/** How long a read in flight may draw a stored failed probe as Checking…: a read that never
 *  answers (a busy or restarting daemon) then draws the stored state again, whose Sign In or
 *  Refresh models the person can press, never Checking… for good (Kiro, 2026-12-13). */
export const HARNESS_CHECKING_BOUND_MS = 20_000;

export function createPaneQueryClient(): QueryClient {
  // One retry: a failed request usually means the socket closed, and the pane
  // makes a new client (and so a new query key) when it reconnects.
  return new QueryClient({ defaultOptions: { queries: { retry: 1 } } });
}

/// The last catalog the pane fetched, kept per viewer so the model picker opens with real data
/// before acpmux answers (stale-while-revalidate: the query refetches it in the background).
/// Each harness keeps its own models: a fetch whose model probe has not finished for a harness
/// (no models yet) keeps that harness's cached ones, and a harness acpmux no longer lists is
/// dropped. Storage can be missing or blocked; then nothing is cached. In the app the pane's web
/// view has a non-persistent data store, so this cache lasts one app session: the first pane after
/// a launch fetches before its picker has models. A host-backed store is a follow-up.
export class HarnessCatalogCache {
  private memory: { catalog: HarnessCatalog; at: number } | undefined;
  private loaded = false;
  private fetchGeneration = 0;
  constructor(private readonly storage: () => Storage | undefined = defaultStorage) {}

  beginFetch(): number {
    this.fetchGeneration += 1;
    return this.fetchGeneration;
  }

  read(): { catalog: HarnessCatalog; at: number } | undefined {
    if (this.loaded) return this.memory;
    this.loaded = true;
    try {
      const value = JSON.parse(this.storage()?.getItem(HARNESS_CATALOG_STORAGE_KEY) ?? "null") as {
        catalog?: unknown;
        at?: unknown;
      } | null;
      if (value && Array.isArray(value.catalog) && typeof value.at === "number")
        this.memory = { catalog: unknownUntilFetched(value.catalog as HarnessCatalog), at: value.at };
    } catch {
      // A broken entry reads as none; the next fetch writes a good one.
    }
    return this.memory;
  }

  /// `fresh` with each harness's cached models where `fresh` has none yet; stored for next time.
  /// A folder's profiles pass through but are never stored: they belong to one chat's folder.
  merge(fresh: HarnessCatalog, at: number, generation = this.fetchGeneration): HarnessCatalog {
    const profiles: HarnessCatalog = [];
    for (let i = 0; i < fresh.length; i += 1) if (fresh[i]!.folder) profiles.push(fresh[i]!);
    if (generation < this.fetchGeneration) {
      const current = this.read()?.catalog ?? [];
      return profiles.length > 0 ? [...current, ...profiles] : current;
    }
    this.fetchGeneration = generation;
    const existing = this.read()?.catalog;
    let cached: Map<string, HarnessCatalog[number]> | undefined;
    if (existing && existing.length > 0) {
      cached = new Map();
      for (let i = 0; i < existing.length; i += 1) cached.set(existing[i]!.id, existing[i]!);
    }
    const merged: HarnessCatalog = [];
    for (let i = 0; i < fresh.length; i += 1) {
      const entry = fresh[i]!;
      if (entry.folder) continue;
      const prior = !probedModels(entry) && cached ? cached.get(entry.id) : undefined;
      merged.push(prior && probedModels(prior) ? { ...entry, models: prior.models } : entry);
    }
    this.memory = { catalog: merged, at };
    try {
      const store = this.storage();
      const raw = JSON.stringify(this.memory);
      if (store && store.getItem(HARNESS_CATALOG_STORAGE_KEY) !== raw) store.setItem(HARNESS_CATALOG_STORAGE_KEY, raw);
    } catch {
      // Private windows and blocked storage keep the catalog for this page only.
    }
    return profiles.length > 0 ? [...merged, ...profiles] : merged;
  }
}

/// A stored catalog as a new pane draws it before acpmux answers: a harness whose model probe had
/// failed, or was being retried, when it was stored is unknown now, so it reads as checking, never
/// as the stored "Unavailable" (Leo 2026-12-12: "eliminate the sometimes a harness showing as
/// unavailable bug"). A launcher refusal (`unavailable` without `probeFailed`) is acpmux's config
/// and stays, and so does a confirmed chat-start refusal (`refusalConfirmed`: sign-in, auth).
export function unknownUntilFetched(catalog: HarnessCatalog): HarnessCatalog {
  let out: HarnessCatalog | undefined;
  for (let i = 0; i < catalog.length; i += 1) {
    const entry = catalog[i]!;
    if (!entry.probeFailed || entry.refusalConfirmed || entry.signInRefusal) {
      if (out) out.push(entry);
      continue;
    }
    if (!out) out = catalog.slice(0, i);
    const { unavailable: _unavailable, probeFailed: _probeFailed, signInRefusal: _signInRefusal, ...rest } = entry;
    out.push({ ...rest, checking: true as const });
  }
  return out ?? catalog;
}

/// Whether acpmux has a real list for the harness: until an agent's probe ends it reports only its
/// default placeholder (`[{id: "default"}]`), which must not replace the list cached last time
/// (OpenCode's picker read empty on every launch).
function probedModels(entry: HarnessCatalog[number]): boolean {
  for (let i = 0; i < entry.models.length; i += 1) {
    if (!isDefaultChoice(entry.models[i]!)) return true;
  }
  return false;
}

function scheduleVisibleTimeout(delayMs: number, onFire: () => void): () => void {
  const start = Date.now();
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = () => {};
  const clear = () => {
    if (timer !== undefined) clearTimeout(timer);
    timer = undefined;
  };
  const finish = () => {
    if (done) return;
    done = true;
    timer = undefined;
    unsubscribe();
    onFire();
  };
  const arm = (now = Date.now(), initial = false) => {
    if (done || timer !== undefined || isPageHidden()) return;
    const remaining = Math.max(0, delayMs - Math.max(0, now - start));
    if (remaining === 0 && !initial) return finish();
    // timeout: run catalog probe retry / checking bound once elapsed while visible (hibernates while hidden)
    timer = setTimeout(() => {
      timer = undefined;
      if (!done && !isPageHidden()) finish();
    }, remaining);
  };
  arm(start, true);
  if (!done) unsubscribe = onPageVisibilityChange((hidden) => (hidden ? clear() : arm()));
  return () => {
    done = true;
    unsubscribe();
    clear();
  };
}

function defaultStorage(): Storage | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

/// The pane's catalog cache.
export const harnessCatalogCache = new HarnessCatalogCache();

/** Key per direct client: a reconnect to a restarted daemon fetches its catalog fresh. A chat
 *  folder (`cwd`) gets its own entry, since its folder profiles differ. */
export function harnessCatalogKey(clientId: number, cwd?: string) {
  return cwd ? (["acpmux", "harnesses", clientId, cwd] as const) : (["acpmux", "harnesses", clientId] as const);
}

/// The catalog of a direct client follows the daemon: each `_acpmux/harnesses_changed` (a profile
/// written, live model lists refreshed in the background) marks this client's catalog queries
/// (every chat folder's) stale, so an open picker re-reads `_acpmux/harnesses` and `_acpmux/models`
/// at once. Event-driven: no polling, no reconnect.
export function followHarnessChanges(
  client: { onHarnessesChanged?: () => void; onCatalogChanged?: () => void },
  queryClient: QueryClient,
  clientId: number,
  onCatalogChanged?: () => void,
): void {
  client.onHarnessesChanged = () => {
    void rereadHarnesses(queryClient, harnessCatalogKey(clientId));
    // A machine's agents are read again with this Mac's: a profile written or a list refreshed.
    void queryClient.invalidateQueries({ queryKey: peerHarnessesKey(clientId) });
  };
  client.onCatalogChanged = onCatalogChanged;
}

// Invalidation alone joins an in-flight first fetch when there is no cached data.
// Its snapshot can predate the notice, so retire it before requesting the new list.
export function rereadHarnesses(client: QueryClient, queryKey: readonly unknown[] = ["acpmux", "harnesses"]) {
  void client.cancelQueries({ queryKey, fetchStatus: "fetching" });
  return client.invalidateQueries({ queryKey });
}

/// An installed harness acpmux listed before its model probe answered (only its "default"
/// placeholder, no refusal): any harness, not only Grok (Muse Code's tab read "No models yet" while
/// acpmux already had its six models). The Chief picks its own model and never lists one.
export function awaitsProbe(row: HarnessCatalog[number]): boolean {
  return (
    row.pickable !== false &&
    !row.unavailable &&
    !row.folder &&
    !picksOwnModel(row.family ?? row.id) &&
    !probedModels(row)
  );
}

// A pane can stay focused across a model release. A normal read lets acpmux decide
// which probes are due, without forcing every CLI to launch on every open.
export function useRefreshOnPickerOpen(shown: boolean) {
  const client = useContext(QueryClientContext);
  useEffect(() => {
    if (!shown || !client) return;
    const queryKey = ["acpmux", "harnesses"];
    // The first read can predate a CLI's model probe. Re-read incomplete lists
    // on open and once more if a completion event was missed. Never force a CLI restart.
    const read = (includeStale: boolean) =>
      client.refetchQueries(
        {
          queryKey,
          type: "active",
          predicate: (query) => {
            if (includeStale && query.isStale()) return true;
            const rows = query.state.data as HarnessCatalog | undefined;
            return rows?.some((row) => row.checking || awaitsProbe(row)) ?? false;
          },
        },
        { cancelRefetch: false },
      );
    void read(true);
    return scheduleVisibleTimeout(3000, () => void read(false));
  }, [client, shown]);
}

/** Key per direct client and machine (never under `harnessCatalogKey`: `useHarnessesListed` reads
 *  only this Mac's listing). */
export function peerHarnessesKey(clientId: number, peer?: string) {
  return peer
    ? (["acpmux", "peerHarnesses", clientId, peer] as const)
    : (["acpmux", "peerHarnesses", clientId] as const);
}

/// The agents another machine can start a chat with, while it is where a new chat will start
/// (`peer`) and acpmux has it connected (`ready`). Each machine is cached on its own; a pick of one
/// reads it again (stale at once), and `_acpmux/harnesses_changed` marks every one stale
/// (`followHarnessChanges`). A refused, failed or timed-out read is undefined, as no machine is:
/// it never holds a send (machineHarnesses.ts `machineHarnessVerdict`).
export function useMachineHarnesses(
  source: { id: number; client: HarnessCatalogSource } | undefined,
  peer: string | undefined,
  ready: boolean,
): MachineHarnesses | undefined {
  const read = source?.client.peerHarnesses;
  const query = useQuery({
    queryKey: peerHarnessesKey(source?.id ?? 0, peer),
    queryFn: async () => readMachineHarnesses(await read!.call(source!.client, peer!)) ?? null,
    enabled: read !== undefined && peer !== undefined && ready,
    staleTime: 0,
    // acpmux already waited up to 5 s for the machine; another try would only hold the answer longer.
    retry: false,
    refetchOnWindowFocus: false,
  });
  return peer !== undefined && ready && query.isSuccess ? (query.data ?? undefined) : undefined;
}

/// Whether a folder profile from `folder` applies to a chat in `cwd` (the folder or inside it).
export function profileCovers(folder: string, cwd: string | undefined): boolean {
  if (!cwd) return false;
  const root = folder.endsWith("/") ? folder.slice(0, -1) : folder;
  return cwd === root || cwd.startsWith(`${root}/`);
}

/**
 * The harness catalog for the composer's model picker. With a direct client it
 * comes from acpmux through the query cache; without one (the Swift bridge or
 * the mock host push it in the snapshot) the snapshot's catalog is used as is. Until either
 * arrives, the catalog cached from the last fetch stands in (`cache`), and a client's first
 * fetch starts from it as stale data. With `cwd` (the chat's folder) the catalog also lists that
 * folder's profiles; a profile of another folder (the previous chat's, kept while the new
 * folder's fetch runs) is never shown.
 */
export function useHarnessCatalog(
  source: { id: number; client: HarnessCatalogSource } | undefined,
  snapshotCatalog: HarnessCatalog,
  cache: HarnessCatalogCache = harnessCatalogCache,
  cwd?: string,
  checkingBoundMs: number = HARNESS_CHECKING_BOUND_MS,
): HarnessCatalog {
  const query = useQuery({
    queryKey: harnessCatalogKey(source?.id ?? 0, cwd),
    queryFn: async ({ signal }) => {
      const generation = cache.beginFetch();
      const entries = await source!.client.harnesses(cwd);
      // The socket request can still answer after cancellation. Keep it out of the shared cache.
      return signal.aborted ? entries : cache.merge(entries, Date.now(), generation);
    },
    enabled: source !== undefined,
    staleTime: HARNESS_CATALOG_STALE_MS,
    // The cached catalog draws at once and counts as stale, so every client fetches its own.
    initialData: () => cache.read()?.catalog,
    initialDataUpdatedAt: 0,
    // A new client's catalog replaces the last one when it arrives, so the
    // model picker does not empty out across a reconnect.
    placeholderData: keepPreviousData,
  });
  const cached = () => cache.read()?.catalog ?? snapshotCatalog;
  let catalog: HarnessCatalog;
  if (!source) catalog = snapshotCatalog.length > 0 ? snapshotCatalog : cached();
  // Until this client's fetch lands, a catalog the host pushed wins over the cached one.
  else if (query.dataUpdatedAt === 0 && snapshotCatalog.length > 0) catalog = snapshotCatalog;
  else catalog = query.data ?? cached();
  const checkingOutlasted = useOutlasted(query.isFetching, checkingBoundMs);
  if (query.isFetching && !checkingOutlasted) catalog = unknownUntilFetched(catalog);
  return useMemo(() => {
    let filtered: HarnessCatalog | undefined;
    for (let i = 0; i < catalog.length; i += 1) {
      const entry = catalog[i]!;
      if (entry.folder && !profileCovers(entry.folder.folder, cwd)) {
        if (!filtered) filtered = catalog.slice(0, i);
      } else if (filtered) {
        filtered.push(entry);
      }
    }
    return filtered ?? catalog;
  }, [catalog, cwd]);
}

/// True once a harness fetch of this pane landed (acpmux answered). A cached catalog from an earlier
/// launch, or no answer yet, is not a listing: an empty catalog then says nothing about what is
/// installed (the composer's Add harness chip waits for this). It hears the cache in the same batch
/// as the catalog's own query observers (`notifyManager.batchCalls`, as useQuery subscribes), so no
/// frame draws the listing landed before the catalog it lists: that frame drew Add harness for a
/// moment over a first launch's model chip.
export function useHarnessesListed(): boolean {
  // A page drawn with no query client (a gallery entry, a unit test of the New Tab page) has heard
  // no listing: false, as before the fetch lands.
  const client = useContext(QueryClientContext);
  // A stable subscribe: a new one each render made React resubscribe on every streamed commit.
  const subscribe = useCallback(
    (listener: () => void) =>
      client?.getQueryCache().subscribe(notifyManager.batchCalls(listener)) ?? (() => undefined),
    [client],
  );
  return useSyncExternalStore(
    subscribe,
    () =>
      client
        ?.getQueryCache()
        .findAll({ queryKey: ["acpmux", "harnesses"] })
        .some((query) => query.state.status === "success" && query.state.dataUpdatedAt > 0) ?? false,
  );
}

/// Whether `active` has stayed true for `boundMs` since it last turned true; false again once it ends.
function useOutlasted(active: boolean, boundMs: number): boolean {
  const [outlasted, setOutlasted] = useState(false);
  const [tracked, setTracked] = useState(() => ({ active, boundMs }));
  if (tracked.active !== active || tracked.boundMs !== boundMs) {
    setTracked({ active, boundMs });
    if (outlasted) setOutlasted(false);
  }
  useEffect(() => {
    if (!active) return;
    return scheduleVisibleTimeout(boundMs, () => setOutlasted(true));
  }, [active, boundMs]);
  return active && outlasted;
}
