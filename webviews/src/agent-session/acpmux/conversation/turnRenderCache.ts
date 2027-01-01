// Per-turn render cache keyed by content hash on disk (IndexedDB + synchronous L1 LRU).
//
// Leo: "we should be able to access things quickly since they're saved on disk the rendering and whatnot".
//
// Why: when a bounded chat opens, switches tabs, relaunches, or scrolls back to older turns that were
// shed from page memory, every finished turn's Markdown blocks (`IncrementalMarkdown`) and row heights
// (`KeptLayouts`) had to be parsed and measured again on the main thread. Finished turns are immutable:
// keying their parsed blocks and measured heights by content hash lets a relaunch, tab switch, or
// older-window scroll reuse them directly from disk without stale-cache risk or frame drops.
//
// Architecture:
// - L1: synchronous in-memory Map LRU (fast O(1) lookup inside render & layoutConversation; 0 async stalls).
// - L2: IndexedDB (`cmux.turnRenderCache.v1`), bounded by entries and bytes with LRU eviction.
// - Writes batch in idle time (`requestIdleCallback` / `setTimeout`), never blocking a 16 ms scroll frame.
// - Reads hydrate L1 in a single batched readonly transaction when a chat or older window arrives.

import type { RowHeight as LayoutHeight } from "../model";
import type { MdBlock } from "./markdownModel";
import type { RowHeight } from "./keptLayouts";
import { heightPasses } from "./heightChanges";
import { keptPrefix } from "./prefixFlatMap";

export const RENDER_CACHE_SCHEMA = "v1";
const DB_NAME = "cmux.turnRenderCache.v1";
const STORE_NAME = "entries";

export const L1_MAX_ENTRIES = 2048;
export const L1_MAX_BYTES = 8 * 1024 * 1024;
/// Reduced L1 budget while a tab is hidden in a shared renderer; L2 IndexedDB stays intact on disk.
export const HIDDEN_L1_MAX_ENTRIES = 128;
export const HIDDEN_L1_MAX_BYTES = 512 * 1024;
export const L2_MAX_ENTRIES = 4096;
export const L2_MAX_BYTES = 24 * 1024 * 1024;
/// Bounded per-idle-turn write batch so background IndexedDB persistence never blocks an animation frame.
const IDLE_FLUSH_BATCH = 64;
/// Bounded per-transaction IndexedDB read batch so large hydrations yield between chunks instead of
/// delivering thousands of `IDBRequest.onsuccess` callbacks in a single blocking frame.
const IDB_GET_BATCH = 64;
/// Bounded per-transaction IndexedDB prune delete batch.
const IDB_PRUNE_BATCH = 128;
/// The most keys kept as "not on disk". Past it the set starts over, and those keys are asked once more.
const ABSENT_MAX_KEYS = 16_384;

export type CachedKeyedBlock = { key: string; block: MdBlock };

/// Shape matching `IncrementalMarkdown`'s `WholeParse` so a cache hit skips parsing completely.
export type CachedMarkdownParse = {
  closed: readonly CachedKeyedBlock[];
  closedEnd: number;
  tail: CachedKeyedBlock[];
  closedFences: number;
  fenceOpen: boolean;
};

/// A minimal row view needed to compute a content hash for height caching.
export type CacheableRow = {
  id: string;
  kind?: string;
  version: number;
  text?: string;
  streaming?: boolean;
};

export type DiskRecord = {
  key: string;
  schema: string;
  kind: "md" | "row";
  usedAt: number;
  bytes: number;
  payload: unknown;
};

/// Persistence backend (IndexedDB in browsers/webviews; injectable in unit tests).
export interface RenderCacheDiskBackend {
  /// The records the store has for `keys`. Rejects when the read did not run to its end: a key
  /// with no record in a resolved read is one the store does not have.
  getMany(keys: readonly string[]): Promise<DiskRecord[]>;
  putMany(records: readonly DiskRecord[]): Promise<void>;
  prune(maxEntries: number, maxBytes: number): Promise<void>;
  clear?(): Promise<void>;
}

/// FNV-1a 32-bit over UTF-16 code units, from `seed` (matches `codeCacheKey.ts`).
function fnv1a(text: string, seed: number): number {
  let hash = seed >>> 0;
  for (let at = 0; at < text.length; at += 1) {
    hash ^= text.charCodeAt(at);
    hash = Math.imul(hash, 0x01000193);
  }
  return hash >>> 0;
}

/// Two independent 32-bit FNV-1a hashes + length: fast, synchronous, 64-bit collision resistance.
export function contentHash(text: string): string {
  const h1 = fnv1a(text, 0x811c9dc5).toString(36);
  const h2 = fnv1a(text, 0x9e3779b9).toString(36);
  return `${RENDER_CACHE_SCHEMA}:${text.length}:${h1}:${h2}`;
}

/// Stable content-hash key for a finished message's Markdown parse.
export function markdownCacheKey(source: string, messageAt: number | undefined): string {
  const prefix = messageAt === undefined ? "" : `${messageAt}\u0000`;
  return `md:${contentHash(prefix + source)}`;
}

/// Stable content-hash key for a finished row's measured height at a given width, scale, and look.
/// `hash`: the text's `contentHash`, when the caller has it.
export function rowHeightCacheKey(
  row: CacheableRow,
  width: number,
  scale: number,
  lookKey: string,
  hash?: string,
): string | undefined {
  if (row.streaming) return undefined;
  const text = row.text;
  if (!text) return undefined;
  const roundedWidth = Math.round(width * 2) / 2;
  const roundedScale = Math.round(scale * 100) / 100;
  const kind = row.kind ?? "";
  return `row:${roundedWidth}:${roundedScale}:${lookKey}:${kind}:${hash ?? contentHash(text)}`;
}

function mdBytes(p: CachedMarkdownParse, sourceLen?: number): number {
  let b = 96 + (p.closed.length + p.tail.length) * 96;
  if (sourceLen !== undefined) return b + sourceLen * 3;
  if (Number.isFinite(p.closedEnd) && p.closedEnd > 0) b += p.closedEnd * 3;
  for (const { block: x } of p.tail) b += "text" in x ? x.text.length * 3 : x.type === "code" ? x.code.length * 3 : 128;
  return b;
}

function isValidMarkdownParse(value: unknown): value is CachedMarkdownParse {
  if (!value || typeof value !== "object") return false;
  const v = value as Record<string, unknown>;
  return (
    Array.isArray(v.closed) &&
    typeof v.closedEnd === "number" &&
    Array.isArray(v.tail) &&
    typeof v.closedFences === "number" &&
    typeof v.fenceOpen === "boolean"
  );
}

function isValidRowHeight(value: unknown): value is RowHeight {
  if (!value || typeof value !== "object") return false;
  const v = value as Record<string, unknown>;
  return (
    typeof v.width === "number" &&
    Number.isFinite(v.width) &&
    typeof v.height === "number" &&
    Number.isFinite(v.height) &&
    v.height >= 0
  );
}

/// IndexedDB-backed disk store (used automatically in cmux webviews / browsers).
export function createIndexedDbBackend(dbName = DB_NAME): RenderCacheDiskBackend | undefined {
  const idb = typeof globalThis !== "undefined" ? (globalThis as { indexedDB?: IDBFactory }).indexedDB : undefined;
  if (!idb) return undefined;

  let dbPromise: Promise<IDBDatabase | undefined> | undefined;
  const openDb = (): Promise<IDBDatabase | undefined> => {
    if (dbPromise) return dbPromise;
    dbPromise = new Promise((resolve) => {
      try {
        const req = idb.open(dbName, 1);
        req.onupgradeneeded = () => {
          const db = req.result;
          if (!db.objectStoreNames.contains(STORE_NAME)) {
            const store = db.createObjectStore(STORE_NAME, { keyPath: "key" });
            store.createIndex("usedAt", "usedAt", { unique: false });
          }
        };
        req.onsuccess = () => resolve(req.result);
        req.onerror = () => resolve(undefined);
        req.onblocked = () => resolve(undefined);
      } catch {
        resolve(undefined);
      }
    });
    return dbPromise;
  };

  const keyBytes = new Map<string, number>();
  let approxBytes = 0;

  return {
    async getMany(keys: readonly string[]): Promise<DiskRecord[]> {
      if (keys.length === 0) return [];
      const db = await openDb();
      if (!db) return [];
      const getBatch = (slice: readonly string[]): Promise<DiskRecord[]> =>
        new Promise((resolve, reject) => {
          try {
            const tx = db.transaction(STORE_NAME, "readonly");
            const store = tx.objectStore(STORE_NAME);
            const found: DiskRecord[] = [];
            for (const key of slice) {
              const req = store.get(key);
              req.onsuccess = () => {
                const rec = req.result as DiskRecord | undefined;
                if (rec && rec.schema === RENDER_CACHE_SCHEMA) found.push(rec);
              };
            }
            tx.oncomplete = () => resolve(found);
            // A read that stopped part way says nothing of the keys it did not reach.
            const stopped = () => reject(new Error("render cache read did not end"));
            tx.onerror = stopped;
            tx.onabort = stopped;
          } catch (error) {
            reject(error);
          }
        });
      if (keys.length <= IDB_GET_BATCH) return getBatch(keys);
      const found: DiskRecord[] = [];
      for (let at = 0; at < keys.length; at += IDB_GET_BATCH) {
        const part = await getBatch(keys.slice(at, at + IDB_GET_BATCH));
        for (const rec of part) found.push(rec);
        if (at + IDB_GET_BATCH < keys.length) {
          await new Promise<void>((r) => setTimeout(r, 0));
        }
      }
      return found;
    },

    async putMany(records: readonly DiskRecord[]): Promise<void> {
      if (records.length === 0) return;
      const db = await openDb();
      if (!db) return;
      for (const rec of records) {
        const prev = keyBytes.get(rec.key) ?? 0;
        const next = typeof rec.bytes === "number" && Number.isFinite(rec.bytes) ? rec.bytes : 0;
        keyBytes.set(rec.key, next);
        approxBytes += next - prev;
      }
      return new Promise((resolve) => {
        try {
          const tx = db.transaction(STORE_NAME, "readwrite");
          const store = tx.objectStore(STORE_NAME);
          for (const rec of records) store.put(rec);
          tx.oncomplete = () => resolve();
          tx.onerror = () => resolve();
          tx.onabort = () => resolve();
        } catch {
          resolve();
        }
      });
    },

    async prune(maxEntries: number, maxBytes: number): Promise<void> {
      const db = await openDb();
      if (!db) return;
      // Fast O(1) entry count check before opening any cursor.
      const count = await new Promise<number>((resolve) => {
        try {
          const tx = db.transaction(STORE_NAME, "readonly");
          const req = tx.objectStore(STORE_NAME).count();
          req.onsuccess = () => resolve(typeof req.result === "number" ? req.result : 0);
          req.onerror = () => resolve(0);
          tx.onerror = () => resolve(0);
          tx.onabort = () => resolve(0);
        } catch {
          resolve(0);
        }
      });
      let remainingEntries = Math.max(0, count - maxEntries);
      if (remainingEntries === 0 && approxBytes <= maxBytes) return;

      // Delete only the oldest excess entries in bounded chunks so prune never blocks a frame.
      while (remainingEntries > 0 || approxBytes > maxBytes) {
        const needBytes = approxBytes > maxBytes;
        const batchLimit =
          !needBytes && remainingEntries > 0 ? Math.min(remainingEntries, IDB_PRUNE_BATCH) : IDB_PRUNE_BATCH;
        const deleted = await new Promise<number>((resolve) => {
          try {
            const tx = db.transaction(STORE_NAME, "readwrite");
            const store = tx.objectStore(STORE_NAME);
            const index = store.index("usedAt");
            let removed = 0;
            const openReq =
              !needBytes && typeof index.openKeyCursor === "function" ? index.openKeyCursor() : index.openCursor();
            openReq.onsuccess = () => {
              const cursor = openReq.result;
              if (!cursor || removed >= batchLimit) return;
              if (needBytes && remainingEntries <= 0 && approxBytes <= maxBytes) return;
              const primaryKey = String(cursor.primaryKey);
              let recBytes = keyBytes.get(primaryKey);
              if (recBytes === undefined && "value" in cursor) {
                const val = (cursor as IDBCursorWithValue).value as DiskRecord | undefined;
                recBytes = typeof val?.bytes === "number" ? val.bytes : 0;
              }
              if (recBytes !== undefined) {
                approxBytes = Math.max(0, approxBytes - recBytes);
                keyBytes.delete(primaryKey);
              }
              store.delete(cursor.primaryKey);
              removed += 1;
              if (remainingEntries > 0) remainingEntries -= 1;
              if (removed < batchLimit && (remainingEntries > 0 || approxBytes > maxBytes)) {
                cursor.continue();
              }
            };
            tx.oncomplete = () => resolve(removed);
            tx.onerror = () => resolve(0);
            tx.onabort = () => resolve(0);
          } catch {
            resolve(0);
          }
        });
        if (deleted === 0) {
          if (approxBytes > maxBytes) {
            keyBytes.clear();
            approxBytes = 0;
          }
          break;
        }
        if (remainingEntries > 0 || approxBytes > maxBytes) {
          await new Promise<void>((r) => setTimeout(r, 0));
        }
      }
    },

    async clear(): Promise<void> {
      keyBytes.clear();
      approxBytes = 0;
      const db = await openDb();
      if (!db) return;
      return new Promise((resolve) => {
        try {
          const tx = db.transaction(STORE_NAME, "readwrite");
          tx.objectStore(STORE_NAME).clear();
          tx.oncomplete = () => resolve();
          tx.onerror = () => resolve();
          tx.onabort = () => resolve();
        } catch {
          resolve();
        }
      });
    },
  };
}

type L1Entry = {
  kind: "md" | "row";
  bytes: number;
  payload: CachedMarkdownParse | RowHeight;
};

export type TurnRenderCacheOptions = {
  backend?: RenderCacheDiskBackend;
  l1MaxEntries?: number;
  l1MaxBytes?: number;
  l2MaxEntries?: number;
  l2MaxBytes?: number;
  flushDelayMs?: number;
  idleFlushBatch?: number;
  now?: () => number;
};

export class TurnRenderCache {
  private readonly backend: RenderCacheDiskBackend | undefined;
  private readonly l1MaxEntries: number;
  private readonly l1MaxBytes: number;
  private readonly l2MaxEntries: number;
  private readonly l2MaxBytes: number;
  private readonly flushDelayMs: number;
  private readonly idleFlushBatch: number;
  private readonly now: () => number;

  private readonly l1 = new Map<string, L1Entry>();
  private l1Bytes = 0;
  private readonly pending = new Map<string, DiskRecord>();
  private flushTimer: ReturnType<typeof setTimeout> | undefined;
  private flushIdle: number | undefined;
  private activeFlush: Promise<void> | undefined;
  private writesSincePrune = 0;
  private inFlightHydrate = new Set<string>();
  /// A row's text hash, by row object. A chat's rows are read at each commit (`putRowHeights`,
  /// `hydrateRows`), a streamed chunk included, and a hash reads the whole text: made again for every
  /// row at every commit, it cost more than the rows' own work, and more with every row of the chat.
  /// `key`: the height key last built from it, for that kind, width, scale and look.
  private readonly hashes = new WeakMap<
    object,
    {
      text: string;
      hash: string;
      kind?: string;
      width?: number;
      scale?: number;
      look?: string;
      key?: string;
      putMeasured?: RowHeight;
      putHeight?: number;
      putDrops?: number;
      putWidth?: number;
      putScale?: number;
      putLook?: string;
    }
  >();
  /// Bounded O(1) cursor for incremental `putRowHeights` passes (WeakRef avoids retaining old snapshots).
  private lastPut:
    | {
        rows: WeakRef<readonly CacheableRow[]>;
        width: number;
        scale: number;
        lookKey: string;
        drops: number;
        settledPrefix: number;
        lastTextIndex: number;
        remeasured?: Set<number>;
      }
    | undefined;
  /// Bounded O(1) cursor for incremental `hydrateRows` passes (WeakRef avoids retaining old snapshots).
  private lastHydrate:
    | {
        rows: WeakRef<readonly CacheableRow[]>;
        rw: number;
        rs: number;
        lookKey: string;
        variant: string;
        drops: number;
        settledPrefix: number;
      }
    | undefined;
  /// A row's disk keys, by row object, with the text, time, kind, width, scale and look they are for.
  /// `settled`: the `drops` count at which each key was in L1 or absent. No key left either since
  /// while the count is the same, so the row has nothing to ask.
  private readonly rowKeys = new WeakMap<
    object,
    {
      text: string;
      at: number | undefined;
      kind: string | undefined;
      variant: string;
      mdKeys: string[];
      keys: string[];
      settled?: number;
    }
  >();
  /// Counts the times an entry left L1 other than by its own replacement, or the absent keys started over.
  private drops = 0;
  /// Keys a whole disk read did not find. They are not asked again until they are written: a row has
  /// up to three keys and most rows have no record under one of them, so every commit asked the disk
  /// for them again.
  private readonly absent = new Set<string>();
  /// Keys written while a read of them was in flight: that read's "not found" is older than the write.
  private readonly writtenInFlight = new Set<string>();

  /// Counters for diagnostics, benchmarks, and unit tests.
  stats = {
    mdHits: 0,
    mdMisses: 0,
    rowHits: 0,
    rowMisses: 0,
    diskHydrated: 0,
    diskFlushes: 0,
  };

  constructor(options: TurnRenderCacheOptions = {}) {
    this.backend = "backend" in options ? options.backend : createIndexedDbBackend();
    this.l1MaxEntries = options.l1MaxEntries ?? L1_MAX_ENTRIES;
    this.l1MaxBytes = options.l1MaxBytes ?? L1_MAX_BYTES;
    this.l2MaxEntries = options.l2MaxEntries ?? L2_MAX_ENTRIES;
    this.l2MaxBytes = options.l2MaxBytes ?? L2_MAX_BYTES;
    this.flushDelayMs = options.flushDelayMs ?? 150;
    this.idleFlushBatch = Math.max(1, options.idleFlushBatch ?? IDLE_FLUSH_BATCH);
    this.now = options.now ?? (() => Date.now());
  }

  private setL1(key: string, entry: L1Entry): void {
    const prev = this.l1.get(key);
    if (prev) {
      this.l1Bytes -= prev.bytes;
      this.l1.delete(key);
    }
    this.l1.set(key, entry);
    this.l1Bytes += entry.bytes;
    while (this.l1.size > this.l1MaxEntries || (this.l1Bytes > this.l1MaxBytes && this.l1.size > 1)) {
      const oldestKey = this.l1.keys().next().value;
      if (oldestKey === undefined) break;
      const oldest = this.l1.get(oldestKey);
      this.l1.delete(oldestKey);
      this.drops += 1;
      if (oldest) this.l1Bytes -= oldest.bytes;
    }
  }

  private touchL1(key: string): L1Entry | undefined {
    const entry = this.l1.get(key);
    if (!entry) return undefined;
    this.l1.delete(key);
    this.l1.set(key, entry);
    return entry;
  }

  private enqueueDisk(key: string, kind: "md" | "row", bytes: number, payload: CachedMarkdownParse | RowHeight): void {
    if (!this.backend) return;
    this.absent.delete(key);
    if (this.inFlightHydrate.has(key)) this.writtenInFlight.add(key);
    this.pending.set(key, {
      key,
      schema: RENDER_CACHE_SCHEMA,
      kind,
      usedAt: this.now(),
      bytes,
      payload,
    });
    this.scheduleFlush();
  }

  private scheduleFlush(): void {
    if (this.flushTimer !== undefined || this.flushIdle !== undefined || this.activeFlush !== undefined) return;
    if (typeof requestIdleCallback === "function") {
      this.flushIdle = requestIdleCallback(
        (deadline) => {
          this.flushIdle = undefined;
          const limit =
            deadline && !deadline.didTimeout && deadline.timeRemaining() < 4
              ? Math.min(16, this.idleFlushBatch)
              : this.idleFlushBatch;
          void this.flushChunk(limit);
        },
        { timeout: Math.max(500, this.flushDelayMs * 4) },
      );
    } else {
      this.flushTimer = setTimeout(() => {
        this.flushTimer = undefined;
        void this.flushChunk(this.idleFlushBatch);
      }, this.flushDelayMs);
    }
  }

  /// Flushes up to `limit` queued writes per idle turn and re-schedules any remainder.
  private async flushChunk(limit: number): Promise<void> {
    if (!this.backend || this.pending.size === 0 || this.activeFlush !== undefined) return;
    const batch: DiskRecord[] = [];
    for (const [key, rec] of this.pending) {
      batch.push(rec);
      this.pending.delete(key);
      if (batch.length >= limit) break;
    }
    const run = (async () => {
      try {
        await this.backend!.putMany(batch);
        this.stats.diskFlushes += 1;
        this.writesSincePrune += batch.length;
        if (this.writesSincePrune >= 64 && (this.pending.size === 0 || this.writesSincePrune >= 256)) {
          this.writesSincePrune = 0;
          await this.backend!.prune(this.l2MaxEntries, this.l2MaxBytes);
        }
      } catch {
        // Persistence failure never affects rendering; L1 stays intact.
      }
    })();
    this.activeFlush = run;
    try {
      await run;
    } finally {
      if (this.activeFlush === run) this.activeFlush = undefined;
      if (this.pending.size > 0) this.scheduleFlush();
    }
  }

  /// Flushes all queued writes to the disk backend immediately and prunes past L2 caps.
  async flush(): Promise<void> {
    if (this.flushTimer !== undefined) {
      clearTimeout(this.flushTimer);
      this.flushTimer = undefined;
    }
    if (this.flushIdle !== undefined && typeof cancelIdleCallback === "function") {
      cancelIdleCallback(this.flushIdle);
      this.flushIdle = undefined;
    }
    if (this.activeFlush !== undefined) {
      await this.activeFlush;
    }
    if (!this.backend || this.pending.size === 0) return;
    while (this.pending.size > 0) {
      const batch = [...this.pending.values()];
      this.pending.clear();
      const run = (async () => {
        try {
          await this.backend!.putMany(batch);
          this.stats.diskFlushes += 1;
          this.writesSincePrune += batch.length;
          if (this.writesSincePrune >= 64) {
            this.writesSincePrune = 0;
            await this.backend!.prune(this.l2MaxEntries, this.l2MaxBytes);
          }
        } catch {
          // Persistence failure never affects rendering; L1 stays intact.
        }
      })();
      this.activeFlush = run;
      try {
        await run;
      } finally {
        if (this.activeFlush === run) this.activeFlush = undefined;
      }
    }
  }

  /// Synchronous L1 lookup for a finished message's parsed Markdown blocks.
  getMarkdownParse(source: string, messageAt: number | undefined): CachedMarkdownParse | undefined {
    if (!source) return undefined;
    const key = markdownCacheKey(source, messageAt);
    const entry = this.touchL1(key);
    if (entry && entry.kind === "md" && isValidMarkdownParse(entry.payload)) {
      this.stats.mdHits += 1;
      return entry.payload;
    }
    this.stats.mdMisses += 1;
    return undefined;
  }

  /// Records a finished message's parsed Markdown blocks in L1 and queues disk persistence.
  putMarkdownParse(source: string, messageAt: number | undefined, parsed: CachedMarkdownParse): void {
    if (!source) return;
    const key = markdownCacheKey(source, messageAt);
    const bytes = mdBytes(parsed, source.length);
    this.setL1(key, { kind: "md", bytes, payload: parsed });
    this.enqueueDisk(key, "md", bytes, parsed);
  }

  /// `rowHeightCacheKey` with the row's text hash kept from its last use.
  private rowKey(row: CacheableRow, width: number, scale: number, lookKey: string): string | undefined {
    const text = row.text;
    if (row.streaming || !text) return undefined;
    let kept = this.hashes.get(row);
    if (kept?.text !== text) this.hashes.set(row, (kept = { text, hash: contentHash(text) }));
    else if (
      kept.key !== undefined &&
      kept.kind === row.kind &&
      kept.width === width &&
      kept.scale === scale &&
      kept.look === lookKey
    )
      return kept.key;
    const key = rowHeightCacheKey(row, width, scale, lookKey, kept.hash);
    kept.kind = row.kind;
    kept.width = width;
    kept.scale = scale;
    kept.look = lookKey;
    kept.key = key;
    return key;
  }

  /// Synchronous L1 lookup for a finished row's measured height at `(width, scale, lookKey)`.
  getRowHeight(row: CacheableRow, width: number, scale: number, lookKey: string): RowHeight | undefined {
    const key = this.rowKey(row, width, scale, lookKey);
    if (!key) return undefined;
    const entry = this.touchL1(key);
    if (entry && entry.kind === "row" && isValidRowHeight(entry.payload)) {
      this.stats.rowHits += 1;
      return entry.payload;
    }
    this.stats.rowMisses += 1;
    return undefined;
  }

  private putRowHeightWithKey(key: string, height: RowHeight): void {
    const clean: RowHeight = {
      width: height.width,
      height: height.height,
      ...(height.edge !== undefined ? { edge: height.edge } : {}),
      ...(height.scale !== undefined ? { scale: height.scale } : {}),
      ...(height.open !== undefined ? { open: height.open } : {}),
    };
    const bytes = 128;
    this.setL1(key, { kind: "row", bytes, payload: clean });
    this.enqueueDisk(key, "row", bytes, clean);
  }

  /// Records a finished row's measured height in L1 and queues disk persistence.
  putRowHeight(row: CacheableRow, width: number, scale: number, lookKey: string, height: RowHeight): void {
    if (!isValidRowHeight(height)) return;
    const key = this.rowKey(row, width, scale, lookKey);
    if (!key) return;
    this.putRowHeightWithKey(key, height);
  }

  private putSingleRowHeight(
    row: CacheableRow,
    heights: WeakMap<object, LayoutHeight>,
    width: number,
    scale: number,
    lookKey: string,
  ): boolean {
    if (row.streaming) return false;
    if (!row.text) return true;
    const measured = heights.get(row);
    if (!measured) return false;
    // A drag can return to a remembered width without promoting its sample (model.ts heightAt).
    // withHeight keeps older widths only while edge, scale and open state are shared.
    const older = measured.width === width ? undefined : measured.older?.find((entry) => entry.width === width);
    const sample = older ?? measured;
    if (Math.abs(sample.width - width) > 0.5 || !isValidRowHeight(sample)) return false;
    const cached = this.hashes.get(row);
    if (
      cached !== undefined &&
      cached.putMeasured === measured &&
      cached.putHeight === sample.height &&
      cached.putDrops === this.drops &&
      cached.putWidth === width &&
      cached.putScale === scale &&
      cached.putLook === lookKey &&
      cached.text === row.text &&
      cached.kind === row.kind
    ) {
      return true;
    }
    const key = this.rowKey(row, width, scale, lookKey);
    if (!key) return false;
    const existing = this.l1.get(key);
    if (
      !existing ||
      existing.kind !== "row" ||
      !isValidRowHeight(existing.payload) ||
      Math.abs(existing.payload.height - sample.height) >= 0.5 ||
      existing.payload.edge !== measured.edge ||
      (existing.payload.scale ?? 1) !== (measured.scale ?? 1) ||
      (existing.payload.open ?? "") !== (measured.open ?? "")
    ) {
      this.putRowHeightWithKey(key, older ? { ...measured, ...older } : measured);
    }
    const entry = this.hashes.get(row);
    if (entry !== undefined) {
      entry.putMeasured = measured;
      entry.putHeight = sample.height;
      entry.putDrops = this.drops;
      entry.putWidth = width;
      entry.putScale = scale;
      entry.putLook = lookKey;
    }
    return true;
  }

  /// Batch-records settled heights for finished rows (skips rows already identical in L1).
  /// On streaming/append commits where `rows` shares an immutable prefix with the prior commit
  /// (`prefixFlatMap.ts`), jumps straight to the changed tail in O(1) while also re-checking the
  /// last finished text row before the tail in case an appended footer changed its edge height.
  putRowHeights(
    rows: readonly CacheableRow[],
    heights: WeakMap<object, LayoutHeight>,
    width: number,
    scale: number,
    lookKey: string,
  ): void {
    if (!this.backend || width <= 0) return;
    const dropsBefore = this.drops;
    let start = 0;
    let lastTextIndex = -1;
    const prev = this.lastPut;
    const prevRows = prev?.rows.deref();
    if (
      prev !== undefined &&
      prevRows !== undefined &&
      rows !== prevRows &&
      heightPasses.get(heights) === prev &&
      prev.width === width &&
      prev.scale === scale &&
      prev.lookKey === lookKey &&
      prev.drops === dropsBefore &&
      prev.settledPrefix > 0
    ) {
      const kept = keptPrefix(prevRows, rows);
      const reusable = Math.min(kept, prev.settledPrefix);
      // A rewind into an oversized prefix can expose rows that already left L1.
      // Refill them as before, including the newly exposed edge.
      if (reusable > 0 && (kept >= prev.settledPrefix || prev.settledPrefix <= this.l1MaxEntries)) {
        start = reusable;
        // A resize can return to this width after the reader opens a message.
        // The row is unchanged, but layoutConversation replaced its measurement.
        if (prev.remeasured) {
          for (const index of prev.remeasured) {
            if (index < reusable) this.putSingleRowHeight(rows[index]!, heights, width, scale, lookKey);
          }
        }
        lastTextIndex = prev.lastTextIndex < reusable ? prev.lastTextIndex : -1;
        // A row appended or changed at `kept` can change the edge height of the last finished
        // text row immediately preceding it (e.g. a footer arriving after a reply): re-check it.
        if (
          lastTextIndex >= 0 &&
          !prev.remeasured?.has(lastTextIndex) &&
          (kept < rows.length || kept < prevRows.length)
        ) {
          this.putSingleRowHeight(rows[lastTextIndex]!, heights, width, scale, lookKey);
        }
      }
    }
    let prefixSettling = true;
    let settledPrefix = start;
    for (let i = start; i < rows.length; i += 1) {
      const row = rows[i]!;
      if (row.streaming) {
        prefixSettling = false;
        continue;
      }
      if (!row.text) {
        if (prefixSettling) settledPrefix = i + 1;
        continue;
      }
      const ok = this.putSingleRowHeight(row, heights, width, scale, lookKey);
      if (ok && prefixSettling) {
        settledPrefix = i + 1;
        lastTextIndex = i;
      } else if (!ok) {
        prefixSettling = false;
      }
    }
    // A prefix larger than L1 can evict its own first rows on every pass. They were
    // already recorded, so keep the cursor for append-only updates. Drops between
    // passes (e.g. trimming a hidden pane) still invalidate it via the check above.
    this.lastPut =
      this.drops === dropsBefore || settledPrefix > this.l1MaxEntries
        ? {
            rows: new WeakRef(rows),
            width,
            scale,
            lookKey,
            drops: this.drops,
            settledPrefix,
            lastTextIndex,
          }
        : undefined;
    if (this.lastPut) heightPasses.set(heights, this.lastPut);
    else heightPasses.delete(heights);
  }

  /// Hydrates L1 from disk in a single batched transaction for any finished rows (both their
  /// Markdown parses and their measured heights) not already warm in L1. Never throws.
  /// Callers pass a chat's rows at each commit: a row's keys are built once, a key the disk does
  /// not have is asked once, and streaming/append commits sharing an immutable prefix skip the
  /// settled prefix in O(1).
  async hydrateRows(
    rows: readonly (CacheableRow & { at?: number })[],
    width: number,
    scale: number,
    lookKey: string,
  ): Promise<number> {
    if (!this.backend || rows.length === 0) return 0;
    const keys: string[] = [];
    // The width and scale as the row key rounds them.
    const rw = Math.round(width * 2) / 2;
    const rs = Math.round(scale * 100) / 100;
    const prev = this.lastHydrate;
    const sameVariant = prev !== undefined && prev.rw === rw && prev.rs === rs && prev.lookKey === lookKey;
    const variant = sameVariant ? prev.variant : `${rw}:${rs}:${lookKey}`;
    const dropsBefore = this.drops;
    let start = 0;
    const prevRows = sameVariant ? prev.rows.deref() : undefined;
    if (
      prev !== undefined &&
      prevRows !== undefined &&
      rows !== prevRows &&
      prev.drops === dropsBefore &&
      prev.settledPrefix > 0
    ) {
      const kept = keptPrefix(prevRows, rows);
      start = Math.min(kept, prev.settledPrefix);
    }
    let prefixSettling = true;
    let settledPrefix = start;
    for (let i = start; i < rows.length; i += 1) {
      const row = rows[i]!;
      const text = row.text;
      if (row.streaming) {
        prefixSettling = false;
        continue;
      }
      if (!text) {
        if (prefixSettling) settledPrefix = i + 1;
        continue;
      }
      let kept = this.rowKeys.get(row);
      if (!kept || kept.text !== text || kept.at !== row.at || kept.kind !== row.kind || kept.variant !== variant) {
        const mdKeys =
          kept && kept.text === text && kept.at === row.at
            ? kept.mdKeys
            : row.at !== undefined
              ? [markdownCacheKey(text, row.at), markdownCacheKey(text, undefined)]
              : [markdownCacheKey(text, undefined)];
        const rowKey = width > 0 ? this.rowKey(row, width, scale, lookKey) : undefined;
        const of = rowKey ? [...mdKeys, rowKey] : mdKeys;
        this.rowKeys.set(row, (kept = { text, at: row.at, kind: row.kind, variant, mdKeys, keys: of }));
      } else if (kept.settled === this.drops) {
        if (prefixSettling) settledPrefix = i + 1;
        continue;
      }
      let settled = true;
      for (const key of kept.keys) {
        if (this.l1.has(key) || this.absent.has(key)) continue;
        settled = false;
        if (this.inFlightHydrate.has(key)) continue;
        keys.push(key);
        this.inFlightHydrate.add(key);
      }
      if (settled) {
        kept.settled = this.drops;
        if (prefixSettling) settledPrefix = i + 1;
      } else {
        prefixSettling = false;
      }
    }
    this.lastHydrate = {
      rows: new WeakRef(rows),
      rw,
      rs,
      lookKey,
      variant,
      drops: this.drops,
      settledPrefix,
    };
    if (keys.length === 0) return 0;
    try {
      const records = await this.backend.getMany(keys);
      // The keys this read gave an entry for.
      const usable = new Set<string>();
      for (const rec of records) {
        if (rec.schema !== RENDER_CACHE_SCHEMA) continue;
        if (rec.kind === "md" && isValidMarkdownParse(rec.payload)) {
          this.setL1(rec.key, { kind: "md", bytes: rec.bytes || mdBytes(rec.payload), payload: rec.payload });
          usable.add(rec.key);
        } else if (rec.kind === "row" && isValidRowHeight(rec.payload)) {
          this.setL1(rec.key, { kind: "row", bytes: rec.bytes || 128, payload: rec.payload });
          usable.add(rec.key);
        }
      }
      const loaded = usable.size;
      this.stats.diskHydrated += loaded;
      // The read ran to its end: a key with no record, or with one of no use, is not on disk.
      if (this.absent.size + keys.length > ABSENT_MAX_KEYS) {
        this.absent.clear();
        this.drops += 1;
      }
      for (const key of keys) {
        if (!usable.has(key) && !this.writtenInFlight.has(key) && !this.pending.has(key)) this.absent.add(key);
      }
      return loaded;
    } catch {
      // A read that failed says nothing of its keys: they are asked again.
      return 0;
    } finally {
      for (const key of keys) {
        this.inFlightHydrate.delete(key);
        this.writtenInFlight.delete(key);
      }
    }
  }

  get l1Size(): number {
    return this.l1.size;
  }

  get l1ByteSize(): number {
    return this.l1Bytes;
  }

  /// Trims the in-memory L1 LRU to at most `maxEntries` and `maxBytes`, leaving L2 IndexedDB and
  /// pending disk writes untouched so reshowing the tab can rehydrate from disk.
  trimL1(maxEntries: number, maxBytes: number): void {
    let evicted = false;
    // ends: each pass deletes the oldest L1 entry.
    while (this.l1.size > maxEntries || this.l1Bytes > maxBytes) {
      const oldest = this.l1.keys().next().value;
      if (oldest === undefined) break;
      const entry = this.l1.get(oldest);
      this.l1.delete(oldest);
      if (entry) this.l1Bytes = Math.max(0, this.l1Bytes - entry.bytes);
      evicted = true;
    }
    if (evicted) {
      this.lastHydrate = undefined;
      this.drops += 1;
    }
  }

  clearMemory(): void {
    this.l1.clear();
    this.l1Bytes = 0;
    this.pending.clear();
    this.inFlightHydrate.clear();
    this.absent.clear();
    this.writtenInFlight.clear();
    this.lastPut = undefined;
    this.lastHydrate = undefined;
    this.drops += 1;
  }
}

/// Shared singleton used by `IncrementalMarkdown`, `KeptLayouts`, and `VirtualTranscript`.
export let turnRenderCache = new TurnRenderCache();

/// Trims the shared L1 render cache when the page goes hidden (L2 IndexedDB remains warm on disk).
export function trimTurnRenderCacheForHidden(): void {
  turnRenderCache.trimL1(HIDDEN_L1_MAX_ENTRIES, HIDDEN_L1_MAX_BYTES);
}

/// Tests: swap the shared singleton (returns a restore function).
export function setTurnRenderCacheForTest(next: TurnRenderCache): () => void {
  const prev = turnRenderCache;
  turnRenderCache = next;
  return () => {
    turnRenderCache = prev;
  };
}
