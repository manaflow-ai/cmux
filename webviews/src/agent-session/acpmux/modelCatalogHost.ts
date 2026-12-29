import { useMemo, useSyncExternalStore } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { postNative } from "./native";
import { NativeError } from "./nativeError";
import type { AcpmuxSnapshot } from "./model";
import { lazyChunk } from "../../lazyChunk";
import { weakJsonKey } from "../../ui/runtimeCache";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  EMPTY_MODEL_CATALOG,
  buildPickerCatalog,
  getBundledCatalogFallback,
  workedProfiles,
  readModelCatalog,
  type ModelCatalog,
  type PickerCatalog,
} from "./modelCatalogData";

// The model catalog the app host delivers (`models.catalog`: request and host event), held once per
// page. Until the host answers, the snapshot bundled with the page stands in (`provisional`); a host
// that does not know the method (an older app) leaves the bundled one in place. The host's last
// answer is kept in localStorage and stands in first: the model chip's name and effort come from
// the catalog, so a relaunched chat drew them from the bundled one and widened when the host
// answered (143 to 154 px, ask-66b7d014c3). It stays provisional, so the host is still asked.

/** The host's answer: the cached server catalog (null when the app has none yet), how it got it, and
 *  cmux.json `agentPane.models`. */
export type ModelCatalogDelivery = { catalog?: unknown; delivery?: unknown; user?: unknown };

type State = { catalog: ModelCatalog; user: unknown; provisional: boolean };

const STORAGE_KEY = "cmux.acpmux.modelCatalog";
const EMPTY_SESSIONS: AcpmuxSnapshot["sessions"] = [];
const EMPTY_WORKED: string[] = [];

let bundledLoad: Promise<ModelCatalog> | undefined;

/** Loads the 250.4 kB bundled catalog fallback on demand (cold launch / offline / tests). */
export const loadBundledModelCatalog = lazyChunk((): Promise<ModelCatalog> => {
  const existing = getBundledCatalogFallback();
  if (existing) return Promise.resolve(existing);
  if (!bundledLoad) {
    bundledLoad = import("./bundledModelCatalog").then(
      (module) => {
        if (state.provisional && state.catalog === EMPTY_MODEL_CATALOG) {
          state = { ...state, catalog: module.BUNDLED_MODEL_CATALOG };
          notifyListeners();
        }
        return module.BUNDLED_MODEL_CATALOG;
      },
      (error: unknown) => {
        bundledLoad = undefined;
        throw error;
      },
    );
  }
  return bundledLoad;
});

function remembered(): State {
  try {
    const kept = JSON.parse(globalThis.localStorage?.getItem(STORAGE_KEY) ?? "null") as ModelCatalogDelivery | null;
    const catalog = kept && readModelCatalog(kept.catalog);
    if (catalog) return { catalog, user: kept.user ?? undefined, provisional: true };
  } catch {
    // An unreadable entry: the bundled catalog, as on a first launch.
  }
  const fallback = getBundledCatalogFallback();
  if (fallback) return { catalog: fallback, user: undefined, provisional: true };
  return { catalog: EMPTY_MODEL_CATALOG, user: undefined, provisional: true };
}

function remember(delivery: ModelCatalogDelivery): void {
  try {
    const store = globalThis.localStorage;
    const raw = JSON.stringify({ catalog: delivery.catalog, user: delivery.user });
    if (store && store.getItem(STORAGE_KEY) !== raw) store.setItem(STORAGE_KEY, raw);
  } catch {
    // Storage full or off: the next launch starts on the bundled catalog.
  }
}

let state: State = remembered();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}
let pending: Promise<void> | undefined;
let reload: Promise<void> | undefined;

/** Folds a host answer or `models.catalog` event into the page's catalog. */
export function receiveModelCatalog(value: unknown): void {
  const delivery = (value ?? {}) as ModelCatalogDelivery;
  const catalog = readModelCatalog(delivery.catalog);
  // Older hosts can acknowledge a reload without a catalog. Once settled, that answer changes
  // nothing: notifying the external store would force a synchronous pane render during startup.
  if (!catalog && !state.provisional && state.user === (delivery.user ?? undefined)) return;
  const kind = delivery.delivery === "network" || delivery.delivery === "disk" ? delivery.delivery : undefined;
  state = {
    catalog: catalog ? { ...catalog, ...(kind ? { delivery: kind } : {}) } : state.catalog,
    user: delivery.user ?? undefined,
    provisional: false,
  };
  if (catalog) remember(delivery);
  notifyListeners();
}

/** How long the page waits for acpmux's catalog, and for a refresh (two catalog URLs and the
 *  public feed, each up to 30 s, but usually a 304 in well under a second). A daemon that never
 *  answers must not hold `pending`, which every later load waits on. */
const ACPMUX_WAIT_MS = 15_000;
const ACPMUX_REFRESH_WAIT_MS = 45_000;

function withinTime<T>(promise: Promise<T>, ms: number): Promise<T> {
  const start = Date.now();
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = () => {};
  const late = new Promise<never>((_, reject) => {
    const finish = () => {
      if (done) return;
      done = true;
      timer = undefined;
      unsubscribe();
      // l10n-allow: a rejection the catalog loader handles, never drawn
      reject(new Error(`no model catalog from acpmux in ${ms / 1000} s`));
    };
    const arm = (now = Date.now(), initial = false) => {
      if (done || timer !== undefined || isPageHidden()) return;
      const remaining = Math.max(0, ms - Math.max(0, now - start));
      if (remaining === 0 && !initial) {
        finish();
        return;
      }
      // timeout: bound model catalog fetch wait while visible (hibernates while hidden).
      timer = setTimeout(() => {
        timer = undefined;
        if (!done && !isPageHidden()) finish();
      }, remaining);
    };
    arm(start, true);
    if (!done) {
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) {
          if (timer !== undefined) {
            clearTimeout(timer);
            timer = undefined;
          }
          return;
        }
        arm();
      });
    }
  });
  return Promise.race([promise, late]).finally(() => {
    done = true;
    unsubscribe();
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  });
}

/** Asks the host for its catalog; one request at a time. `refresh` makes the host fetch first. A
 *  host that does not serve `models.catalog` (the app today) leaves it to acpmux's own catalog,
 *  through the pane's direct client: its copy with the public feed's newer models over it, so a
 *  model released today reaches the picker without a page or app update (user 2026-11-19: "gemini
 *  neon didn't automatically appear in model picker for us"). */
export function loadModelCatalog(refresh = false): Promise<void> {
  if (pending) return refresh ? pending.then(() => loadModelCatalog(true)) : pending;
  if (!pending)
    pending = withinTime(
      postNative<ModelCatalogDelivery>("models.catalog", refresh ? { refresh: true } : {}),
      refresh ? ACPMUX_REFRESH_WAIT_MS : ACPMUX_WAIT_MS,
    )
      .then(receiveModelCatalog, (error: unknown) => {
        const acpmux = window.cmuxAcpmuxActions?.["models.catalog"];
        // Any host refusal (unserved, not connected) still has acpmux's copy, which beats the bundle.
        if (!acpmux) throw error;
        return withinTime(acpmux({ refresh }), refresh ? ACPMUX_REFRESH_WAIT_MS : ACPMUX_WAIT_MS).then((reply) => {
          if (window.cmuxAcpmuxActions?.["models.catalog"] !== acpmux) return;
          const catalog = (reply as { catalog?: unknown } | undefined)?.catalog;
          // No catalog in the reply (an older acpmux) keeps the bundled one, still provisional.
          if (readModelCatalog(catalog)) receiveModelCatalog({ catalog, delivery: "network" });
        });
      })
      .finally(() => {
        pending = undefined;
      });
  return pending;
}

/** A connection or catalog event may arrive after an in-flight read took its snapshot. Read once
 * more after it settles, including after a refusal; coalesce events waiting on that same read. */
export function reloadModelCatalog(): Promise<void> {
  if (!pending) return loadModelCatalog();
  if (!reload)
    reload = pending
      .catch(() => undefined)
      .then(() => {
        reload = undefined;
        return loadModelCatalog();
      });
  return reload;
}

/** A host that does not know `models.catalog` (the app today) refuses it as an invalid request. */
function keepBundledWhenUnserved(error: unknown): void {
  if (error instanceof NativeError && error.code === "native.invalid_request") return;
  throw error;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  if (state.provisional) {
    if (state.catalog === EMPTY_MODEL_CATALOG) void loadBundledModelCatalog().catch(() => undefined);
    void loadModelCatalog().catch(() => undefined);
  }
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/** The catalog a render reads now. */
export function modelCatalogState(): State {
  return state;
}

export function useModelCatalogState(): State {
  return useSyncExternalStore(subscribe, modelCatalogState, modelCatalogState);
}

/** Test seam: the catalog the page holds now. */
export function modelCatalogStateForTests(): State {
  return state;
}

/** Test seam: back to the bundled catalog, or with `relaunch` to what a new page starts on (the
 *  remembered answer). */
export function resetModelCatalogForTests(relaunch = false): void {
  if (!relaunch) globalThis.localStorage?.removeItem(STORAGE_KEY);
  state = remembered();
  pending = undefined;
  reload = undefined;
}

/// The picker catalogs built last, shared by every `usePickerCatalog` on the page. A composer mounted
/// anew (a chat switch mounts the target's) starts with an empty memo, and rebuilt the catalog the pane
/// already built for the same inputs: ~1.3 ms of the switch's first render (settled-page bench,
/// chat_switch, PickerChips > buildPickerCatalog). The catalog, user layer and acpmux list by object,
/// the session and worked profiles by value; the join reads nothing else.
const SHARED_PICKERS = 4;
let sharedPickers: {
  catalog: ModelCatalog;
  user: unknown;
  acpmux: AcpmuxSnapshot["catalog"];
  sessionKey: string;
  workedKey: string;
  provisional: boolean | undefined;
  picker: PickerCatalog;
}[] = [];

function sharedPickerCatalog(
  catalog: ModelCatalog,
  user: unknown,
  acpmux: AcpmuxSnapshot["catalog"],
  session: Parameters<typeof usePickerCatalog>[1],
  sessionKey: string,
  workedKey: string,
  provisional: boolean | undefined,
): PickerCatalog {
  for (let i = 0; i < sharedPickers.length; i += 1) {
    const entry = sharedPickers[i]!;
    if (
      entry.catalog === catalog &&
      entry.user === user &&
      entry.acpmux === acpmux &&
      entry.sessionKey === sessionKey &&
      entry.workedKey === workedKey &&
      entry.provisional === provisional
    ) {
      return entry.picker;
    }
  }
  const picker = buildPickerCatalog({
    catalog,
    user,
    acpmux,
    session,
    worked: workedKey ? workedKey.split("\n") : EMPTY_WORKED,
    provisional,
  });
  sharedPickers.unshift({ catalog, user, acpmux, sessionKey, workedKey, provisional, picker });
  if (sharedPickers.length > SHARED_PICKERS) sharedPickers.length = SHARED_PICKERS;
  return picker;
}

/**
 * The picker's data (CONTRACT section 3). `refresh()` is for the picker's open: it re-asks the host
 * for the catalog and acpmux for its harness list (profiles can change while the pane is open; a
 * push event from acpmux will replace this re-fetch later).
 */
const optStr = (v: string | undefined) => (v === undefined ? "-" : `${v.length}:${v}`);
function configOptionsKey(options: unknown): string {
  if (options === undefined) return "u";
  if (options === null || typeof options !== "object") return `p:${String(options)}`;
  return weakJsonKey(options);
}
export function sessionCatalogKey(session: { harness?: string; model?: string; configOptions?: unknown }): string {
  return `${optStr(session.harness)},${optStr(session.model)},${configOptionsKey(session.configOptions)}`;
}

export function usePickerCatalog(
  acpmux: AcpmuxSnapshot["catalog"],
  session?: {
    harness?: string;
    /** The model the session reports running (summary.model). */
    model?: string;
    configOptions?: NonNullable<AcpmuxSnapshot["summary"]>["configOptions"];
  },
  /** acpmux's chats: a provider's pick starts the profile its chats last completed a turn on. */
  sessions: AcpmuxSnapshot["sessions"] = EMPTY_SESSIONS,
): { catalog: PickerCatalog; date?: string; refresh(): Promise<void> } {
  const { catalog, user, provisional } = useModelCatalogState();
  const queryClient = useQueryClient();
  const workedKey = workedProfiles(sessions).join("\n");
  // The session by its value: each summary update gives the same harness, model and options in new
  // objects (18 of a streamed reply's 80 renders here at 6000 rows, composer-typing.bench.ts stream
  // mode), and each rebuilt the whole picker catalog, 4-8 ms inside a tool call's 60-80 ms commit.
  const sessionKey = session ? sessionCatalogKey(session) : "";
  // oxlint-disable-next-line react-hooks/exhaustive-deps -- the session's value is its key.
  const sameSession = useMemo(() => session, [sessionKey]);
  const picker = useMemo(
    () => sharedPickerCatalog(catalog, user, acpmux, sameSession, sessionKey, workedKey, provisional),
    [catalog, user, acpmux, sameSession, sessionKey, workedKey, provisional],
  );
  return {
    catalog: picker,
    date: catalog.generatedAt,
    async refresh() {
      // The agents' live lists: the pane's direct client re-probes them; without one the catalog
      // only re-reads. A host without `models.catalog` keeps the bundled catalog, which is no failure.
      const probe = window.cmuxAcpmuxActions?.["models.refresh"];
      await Promise.all([
        loadModelCatalog(true).catch(keepBundledWhenUnserved),
        withinTime(
          probe ? probe({}) : queryClient.invalidateQueries({ queryKey: ["acpmux", "harnesses"] }),
          ACPMUX_REFRESH_WAIT_MS,
        ),
      ]);
    },
  };
}
