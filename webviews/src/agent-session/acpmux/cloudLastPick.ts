// The agent and model last picked for a Cloud machine: Cloud's own bucket, apart from This Mac's
// (lastPick.ts). Austin, 2026-11-27: "Cloud + autocloud have their own bucket of models and this mac
// is just your local setup ... We should store a state for the local models and a different state for
// the cloud+autocloud so that we can remain consistent". A Cloud pick (cloudAgentPick.ts holds it for
// the page) is remembered here, never in This Mac's last pick; the next page with Cloud picked shows
// it and its first send names it, so a Cloud chat never starts on the agent This Mac last used.
// This page's storage ends with the launch, so the app keeps a copy (`newTab.remember` with
// `place: "cloud"`, AgentPaneLastPicks `cloud`) and the New Tab context brings it back (`lastPicks.cloud`).
import { useState, useSyncExternalStore } from "react";
import { postNative } from "./native";

/// `effort`: the level picked with it (model-picker-local-cloud-state), so a level comes back with its
/// model; a pick of another agent names its own or none.
export type CloudLastPick = { harness: string; model?: string; effort?: string };

const STORAGE_KEY = "cmux.acpmux.cloudLastPick";
const NOOP = () => undefined;

type HookState = { pick: CloudLastPick | undefined; version: number };

type PickListener = (pick: CloudLastPick | undefined, version: number) => void;
const listeners = new Set<PickListener>();
let listenersSnapshot: PickListener[] | null = null;
let pageVersion = 0;
let lastPagePick: CloudLastPick | undefined;

function emit(pick: CloudLastPick | undefined): void {
  pageVersion += 1;
  lastPagePick = pick;
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!(pick, pageVersion);
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!(pick, pageVersion);
}

function createPageStore() {
  let state: HookState = { pick: cloudLastPick(), version: pageVersion };
  return {
    subscribe: (notify: () => void) => {
      const onEvent = (pick: CloudLastPick | undefined, version: number) => {
        if (version <= state.version) return;
        state = { pick, version };
        notify();
      };
      listeners.add(onEvent);
      listenersSnapshot = null;
      if (pageVersion > state.version) {
        onEvent(lastPagePick, pageVersion);
      }
      return () => {
        if (listeners.delete(onEvent)) listenersSnapshot = null;
      };
    },
    getSnapshot: () => state.pick,
  };
}

function parse(value: unknown): CloudLastPick | undefined {
  const pick = value as Partial<CloudLastPick> | null;
  if (typeof pick?.harness !== "string" || pick.harness === "" || pick.harness.length > 128) return undefined;
  const out: CloudLastPick = { harness: pick.harness };
  if (typeof pick.model === "string" && pick.model !== "" && pick.model.length <= 256) out.model = pick.model;
  if (typeof pick.effort === "string" && pick.effort !== "" && pick.effort !== "default" && pick.effort.length <= 128)
    out.effort = pick.effort;
  return out;
}

type Stored = { pick?: CloudLastPick; picked?: boolean };

function buildStored(pick: CloudLastPick | undefined, picked: boolean): Stored {
  const out: Stored = {};
  if (pick) out.pick = pick;
  if (picked) out.picked = true;
  return out;
}

const EMPTY_STORED: Stored = {};
let cachedRead: { raw: string | null; stored: Stored } | undefined;

function read(): Stored {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
    if (cachedRead && cachedRead.raw === raw) return cachedRead.stored;
    const parsed = JSON.parse(raw ?? "{}") as Stored | null;
    const stored = buildStored(parse(parsed?.pick), parsed?.picked === true);
    cachedRead = { raw, stored };
    return stored;
  } catch {
    return EMPTY_STORED;
  }
}

function write(stored: Stored): void {
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      const raw = JSON.stringify(stored);
      const shouldWrite = cachedRead ? cachedRead.raw !== raw : storage.getItem(STORAGE_KEY) !== raw;
      if (shouldWrite) storage.setItem(STORAGE_KEY, raw);
      cachedRead = { raw, stored: buildStored(parse(stored.pick), stored.picked === true) };
    }
  } catch {
    // Storage unavailable: the next Cloud page starts on This Mac's last pick, as before.
  }
  emit(stored.pick);
}

/** The Cloud pick last made, if any. */
export function cloudLastPick(): CloudLastPick | undefined {
  return read().pick;
}

/** The app's copy (the New Tab context's `lastPicks.cloud`) seeds this page until the page picks. */
export function seedCloudLastPick(value: unknown): void {
  if (read().picked) return;
  const pick = parse(value);
  if (pick) write({ pick });
}

/** Re-reads Cloud's remembered pick from shared storage when a parked spare page is adopted by a
 *  new tab (App.tsx `adoptForTab`), without ever mutating an already-open composer when another
 *  tab writes to localStorage. */
export function refreshCloudLastPickForAdoption(): void {
  emit(cloudLastPick());
}

/// Remembers `pick` as Cloud's: the agent and model the next page with Cloud picked starts on.
/// `post` sends it to the app (a page's `callNative`); else the page's native bridge.
export function rememberCloudPick(
  pick: CloudLastPick,
  post?: (method: string, params: Record<string, unknown>) => Promise<unknown>,
): void {
  const kept = parse(pick);
  if (!kept) return;
  const before = read().pick;
  // A pick naming no model keeps the model (and a pick naming no level, the level) last picked on the
  // same agent.
  const same = before?.harness === kept.harness ? before : undefined;
  const model = kept.model ?? same?.model;
  const effort = kept.effort ?? same?.effort;
  const next: CloudLastPick = { harness: kept.harness };
  if (model) next.model = model;
  if (effort) next.effort = effort;
  write({ pick: next, picked: true });
  const params: Record<string, unknown> = {
    agent: next.harness,
    place: "cloud",
  };
  if (next.model) params.model = next.model;
  if (next.effort) params.effort = next.effort;
  const direct = post ? undefined : globalThis.window?.cmuxAcpmuxActions?.["newTab.remember"];
  const send = post ?? ((method: string, body: typeof params) => (direct ? direct(body) : postNative(method, body)));
  try {
    void Promise.resolve(send("newTab.remember", params)).catch(NOOP);
  } catch {
    // No bridge (a test page): this page still keeps it.
  }
}

/** Tests only: forgets the pick. */
export function clearCloudLastPick(): void {
  cachedRead = undefined;
  try {
    globalThis.localStorage?.removeItem(STORAGE_KEY);
  } catch {
    // Nothing kept.
  }
  emit(undefined);
}

/** `cloudLastPick()` for this page: snapshotted on open (and refreshed on spare adoption), updated
 *  by picks made on this page or the app's seed, never overwritten mid-compose by another tab. */
const serverSnapshot = (): CloudLastPick | undefined => undefined;

export function useCloudLastPick(): CloudLastPick | undefined {
  const [store] = useState(createPageStore);
  return useSyncExternalStore(store.subscribe, store.getSnapshot, serverSnapshot);
}
