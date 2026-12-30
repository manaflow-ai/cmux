// A message surge the chat's inbox holds (cmuxterm-hq RFD 0018, per-host-dedup handbook page): when
// other agents write faster than the chat should take turns, acpmux stores their messages in the
// chat's inbox and wakes the agent only for the ones that need it. Session Info draws that as one row
// of Background tasks (session-info/agentSide.ts), never a row per held message (Leo, 2026-11-20: "when it gets
// to states like this all of you need to be able to temporarily let the messages go to some inbox
// that you later categorize/read maybe with a cheaper model to filter things").
//
// The wire (acpmux's receiver, forum-surge-inbox): a persisted mux `inbox` event with
// `msg.surgeHeld === true` and `msg.surge = {held, needYou}`, a cumulative snapshot, and later
// `inbox_triaged` events with a new `msg.surge`. The newest snapshot by seq is the row; a page of
// older events read later never moves it back. `_acpmux/inbox_threads` lists the threads, and may
// carry the same `surge` snapshot.
import type { InboxNotice, InboxThread, SenderRef } from "./inboxNotice";
import { foldFind } from "./chatFind";

/// The chat's held surge, as its newest snapshot said.
export type SurgeHold = {
  /// Messages held in the inbox without a turn.
  held: number;
  /// Of them, the ones that need the person or the agent (blocks and questions).
  needYou: number;
  /// The event's seq (0 for a listing's snapshot, which any event replaces).
  seq: number;
  /// When the snapshot was taken (Unix ms), when known.
  at?: number;
};

const count = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? Math.floor(value) : undefined;

/// A `surge` object's counts, or undefined when it names none.
export function surgeCounts(value: unknown): { held: number; needYou: number } | undefined {
  if (!value || typeof value !== "object") return undefined;
  const record = value as Record<string, unknown>;
  const held = count(record.held);
  const needYou = count(record.needYou);
  if (held === undefined && needYou === undefined) return undefined;
  return { held: held ?? 0, needYou: needYou ?? 0 };
}

const EMPTY_RECORD: Record<string, unknown> = {};

/// The snapshot a mux event carries: a held `inbox` event's or an `inbox_triaged` event's.
export function surgeOfEvent(kind: string, msg: unknown, seq: number, at?: number): SurgeHold | undefined {
  if (kind !== "inbox" && kind !== "inbox_triaged") return undefined;
  const record = (msg ?? EMPTY_RECORD) as Record<string, unknown>;
  if (kind === "inbox" && record.surgeHeld !== true) return undefined;
  const counts = surgeCounts(record.surge);
  if (!counts) return undefined;
  const hold: SurgeHold = { held: counts.held, needYou: counts.needYou, seq };
  if (at !== undefined) hold.at = at;
  return hold;
}

/// The newer of two snapshots: by seq, a tie to the later one heard.
export function newerSurge(current: SurgeHold | undefined, next: SurgeHold | undefined): SurgeHold | undefined {
  if (!next) return current;
  if (!current || next.seq >= current.seq) return next;
  return current;
}

/// Whether the row draws: something is held or needs the person.
export const surgeShows = (surge: SurgeHold | undefined): surge is SurgeHold =>
  Boolean(surge && (surge.held > 0 || surge.needYou > 0));

/// One thread of `_acpmux/inbox_threads` (hub/inbox.rs `inbox_threads`).
type ListedThread = {
  threadId?: unknown;
  label?: unknown;
  from?: unknown;
  count?: unknown;
  unread?: unknown;
  newestAt?: unknown;
  newestPreview?: unknown;
  class?: unknown;
  sender?: unknown;
  surgeHeld?: unknown;
  held?: unknown;
  /// The daemon's rule for "need you" (surge_triage.rs `needs_person`): a permission, or a
  /// question to the person.
  needYou?: unknown;
};

/// A listed thread as the received-messages card (InboxNoticeCard.tsx) draws one, with when its
/// newest message came for the order.
export type HeldThread = InboxThread & { newestAt: number };

const text = (value: unknown): string => (typeof value === "string" ? value : "");

const senderOf = (value: unknown): SenderRef | undefined => {
  if (!value || typeof value !== "object") return undefined;
  const record = value as Record<string, unknown>;
  const session = text(record.session);
  const label = text(record.label);
  if (!session && !label) return undefined;
  const ref: SenderRef = {};
  if (session) ref.session = session;
  if (label) ref.label = label;
  return ref;
};

/// The listing's reply as the threads the panel lists: a listing that marks held threads
/// (`surgeHeld` or `held` on a thread) lists only those; one that marks none lists every thread.
/// The ones that need the person first, then the newest.
const WS_SPLIT_RE = /\s+/;

type CachedThreadHay = {
  label: string;
  preview: string;
  senderLabel: string;
  from: readonly string[];
  fromSnapshot: readonly string[];
  hay: string;
};

const threadHayCache = new WeakMap<HeldThread, CachedThreadHay>();

function sameStrings(a: readonly string[], b: readonly string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) if (a[i] !== b[i]) return false;
  return true;
}

function threadHaystack(thread: HeldThread): string {
  const senderLabel = thread.sender?.label ?? "";
  const cached = threadHayCache.get(thread);
  if (
    cached &&
    cached.label === thread.label &&
    cached.preview === thread.preview &&
    cached.senderLabel === senderLabel &&
    cached.from === thread.from &&
    sameStrings(cached.fromSnapshot, thread.from)
  ) {
    return cached.hay;
  }
  let joined = thread.label;
  for (let i = 0; i < thread.from.length; i += 1) joined += `\n${thread.from[i]!}`;
  joined += `\n${senderLabel}\n${thread.preview}`;
  const hay = foldFind(joined);
  threadHayCache.set(thread, {
    label: thread.label,
    preview: thread.preview,
    senderLabel,
    from: thread.from,
    fromSnapshot: thread.from.slice(),
    hay,
  });
  return hay;
}

export function heldThreads(reply: unknown): HeldThread[] {
  const listed = (reply as { threads?: unknown } | null)?.threads;
  if (!Array.isArray(listed) || listed.length === 0) return [];
  let marks = false;
  for (let i = 0; i < listed.length; i += 1) {
    const entry = listed[i];
    if (entry && typeof entry === "object") {
      const row = entry as ListedThread;
      if (row.surgeHeld === true || row.held === true) {
        marks = true;
        break;
      }
    }
  }
  const threads: HeldThread[] = [];
  for (let i = 0; i < listed.length; i += 1) {
    const entry = listed[i];
    if (!entry || typeof entry !== "object") continue;
    const row = entry as ListedThread;
    if (marks && row.surgeHeld !== true && row.held !== true) continue;
    const threadId = text(row.threadId);
    if (!threadId) continue;
    const from: string[] = [];
    if (Array.isArray(row.from)) {
      for (let j = 0; j < row.from.length; j += 1) {
        const senderName = row.from[j];
        if (typeof senderName === "string" && senderName !== "") from.push(senderName);
      }
    }
    const sender = senderOf(row.sender);
    const heldThread: HeldThread = {
      threadId,
      label: text(row.label),
      from,
      count: count(row.count) || 1,
      preview: text(row.newestPreview),
      // The bar's "need you" count and its filter are one rule, the daemon's; an older daemon
      // sends no `needYou`, so its urgent class stands in.
      blocker: typeof row.needYou === "boolean" ? row.needYou : row.class === "blocker",
      promptIds: [],
      newestAt: count(row.newestAt) ?? 0,
    };
    if (sender) {
      heldThread.sender = sender;
      if (sender.session) heldThread.fromSession = sender.session;
    }
    threads.push(heldThread);
  }
  if (threads.length > 1) {
    threads.sort((a, b) => Number(b.blocker) - Number(a.blocker) || b.newestAt - a.newestAt);
  }
  return threads;
}

/// The threads a search keeps: every word of it in the thread's label, senders or newest preview
/// (case and accents folded as Find folds them). An empty search keeps them all.
export function searchThreads(threads: readonly HeldThread[], query: string): HeldThread[] {
  const folded = foldFind(query).trim();
  if (!folded) return threads.slice();
  const words = folded.split(WS_SPLIT_RE);
  const out: HeldThread[] = [];
  if (words.length === 1) {
    const word = words[0]!;
    for (let i = 0; i < threads.length; i += 1) {
      const thread = threads[i]!;
      if (threadHaystack(thread).includes(word)) out.push(thread);
    }
    return out;
  }
  for (let i = 0; i < threads.length; i += 1) {
    const thread = threads[i]!;
    const hay = threadHaystack(thread);
    let matched = true;
    for (let j = 0; j < words.length; j += 1) {
      if (!hay.includes(words[j]!)) {
        matched = false;
        break;
      }
    }
    if (matched) out.push(thread);
  }
  return out;
}

/// The threads drawn, as one notice for the received-messages card.
export function heldNotice(threads: readonly HeldThread[], shown: number): InboxNotice {
  return { threads: threads.slice(0, Math.max(0, shown)) };
}
