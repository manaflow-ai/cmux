import { createContext } from "react";
import type { IncomingMessage } from "./incomingMessage";
import type { InboxThread } from "./inboxNotice";
import { senderName } from "./senderIdentity";

/// How the hover lays its messages out. `threads`, the default: each sender once, newest first,
/// with its count and its newest message whole. `digest`: the newest message whole, then the other
/// senders' names with their counts. `messages`: each message's sender, then two lines of it, five
/// at most. `lines`: one line each, "sender  first line". `names`: the senders only, each once,
/// with their marks (the list it was, without the noise).
export type GroupHoverLook = "threads" | "digest" | "messages" | "lines" | "names";
export const GroupHoverLookContext = createContext<GroupHoverLook>("threads");

/// A sender's short name: the part after its machine ("gcp-agent-lane-1/ux-owner" reads "ux-owner").
export function shortSender(name: string): string {
  const full = senderName(name);
  const slash = full.lastIndexOf("/");
  if (slash < 0) return full.trim() || full;
  return full.slice(slash + 1).trim() || full;
}

/// What a group's hover lists: its messages, newest first, and how many messages the group holds in
/// all, so "+N more" counts the true rest (a thread that held only its preview is one line for its
/// whole count). `counts[i]`, when given, is how many messages `messages[i]` stands for (one when
/// not given), so the digest counts each sender's true share.
export type GroupHoverList = { messages: readonly IncomingMessage[]; total: number; counts?: readonly number[] };

/// A group's hover from its members, oldest first; `counts[i]` is how many messages member i stands
/// for (a preview-only inbox delivery stands for its thread's count), one when not given; `ats[i]`
/// is member i's row time. Newest first by when each message came (its own `at`, an inbox
/// message's, else its row's), never by the members' order alone: an inbox notice lists its
/// threads in its own order. A tie, or a member with no time, keeps the later member first.
function extractList(entries: readonly { message: IncomingMessage; count: number }[], total: number): GroupHoverList {
  const messages: IncomingMessage[] = [];
  const counts: number[] = [];
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    messages.push(entry.message);
    counts.push(entry.count);
  }
  return { messages, total, counts };
}

export function hoverMessages(
  messages: readonly (IncomingMessage | undefined)[],
  counts: readonly (number | undefined)[] = [],
  ats: readonly (number | undefined)[] = [],
): GroupHoverList {
  const listed: { message: IncomingMessage; at?: number; order: number; count: number }[] = [];
  let total = 0;
  for (let index = 0; index < messages.length; index += 1) {
    const message = messages[index];
    if (!message) continue;
    const at = message.at ?? ats[index];
    const count = Math.max(1, counts[index] ?? 1);
    const entry: { message: IncomingMessage; at?: number; order: number; count: number } = {
      message,
      order: index,
      count,
    };
    if (at !== undefined) entry.at = at;
    listed.push(entry);
    total += count;
  }
  if (listed.length > 1) {
    listed.sort((a, b) =>
      a.at !== undefined && b.at !== undefined ? b.at - a.at || b.order - a.order : b.order - a.order,
    );
  }
  return extractList(listed, total);
}

/// An inbox notice's hover: every message of every thread, newest first by when acpmux recorded it
/// (`at`), then the untimed ones by the notice's order, the later first; a thread that held only its preview is one line that counts
/// the thread's whole count (Leo, 2026-11-07, on a "Received 7 messages" hover that listed one).
export function inboxHover(threads: readonly InboxThread[]): GroupHoverList {
  const entries: { message: IncomingMessage; at?: number; order: number; count: number }[] = [];
  let total = 0;
  for (let t = 0; t < threads.length; t += 1) {
    const thread = threads[t]!;
    const newest = thread.messages?.at(-1)?.from || thread.from.at(-1) || "";
    const session = thread.fromSession ?? thread.sender?.session;
    if (thread.messages?.length) {
      for (let m = 0; m < thread.messages.length; m += 1) {
        const message = thread.messages[m]!;
        const name = message.from || newest;
        const incoming: IncomingMessage = { name, raw: "", text: message.text };
        // The thread's session and family are its newest sender's: another sender's are its own.
        const resolvedSession = message.sender?.session || (name === newest ? session : undefined);
        if (resolvedSession) incoming.sessionId = resolvedSession;
        const resolvedHarness = message.harness || (name === newest ? thread.fromHarness : undefined);
        if (resolvedHarness) incoming.harness = resolvedHarness;
        if (message.unverified) incoming.unverified = true;
        const entry: { message: IncomingMessage; at?: number; order: number; count: number } = {
          message: incoming,
          order: entries.length,
          count: 1,
        };
        if (message.at !== undefined) entry.at = message.at;
        entries.push(entry);
      }
      total += Math.max(thread.count, thread.messages.length);
    } else {
      const incoming: IncomingMessage = { name: newest, raw: "", text: thread.preview };
      if (session) incoming.sessionId = session;
      if (thread.fromHarness) incoming.harness = thread.fromHarness;
      if (thread.unverified) incoming.unverified = true;
      const count = Math.max(1, thread.count);
      entries.push({ message: incoming, order: entries.length, count });
      total += count;
    }
  }
  // Newest first: the messages acpmux timed by their time (a tie, the later in the notice first),
  // then those it did not (a thread's preview), the later in the notice first.
  if (entries.length > 1) {
    entries.sort((a, b) => {
      if (a.at !== undefined && b.at !== undefined) return b.at - a.at || b.order - a.order;
      if (a.at !== undefined) return -1;
      if (b.at !== undefined) return 1;
      return b.order - a.order;
    });
  }
  return extractList(entries, total);
}

/// The digest's other senders: each once, newest first, with how many messages they sent; the
/// newest sender's earlier messages count under their own name.
export function hoverSenders(list: GroupHoverList): { message: IncomingMessage; count: number; unverified: boolean }[] {
  const newest = list.messages[0];
  if (!newest) return [];
  const senders: { message: IncomingMessage; count: number; unverified: boolean }[] = [];
  const index = new Map<string, number>();
  const add = (message: IncomingMessage, count: number) => {
    const key = senderName(message.name);
    const at = index.get(key);
    if (at === undefined) {
      index.set(key, senders.length);
      senders.push({ message, count, unverified: message.unverified === true });
      return;
    }
    const sender = senders[at]!;
    sender.count += count;
    if (message.unverified === true) sender.unverified = true;
  };
  // A newest line that stands for several (a thread that held only its preview): the rest are that
  // sender's earlier messages.
  const newestRest = Math.max(1, list.counts?.[0] ?? 1) - 1;
  if (newestRest > 0) add(newest, newestRest);
  for (let i = 1; i < list.messages.length; i += 1) {
    add(list.messages[i]!, Math.max(1, list.counts?.[i] ?? 1));
  }
  return senders;
}

/// The threads look's senders: each once, newest first (by its newest message), with its newest
/// message and how many messages it sent in all.
export function hoverThreads(list: GroupHoverList): { message: IncomingMessage; count: number; unverified: boolean }[] {
  const threads: { message: IncomingMessage; count: number; unverified: boolean }[] = [];
  const index = new Map<string, number>();
  for (let at = 0; at < list.messages.length; at += 1) {
    const message = list.messages[at]!;
    const count = Math.max(1, list.counts?.[at] ?? 1);
    const key = senderName(message.name);
    const seen = index.get(key);
    if (seen === undefined) {
      index.set(key, threads.length);
      threads.push({ message, count, unverified: message.unverified === true });
      continue;
    }
    const thread = threads[seen]!;
    thread.count += count;
    if (message.unverified === true) thread.unverified = true;
  }
  return threads;
}
