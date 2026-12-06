/// Older `_acpmux/events` pages that can no longer change, kept per chat across switches.
///
/// Leo (2026-12-01): "like we should be able to access things quickly since they're saved on disk
/// the rendering and whatnot" and "why would you re-read unchanged data".
///
/// A page read with `beforeSeq` at or below `lastSeq + 1` (the log end it came back with) holds
/// only records already written to the chat's journal. The journal only grows past `lastSeq`, so
/// the same request reads the same records again. Those pages are kept here and a repeat read
/// (scroll back down and up, a rail click on a place read before, coming back to a chat) answers
/// from memory instead of a daemon round trip.
///
/// A copy is dropped when the chat's journal is no longer the one it came from: a later read whose
/// `lastSeq` is behind the newest seen (a rewind or journal restore can reuse seqs), a `createdAt`
/// that differs (a new journal under the same id), or `dropChat` (the pane saw a rewind).
/// Bounded by bytes, least recently used first.
///
/// A read whose `beforeSeq` falls inside a kept page (the chat came back on another page edge, so
/// its older reads ask other cursors) answers with that page's records below the cursor: the same
/// records a read would bring, maybe fewer of them, with `hasMore` true when the page went on
/// older. A record the daemon left out of the kept page because a newer one replaced it
/// (superseded output) stays out: the newer one is above the cursor, so the pane holds it already.

/// Total bytes kept, all chats.
export const SEALED_PAGES_MAX_BYTES = 48 * 1024 * 1024;
/// A page larger than this is not kept (one huge page would push out many small ones).
export const SEALED_PAGE_MAX_BYTES = 4 * 1024 * 1024;

export type SealedPageAsk = {
  sessionId: string;
  afterSeq?: number;
  beforeSeq?: number;
  limit?: number;
  maxBytes?: number;
  kinds?: readonly string[];
};

type Kept = { chat: string; result: unknown; bytes: number; shape: string; lo: number; hi: number };
type ChatJournal = { lastSeq: number; createdAt?: number };

/// What an ask reads besides its cursors: a kept page answers a slice only to an ask of the same kinds.
function askShape(ask: SealedPageAsk): string {
  return [ask.sessionId, ask.afterSeq === undefined ? "" : "after", (ask.kinds ?? []).join(",")].join("\u0000");
}

export function sealedPageKey(ask: SealedPageAsk): string {
  return [
    ask.sessionId,
    ask.afterSeq ?? "",
    ask.beforeSeq ?? "",
    ask.limit ?? "",
    ask.maxBytes ?? "",
    (ask.kinds ?? []).join(","),
  ].join("\u0000");
}

/// Whether `result` answered `ask` from records that cannot change: a bounded `beforeSeq` at or
/// below the log end the reply names, and at least one record.
export function pageIsSealed(ask: SealedPageAsk, result: unknown): boolean {
  const reply = result as { lastSeq?: unknown; events?: unknown } | null | undefined;
  if (!reply || typeof reply.lastSeq !== "number" || !Number.isFinite(reply.lastSeq)) return false;
  if (typeof ask.beforeSeq !== "number" || !Number.isFinite(ask.beforeSeq)) return false;
  if (!Array.isArray(reply.events) || reply.events.length === 0) return false;
  return ask.beforeSeq <= reply.lastSeq + 1;
}

function estimateJsonBytes(value: unknown): number {
  if (value === null || value === undefined) return 4;
  switch (typeof value) {
    case "string":
      return value.length + 2;
    case "number": {
      if (!Number.isFinite(value)) return 4;
      const abs = Math.abs(value);
      const sign = value < 0 ? 1 : 0;
      if (Number.isInteger(value)) {
        if (abs < 10) return sign + 1;
        if (abs < 100) return sign + 2;
        if (abs < 1000) return sign + 3;
        if (abs < 10000) return sign + 4;
      }
      return String(value).length;
    }
    case "boolean":
      return value ? 4 : 5;
    case "object": {
      if (Array.isArray(value)) {
        let total = 2;
        for (let i = 0; i < value.length; i += 1) {
          total += estimateJsonBytes(value[i]) + (i > 0 ? 1 : 0);
        }
        return total;
      }
      let total = 2;
      let first = true;
      for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
        if (v === undefined) continue;
        total += (first ? 0 : 1) + k.length + 3 + estimateJsonBytes(v);
        first = false;
      }
      return total;
    }
    default:
      return 0;
  }
}

function cloneJsonValue<T>(value: T): T {
  if (value === null || typeof value !== "object") return value;
  if (Array.isArray(value)) {
    return value.map((item) => cloneJsonValue(item)) as unknown as T;
  }
  const src = value as Record<string, unknown>;
  const out: Record<string, unknown> = {};
  for (const key of Object.keys(src)) out[key] = cloneJsonValue(src[key]);
  return out as T;
}

export class SealedPages {
  private kept = new Map<string, Kept>();
  private journals = new Map<string, ChatJournal>();
  private total = 0;

  constructor(
    private readonly maxBytes = SEALED_PAGES_MAX_BYTES,
    private readonly maxPageBytes = SEALED_PAGE_MAX_BYTES,
  ) {}

  get bytes(): number {
    return this.total;
  }
  get size(): number {
    return this.kept.size;
  }

  /// A fresh copy of the kept reply, or undefined. Callers may change what they get.
  get(ask: SealedPageAsk): unknown {
    const key = sealedPageKey(ask);
    const hit = this.kept.get(key);
    if (hit) {
      this.touch(key, hit);
      return cloneJsonValue(hit.result);
    }
    return this.slice(ask);
  }

  /// A kept page that holds `beforeSeq`, answered from its records below it (see the header).
  private slice(ask: SealedPageAsk): unknown {
    const before = ask.beforeSeq;
    if (ask.afterSeq !== undefined || typeof before !== "number" || !Number.isFinite(before)) return undefined;
    const shape = askShape(ask);
    for (const [key, kept] of this.kept) {
      if (kept.shape !== shape || before <= kept.lo || before > kept.hi) continue;
      const reply = kept.result as { events: { seq: number }[]; hasMore?: unknown };
      let events = reply.events.filter((event) => event.seq < before);
      if (events.length === 0) continue;
      let hasMore = reply.hasMore === true;
      if (typeof ask.limit === "number" && events.length > ask.limit) {
        events = events.slice(events.length - ask.limit);
        hasMore = true;
      }
      this.touch(key, kept);
      return cloneJsonValue({ ...(reply as object), events, hasMore });
    }
    return undefined;
  }

  private touch(key: string, kept: Kept): void {
    // Most recently used last.
    this.kept.delete(key);
    this.kept.set(key, kept);
  }

  /// Notes a reply of `sessionId` (any `_acpmux/events` or attach reply naming `lastSeq`), and keeps
  /// it if it answered `ask` with records that cannot change.
  note(ask: SealedPageAsk, result: unknown): void {
    this.noteJournal(ask.sessionId, result);
    if (!pageIsSealed(ask, result)) return;
    const key = sealedPageKey(ask);
    if (this.kept.has(key)) return;
    const bytes = estimateJsonBytes(result);
    if (bytes > this.maxPageBytes) return;
    const seqs = (result as { events: { seq?: unknown }[] }).events
      .map((event) => event?.seq)
      .filter((seq): seq is number => typeof seq === "number" && Number.isFinite(seq));
    if (seqs.length === 0) return;
    this.kept.set(key, {
      chat: ask.sessionId,
      result: cloneJsonValue(result),
      bytes,
      shape: askShape(ask),
      lo: Math.min(...seqs),
      hi: Math.max(...seqs),
    });
    this.total += bytes;
    // ends: each pass deletes the least recently used entry
    while (this.total > this.maxBytes) {
      const oldest = this.kept.keys().next().value;
      if (oldest === undefined) break;
      this.drop(oldest);
    }
  }

  /// Drops every kept page of `sessionId` (its journal went back or was replaced).
  dropChat(sessionId: string): void {
    for (const [key, kept] of this.kept) if (kept.chat === sessionId) this.drop(key);
    this.journals.delete(sessionId);
  }

  clear(): void {
    this.kept.clear();
    this.journals.clear();
    this.total = 0;
  }

  private noteJournal(sessionId: string, result: unknown): void {
    const reply = result as { lastSeq?: unknown; createdAt?: unknown } | null | undefined;
    if (!reply || typeof reply.lastSeq !== "number" || !Number.isFinite(reply.lastSeq)) return;
    const createdAt = typeof reply.createdAt === "number" ? reply.createdAt : undefined;
    const seen = this.journals.get(sessionId);
    if (
      seen &&
      (reply.lastSeq < seen.lastSeq ||
        (createdAt !== undefined && seen.createdAt !== undefined && createdAt !== seen.createdAt))
    )
      this.dropChat(sessionId);
    const now = this.journals.get(sessionId);
    this.journals.set(sessionId, {
      lastSeq: Math.max(now?.lastSeq ?? 0, reply.lastSeq),
      createdAt: createdAt ?? now?.createdAt,
    });
  }

  private drop(key: string): void {
    const kept = this.kept.get(key);
    if (!kept) return;
    this.kept.delete(key);
    this.total -= kept.bytes;
  }
}
