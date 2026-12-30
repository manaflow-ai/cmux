// The permission mode (Auto, Bypass permissions, Ask, ...) the person last picked, kept in two
// buckets like the agent and model are (cloudLastPick.ts beside lastPick.ts): one for Cloud and
// Auto, one for This Mac (cmux#57157; Austin, 2026-11-28: "the composer settings for cloud+autocloud
// must persist from previous cloud+autocloud and the same thing for this mac ... two categories two
// states"). Each bucket keeps one mode per agent, since mode ids are an agent's own.
//
// A new chat in a bucket starts in that bucket's last pick for its agent: a new workspace, a new tab,
// either split, the palette or the CLI, all of which open a page (often a warm spare one that loaded
// before the pick). So the pick lives in this origin's localStorage, which every agent page shares, and
// a parked spare refreshes from it on adoption (`refreshNewChatModesForAdoption`) while an already-open
// composer stays insulated from other tabs' writes.
// That storage ends with the launch (agent pages run in an in-memory profile), so each pick also goes
// to the app (`newTab.remember` `newChatMode`, AgentPaneLastPicks `newChatModes`), whose copy seeds
// the page again after a relaunch or an update (`seedNewChatModes`).
import { useCallback, useState, useSyncExternalStore } from "react";

import { postNative } from "./native";

export type NewChatModeBucket = "cloud" | "local";

type Stored = Partial<Record<NewChatModeBucket, Record<string, string>>>;
type ModeEvent =
  | { kind: "set"; bucket: NewChatModeBucket; harness: string; modeId: string }
  | { kind: "forget"; bucket: NewChatModeBucket; harness: string; modeId: string }
  | { kind: "replace"; stored: Stored };
type HookState = { stored: Stored; version: number };

const STORAGE_KEY = "cmux.agentPane.newChatMode.v1";
/// The agents kept per bucket; the oldest pick goes first.
const MAX_AGENTS = 32;

const BUCKETS: readonly NewChatModeBucket[] = ["cloud", "local"];
const EMPTY_STORED: Stored = Object.freeze({});
const getEmptyStored = (): Stored => EMPTY_STORED;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const eventListeners = new Set<(event: ModeEvent, version: number) => void>();
let eventListenersSnapshot: ((event: ModeEvent, version: number) => void)[] | null = null;
const MAX_PAGE_EVENTS = 64;
let pageVersion = 0;
let pendingSubscribes = 0;
const pageEvents: Array<{ version: number; event: ModeEvent }> = [];
/// This page's copy, for a store that refuses writes (a full or blocked one): the pick still holds here.
let fallback: Stored | undefined;

function bucketOf(value: unknown): Record<string, string> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const record = value as Record<string, unknown>;
  let out: Record<string, string> | undefined;
  for (const key in record) {
    if (!Object.prototype.hasOwnProperty.call(record, key) || key === "" || key === "__proto__" || key.length > 128)
      continue;
    const mode = record[key];
    if (typeof mode !== "string" || mode === "" || mode.length > 128) continue;
    if (!out) out = {};
    out[key] = mode;
  }
  return out;
}

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
  } catch {
    return null;
  }
}

let cachedParse: { raw: string; stored: Stored } | undefined;

function cloneStored(stored: Stored): Stored {
  const out: Stored = {};
  if (stored.cloud) out.cloud = { ...stored.cloud };
  if (stored.local) out.local = { ...stored.local };
  return out;
}

function normalizeStored(value: Record<string, unknown> | null | undefined): Stored {
  const cloud = bucketOf(value?.cloud);
  const local = bucketOf(value?.local);
  const out: Stored = {};
  if (cloud) out.cloud = cloud;
  if (local) out.local = local;
  return out;
}

function parse(raw: string | null): Stored {
  if (fallback) return fallback;
  if (raw === null) return {};
  if (cachedParse && cachedParse.raw === raw) return cloneStored(cachedParse.stored);
  let stored: Stored = {};
  try {
    stored = normalizeStored(JSON.parse(raw) as Record<string, unknown> | null);
  } catch {
    // A value written by hand or by another build: as if nothing was picked.
    stored = {};
  }
  cachedParse = { raw, stored };
  return cloneStored(stored);
}

function applyEvent(state: HookState, event: ModeEvent, version: number): HookState {
  if (version <= state.version) return state;
  if (event.kind === "replace") return { stored: event.stored, version };
  const kept = { ...state.stored[event.bucket] };
  if (event.kind === "set") {
    delete kept[event.harness];
    kept[event.harness] = event.modeId;
    const names = Object.keys(kept);
    for (let i = 0; i < names.length - MAX_AGENTS; i += 1) delete kept[names[i]!];
  } else if (kept[event.harness] === event.modeId) {
    delete kept[event.harness];
  }
  return { stored: { ...state.stored, [event.bucket]: kept }, version };
}

function createPageStore() {
  let state: HookState = { stored: parse(readRaw()), version: pageVersion };
  let subscribed = false;
  pendingSubscribes += 1;
  return {
    subscribe(notify: () => void) {
      const onEvent = (event: ModeEvent, version: number) => {
        const next = applyEvent(state, event, version);
        if (next === state) return;
        state = next;
        notify();
      };
      eventListeners.add(onEvent);
      if (eventListenersSnapshot !== null) eventListenersSnapshot = null;
      let caughtUp = state;
      for (let i = 0; i < pageEvents.length; i += 1) {
        const entry = pageEvents[i]!;
        if (entry.version > caughtUp.version) caughtUp = applyEvent(caughtUp, entry.event, entry.version);
      }
      if (!subscribed) {
        subscribed = true;
        pendingSubscribes = Math.max(0, pendingSubscribes - 1);
        if (pendingSubscribes === 0) pageEvents.length = 0;
      }
      if (caughtUp !== state) {
        state = caughtUp;
        notify();
      }
      return () => {
        if (eventListeners.delete(onEvent)) eventListenersSnapshot = null;
      };
    },
    getSnapshot: () => state.stored,
  };
}

function emit(event: ModeEvent): void {
  pageVersion += 1;
  if (pendingSubscribes > 0) {
    if (event.kind === "replace") pageEvents.length = 0;
    pageEvents.push({ version: pageVersion, event });
    if (pageEvents.length > MAX_PAGE_EVENTS) pageEvents.splice(0, pageEvents.length - MAX_PAGE_EVENTS);
  }
  if (eventListeners.size === 1) {
    const only = eventListeners.values().next().value;
    if (only) only(event, pageVersion);
  } else if (eventListeners.size > 1) {
    if (eventListenersSnapshot === null) eventListenersSnapshot = Array.from(eventListeners);
    const snap = eventListenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!(event, pageVersion);
  }
  if (listeners.size === 1) {
    const only = listeners.values().next().value;
    if (only) only();
  } else if (listeners.size > 1) {
    if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
    const snap = listenersSnapshot;
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  }
}

/// The mode last picked in `bucket` for `harness`, if any.
export function newChatModeFor(bucket: NewChatModeBucket, harness: string | undefined): string | undefined {
  if (!harness) return undefined;
  return parse(readRaw())[bucket]?.[harness];
}

/// Tells the app about a pick (or a forget), so it outlives the page's storage.
function postToApp(bucket: NewChatModeBucket, harness: string, mode: string, forget = false): void {
  const params = { newChatMode: forget ? { bucket, harness, mode, forget: true } : { bucket, harness, mode } };
  try {
    const direct = globalThis.window?.cmuxAcpmuxActions?.["newTab.remember"];
    void Promise.resolve(direct ? direct(params) : postNative("newTab.remember", params)).catch(() => undefined);
  } catch {
    // No bridge (a test page): this page still keeps it.
  }
}

/// Remembers `modeId` as `bucket`'s last pick for `harness`: the mode the next new chat there starts in.
export function rememberNewChatMode(bucket: NewChatModeBucket, harness: string | undefined, modeId: string): void {
  if (!harness || !modeId || harness.length > 128 || modeId.length > 128) return;
  // Also when this page already holds it: the app's copy may not (a pick from before it kept one).
  postToApp(bucket, harness, modeId);
  const stored = parse(readRaw());
  const kept = { ...stored[bucket] };
  if (kept[harness] === modeId) {
    // Still update this page's in-memory snapshot in case another tab already wrote the same mode.
    emit({ kind: "set", bucket, harness, modeId });
    return;
  }
  delete kept[harness];
  kept[harness] = modeId;
  const names = Object.keys(kept);
  for (let i = 0; i < names.length - MAX_AGENTS; i += 1) delete kept[names[i]!];
  const next: Stored = { ...stored, [bucket]: kept };
  writeStoredModes(next);
  emit({ kind: "set", bucket, harness, modeId });
}

/// Drops `bucket`'s pick for `harness` (a start the agent refused it for), so new chats stop asking for it.
export function forgetNewChatMode(bucket: NewChatModeBucket, harness: string | undefined, modeId: string): void {
  if (!harness) return;
  postToApp(bucket, harness, modeId, true);
  const stored = parse(readRaw());
  if (stored[bucket]?.[harness] !== modeId) {
    emit({ kind: "forget", bucket, harness, modeId });
    return;
  }
  const kept = { ...stored[bucket] };
  delete kept[harness];
  const next: Stored = { ...stored, [bucket]: kept };
  writeStoredModes(next);
  emit({ kind: "forget", bucket, harness, modeId });
}

/// The app's copy (`lastPicks.newChatModes` in the New Tab context, `newChatModes` in a chat page's
/// `newTab.cloudPick` reply) seeds this page: a pick this launch's pages made wins for its agent.
export function seedNewChatModes(value: unknown): void {
  if (!value || typeof value !== "object" || Array.isArray(value)) return;
  const app = value as Record<string, unknown>;
  const stored = parse(readRaw());
  const next: Stored = { ...stored };
  let changed = false;
  for (let b = 0; b < BUCKETS.length; b += 1) {
    const bucket = BUCKETS[b]!;
    const kept = bucketOf(app[bucket]);
    if (!kept) continue;
    const existing = stored[bucket];
    let differs = false;
    for (const harness in kept) {
      if (
        Object.prototype.hasOwnProperty.call(kept, harness) &&
        !(existing && Object.prototype.hasOwnProperty.call(existing, harness))
      ) {
        differs = true;
        break;
      }
    }
    if (differs) {
      next[bucket] = { ...kept, ...existing };
      changed = true;
    }
  }
  if (!changed) return;
  writeStoredModes(next);
  emit({ kind: "replace", stored: next });
}

/// Re-reads the remembered new-chat modes from shared storage when a parked spare page is adopted
/// by a new tab (App.tsx `adoptForTab`), without mutating an already-open composer when another tab
/// changes its mode.
export function refreshNewChatModesForAdoption(): void {
  emit({ kind: "replace", stored: parse(readRaw()) });
}

/// Tests only: forgets every pick.
export function resetNewChatModesForTests(): void {
  fallback = undefined;
  cachedParse = undefined;
  try {
    globalThis.localStorage?.removeItem(STORAGE_KEY);
  } catch {
    // Nothing kept.
  }
  emit({ kind: "replace", stored: {} });
}

/// Calls `listener` when this page picks, seeds, resets or adopts (tests). Cross-tab `storage`
/// events are ignored so an already-open composer never changes its mode mid-compose.
export function subscribeNewChatModes(listener: () => void): () => void {
  listeners.add(listener);
  if (listenersSnapshot !== null) listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// Page-scoped `newChatModeFor(bucket, harness)` lookup: snapshotted on open (and refreshed on
/// spare adoption), updated by same-page picks/seeds/forgets, never overwritten mid-compose by
/// another tab.
export function useNewChatModes(): (bucket: NewChatModeBucket, harness: string | undefined) => string | undefined {
  const [store] = useState(createPageStore);
  const stored = useSyncExternalStore(store.subscribe, store.getSnapshot, getEmptyStored);
  return useCallback(
    (bucket: NewChatModeBucket, harness: string | undefined) => (harness ? stored[bucket]?.[harness] : undefined),
    [stored],
  );
}

/// `newChatModeFor(bucket, harness)` for this page: snapshotted on open (and refreshed on spare
/// adoption), updated by picks made on this page or the app's seed, never overwritten mid-compose
/// by another tab.
export function useNewChatMode(bucket: NewChatModeBucket, harness: string | undefined): string | undefined {
  const modeFor = useNewChatModes();
  return modeFor(bucket, harness);
}

function writeStoredModes(next: Stored): void {
  try {
    const store = globalThis.localStorage;
    const raw = JSON.stringify(next);
    if (store && store.getItem(STORAGE_KEY) !== raw) store.setItem(STORAGE_KEY, raw);
    cachedParse = { raw, stored: normalizeStored(next as Record<string, unknown>) };
    fallback = undefined;
  } catch {
    fallback = next;
  }
}
