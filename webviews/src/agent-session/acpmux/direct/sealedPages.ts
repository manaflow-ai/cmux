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
  /// A `turn-window-v1` read (direct/turnWindow.ts): its turns and cursor key the page, and `beforeSeq`
  /// (the seq the window ends before, never sent) seals it. A window answers only the same window ask.
  turns?: number;
  cursor?: string;
};

type Kept = {
  chat: string;
  result: unknown;
  bytes: number;
  shape: string;
  lo: number;
  hi: number;
  /// Every event carries a finite numeric `seq` in non-decreasing order: `slice` binary-searches it.
  sorted: boolean;
};
type ChatJournal = { lastSeq: number; createdAt?: number };

type MeasureState = {
  bytes: number;
  maxBytes: number;
  exceeded: boolean;
  invalid: boolean;
};

/// Recursion depth past which cycle tracking activates: normal daemon JSON replies are <= 10 deep,
/// so skipping Set mutations on shallow acyclic trees avoids tens of thousands of hash ops per page
/// while still guaranteeing termination and cycle detection for any cyclic graph.
const CYCLE_CHECK_DEPTH = 16;

/// `String(value).length` for an integer below 1e21 (JSON writes those as plain digits), without
/// making the string.
function integerDigits(abs: number): number {
  let digits = 1;
  for (let bound = 10; abs >= bound && digits < 21; bound *= 10) digits += 1;
  return digits;
}

/// What `JSON.stringify(value).length` is for a number: "null" for a non-finite one, else its
/// shortest round-trip form (`-0` writes "0").
function numberBytes(value: number): number {
  if (!Number.isFinite(value)) return 4;
  if (Number.isInteger(value)) {
    if (value === 0) return 1;
    const abs = value < 0 ? -value : value;
    if (abs < 1e21) return integerDigits(abs) + (value < 0 ? 1 : 0);
  }
  return String(value).length;
}

/// A character JSON writes as an escape: a quote, a backslash, a control character, or half of a
/// surrogate pair (a lone one is written `\uXXXX`).
const JSON_ESCAPED = /["\\\u0000-\u001f\ud800-\udfff]/;

/// What `JSON.stringify(value).length` is for a string: its quotes, and each escape at its written
/// length. A string with nothing to escape (almost all) is one native scan.
function stringBytes(value: string): number {
  if (!JSON_ESCAPED.test(value)) return value.length + 2;
  let bytes = 2;
  const length = value.length;
  for (let i = 0; i < length; i += 1) {
    const code = value.charCodeAt(i);
    if (code === 0x22 || code === 0x5c) bytes += 2;
    else if (code < 0x20)
      bytes += code === 0x08 || code === 0x09 || code === 0x0a || code === 0x0c || code === 0x0d ? 2 : 6;
    else if (code >= 0xd800 && code <= 0xdbff) {
      const next = value.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) {
        bytes += 2;
        i += 1;
      } else bytes += 6;
    } else if (code >= 0xdc00 && code <= 0xdfff) bytes += 6;
    else bytes += 1;
  }
  return bytes;
}

/// `JSON.stringify(value).length` without making the string (the byte count `note` keeps and the
/// cap reads, as before #84175), aborting as soon as `maxBytes` is exceeded or a cyclic /
/// unserializable (BigInt) value is encountered.
function measureJsonBytes(value: unknown, state: MeasureState, depth: number, ancestors?: Set<object>): void {
  if (state.exceeded || state.invalid) return;
  if (value === null) {
    state.bytes += 4;
    if (state.bytes > state.maxBytes) state.exceeded = true;
    return;
  }
  switch (typeof value) {
    case "string":
      state.bytes += stringBytes(value);
      if (state.bytes > state.maxBytes) state.exceeded = true;
      return;
    case "number":
      state.bytes += numberBytes(value);
      if (state.bytes > state.maxBytes) state.exceeded = true;
      return;
    case "boolean":
      state.bytes += value ? 4 : 5;
      if (state.bytes > state.maxBytes) state.exceeded = true;
      return;
    case "undefined":
    case "symbol":
    case "function":
      return;
    case "bigint":
      state.invalid = true;
      return;
    case "object": {
      let seen = ancestors;
      if (depth >= CYCLE_CHECK_DEPTH) {
        if (!seen) seen = new Set();
        if (seen.has(value)) {
          state.invalid = true;
          return;
        }
        seen.add(value);
      }
      if (Array.isArray(value)) {
        const len = value.length;
        state.bytes += 2 + (len > 1 ? len - 1 : 0);
        if (state.bytes > state.maxBytes) {
          state.exceeded = true;
        } else {
          const nextDepth = depth + 1;
          for (let i = 0; i < len; i += 1) {
            const elem = value[i];
            if (elem === undefined || typeof elem === "function" || typeof elem === "symbol") {
              state.bytes += 4;
              if (state.bytes > state.maxBytes) {
                state.exceeded = true;
                break;
              }
            } else {
              measureJsonBytes(elem, state, nextDepth, seen);
              if (state.exceeded || state.invalid) break;
            }
          }
        }
      } else {
        const proto = Object.getPrototypeOf(value);
        // A class instance (Date) or an object with its own `toJSON` writes what it says.
        if (
          (proto !== Object.prototype && proto !== null) ||
          typeof (value as { toJSON?: unknown }).toJSON === "function"
        ) {
          try {
            state.bytes += JSON.stringify(value)?.length ?? 4;
            if (state.bytes > state.maxBytes) state.exceeded = true;
          } catch {
            state.invalid = true;
          }
        } else {
          state.bytes += 2;
          if (state.bytes > state.maxBytes) {
            state.exceeded = true;
          } else {
            const src = value as Record<string, unknown>;
            const nextDepth = depth + 1;
            let first = true;
            for (const key in src) {
              if (!Object.prototype.hasOwnProperty.call(src, key)) continue;
              const prop = src[key];
              if (prop === undefined || typeof prop === "function" || typeof prop === "symbol") continue;
              state.bytes += (first ? 0 : 1) + stringBytes(key) + 1;
              first = false;
              if (state.bytes > state.maxBytes) {
                state.exceeded = true;
                break;
              }
              measureJsonBytes(prop, state, nextDepth, seen);
              if (state.exceeded || state.invalid) break;
            }
          }
        }
      }
      if (seen) seen.delete(value);
    }
  }
}

/// Deep-clones a JSON-like value without crossing C++ `structuredClone`, falling back to
/// `structuredClone` for non-plain objects (Date, RegExp, TypedArray, Map, Set).
function clonePlain(value: unknown): unknown {
  if (value === null || typeof value !== "object") return value;
  if (Array.isArray(value)) {
    const out = value.slice();
    for (let i = 0; i < out.length; i += 1) out[i] = clonePlain(out[i]);
    return out;
  }
  const proto = Object.getPrototypeOf(value);
  if (proto !== Object.prototype && proto !== null) return structuredClone(value);
  const src = value as Record<string, unknown>;
  const out: Record<string, unknown> = proto === null ? Object.create(null) : {};
  for (const key in src) {
    if (Object.prototype.hasOwnProperty.call(src, key)) out[key] = clonePlain(src[key]);
  }
  return out;
}

/// First index in seq-sorted `events` whose `seq >= before` (`events.length` if all are `< before`).
function firstAtOrAbove(events: readonly { seq: number }[], before: number): number {
  let low = 0;
  let high = events.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (events[middle]!.seq < before) low = middle + 1;
    else high = middle;
  }
  return low;
}

/// Clones `reply` with `events` replaced by deep clones of `slicedEvents` and `hasMore` updated,
/// avoiding cloning unreturned events.
function cloneSlicedReply(
  reply: Record<string, unknown>,
  slicedEvents: readonly unknown[],
  hasMore: boolean,
): Record<string, unknown> {
  const out: Record<string, unknown> = {};
  for (const key in reply) {
    if (!Object.prototype.hasOwnProperty.call(reply, key)) continue;
    if (key === "events" || key === "hasMore") continue;
    out[key] = clonePlain(reply[key]);
  }
  const clonedEvents = slicedEvents.slice();
  for (let i = 0; i < clonedEvents.length; i += 1) clonedEvents[i] = clonePlain(clonedEvents[i]);
  out.events = clonedEvents;
  out.hasMore = hasMore;
  return out;
}

/// What an ask reads besides its cursors: a kept page answers a slice only to an ask of the same kinds.
function askShape(ask: SealedPageAsk): string {
  return [
    ask.sessionId,
    ask.afterSeq === undefined ? "" : "after",
    (ask.kinds ?? []).join(","),
    ask.turns === undefined ? "" : "window",
  ].join(" ");
}

export function sealedPageKey(ask: SealedPageAsk): string {
  return [
    ask.sessionId,
    ask.afterSeq ?? "",
    ask.beforeSeq ?? "",
    ask.limit ?? "",
    ask.maxBytes ?? "",
    (ask.kinds ?? []).join(","),
    ask.turns ?? "",
    ask.cursor ?? "",
  ].join(" ");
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

export class SealedPages {
  private kept = new Map<string, Kept>();
  /// Secondary index of `kept` by `shape`, maintained in lockstep with `kept` (bounded by `maxBytes`).
  private byShape = new Map<string, Map<string, Kept>>();
  /// Secondary index of `kept` keys by `sessionId`, maintained in lockstep with `kept`.
  private byChat = new Map<string, Set<string>>();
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
      return clonePlain(hit.result);
    }
    return this.slice(ask);
  }

  /// A kept page that holds `beforeSeq`, answered from its records below it (see the header).
  private slice(ask: SealedPageAsk): unknown {
    const before = ask.beforeSeq;
    // A window keeps whole turns and chains its cursor: a slice of another page would break both.
    if (ask.afterSeq !== undefined || ask.turns !== undefined || typeof before !== "number" || !Number.isFinite(before))
      return undefined;
    const candidates = this.byShape.get(askShape(ask));
    if (!candidates) return undefined;
    for (const [key, kept] of candidates) {
      if (before <= kept.lo || before > kept.hi) continue;
      const reply = kept.result as Record<string, unknown> & { events: { seq: number }[]; hasMore?: unknown };
      let sliced: { seq: number }[];
      let hasMore = reply.hasMore === true;
      if (kept.sorted) {
        const end = firstAtOrAbove(reply.events, before);
        if (end === 0) continue;
        let start = 0;
        if (typeof ask.limit === "number" && end > ask.limit) {
          start = end - ask.limit;
          hasMore = true;
        }
        sliced = reply.events.slice(start, end);
      } else {
        let events = reply.events.filter((event) => event.seq < before);
        if (events.length === 0) continue;
        if (typeof ask.limit === "number" && events.length > ask.limit) {
          events = events.slice(events.length - ask.limit);
          hasMore = true;
        }
        sliced = events;
      }
      this.touch(key, kept);
      return cloneSlicedReply(reply, sliced, hasMore);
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
    const rawEvents = (result as { events: { seq?: unknown }[] }).events;
    let lo = Infinity;
    let hi = -Infinity;
    let validCount = 0;
    let sorted = true;
    let prevSeq = -Infinity;
    for (let i = 0; i < rawEvents.length; i += 1) {
      const seq = rawEvents[i]?.seq;
      if (typeof seq === "number" && Number.isFinite(seq)) {
        if (seq < lo) lo = seq;
        if (seq > hi) hi = seq;
        if (seq < prevSeq) sorted = false;
        prevSeq = seq;
        validCount += 1;
      } else {
        sorted = false;
      }
    }
    if (validCount === 0) return;
    const state: MeasureState = { bytes: 0, maxBytes: this.maxPageBytes, exceeded: false, invalid: false };
    measureJsonBytes(result, state, 0);
    if (state.exceeded || state.invalid) return;
    const shape = askShape(ask);
    const entry: Kept = {
      chat: ask.sessionId,
      result: clonePlain(result),
      bytes: state.bytes,
      shape,
      lo,
      hi,
      sorted,
    };
    this.kept.set(key, entry);
    let shapeBucket = this.byShape.get(shape);
    if (!shapeBucket) {
      shapeBucket = new Map();
      this.byShape.set(shape, shapeBucket);
    }
    shapeBucket.set(key, entry);
    let chatBucket = this.byChat.get(ask.sessionId);
    if (!chatBucket) {
      chatBucket = new Set();
      this.byChat.set(ask.sessionId, chatBucket);
    }
    chatBucket.add(key);
    this.total += state.bytes;
    // ends: each pass deletes the least recently used entry
    while (this.total > this.maxBytes) {
      const oldest = this.kept.keys().next().value;
      if (oldest === undefined) break;
      this.drop(oldest);
    }
  }

  /// Drops every kept page of `sessionId` (its journal went back or was replaced).
  dropChat(sessionId: string): void {
    const keys = this.byChat.get(sessionId);
    if (keys) {
      for (const key of keys) this.drop(key);
    }
    this.journals.delete(sessionId);
  }

  clear(): void {
    this.kept.clear();
    this.byShape.clear();
    this.byChat.clear();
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
    const shapeBucket = this.byShape.get(kept.shape);
    if (shapeBucket) {
      shapeBucket.delete(key);
      if (shapeBucket.size === 0) this.byShape.delete(kept.shape);
    }
    const chatBucket = this.byChat.get(kept.chat);
    if (chatBucket) {
      chatBucket.delete(key);
      if (chatBucket.size === 0) this.byChat.delete(kept.chat);
    }
    this.total -= kept.bytes;
  }
}
