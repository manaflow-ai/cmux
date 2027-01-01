// Saved marks on prompts, from the thread minimap's bookmark button. acpmux keeps them with the
// session (`_acpmux/bookmark_get`, `_acpmux/bookmark_set`), so a mark survives a reload, a restart
// and a move, and every pane on the chat shows it. A mark is the seq of the prompt's `user_message`
// record, which is also its row id (`user-<seq>`, direct.ts). The pane keeps a copy per session:
// loaded once from acpmux, changed at once on a toggle (taken back when acpmux refuses it), and
// replaced by acpmux's answer and by the `bookmarks` record another pane's change logs.
import { useCallback, useEffect, useSyncExternalStore } from "react";

/// The mux record acpmux logs when a session's marks change; the pane attaches with it (attachParams.ts).
export { BOOKMARKS_KIND } from "../attachParams";
/// The key of the marks this pane kept in localStorage before acpmux kept them.
export const STORAGE_KEY = "cmux.agentPane.threadBookmarks.v1";

/// How the store reaches acpmux: the pane's client (App.tsx), absent in a page without one.
export type BookmarkTransport = {
  get(sessionId: string): Promise<unknown>;
  set(sessionId: string, seq: number, bookmarked: boolean): Promise<unknown>;
};

const NONE: ReadonlySet<number> = new Set();
const EMPTY_SEQS: number[] = [];
let transport: BookmarkTransport | undefined;
/// Bumped with each transport, so a minimap mounted before the pane connected reads its marks then.
let version = 0;
let marks = new Map<string, ReadonlySet<number>>();
/// Sessions read (or being read) from acpmux under the current transport.
let loaded = new Set<string>();
/// Toggles acpmux has not answered yet, by session: an older answer or record leaves them shown.
const pending = new Map<string, Map<number, boolean>>();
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
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
};

/// The seqs in a reply or record, or undefined when it holds no list.
function seqs(value: unknown): number[] | undefined {
  const list =
    value && typeof value === "object" && "bookmarks" in value ? (value as { bookmarks: unknown }).bookmarks : value;
  if (!Array.isArray(list)) return undefined;
  const out: number[] = [];
  for (let i = 0; i < list.length; i += 1) {
    const seq = list[i];
    if (typeof seq === "number" && Number.isSafeInteger(seq) && seq > 0) out.push(seq);
  }
  return out;
}

/// The marks acpmux holds for `sessionId`, with this pane's unanswered toggles over them.
function settle(sessionId: string, list: number[]): void {
  const waiting = pending.get(sessionId);
  const hasWaiting = waiting !== undefined && waiting.size > 0;
  let next: ReadonlySet<number>;
  if (list.length === 0 && !hasWaiting) {
    next = NONE;
  } else {
    const built = new Set(list);
    if (hasWaiting) {
      for (const [seq, on] of waiting) {
        if (on) built.add(seq);
        else built.delete(seq);
      }
    }
    next = built;
  }
  // The same marks as shown (a chat's first read finding none, most often): the set stays, so no
  // rail or pin renders again for it, a chat switch's frame included.
  const was = marks.get(sessionId) ?? NONE;
  if (was.size === next.size) {
    let same = true;
    for (const seq of next) {
      if (!was.has(seq)) {
        same = false;
        break;
      }
    }
    if (same) return;
  }
  marks = new Map(marks).set(sessionId, next);
  emit();
}

/// The pane's acpmux connection, or none; a new one reads every session's marks again.
export function setBookmarkTransport(next: BookmarkTransport | undefined): void {
  transport = next;
  version += 1;
  // The marks shown stay until each session's read on the new connection answers (no dots leaving
  // and coming back on a reconnect); only the reads are asked again.
  loaded = new Set();
  pending.clear();
  emit();
}

/// A `bookmarks` record from acpmux: another pane (or this one) changed the session's marks.
export function bookmarksHeard(sessionId: string | undefined, list: unknown): void {
  const heard = seqs(list);
  if (sessionId && heard) settle(sessionId, heard);
}

/// Reads the session's marks from acpmux, once per transport, and brings over the marks this pane
/// kept in localStorage for it before (keys `<session>#user-<seq>#<hash>`). A key is forgotten
/// only once acpmux holds its mark; one it refused waits for the next attach.
function load(sessionId: string): void {
  const via = transport;
  if (!via || loaded.has(sessionId)) return;
  loaded.add(sessionId);
  via.get(sessionId).then(
    async (reply) => {
      if (via !== transport) return;
      const held = seqs(reply) ?? EMPTY_SEQS;
      settle(sessionId, held);
      const migrated = localMarks(sessionId);
      if (migrated.length === 0) return;
      const heldSet = held.length > 1 ? new Set(held) : undefined;
      const heldOnly = held.length === 1 ? held[0] : undefined;
      for (let i = 0; i < migrated.length; i += 1) {
        const { key, seq } = migrated[i]!;
        if (seq === undefined || (heldSet ? heldSet.has(seq) : seq === heldOnly)) forgetLocalMark(key);
        else toggleWith(via, sessionId, seq, true, () => forgetLocalMark(key));
      }
    },
    () => {
      // Unreachable or an older acpmux: no marks (the ones kept from the connection before go too),
      // and the next transport asks again.
      if (via !== transport) return;
      loaded.delete(sessionId);
      if (marks.has(sessionId)) {
        marks = new Map(marks);
        marks.delete(sessionId);
        emit();
      }
    },
  );
}

/// `kept` runs once acpmux has taken the change.
function toggleWith(via: BookmarkTransport, sessionId: string, seq: number, on: boolean, kept?: () => void): void {
  const waiting = pending.get(sessionId) ?? new Map<number, boolean>();
  pending.set(sessionId, waiting.set(seq, on));
  const before = marks.get(sessionId) ?? NONE;
  const shown = new Set(before);
  if (on) shown.add(seq);
  else shown.delete(seq);
  marks = new Map(marks).set(sessionId, shown);
  emit();
  const done = () => {
    if (pending.get(sessionId)?.get(seq) === on) pending.get(sessionId)?.delete(seq);
  };
  via.set(sessionId, seq, on).then(
    (reply) => {
      kept?.();
      if (via !== transport) return;
      done();
      const held = seqs(reply);
      if (held) settle(sessionId, held);
    },
    () => {
      if (via !== transport) return;
      // Refused (or unreachable): the mark goes back to what it was, unless a later toggle moved it.
      const later = pending.get(sessionId)?.get(seq) !== on;
      done();
      if (later) return;
      const back = new Set(marks.get(sessionId) ?? NONE);
      if (before.has(seq)) back.add(seq);
      else back.delete(seq);
      marks = new Map(marks).set(sessionId, back);
      emit();
    },
  );
}

const PROMPT_SEQ_RE = /^user-(\d+)$/;
const MARK_SEQ_RE = /^(?:user-(\d+)(?::inbox:.+)?|summary-(\d+))$/;

/// The seq of a prompt row (`user-<seq>`), or undefined for a row acpmux has not logged yet.
export function promptSeq(rowId: string): number | undefined {
  const match = PROMPT_SEQ_RE.exec(rowId);
  const seq = match ? Number(match[1]) : NaN;
  return Number.isSafeInteger(seq) && seq > 0 ? seq : undefined;
}

/// The seq a row's pin is kept under: a prompt's (`user-<seq>`) or an answer's, its turn's
/// `turn_result` record (`summary-<seq>`); undefined for a row acpmux has not logged. A message
/// another chat sent through acpmux's inbox draws as its delivery (`user-<seq>:inbox:<thread>:<n>`,
/// conversation/laneNoticeBatches.ts `inboxChildren`): it is marked under its notice prompt's seq,
/// so its rail tick and row carry a bookmark like every other prompt (Leo, 2026-11-03: "it's also
/// sometimes a bit weird how there's no bookmarks available").
export function markSeq(rowId: string): number | undefined {
  const match = MARK_SEQ_RE.exec(rowId);
  const seq = match ? Number(match[1] ?? match[2]) : NaN;
  return Number.isSafeInteger(seq) && seq > 0 ? seq : undefined;
}

/// The session's marks and their toggle; the caller re-renders when they change.
export function useBookmarks(
  given: string | undefined,
  readOnly = false,
): {
  marks: ReadonlySet<number>;
  toggle: (seq: number) => void;
} {
  // Read only (a guest), no session: nothing is loaded from acpmux, migrated or set.
  const sessionId = readOnly ? undefined : given;
  const connected = useSyncExternalStore(subscribe, currentVersion, currentVersion);
  useEffect(() => {
    if (sessionId) load(sessionId);
  }, [sessionId, connected]);
  const snapshot = useCallback(() => (sessionId ? (marks.get(sessionId) ?? NONE) : NONE), [sessionId]);
  const shown = useSyncExternalStore(subscribe, snapshot, snapshot);
  const toggle = useCallback(
    (seq: number) => {
      if (sessionId && transport) toggleWith(transport, sessionId, seq, !shown.has(seq));
    },
    [sessionId, shown],
  );
  return { marks: shown, toggle };
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

const currentVersion = () => version;

/// The marks this pane kept for `sessionId` in localStorage: each key and its seq (none if unreadable).
function localMarks(sessionId: string): { key: string; seq: number | undefined }[] {
  const prefix = `${sessionId}#user-`;
  const all = readLocalMarks();
  const out: { key: string; seq: number | undefined }[] = [];
  const start = sessionId.length + 1;
  for (let i = 0; i < all.length; i += 1) {
    const key = all[i]!;
    if (!key.startsWith(prefix)) continue;
    const hash = key.indexOf("#", start);
    const rowId = hash >= 0 ? key.slice(start, hash) : key.slice(start);
    out.push({ key, seq: promptSeq(rowId) });
  }
  return out;
}

const EMPTY_LOCAL_MARKS: readonly string[] = [];
let cachedLocalMarks: { raw: string | null; list: readonly string[] } | undefined;

function forgetLocalMark(key: string): void {
  try {
    const existing = readLocalMarks();
    let found = false;
    for (let i = 0; i < existing.length; i += 1) {
      if (existing[i] === key) {
        found = true;
        break;
      }
    }
    if (!found) return;
    const rest: string[] = [];
    for (let i = 0; i < existing.length; i += 1) {
      const kept = existing[i]!;
      if (kept !== key) rest.push(kept);
    }
    const storage = globalThis.localStorage;
    if (!storage) return;
    if (rest.length) {
      const serialized = JSON.stringify(rest);
      storage.setItem(STORAGE_KEY, serialized);
      cachedLocalMarks = { raw: serialized, list: rest };
    } else {
      storage.removeItem(STORAGE_KEY);
      cachedLocalMarks = { raw: null, list: EMPTY_LOCAL_MARKS };
    }
  } catch {
    // Storage blocked: the key stays, and acpmux already holds its mark.
  }
}

function readLocalMarks(): readonly string[] {
  try {
    const raw = globalThis.localStorage?.getItem(STORAGE_KEY) ?? null;
    if (cachedLocalMarks && cachedLocalMarks.raw === raw) return cachedLocalMarks.list;
    if (raw === null) {
      cachedLocalMarks = { raw: null, list: EMPTY_LOCAL_MARKS };
      return EMPTY_LOCAL_MARKS;
    }
    let list: readonly string[] = EMPTY_LOCAL_MARKS;
    try {
      const parsed: unknown = JSON.parse(raw);
      if (Array.isArray(parsed) && parsed.length > 0) {
        const clean: string[] = [];
        for (let i = 0; i < parsed.length; i += 1) {
          const item = parsed[i];
          if (typeof item === "string") clean.push(item);
        }
        list = clean.length > 0 ? clean : EMPTY_LOCAL_MARKS;
      }
    } catch {
      list = EMPTY_LOCAL_MARKS;
    }
    cachedLocalMarks = { raw, list };
    return list;
  } catch {
    return EMPTY_LOCAL_MARKS;
  }
}
