// What a New Tab page already knew, for the next page that mounts (Leo 2026-10-18: closing or
// opening a workspace re-mounted its page, which read every settled value again and jittered). Every
// agent page shares one website data store (AgentPaneView.sharedDataStore), so this origin's
// localStorage is the app run's: a page that mounts draws the last All chats first page on its
// first frame (the machine chip's name comes with the page's context, #22211). The chat index's
// pushes (`deviceChats`) stay the only reason to read the first page again; a blocked store only
// leaves the page to read as before.
import type { AllChatsDesign, AllChatsRow } from "./allChatsListModel";
import { devicePushCount } from "./deviceChats";

const CHATS_KEY = "cmux.acpmux.newTab.chats";

/// The All chats list's first page (no query) as a page last read it.
export type SettledChats = { rows: AllChatsRow[]; nextCursor?: string; ready: boolean; design?: AllChatsDesign };

/// The `deviceChats` push count the stored first page answers, in this page; pushes past it are
/// changes no read here has taken in yet.
let reflected = 0;
/// This page read the first page itself (`rememberChats`).
let readHere = false;

function storage(): Storage | undefined {
  try {
    return globalThis.localStorage;
  } catch {
    return undefined;
  }
}

const chatsCache = new WeakMap<object, { raw: string; value: SettledChats | undefined }>();

function cloneJsonValue(value: unknown): unknown {
  if (!value || typeof value !== "object") return value;
  if (Array.isArray(value)) {
    const out: unknown[] = [];
    for (let i = 0; i < value.length; i += 1) out.push(cloneJsonValue(value[i]));
    return out;
  }
  const source = value as Record<string, unknown>;
  const copy: Record<string, unknown> = {};
  for (const k in source) {
    if (!Object.prototype.hasOwnProperty.call(source, k) || k === "__proto__") continue;
    const v = source[k];
    if (v !== undefined) copy[k] = cloneJsonValue(v);
  }
  return copy;
}

function cloneSettledChats(entry: SettledChats): SettledChats {
  return cloneJsonValue(entry) as SettledChats;
}

function validSettledChats(value: unknown): SettledChats | undefined {
  const candidate = value as SettledChats | null | undefined;
  return candidate && Array.isArray(candidate.rows) && candidate.rows.length > 0 ? candidate : undefined;
}

export function settledChats(): SettledChats | undefined {
  try {
    const store = storage();
    const raw = store?.getItem(CHATS_KEY);
    if (!store || !raw) return undefined;
    const cached = chatsCache.get(store);
    if (cached && cached.raw === raw) return cached.value ? cloneSettledChats(cached.value) : undefined;
    const parsed = validSettledChats(JSON.parse(raw));
    chatsCache.set(store, { raw, value: parsed });
    return parsed ? cloneSettledChats(parsed) : undefined;
  } catch {
    return undefined;
  }
}

/// Keeps a first page read when the push count was `atPush` (taken as the read went out, so a push
/// during the read still counts as unread).
export function rememberChats(value: SettledChats, atPush: number): void {
  reflected = Math.max(reflected, atPush);
  readHere = true;
  try {
    const store = storage();
    if (!store) return;
    const raw = JSON.stringify(value);
    const prevRaw = store.getItem(CHATS_KEY);
    if (prevRaw !== raw) store.setItem(CHATS_KEY, raw);
    const cached = chatsCache.get(store);
    if (prevRaw === raw && cached && cached.raw === raw) return;
    const valid = validSettledChats(value);
    chatsCache.set(store, { raw, value: valid ? cloneSettledChats(valid) : undefined });
  } catch {
    // Storage unavailable: the next page reads its first page as before.
  }
}

/// True when this page has not read the first page yet (the stored one is another page's, maybe
/// from long ago), or the chat index pushed a change since the stored first page was read in this
/// page. A list mounted again in the same page draws its rows and reads nothing.
export function chatsChangedSinceSettled(): boolean {
  return !readHere || devicePushCount() > reflected;
}

/// A new page's start (tests): nothing read in it yet. `keepStore` keeps what other pages stored.
export function resetSettledChatsForTests(options: { keepStore?: boolean } = {}): void {
  reflected = devicePushCount();
  readHere = false;
  if (options.keepStore) return;
  try {
    storage()?.removeItem(CHATS_KEY);
  } catch {
    // A blocked store holds nothing.
  }
}
