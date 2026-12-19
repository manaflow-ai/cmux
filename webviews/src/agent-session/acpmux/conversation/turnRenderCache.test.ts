// Tests for the disk-backed per-turn render cache keyed by content hash (`turnRenderCache.ts`).
// Covers content hashing, simulated app relaunch (0 chars re-parsed for cached turns, exact row
// height seeding), LRU eviction bounds, corrupt/stale-schema rejection, and cold vs warm parse cost.
import { afterEach, describe, expect, test } from "bun:test";
import { IncrementalMarkdown, clearWholeParsesForTest } from "./incrementalMarkdown";
import { KeptLayouts } from "./keptLayouts";
import {
  TurnRenderCache,
  contentHash,
  markdownCacheKey,
  rowHeightCacheKey,
  setTurnRenderCacheForTest,
  type DiskRecord,
  type RenderCacheDiskBackend,
} from "./turnRenderCache";

/// Deterministic in-memory stand-in for IndexedDB that survives across `TurnRenderCache` instances
/// (simulating app relaunch or opening a new tab backed by the same disk store).
function createSimulatedDisk(): RenderCacheDiskBackend & { store: Map<string, DiskRecord> } {
  const store = new Map<string, DiskRecord>();
  return {
    store,
    async getMany(keys) {
      const out: DiskRecord[] = [];
      for (const key of keys) {
        const rec = store.get(key);
        // Round-trip through JSON to verify structured-clone / disk serializability.
        if (rec) out.push(JSON.parse(JSON.stringify(rec)) as DiskRecord);
      }
      return out;
    },
    async putMany(records) {
      for (const rec of records) {
        store.set(rec.key, JSON.parse(JSON.stringify(rec)) as DiskRecord);
      }
    },
    async prune(maxEntries, maxBytes) {
      const sorted = [...store.values()].sort((a, b) => a.usedAt - b.usedAt);
      let total = sorted.reduce((sum, r) => sum + r.bytes, 0);
      let count = sorted.length;
      for (const rec of sorted) {
        if (count <= maxEntries && total <= maxBytes) break;
        store.delete(rec.key);
        count -= 1;
        total -= rec.bytes;
      }
    },
    async clear() {
      store.clear();
    },
  };
}

function richTurnMarkdown(turn: number): string {
  return [
    `## Turn ${turn} summary`,
    "",
    `Processed **${turn * 17} records** with \`turn-window-v1\` and verified no frame over 16 ms.`,
    "",
    `| Metric | Before | After |`,
    `| --- | ---: | ---: |`,
    `| Parse ms | ${(turn % 9) + 12}.4 | 0.1 |`,
    `| Bytes | ${turn * 4096} | ${turn * 24} |`,
    "",
    "```rust",
    `pub fn turn_${turn}(seq: u64) -> u64 {`,
    `    seq.saturating_add(${turn})`,
    "}",
    "```",
    "",
    `- Checked item A for turn ${turn}[^note-${turn}]`,
    `- Checked item B for turn ${turn}`,
    "",
    `[^note-${turn}]: Footnote details for turn ${turn}.`,
  ].join("\n");
}

let restoreCache: (() => void) | undefined;
afterEach(() => {
  restoreCache?.();
  restoreCache = undefined;
  clearWholeParsesForTest();
});

describe("turnRenderCache", () => {
  test("content hash keys distinguish text, messageAt, width, scale, and look", () => {
    expect(contentHash("hello world")).toBe(contentHash("hello world"));
    expect(contentHash("hello world")).not.toBe(contentHash("hello world!"));
    expect(markdownCacheKey("body", 1000)).not.toBe(markdownCacheKey("body", 2000));
    expect(markdownCacheKey("body", undefined)).not.toBe(markdownCacheKey("body", 1000));

    const row = { id: "r1", kind: "agent", version: 1, text: "same body" };
    const k1 = rowHeightCacheKey(row, 800, 1, "default");
    const k2 = rowHeightCacheKey({ ...row, id: "r999" }, 800, 1, "default");
    // Same content in another chat / fork shares the same content-hash key.
    expect(k1).toBe(k2);
    expect(k1).not.toBe(rowHeightCacheKey(row, 600, 1, "default"));
    expect(k1).not.toBe(rowHeightCacheKey(row, 800, 1.25, "default"));
    expect(k1).not.toBe(rowHeightCacheKey(row, 800, 1, "compact"));
    // Streaming rows are never keyed/persisted.
    expect(rowHeightCacheKey({ ...row, streaming: true }, 800, 1, "default")).toBeUndefined();
  });

  test("simulated relaunch hydrates markdown parses from disk with 0 chars re-parsed", async () => {
    const disk = createSimulatedDisk();
    const firstCache = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    restoreCache = setTurnRenderCacheForTest(firstCache);

    const turns = Array.from({ length: 40 }, (_, i) => ({
      id: `m-${i}`,
      kind: "agent",
      version: 1,
      text: richTurnMarkdown(i + 1),
      at: 1_700_000_000_000 + i * 1000,
    }));

    // Cold render: every turn parses from scratch and queues to disk.
    const coldBlocks = turns.map((turn) => {
      const parser = new IncrementalMarkdown();
      const blocks = parser.update(turn.text, { messageAt: turn.at });
      expect(parser.lastParsedLength).toBeGreaterThan(0);
      return blocks;
    });
    await firstCache.flush();
    expect(disk.store.size).toBe(40);

    // Simulate app relaunch / brand-new tab: empty L1 & empty in-memory wholeParses.
    clearWholeParsesForTest();
    const reopenedCache = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    restoreCache();
    restoreCache = setTurnRenderCacheForTest(reopenedCache);

    const hydrated = await reopenedCache.hydrateRows(turns, 800, 1, "default");
    expect(hydrated).toBe(40);

    // Every turn now hits disk-hydrated L1 with 0 chars parsed and identical blocks.
    turns.forEach((turn, idx) => {
      const parser = new IncrementalMarkdown();
      const warmBlocks = parser.update(turn.text, { messageAt: turn.at });
      expect(parser.lastParsedLength).toBe(0);
      expect(warmBlocks).toEqual(coldBlocks[idx]);
    });
    expect(reopenedCache.stats.mdHits).toBe(40);
    expect(reopenedCache.stats.mdMisses).toBe(0);
  });

  test("simulated relaunch hydrates row heights into KeptLayouts.seed and ignores modified content", async () => {
    const disk = createSimulatedDisk();
    const firstCache = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    restoreCache = setTurnRenderCacheForTest(firstCache);

    const rows = Array.from({ length: 15 }, (_, i) => ({
      id: `row-${i}`,
      kind: "agent",
      version: 1,
      text: `Rendered reply body ${i}`,
    }));
    const heights = new WeakMap<object, { width: number; height: number; scale: number }>();
    rows.forEach((row, i) => heights.set(row, { width: 760, height: 120 + i * 14, scale: 1 }));

    firstCache.putRowHeights(rows, heights, 760, 1, "look-a");
    await firstCache.flush();
    expect(disk.store.size).toBe(15);

    // Fresh process / tab: empty KeptLayouts + fresh TurnRenderCache hydrated from disk.
    const reopenedCache = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    restoreCache();
    restoreCache = setTurnRenderCacheForTest(reopenedCache);
    await reopenedCache.hydrateRows(rows, 760, 1, "look-a");

    const layouts = new KeptLayouts<unknown, (typeof rows)[number]>();
    // Clone row objects (as reopening a chat creates fresh row objects) and mutate one row's text.
    const reopenedRows = rows.map((row, i) => ({
      ...row,
      text: i === 7 ? "Edited reply text that invalidates hash" : row.text,
    }));
    const seeded = new WeakMap<(typeof rows)[number], { width: number; height: number; scale?: number }>();
    layouts.seed("session-1", reopenedRows, seeded, 1, { width: 760, lookKey: "look-a" });

    for (let i = 0; i < reopenedRows.length; i++) {
      if (i === 7) {
        expect(seeded.get(reopenedRows[i]!)).toBeUndefined();
      } else {
        expect(seeded.get(reopenedRows[i]!)?.height).toBe(120 + i * 14);
      }
    }
  });

  test("a chat's rows passed at each commit are asked of the disk once, also the keys it does not have", async () => {
    const disk = createSimulatedDisk();
    const asked: string[][] = [];
    const cache = new TurnRenderCache({
      backend: {
        ...disk,
        getMany: (keys) => {
          asked.push([...keys]);
          return disk.getMany(keys);
        },
      },
    });
    const rows = Array.from({ length: 4 }, (_, index) => ({
      id: `r${index}`,
      kind: "assistant",
      version: 1,
      text: richTurnMarkdown(index),
      at: 1_000 + index,
    }));
    // Nothing is on disk: every key is a miss.
    expect(await cache.hydrateRows(rows, 760, 1, "look")).toBe(0);
    expect(asked.map((keys) => keys.length)).toEqual([12]);
    // The same rows at the next commits (a reply streams under them): nothing is asked.
    await cache.hydrateRows(rows, 760, 1, "look");
    await cache.hydrateRows([...rows], 760.2, 1, "look");
    // The same text in new row objects (a chat opened again) has the same keys.
    await cache.hydrateRows(
      rows.map((row) => ({ ...row })),
      760,
      1,
      "look",
    );
    expect(asked.length).toBe(1);
    // A row that came is asked for itself only.
    const came = { id: "r4", kind: "assistant", version: 1, text: richTurnMarkdown(4), at: 1_004 };
    await cache.hydrateRows([...rows, came], 760, 1, "look");
    expect(asked.map((keys) => keys.length)).toEqual([12, 3]);
    // A streaming row is not asked, and is asked once it is done.
    const live = { id: "r5", kind: "assistant", version: 1, text: "Half an answ", streaming: true };
    await cache.hydrateRows([...rows, came, live], 760, 1, "look");
    expect(asked.length).toBe(2);
    await cache.hydrateRows(
      [...rows, came, { ...live, version: 2, text: "Half an answer.", streaming: false }],
      760,
      1,
      "look",
    );
    expect(asked.map((keys) => keys.length)).toEqual([12, 3, 2]);
    // Another width and another look have other heights: each row's height is asked, its parses are not.
    await cache.hydrateRows(rows, 600, 1, "look");
    await cache.hydrateRows(rows, 600, 1, "other look");
    expect(asked.map((keys) => keys.length).slice(3)).toEqual([4, 4]);
    expect(
      asked
        .slice(3)
        .flat()
        .every((key) => key.startsWith("row:")),
    ).toBe(true);
    // A row whose text changed in place has other keys.
    rows[0]!.text = `${rows[0]!.text}\n\nMore.`;
    await cache.hydrateRows(rows, 600, 1, "look");
    expect(asked.map((keys) => keys.length).slice(5)).toEqual([3]);
  });

  test("a divider drag reuses both Markdown keys while heights follow each width", async () => {
    const disk = createSimulatedDisk();
    let asked: readonly string[] = [];
    const cache = new TurnRenderCache({
      backend: {
        ...disk,
        getMany: (keys) => {
          asked = keys;
          return disk.getMany(keys);
        },
      },
    });
    const rows = Array.from({ length: 256 }, (_, i) => ({
      id: String(i),
      version: 1,
      text: `${i} ${"a".repeat(2048)}`,
      kind: "assistant",
      at: i % 2 ? 1000 + i : undefined,
    }));
    await cache.hydrateRows(rows, 760, 1, "look");
    for (let width = 759; width >= 740; width--) {
      await cache.hydrateRows(rows, width, 1, "look");
      expect(asked.length).toBe(rows.length);
      expect(rowHeightCacheKey(rows[0]!, width, 1, "look")).toBe(asked[0]!);
    }
    expect(cache.stats.mdKeyRows).toBe(rows.length);
    // Restoring a timestamp changes the Markdown key even while the row object survives.
    const row = rows[0]!;
    row.at = 1234;
    await cache.hydrateRows(rows, 740, 1, "look");
    expect(asked).toEqual([markdownCacheKey(row.text, row.at)]);
    expect(cache.stats.mdKeyRows).toBe(rows.length + 1);
  });

  test("a disk read that failed leaves its keys to ask again", async () => {
    const disk = createSimulatedDisk();
    let fails = true;
    let reads = 0;
    const cache = new TurnRenderCache({
      backend: {
        ...disk,
        getMany: (keys) => {
          reads += 1;
          return fails ? Promise.reject(new Error("disk")) : disk.getMany(keys);
        },
      },
    });
    const rows = [{ id: "r0", kind: "assistant", version: 1, text: richTurnMarkdown(0) }];
    expect(await cache.hydrateRows(rows, 760, 1, "look")).toBe(0);
    fails = false;
    await cache.hydrateRows(rows, 760, 1, "look");
    await cache.hydrateRows(rows, 760, 1, "look");
    expect(reads).toBe(2);
  });

  test("a height the memory dropped comes from the disk again, for the same row object", async () => {
    const disk = createSimulatedDisk();
    const row = { id: "r0", kind: "assistant", version: 1, text: richTurnMarkdown(0) };
    const others = [1, 2, 3].map((index) => ({
      id: `r${index}`,
      kind: "assistant",
      version: 1,
      text: richTurnMarkdown(index),
    }));
    const writer = new TurnRenderCache({ backend: disk });
    writer.putRowHeight(row, 760, 1, "look", { width: 760, height: 120 });
    await writer.flush();

    // A memory of two entries: another chat's rows push this row's height out.
    const cache = new TurnRenderCache({ backend: disk, l1MaxEntries: 2 });
    expect(await cache.hydrateRows([row], 760, 1, "look")).toBe(1);
    expect(cache.getRowHeight(row, 760, 1, "look")?.height).toBe(120);
    for (const other of others) cache.putRowHeight(other, 760, 1, "look", { width: 760, height: 40 });
    expect(cache.getRowHeight(row, 760, 1, "look")).toBeUndefined();
    expect(await cache.hydrateRows([row], 760, 1, "look")).toBe(1);
    expect(cache.getRowHeight(row, 760, 1, "look")?.height).toBe(120);
  });

  test("a record of no use to the cache is asked for once, like a key with no record", async () => {
    const disk = createSimulatedDisk();
    let reads = 0;
    const cache = new TurnRenderCache({
      backend: {
        ...disk,
        getMany: (keys) => {
          reads += 1;
          return disk.getMany(keys);
        },
      },
    });
    const row = { id: "r0", kind: "assistant", version: 1, text: richTurnMarkdown(0) };
    const key = rowHeightCacheKey(row, 760, 1, "look")!;
    disk.store.set(key, {
      key,
      schema: "v1",
      kind: "row",
      usedAt: 1,
      bytes: 64,
      payload: { width: "not-a-number", height: -5 } as never,
    });
    expect(await cache.hydrateRows([row], 760, 1, "look")).toBe(0);
    await cache.hydrateRows([row], 760, 1, "look");
    expect(reads).toBe(1);
    // The height the row draws replaces the record.
    cache.putRowHeight(row, 760, 1, "look", { width: 760, height: 120 });
    await cache.flush();
    expect(disk.store.get(key)?.payload).toEqual({ width: 760, height: 120 });
  });

  test("a height written after the disk said it has none is asked for once the memory drops it", async () => {
    const disk = createSimulatedDisk();
    const cache = new TurnRenderCache({ backend: disk, l1MaxEntries: 2 });
    const row = { id: "r0", kind: "assistant", version: 1, text: richTurnMarkdown(0) };
    const others = [1, 2, 3].map((index) => ({
      id: `r${index}`,
      kind: "assistant",
      version: 1,
      text: richTurnMarkdown(index),
    }));
    expect(await cache.hydrateRows([row], 760, 1, "look")).toBe(0);
    cache.putRowHeight(row, 760, 1, "look", { width: 760, height: 120 });
    await cache.flush();
    for (const other of others) cache.putRowHeight(other, 760, 1, "look", { width: 760, height: 40 });
    expect(cache.getRowHeight(row, 760, 1, "look")).toBeUndefined();
    expect(await cache.hydrateRows([row], 760, 1, "look")).toBe(1);
    expect(cache.getRowHeight(row, 760, 1, "look")?.height).toBe(120);
  });

  test("a height written while its read is in flight is not taken as absent from the disk", async () => {
    const disk = createSimulatedDisk();
    let release = () => {};
    const held = new Promise<void>((resolve) => (release = resolve));
    let reads = 0;
    const cache = new TurnRenderCache({
      backend: {
        ...disk,
        getMany: async (keys) => {
          reads += 1;
          // The first read answers from the disk as it was before the write.
          const found = await disk.getMany(keys);
          if (reads === 1) await held;
          return found;
        },
      },
      l1MaxEntries: 2,
    });
    const row = { id: "r0", kind: "assistant", version: 1, text: richTurnMarkdown(0) };
    const others = [1, 2, 3].map((index) => ({
      id: `r${index}`,
      kind: "assistant",
      version: 1,
      text: richTurnMarkdown(index),
    }));
    const first = cache.hydrateRows([row], 760, 1, "look");
    cache.putRowHeight(row, 760, 1, "look", { width: 760, height: 120 });
    await cache.flush();
    for (const other of others) cache.putRowHeight(other, 760, 1, "look", { width: 760, height: 40 });
    release();
    expect(await first).toBe(0);
    expect(cache.getRowHeight(row, 760, 1, "look")).toBeUndefined();
    expect(await cache.hydrateRows([row], 760, 1, "look")).toBe(1);
    expect(cache.getRowHeight(row, 760, 1, "look")?.height).toBe(120);
  });

  test("a row's height is found under the key of its text as it is now", () => {
    const cache = new TurnRenderCache({ backend: undefined });
    const row = { id: "r0", kind: "assistant", version: 1, text: richTurnMarkdown(0) };
    const height = { width: 760, height: 120 };
    cache.putRowHeight(row, 760, 1, "look", height);
    expect(cache.getRowHeight(row, 760, 1, "look")?.height).toBe(120);
    // The same text in another row object has the same key.
    expect(cache.getRowHeight({ ...row }, 760, 1, "look")?.height).toBe(120);
    expect(rowHeightCacheKey(row, 760, 1, "look", contentHash(row.text))).toBe(rowHeightCacheKey(row, 760, 1, "look")!);
    // The text changed in place: the height kept for the old text is not this row's.
    row.text = `${row.text}\n\nMore.`;
    expect(cache.getRowHeight(row, 760, 1, "look")).toBeUndefined();
  });

  test("enforces bounded L1 and L2 LRU limits and rejects corrupt or wrong-schema disk records", async () => {
    const disk = createSimulatedDisk();
    let clock = 1000;
    const cache = new TurnRenderCache({
      backend: disk,
      l1MaxEntries: 4,
      l2MaxEntries: 5,
      l2MaxBytes: 1024 * 1024,
      flushDelayMs: 1,
      now: () => (clock += 10),
    });

    for (let i = 0; i < 8; i++) {
      cache.putRowHeight({ id: `r-${i}`, kind: "agent", version: 1, text: `turn ${i}` }, 700, 1, "look", {
        width: 700,
        height: 100 + i,
      });
    }
    expect(cache.l1Size).toBeLessThanOrEqual(4);
    await cache.flush();
    await disk.prune(5, 1024 * 1024);
    expect(disk.store.size).toBeLessThanOrEqual(5);

    // Inject wrong-schema and corrupt-payload records into disk; hydration ignores them cleanly.
    const badKey = markdownCacheKey("corrupt body", undefined);
    disk.store.set(badKey, {
      key: badKey,
      schema: "v0-old",
      kind: "md",
      usedAt: 99999,
      bytes: 64,
      payload: { closed: [], closedEnd: 0, tail: [], closedFences: 0, fenceOpen: false },
    });
    const badRowKey = rowHeightCacheKey({ id: "b", kind: "agent", version: 1, text: "corrupt row" }, 700, 1, "look")!;
    disk.store.set(badRowKey, {
      key: badRowKey,
      schema: "v1",
      kind: "row",
      usedAt: 99999,
      bytes: 64,
      payload: { width: "not-a-number", height: -5 },
    });

    const fresh = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    const loaded = await fresh.hydrateRows(
      [
        { id: "a", kind: "agent", version: 1, text: "corrupt body" },
        { id: "b", kind: "agent", version: 1, text: "corrupt row" },
      ],
      700,
      1,
      "look",
    );
    expect(loaded).toBe(0);
    expect(fresh.getMarkdownParse("corrupt body", undefined)).toBeUndefined();
  });

  test("before vs after parse cost on 200 rich markdown turns", async () => {
    const disk = createSimulatedDisk();
    const cache = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    restoreCache = setTurnRenderCacheForTest(cache);
    const turns = Array.from({ length: 200 }, (_, i) => ({
      id: `t-${i}`,
      kind: "agent",
      version: 1,
      text: richTurnMarkdown(i + 1),
    }));

    const t0 = performance.now();
    let coldChars = 0;
    for (const turn of turns) {
      const p = new IncrementalMarkdown();
      p.update(turn.text);
      coldChars += p.lastParsedLength;
    }
    const coldMs = performance.now() - t0;
    await cache.flush();

    clearWholeParsesForTest();
    const reopened = new TurnRenderCache({ backend: disk, flushDelayMs: 1 });
    restoreCache();
    restoreCache = setTurnRenderCacheForTest(reopened);
    await reopened.hydrateRows(turns, 800, 1, "default");

    const t1 = performance.now();
    let warmChars = 0;
    for (const turn of turns) {
      const p = new IncrementalMarkdown();
      p.update(turn.text);
      warmChars += p.lastParsedLength;
    }
    const warmMs = performance.now() - t1;

    expect(coldChars).toBeGreaterThan(50_000);
    expect(warmChars).toBe(0);
    expect(warmMs).toBeLessThan(coldMs);
    console.log(
      `TURN_RENDER_CACHE_BENCH turns=200 cold_ms=${coldMs.toFixed(2)} warm_ms=${warmMs.toFixed(2)} cold_chars=${coldChars} warm_chars=${warmChars}`,
    );
  });
});
