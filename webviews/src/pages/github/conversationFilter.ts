// The conversation's filters and order: everything, only review threads still open (each review
// keeps just its unresolved comments), or only what the signed-in person wrote; newest first by
// default, so a long review history opens on its latest word.
import type { ConversationEntry } from "./types";

export type ConversationFilter = "all" | "unresolved" | "mine";
export type ConversationOrder = "newest" | "oldest";

const PARSED_AT_CACHE_LIMIT = 512;
const parsedAtCache = new Map<string, number>();

function unresolved(entry: ConversationEntry): ConversationEntry["comments"] {
  const comments = entry.comments;
  const open: ConversationEntry["comments"] = [];
  for (let i = 0; i < comments.length; i += 1) {
    const comment = comments[i]!;
    if (comment.resolved === false) open.push(comment);
  }
  return open;
}

function hasUnresolved(entry: ConversationEntry): boolean {
  for (let i = 0; i < entry.comments.length; i += 1) {
    if (entry.comments[i]!.resolved === false) return true;
  }
  return false;
}

function entryTime(entry: ConversationEntry): number {
  const raw = entry.at;
  const cached = parsedAtCache.get(raw);
  if (cached !== undefined) return cached;
  const at = Date.parse(raw);
  const value = Number.isFinite(at) ? at : 0;
  if (parsedAtCache.size >= PARSED_AT_CACHE_LIMIT) {
    const oldest = parsedAtCache.keys().next().value;
    if (oldest !== undefined) parsedAtCache.delete(oldest);
  }
  parsedAtCache.set(raw, value);
  return value;
}

/** Whether `entry` was written by `viewer` (GitHub logins compare without case). */
export function mine(entry: ConversationEntry, viewer: string | undefined): boolean {
  return !!viewer && entry.author.toLowerCase() === viewer.toLowerCase();
}

/** How many entries each filter keeps. */
export function filterCounts(entries: readonly ConversationEntry[], viewer: string | undefined) {
  const lowerViewer = viewer ? viewer.toLowerCase() : undefined;
  let unresolvedCount = 0;
  let mineCount = 0;
  for (let i = 0; i < entries.length; i += 1) {
    const entry = entries[i]!;
    if (hasUnresolved(entry)) unresolvedCount += 1;
    if (lowerViewer && entry.author.toLowerCase() === lowerViewer) mineCount += 1;
  }
  return {
    all: entries.length,
    unresolved: unresolvedCount,
    mine: mineCount,
  };
}

/** `entries` through `filter`, in `order`; entries with the same time keep the read's order. */
export function filterConversation(
  entries: readonly ConversationEntry[],
  filter: ConversationFilter,
  order: ConversationOrder,
  viewer: string | undefined,
): ConversationEntry[] {
  const indexed: { entry: ConversationEntry; index: number; time: number }[] = [];
  if (filter === "unresolved") {
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      const open = unresolved(entry);
      if (open.length) {
        const next = { ...entry, comments: open };
        indexed.push({ entry: next, index: indexed.length, time: entryTime(next) });
      }
    }
  } else if (filter === "mine") {
    const lowerViewer = viewer ? viewer.toLowerCase() : undefined;
    if (lowerViewer) {
      for (let i = 0; i < entries.length; i += 1) {
        const entry = entries[i]!;
        if (entry.author.toLowerCase() === lowerViewer) {
          indexed.push({ entry, index: indexed.length, time: entryTime(entry) });
        }
      }
    }
  } else {
    for (let i = 0; i < entries.length; i += 1) {
      const entry = entries[i]!;
      indexed.push({ entry, index: i, time: entryTime(entry) });
    }
  }
  indexed.sort((a, b) => {
    const delta = order === "newest" ? b.time - a.time : a.time - b.time;
    return delta || a.index - b.index;
  });
  const out: ConversationEntry[] = [];
  for (let i = 0; i < indexed.length; i += 1) out.push(indexed[i]!.entry);
  return out;
}
