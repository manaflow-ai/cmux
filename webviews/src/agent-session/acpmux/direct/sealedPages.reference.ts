/// The SealedPages implementation before #84175 (JSON.stringify sizing, structuredClone copies, a
/// linear LRU scan for slices), kept unchanged as the differential test oracle for
/// sealedPages.property.test.ts. Test-only: nothing in the app imports it.
import { SEALED_PAGE_MAX_BYTES, SEALED_PAGES_MAX_BYTES, type SealedPageAsk } from "./sealedPages";

type Kept = { chat: string; result: unknown; bytes: number; shape: string; lo: number; hi: number };
type ChatJournal = { lastSeq: number; createdAt?: number };

/// What an ask reads besides its cursors: a kept page answers a slice only to an ask of the same kinds.
function askShape(ask: SealedPageAsk): string {
  return [
    ask.sessionId,
    ask.afterSeq === undefined ? "" : "after",
    (ask.kinds ?? []).join(","),
    ask.turns === undefined ? "" : "window",
  ].join("\u0000");
}

export function sealedPageKeyReference(ask: SealedPageAsk): string {
  return [
    ask.sessionId,
    ask.afterSeq ?? "",
    ask.beforeSeq ?? "",
    ask.limit ?? "",
    ask.maxBytes ?? "",
    (ask.kinds ?? []).join(","),
    ask.turns ?? "",
    ask.cursor ?? "",
  ].join("\u0000");
}

/// Whether `result` answered `ask` from records that cannot change: a bounded `beforeSeq` at or
/// below the log end the reply names, and at least one record.
export function pageIsSealedReference(ask: SealedPageAsk, result: unknown): boolean {
  const reply = result as { lastSeq?: unknown; events?: unknown } | null | undefined;
  if (!reply || typeof reply.lastSeq !== "number" || !Number.isFinite(reply.lastSeq)) return false;
  if (typeof ask.beforeSeq !== "number" || !Number.isFinite(ask.beforeSeq)) return false;
  if (!Array.isArray(reply.events) || reply.events.length === 0) return false;
  return ask.beforeSeq <= reply.lastSeq + 1;
}

export class SealedPagesReference {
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
    const key = sealedPageKeyReference(ask);
    const hit = this.kept.get(key);
    if (hit) {
      this.touch(key, hit);
      return structuredClone(hit.result);
    }
    return this.slice(ask);
  }

  /// A kept page that holds `beforeSeq`, answered from its records below it (see the header).
  private slice(ask: SealedPageAsk): unknown {
    const before = ask.beforeSeq;
    // A window keeps whole turns and chains its cursor: a slice of another page would break both.
    if (ask.afterSeq !== undefined || ask.turns !== undefined || typeof before !== "number" || !Number.isFinite(before))
      return undefined;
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
      return structuredClone({ ...(reply as object), events, hasMore });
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
    if (!pageIsSealedReference(ask, result)) return;
    const key = sealedPageKeyReference(ask);
    if (this.kept.has(key)) return;
    let bytes: number;
    try {
      bytes = JSON.stringify(result).length;
    } catch {
      return;
    }
    if (bytes > this.maxPageBytes) return;
    const seqs = (result as { events: { seq?: unknown }[] }).events
      .map((event) => event?.seq)
      .filter((seq): seq is number => typeof seq === "number" && Number.isFinite(seq));
    if (seqs.length === 0) return;
    this.kept.set(key, {
      chat: ask.sessionId,
      result: structuredClone(result),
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
