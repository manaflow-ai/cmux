// The permission mode (Auto, Bypass permissions, Ask, ...) the person last picked, kept in two
// buckets like the agent and model are (cloudLastPick.ts beside lastPick.ts): one for Cloud and
// Auto, one for This Mac (cmux#57157; Austin, 2026-11-28: "the composer settings for cloud+autocloud
// must persist from previous cloud+autocloud and the same thing for this mac ... two categories two
// states"). Each bucket keeps one mode per agent, since mode ids are an agent's own.
//
// A new chat in a bucket starts in that bucket's last pick for its agent: a new workspace, a new tab,
// either split, the palette or the CLI, all of which open a page (often a warm spare one that loaded
// before the pick). So the pick lives in this origin's localStorage, which every agent page shares, and
// a page already open hears a pick made on another one (the `storage` event) as well as its own.
// That storage ends with the launch (agent pages run in an in-memory profile), so each pick also goes
// to the app (`newTab.remember` `newChatMode`, AgentPaneLastPicks `newChatModes`), whose copy seeds
// the page again after a relaunch or an update (`seedNewChatModes`).
import { useSyncExternalStore } from "react";

import { postNative } from "./native";

export type NewChatModeBucket = "cloud" | "local";

type Stored = Partial<Record<NewChatModeBucket, Record<string, string>>>;

const STORAGE_KEY = "cmux.agentPane.newChatMode.v1";
/// The agents kept per bucket; the oldest pick goes first.
const MAX_AGENTS = 32;

const listeners = new Set<() => void>();
/// This page's copy, for a store that refuses writes (a full or blocked one): the pick still holds here.
let fallback: Stored | undefined;

function bucketOf(value: unknown): Record<string, string> | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const entries = Object.entries(value as Record<string, unknown>).filter(
    (entry): entry is [string, string] =>
      entry[0] !== "" &&
      entry[0].length <= 128 &&
      typeof entry[1] === "string" &&
      entry[1] !== "" &&
      entry[1].length <= 128,
  );
  return entries.length ? Object.fromEntries(entries) : undefined;
}

function readRaw(): string | null {
  try {
    return globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
  } catch {
    return null;
  }
}

function parse(raw: string | null): Stored {
  if (fallback) return fallback;
  if (raw === null) return {};
  try {
    const value = JSON.parse(raw) as Record<string, unknown> | null;
    const cloud = bucketOf(value?.cloud);
    const local = bucketOf(value?.local);
    return { ...(cloud ? { cloud } : {}), ...(local ? { local } : {}) };
  } catch {
    // A value written by hand or by another build: as if nothing was picked.
    return {};
  }
}

function emit(): void {
  for (const listener of listeners) listener();
}

/// The mode last picked in `bucket` for `harness`, if any.
export function newChatModeFor(bucket: NewChatModeBucket, harness: string | undefined): string | undefined {
  if (!harness) return undefined;
  return parse(readRaw())[bucket]?.[harness];
}

/// Tells the app about a pick (or a forget), so it outlives the page's storage.
function postToApp(bucket: NewChatModeBucket, harness: string, mode: string, forget = false): void {
  const params = { newChatMode: { bucket, harness, mode, ...(forget ? { forget: true } : {}) } };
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
  if (kept[harness] === modeId) return;
  delete kept[harness];
  kept[harness] = modeId;
  const names = Object.keys(kept);
  for (const name of names.slice(0, Math.max(0, names.length - MAX_AGENTS))) delete kept[name];
  const next: Stored = { ...stored, [bucket]: kept };
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, JSON.stringify(next));
    fallback = undefined;
  } catch {
    fallback = next;
  }
  emit();
}

/// Drops `bucket`'s pick for `harness` (a start the agent refused it for), so new chats stop asking for it.
export function forgetNewChatMode(bucket: NewChatModeBucket, harness: string | undefined, modeId: string): void {
  if (!harness) return;
  postToApp(bucket, harness, modeId, true);
  const stored = parse(readRaw());
  if (stored[bucket]?.[harness] !== modeId) return;
  const kept = { ...stored[bucket] };
  delete kept[harness];
  const next: Stored = { ...stored, [bucket]: kept };
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, JSON.stringify(next));
    fallback = undefined;
  } catch {
    fallback = next;
  }
  emit();
}

/// The app's copy (`lastPicks.newChatModes` in the New Tab context, `newChatModes` in a chat page's
/// `newTab.cloudPick` reply) seeds this page: a pick this launch's pages made wins for its agent.
export function seedNewChatModes(value: unknown): void {
  if (!value || typeof value !== "object" || Array.isArray(value)) return;
  const app = value as Record<string, unknown>;
  const stored = parse(readRaw());
  const next: Stored = { ...stored };
  let changed = false;
  for (const bucket of ["cloud", "local"] as const) {
    const kept = bucketOf(app[bucket]);
    if (!kept) continue;
    const merged = { ...kept, ...stored[bucket] };
    if (Object.keys(merged).some((harness) => merged[harness] !== stored[bucket]?.[harness])) {
      next[bucket] = merged;
      changed = true;
    }
  }
  if (!changed) return;
  try {
    globalThis.localStorage?.setItem(STORAGE_KEY, JSON.stringify(next));
    fallback = undefined;
  } catch {
    fallback = next;
  }
  emit();
}

/// Tests only: forgets every pick.
export function resetNewChatModesForTests(): void {
  fallback = undefined;
  try {
    globalThis.localStorage?.removeItem(STORAGE_KEY);
  } catch {
    // Nothing kept.
  }
  emit();
}

function onStorage(event: StorageEvent): void {
  // Another page's pick (or the store cleared, a null key).
  if (event.key === STORAGE_KEY || event.key === null) emit();
}

/// Calls `listener` when any page picks (tests, and `useNewChatMode`).
export function subscribeNewChatModes(listener: () => void): () => void {
  if (listeners.size === 0) globalThis.addEventListener?.("storage", onStorage);
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
    if (listeners.size === 0) globalThis.removeEventListener?.("storage", onStorage);
  };
}

/// `newChatModeFor(bucket, harness)`, drawn again when this page or another one picks.
export function useNewChatMode(bucket: NewChatModeBucket, harness: string | undefined): string | undefined {
  return useSyncExternalStore(
    subscribeNewChatModes,
    () => newChatModeFor(bucket, harness),
    () => undefined,
  );
}
