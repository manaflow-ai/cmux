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

import type { MdBlock } from "./markdownModel";
import type { RowHeight } from "./keptLayouts";

export const RENDER_CACHE_SCHEMA = "v1";
const DB_NAME = "cmux.turnRenderCache.v1";
const STORE_NAME = "entries";

export const L1_MAX_ENTRIES = 2048;
export const L1_MAX_BYTES = 8 * 1024 * 1024;
export const L2_MAX_ENTRIES = 4096;
export const L2_MAX_BYTES = 24 * 1024 * 1024;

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
export function rowHeightCacheKey(
  row: CacheableRow,
  width: number,
  scale: number,
  lookKey: string,
): string | undefined {
  if (row.streaming) return undefined;
  const text = row.text;
  if (!text) return undefined;
  const roundedWidth = Math.round(width * 2) / 2;
  const roundedScale = Math.round(scale * 100) / 100;
  const kind = row.kind ?? "";
  return `row:${roundedWidth}:${roundedScale}:${lookKey}:${kind}:${contentHash(text)}`;
}

function estimateBytes(value: unknown): number {
  try {
    return JSON.stringify(value).length * 2;
  } catch {
    return 1024;
  }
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

  return {
    async getMany(keys: readonly string[]): Promise<DiskRecord[]> {
      if (keys.length === 0) return [];
      const db = await openDb();
      if (!db) return [];
      return new Promise((resolve) => {
        try {
          const tx = db.transaction(STORE_NAME, "readonly");
          const store = tx.objectStore(STORE_NAME);
          const found: DiskRecord[] = [];
          for (const key of keys) {
            const req = store.get(key);
            req.onsuccess = () => {
              const rec = req.result as DiskRecord | undefined;
              if (rec && rec.schema === RENDER_CACHE_SCHEMA) found.push(rec);
            };
          }
          tx.oncomplete = () => resolve(found);
          tx.onerror = () => resolve(found);
          tx.onabort = () => resolve(found);
        } catch {
          resolve([]);
        }
      });
    },

    async putMany(records: readonly DiskRecord[]): Promise<void> {
      if (records.length === 0) return;
      const db = await openDb();
      if (!db) return;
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
      return new Promise((resolve) => {
        try {
          const tx = db.transaction(STORE_NAME, "readwrite");
          const store = tx.objectStore(STORE_NAME);
          const index = store.index("usedAt");
          const all: { key: string; bytes: number }[] = [];
          let totalBytes = 0;
          const cursorReq = index.openCursor();
          cursorReq.onsuccess = () => {
            const cursor = cursorReq.result;
            if (cursor) {
              const val = cursor.value as DiskRecord;
              const b = typeof val.bytes === "number" ? val.bytes : 0;
              all.push({ key: val.key, bytes: b });
              totalBytes += b;
              cursor.continue();
              return;
            }
            let count = all.length;
            for (const item of all) {
              if (count <= maxEntries && totalBytes <= maxBytes) break;
              store.delete(item.key);
              count -= 1;
              totalBytes -= item.bytes;
            }
          };
          tx.oncomplete = () => resolve();
          tx.onerror = () => resolve();
          tx.onabort = () => resolve();
        } catch {
          resolve();
        }
      });
    },

    async clear(): Promise<void> {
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
  now?: () => number;
};

export class TurnRenderCache {
  private readonly backend: RenderCacheDiskBackend | undefined;
  private readonly l1MaxEntries: number;
  private readonly l1MaxBytes: number;
  private readonly l2MaxEntries: number;
  private readonly l2MaxBytes: number;
  private readonly flushDelayMs: number;
  private readonly now: () => number;

  private readonly l1 = new Map<string, L1Entry>();
  private l1Bytes = 0;
  private readonly pending = new Map<string, DiskRecord>();
  private flushTimer: ReturnType<typeof setTimeout> | undefined;
  private flushIdle: number | undefined;
  private writesSincePrune = 0;
  private inFlightHydrate = new Set<string>();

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
    if (this.flushTimer !== undefined || this.flushIdle !== undefined) return;
    const run = () => {
      this.flushTimer = undefined;
      this.flushIdle = undefined;
      void this.flush();
    };
    if (typeof requestIdleCallback === "function") {
      this.flushIdle = requestIdleCallback(run, { timeout: Math.max(500, this.flushDelayMs * 4) });
    } else {
      this.flushTimer = setTimeout(run, this.flushDelayMs);
    }
  }

  /// Flushes queued writes to the disk backend immediately and prunes past L2 caps.
  async flush(): Promise<void> {
    if (this.flushTimer !== undefined) {
      clearTimeout(this.flushTimer);
      this.flushTimer = undefined;
    }
    if (this.flushIdle !== undefined && typeof cancelIdleCallback === "function") {
      cancelIdleCallback(this.flushIdle);
      this.flushIdle = undefined;
    }
    if (!this.backend || this.pending.size === 0) return;
    const batch = [...this.pending.values()];
    this.pending.clear();
    try {
      await this.backend.putMany(batch);
      this.stats.diskFlushes += 1;
      this.writesSincePrune += batch.length;
      if (this.writesSincePrune >= 64) {
        this.writesSincePrune = 0;
        await this.backend.prune(this.l2MaxEntries, this.l2MaxBytes);
      }
    } catch {
      // Persistence failure never affects rendering; L1 stays intact.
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
    const bytes = estimateBytes(parsed);
    this.setL1(key, { kind: "md", bytes, payload: parsed });
    this.enqueueDisk(key, "md", bytes, parsed);
  }

  /// Synchronous L1 lookup for a finished row's measured height at `(width, scale, lookKey)`.
  getRowHeight(row: CacheableRow, width: number, scale: number, lookKey: string): RowHeight | undefined {
    const key = rowHeightCacheKey(row, width, scale, lookKey);
    if (!key) return undefined;
    const entry = this.touchL1(key);
    if (entry && entry.kind === "row" && isValidRowHeight(entry.payload)) {
      this.stats.rowHits += 1;
      return entry.payload;
    }
    this.stats.rowMisses += 1;
    return undefined;
  }

  /// Records a finished row's measured height in L1 and queues disk persistence.
  putRowHeight(row: CacheableRow, width: number, scale: number, lookKey: string, height: RowHeight): void {
    if (!isValidRowHeight(height)) return;
    const key = rowHeightCacheKey(row, width, scale, lookKey);
    if (!key) return;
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

  /// Batch-records settled heights for finished rows (skips rows already identical in L1).
  putRowHeights(
    rows: readonly CacheableRow[],
    heights: WeakMap<object, RowHeight>,
    width: number,
    scale: number,
    lookKey: string,
  ): void {
    if (!this.backend || width <= 0) return;
    for (const row of rows) {
      if (row.streaming || !row.text) continue;
      const measured = heights.get(row);
      if (!measured || Math.abs(measured.width - width) > 0.5) continue;
      const key = rowHeightCacheKey(row, width, scale, lookKey);
      if (!key) continue;
      const existing = this.l1.get(key);
      if (
        existing &&
        existing.kind === "row" &&
        isValidRowHeight(existing.payload) &&
        Math.abs(existing.payload.height - measured.height) < 0.5
      ) {
        continue;
      }
      this.putRowHeight(row, width, scale, lookKey, measured);
    }
  }

  /// Hydrates L1 from disk in a single batched transaction for any finished rows (both their
  /// Markdown parses and their measured heights) not already warm in L1. Never throws.
  async hydrateRows(
    rows: readonly (CacheableRow & { at?: number })[],
    width: number,
    scale: number,
    lookKey: string,
  ): Promise<number> {
    if (!this.backend || rows.length === 0) return 0;
    const keys: string[] = [];
    for (const row of rows) {
      if (row.streaming || !row.text) continue;
      const mdKey = markdownCacheKey(row.text, row.at);
      if (!this.l1.has(mdKey) && !this.inFlightHydrate.has(mdKey)) {
        keys.push(mdKey);
        this.inFlightHydrate.add(mdKey);
      }
      // Also check without messageAt (many callers omit messageAt).
      if (row.at !== undefined) {
        const mdKeyPlain = markdownCacheKey(row.text, undefined);
        if (!this.l1.has(mdKeyPlain) && !this.inFlightHydrate.has(mdKeyPlain)) {
          keys.push(mdKeyPlain);
          this.inFlightHydrate.add(mdKeyPlain);
        }
      }
      if (width > 0) {
        const rowKey = rowHeightCacheKey(row, width, scale, lookKey);
        if (rowKey && !this.l1.has(rowKey) && !this.inFlightHydrate.has(rowKey)) {
          keys.push(rowKey);
          this.inFlightHydrate.add(rowKey);
        }
      }
    }
    if (keys.length === 0) return 0;
    try {
      const records = await this.backend.getMany(keys);
      let loaded = 0;
      for (const rec of records) {
        if (rec.schema !== RENDER_CACHE_SCHEMA) continue;
        if (rec.kind === "md" && isValidMarkdownParse(rec.payload)) {
          this.setL1(rec.key, { kind: "md", bytes: rec.bytes || estimateBytes(rec.payload), payload: rec.payload });
          loaded += 1;
        } else if (rec.kind === "row" && isValidRowHeight(rec.payload)) {
          this.setL1(rec.key, { kind: "row", bytes: rec.bytes || 128, payload: rec.payload });
          loaded += 1;
        }
      }
      this.stats.diskHydrated += loaded;
      return loaded;
    } catch {
      return 0;
    } finally {
      for (const key of keys) this.inFlightHydrate.delete(key);
    }
  }

  get l1Size(): number {
    return this.l1.size;
  }

  clearMemory(): void {
    this.l1.clear();
    this.l1Bytes = 0;
    this.pending.clear();
    this.inFlightHydrate.clear();
  }
}

/// Shared singleton used by `IncrementalMarkdown`, `KeptLayouts`, and `VirtualTranscript`.
export let turnRenderCache = new TurnRenderCache();

/// Tests: swap the shared singleton (returns a restore function).
export function setTurnRenderCacheForTest(next: TurnRenderCache): () => void {
  const prev = turnRenderCache;
  turnRenderCache = next;
  return () => {
    turnRenderCache = prev;
  };
}
