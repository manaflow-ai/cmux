// Stash: the composer's draft put aside with one key (⌃S), the prompt emptied for something else,
// and the draft brought back (⌃S on an empty prompt, or a pick from the Stashed chip's list). Each
// chat holds a short stack, newest first. The stacks live in acpmux (`stash.rs`), not in the page:
// the pane's web views keep no storage past their page, and acpmux's stash outlives a reload, a new
// page and a relaunch. A chat is the composer's key: its session id, or a new chat's own key until
// it has one (`moveStash`). The page keeps each chat's list as acpmux last answered it; a list row's
// chips have no contents, and `readStashed` reads one draft whole. A draft leaves acpmux only once
// the composer holds it again (`dropStashed` after the restore), so nothing is lost in between.
import { useEffect, useState, useSyncExternalStore } from "react";
import { withoutInlineTokens, type ComposerAttachment } from "../attachments";

export type StashedDraft = {
  id: string;
  text: string;
  /// A list row's chips have no contents and its text is only the start; `readStashed`'s are whole.
  attachments: ComposerAttachment[];
  at: number;
};

/// How the page reaches acpmux's stash (direct.ts listStash, pushStash, getStash, dropStash, moveStash).
export type StashTransport = {
  list(chat: string): Promise<unknown>;
  push(chat: string, text: string, attachments: readonly ComposerAttachment[], replaces?: string): Promise<unknown>;
  get(chat: string, id: string): Promise<unknown>;
  drop(chat: string, id: string): Promise<unknown>;
  /// Moves `chat`'s whole stack onto `to`'s in one write (`stash_move`).
  move(chat: string, to: string): Promise<unknown>;
};

const NONE: readonly StashedDraft[] = [];
/// The most drafts one chat holds, as acpmux keeps (`stash.rs` STASH_LIMIT).
export const STASH_LIMIT = 5;
/// Maximum chats retained in `stacks` and `changes` (LRU) so long-lived sessions stay bounded.
export const MAX_STASH_CHATS = 128;
let transport: StashTransport | undefined;
const stacks = new Map<string, readonly StashedDraft[]>();
/// The chats a composer shows, read again when the transport comes.
const wanted = new Set<string>();
const WS_RUN_RE = /\s+/g;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const emit = () => {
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
};
function pruneChatMap<V>(map: Map<string, V>): void {
  if (map.size <= MAX_STASH_CHATS) return;
  for (const key of map.keys()) {
    if (map.size <= MAX_STASH_CHATS) break;
    if (wanted.has(key) || pushes.has(key) || moving.has(key) || reading.has(key)) continue;
    map.delete(key);
  }
}
const setStack = (chat: string, list: readonly StashedDraft[]) => {
  if (list.length) {
    stacks.delete(chat);
    stacks.set(chat, list);
    pruneChatMap(stacks);
  } else stacks.delete(chat);
  emit();
};

/// One draft from acpmux's answer, or undefined when it is not one.
export function draftFrom(value: unknown): StashedDraft | undefined {
  if (!value || typeof value !== "object") return undefined;
  const { id, text, at, attachments } = value as Record<string, unknown>;
  if (typeof id !== "string" || typeof text !== "string" || typeof at !== "number") return undefined;
  const chips: ComposerAttachment[] = [];
  if (Array.isArray(attachments)) {
    for (let i = 0; i < attachments.length; i += 1) {
      const chip = attachments[i];
      if (chip && typeof chip === "object") chips.push(chip as ComposerAttachment);
    }
  }
  return {
    id,
    text,
    at,
    attachments: chips,
  };
}

/// A list answer's drafts (`{drafts: [...]}`), malformed ones left out.
export function draftsFrom(value: unknown): StashedDraft[] {
  const list = value && typeof value === "object" ? (value as { drafts?: unknown }).drafts : undefined;
  if (!Array.isArray(list) || list.length === 0) return [];
  const out: StashedDraft[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const draft = draftFrom(list[i]);
    if (draft) out.push(draft);
  }
  return out;
}

/// Connects the page to acpmux's stash (none: the pane closed). Another connection (a reconnect,
/// another machine's acpmux) starts from no stacks: the old one's drafts are never shown or brought
/// back, and its answers still on their way are dropped. Every shown chat is read again.
export function setStashTransport(next: StashTransport | undefined): void {
  if (next === transport) return;
  transport = next;
  if (stacks.size) {
    stacks.clear();
    emit();
  }
  if (!next) return;
  for (const chat of wanted) void refreshStash(chat).then(() => retryMoves(chat));
}

/// Pushes still out, per chat: a move of that chat's stack waits for them, so a draft stashed just
/// before the chat got its session is moved too, never left behind.
const pushes = new Map<string, Set<Promise<unknown>>>();

/// In-flight `refreshStash` read counts per chat so `changes` tokens are never evicted while a read is pending.
const reading = new Map<string, number>();
/// Strictly monotonic mutation token so an evicted entry can never match a prior read token.
let nextChangeToken = 1;
/// Pushes and drops begun or ended, per chat: a list read while one was out may not hold it.
const changes = new Map<string, number>();
const changed = (chat: string) => {
  const token = nextChangeToken++;
  changes.delete(chat);
  changes.set(chat, token);
  pruneChatMap(changes);
};

/// Tests only: current bounded cache sizes.
export const draftStashCacheSizesForTests = (): { stacks: number; changes: number } => ({
  stacks: stacks.size,
  changes: changes.size,
});

/// Reads `chat`'s stack from acpmux. A failed read keeps what the page had; an answer read while a
/// push or drop was out is dropped and the stack read again, so it never takes back a stash the
/// page already shows. Whether the page now holds what acpmux answered.
export function refreshStash(chat: string): Promise<boolean> {
  const link = transport;
  if (!link) return Promise.resolve(false);
  const at = changes.get(chat);
  reading.set(chat, (reading.get(chat) ?? 0) + 1);
  const release = () => {
    const left = (reading.get(chat) ?? 1) - 1;
    if (left <= 0) reading.delete(chat);
    else reading.set(chat, left);
  };
  return link.list(chat).then(
    (answer) => {
      release();
      if (link !== transport) return false;
      if (at !== changes.get(chat)) return refreshStash(chat);
      setStack(chat, draftsFrom(answer));
      return true;
    },
    () => {
      release();
      return false;
    },
  );
}

/// Puts the draft on top of `chat`'s stack in acpmux, in place of draft `replaces` when given (one
/// write: a full stack lets no other go). Nothing is stashed for an empty draft, nor when acpmux
/// does not take it (no connection, a refusal, a draft too large to answer whole): the composer
/// keeps the draft then. Whether it was stashed.
export async function stashDraft(
  chat: string,
  text: string,
  attachments: readonly ComposerAttachment[],
  replaces?: string,
): Promise<boolean> {
  const link = transport;
  if (!link || (!text.trim() && attachments.length === 0)) return false;
  changed(chat);
  const pushed = link.push(chat, text, attachments, replaces);
  const out = pushes.get(chat) ?? new Set<Promise<unknown>>();
  out.add(pushed);
  pushes.set(chat, out);
  try {
    const answer = await pushed;
    const row = draftFrom((answer as { draft?: unknown } | undefined)?.draft);
    // A connection that changed meanwhile: the composer keeps the draft (the old acpmux has a copy).
    if (!row || link !== transport) return false;
    const existing = stacks.get(chat) ?? NONE;
    const nextStack: StashedDraft[] = [row];
    for (let i = 0; i < existing.length && nextStack.length < STASH_LIMIT; i += 1) {
      const entry = existing[i]!;
      if (entry.id !== row.id && entry.id !== replaces) nextStack.push(entry);
    }
    setStack(chat, nextStack);
    return true;
  } catch {
    return false;
  } finally {
    out.delete(pushed);
    if (!out.size && pushes.get(chat) === out) pushes.delete(chat);
    changed(chat);
  }
}

/// Draft `id` of `chat`, whole (its chips' contents too); it stays stashed until `dropStashed`.
export async function readStashed(chat: string, id: string): Promise<StashedDraft | undefined> {
  const link = transport;
  if (!link) return undefined;
  try {
    const draft = draftFrom(((await link.get(chat, id)) as { draft?: unknown } | undefined)?.draft);
    return link === transport ? draft : undefined;
  } catch {
    return undefined;
  }
}

/// Removes draft `id` from `chat`'s stack, at once in the page. A drop acpmux does not take reads
/// the stack again, so the draft it still keeps shows again. Whether acpmux dropped it.
export async function dropStashed(chat: string, id: string): Promise<boolean> {
  const link = transport;
  if (!link) return false;
  const existing = stacks.get(chat) ?? NONE;
  const remaining: StashedDraft[] = [];
  for (let i = 0; i < existing.length; i += 1) {
    const entry = existing[i]!;
    if (entry.id !== id) remaining.push(entry);
  }
  setStack(chat, remaining);
  changed(chat);
  const dropped = await link.drop(chat, id).then(
    () => true,
    () => false,
  );
  changed(chat);
  if (!dropped) void refreshStash(chat);
  return dropped;
}

/// Moves not yet done, by the chat they go to, each with the drafts it is to bring: tried again
/// when that chat shows or acpmux connects again, so a move that failed leaves no draft where no
/// composer looks. A move is done only once every draft it read from the new chat's stack is
/// accounted for: named in acpmux's answer (`ids`, the drafts it took, those a full stack let go
/// too) or listed on the chat's stack. Another acpmux (another machine), which holds none of them
/// and takes none, leaves it waiting for the one that does.
type PendingMove = { ids: Set<string>; read: boolean };
const moves = new Map<string, Map<string, PendingMove>>();
const moving = new Set<string>();

/// A new chat's stack follows it once it has a session. acpmux moves it in one write under its
/// lock (`stash_move`): no failure midway and no trimming of old chats loses a draft, and a move
/// tried again adds none twice.
export async function moveStash(from: string, to: string): Promise<void> {
  if (from === to) return;
  // A new chat's drafts belong to the session they were first sent to: while that move waits,
  // another chat the tab opens tries it again and never takes them.
  for (const [pinned, waiting] of moves) if (pinned !== to && waiting.has(from)) return moveNow(from, pinned);
  const sources = moves.get(to) ?? new Map<string, PendingMove>();
  if (!sources.has(from)) sources.set(from, { ids: new Set(), read: false });
  moves.set(to, sources);
  await moveNow(from, to);
}

async function moveNow(from: string, to: string): Promise<void> {
  const link = transport;
  if (!link || moving.has(from)) return;
  moving.add(from);
  try {
    // A stash into the new chat still on its way lands first, so the move takes it too.
    await Promise.allSettled(pushes.get(from) ?? []);
    // The drafts this acpmux holds for the new chat now, read on this connection.
    const pending = moves.get(to)?.get(from);
    if (pending && (await refreshStash(from))) {
      pending.read = true;
      for (const entry of stacks.get(from) ?? NONE) pending.ids.add(entry.id);
    }
    // Nothing to bring, now or from an earlier try: done, with no move asked.
    if (pending?.read && !pending.ids.size && !(stacks.get(from) ?? NONE).length) {
      const sources = moves.get(to);
      sources?.delete(from);
      if (!sources?.size) moves.delete(to);
      return;
    }
    changed(from);
    changed(to);
    const answer = await link.move(from, to).catch(() => undefined);
    const raw = (answer as { ids?: unknown } | undefined)?.ids;
    const taken = new Set<string>();
    if (Array.isArray(raw)) {
      for (let i = 0; i < raw.length; i += 1) {
        const item = raw[i];
        if (typeof item === "string") taken.add(item);
      }
    }
    changed(from);
    changed(to);
    await Promise.all([refreshStash(from), refreshStash(to)]);
    const toStack = stacks.get(to) ?? NONE;
    const listed = new Set<string>();
    for (let i = 0; i < toStack.length; i += 1) listed.add(toStack[i]!.id);
    const sources = moves.get(to);
    let allAccounted = false;
    if (link === transport && pending?.read && !(stacks.get(from) ?? NONE).length) {
      allAccounted = true;
      for (const id of pending.ids) {
        if (!taken.has(id) && !listed.has(id)) {
          allAccounted = false;
          break;
        }
      }
    }
    const whole = allAccounted;
    if (whole && sources) {
      sources.delete(from);
      if (!sources.size) moves.delete(to);
    }
  } finally {
    moving.delete(from);
  }
}

export type StashPlace = { sessionId?: string; newChatKey: string };

/// The moves a composer asks as what it shows goes from `before` to `now` (`mounted`: the page
/// just opened or reloaded on `now`). A new chat's drafts follow it only when it gets its session
/// on this page: a page opened on a session, or a switch from one session to another, asks none,
/// since nothing on the page says which chat the tab's leftovers were for (its composer lists them
/// instead, `useDraftStash`'s `leftovers`). The page's own key's drafts follow the tab's key.
export function stashMoves(before: StashPlace, now: StashPlace, mounted: boolean): [string, string][] {
  if (mounted) return [];
  const keyMoved = before.newChatKey !== now.newChatKey;
  if (now.sessionId) {
    if (before.sessionId) return [];
    return [
      [now.newChatKey, now.sessionId],
      ...(keyMoved ? [[before.newChatKey, now.sessionId] as [string, string]] : []),
    ];
  }
  return keyMoved ? [[before.newChatKey, now.newChatKey]] : [];
}

/// The moves into `chat` a failure left unfinished, tried again (as `chat` shows, and as acpmux
/// connects again).
export function retryMoves(chat: string): Promise<void> {
  const sources = moves.get(chat);
  if (!sources || sources.size === 0) return Promise.resolve();
  const tasks: Promise<void>[] = [];
  for (const from of sources.keys()) tasks.push(moveNow(from, chat));
  return Promise.all(tasks).then(() => undefined);
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};

/// `chat`'s stack, newest first, read from acpmux when the chat shows.
export function useStash(chat: string): readonly StashedDraft[] {
  useEffect(() => {
    wanted.add(chat);
    void refreshStash(chat).then(() => retryMoves(chat));
    return () => void wanted.delete(chat);
  }, [chat]);
  return useSyncExternalStore(
    subscribe,
    () => stacks.get(chat) ?? NONE,
    () => NONE,
  );
}

/// The tab this page is (the handshake's `tab`, kept by the app across a relaunch), so a new chat's
/// stack has a key that outlives the page: `new-tab:<tab>`. Before it is known (an older app, the
/// gallery) a composer has a key of its own, and its stack moves to the tab's once it is known.
let paneTab: string | undefined;
/// The tab this page is, once known.
export const stashTab = (): string | undefined => paneTab;
const tabListeners = new Set<() => void>();
let tabListenersSnapshot: (() => void)[] | null = null;
export function setStashTab(tab: string | undefined): void {
  if (tab === paneTab) return;
  paneTab = tab;
  const size = tabListeners.size;
  if (size === 0) return;
  if (size === 1) {
    tabListeners.values().next().value!();
    return;
  }
  let snapshot = tabListenersSnapshot;
  if (snapshot === null) {
    snapshot = [...tabListeners];
    tabListenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (tabListeners.has(listener)) listener();
  }
}
const subscribeTab = (listener: () => void) => {
  tabListeners.add(listener);
  tabListenersSnapshot = null;
  return () => {
    if (tabListeners.delete(listener)) tabListenersSnapshot = null;
  };
};
const ownKey = () => `new-${globalThis.crypto?.randomUUID?.() ?? `${Date.now()}-${Math.random()}`}`;

/// The New Tab page's stack, one for every New Tab: it never moves into a chat.
export const NEW_TAB_STASH = "new-tab-page";

/// The stash key of a composer's new chat (no session yet).
export function useNewChatStash(): string {
  const [own] = useState(ownKey);
  const tab = useSyncExternalStore(
    subscribeTab,
    () => paneTab,
    () => undefined,
  );
  return tab ? `new-tab:${tab}` : own;
}

/// The stack the page holds for `chat` now.
export const stashedNow = (chat: string): readonly StashedDraft[] => stacks.get(chat) ?? NONE;

/// Tests: forget the page's stacks and use `next` as acpmux.
export function resetStashForTests(next?: StashTransport): void {
  paneTab = undefined;
  stacks.clear();
  wanted.clear();
  changes.clear();
  reading.clear();
  moves.clear();
  moving.clear();
  pushes.clear();
  transport = next;
}

/// A stashed draft on one line, for its row in the list.
export function stashPreview(entry: StashedDraft): string {
  return withoutInlineTokens(entry.text).replace(WS_RUN_RE, " ").trim().slice(0, 120);
}
