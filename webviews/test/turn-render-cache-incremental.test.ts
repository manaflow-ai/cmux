// l10n-allow-file: incremental putRowHeights and hydrateRows equivalence and O(1) streaming tests.
import { describe, expect, test } from "bun:test";
import { noteRemeasuredHeight } from "../src/agent-session/acpmux/conversation/heightChanges";
import { noteKeptPrefix } from "../src/agent-session/acpmux/conversation/prefixFlatMap";
import {
  TurnRenderCache,
  type CacheableRow,
  type DiskRecord,
  type RenderCacheDiskBackend,
} from "../src/agent-session/acpmux/conversation/turnRenderCache";
import type { RowHeight } from "../src/agent-session/acpmux/conversation/keptLayouts";

function createDisk() {
  const store = new Map<string, DiskRecord>();
  const getCalls: string[][] = [];
  const backend: RenderCacheDiskBackend = {
    async getMany(keys) {
      getCalls.push([...keys]);
      const out: DiskRecord[] = [];
      for (const k of keys) {
        const rec = store.get(k);
        if (rec) out.push(rec);
      }
      return out;
    },
    async putMany(records) {
      for (const rec of records) store.set(rec.key, rec);
    },
    async prune() {},
  };
  return { store, getCalls, backend };
}

describe("TurnRenderCache incremental streaming fast path", () => {
  test("putRowHeights skips settled immutable prefixes in O(1) while catching edge updates, tail finishes, mutations, and L1 evictions", async () => {
    const disk = createDisk();
    const cache = new TurnRenderCache({ backend: disk.backend, l1MaxEntries: 4096 });
    const heights = new WeakMap<object, RowHeight>();
    let prefixTextReads = 0;

    // 500 finished turns with a getter on row 0..498 to prove O(1) prefix skipping does not re-scan settled rows.
    const base: CacheableRow[] = Array.from({ length: 500 }, (_, i) => {
      const value = `Finished reply turn ${i} with steady content.`;
      const row: CacheableRow = {
        id: `r-${i}`,
        kind: "assistant",
        version: 1,
        get text() {
          if (i < 499) prefixTextReads += 1;
          return value;
        },
      };
      heights.set(row, { width: 760, height: 80 + (i % 10) * 12, scale: 1 });
      return row;
    });

    const live0: CacheableRow = { id: "live", kind: "assistant", version: 1, text: "Streaming...", streaming: true };
    let rows: CacheableRow[] = [...base, live0];
    cache.putRowHeights(rows, heights, 760, 1, "look");
    await cache.flush();
    expect(disk.store.size).toBe(500);

    // Stream 50 token updates to the tail row: settled prefix rows 0..498 must NOT be rescanned.
    prefixTextReads = 0;
    for (let t = 2; t <= 51; t += 1) {
      const next = rows.slice();
      next[next.length - 1] = {
        id: "live",
        kind: "assistant",
        version: t,
        text: `Streaming token ${t}`,
        streaming: true,
      };
      noteKeptPrefix(next, rows, rows.length - 1, true);
      cache.putRowHeights(next, heights, 760, 1, "look");
      rows = next;
    }
    expect(prefixTextReads).toBe(0);

    // When a footer appends after row 499 and changes row 499's height (edge change), putRowHeights catches it.
    heights.set(base[499]!, { width: 760, height: 222, scale: 1 });
    const withFooter = [...base, { id: "footer-499", kind: "turnSummary", version: 1 }];
    noteKeptPrefix(withFooter, rows, 500, true);
    cache.putRowHeights(withFooter, heights, 760, 1, "look");
    await cache.flush();
    expect(cache.getRowHeight(base[499]!, 760, 1, "look")?.height).toBe(222);

    // When the streaming row finishes and gets a height, it is recorded immediately.
    const finishedLive: CacheableRow = {
      id: "live",
      kind: "assistant",
      version: 52,
      text: "Final completed answer.",
      streaming: false,
    };
    heights.set(finishedLive, { width: 760, height: 144, scale: 1 });
    const afterFinish = [...withFooter, finishedLive];
    noteKeptPrefix(afterFinish, withFooter, withFooter.length, true);
    cache.putRowHeights(afterFinish, heights, 760, 1, "look");
    await cache.flush();
    expect(cache.getRowHeight(finishedLive, 760, 1, "look")?.height).toBe(144);

    // Same-array reference mutation to `heights` is still caught (no blind skip on `rows === prevRows`).
    heights.set(base[0]!, { width: 760, height: 333, scale: 1 });
    cache.putRowHeights(afterFinish, heights, 760, 1, "look");
    await cache.flush();
    expect(cache.getRowHeight(base[0]!, 760, 1, "look")?.height).toBe(333);

    // After clearMemory (or L1 eviction), settled prefix resets and rows are re-recorded.
    cache.clearMemory();
    const afterClear = [...afterFinish, { id: "live-2", kind: "assistant", version: 1, text: "Next", streaming: true }];
    noteKeptPrefix(afterClear, afterFinish, afterFinish.length, true);
    cache.putRowHeights(afterClear, heights, 760, 1, "look");
    expect(cache.getRowHeight(base[0]!, 760, 1, "look")?.height).toBe(333);
  });

  test("hydrateRows skips settled immutable prefixes in O(1) during live streaming and still hydrates newly finished rows", async () => {
    const disk = createDisk();
    const cache = new TurnRenderCache({ backend: disk.backend, l1MaxEntries: 4096 });
    let prefixTextReads = 0;

    const base: (CacheableRow & { at?: number })[] = Array.from({ length: 400 }, (_, i) => {
      const value = `Turn ${i} body text.`;
      return {
        id: `h-${i}`,
        kind: "assistant",
        version: 1,
        at: 1000 + i,
        get text() {
          prefixTextReads += 1;
          return value;
        },
      };
    });

    let rows: (CacheableRow & { at?: number })[] = [
      ...base,
      { id: "live", kind: "assistant", version: 1, text: "Half", streaming: true },
    ];
    await cache.hydrateRows(rows, 760, 1, "look");
    // Second call with settled rows advances settledPrefix across base.
    await cache.hydrateRows(rows, 760, 1, "look");
    expect(disk.getCalls.length).toBe(1);

    // Stream 60 token deltas: prefix rows 0..399 are skipped completely in O(1).
    prefixTextReads = 0;
    for (let t = 2; t <= 61; t += 1) {
      const next = rows.slice();
      next[next.length - 1] = {
        id: "live",
        kind: "assistant",
        version: t,
        text: `Half token ${t}`,
        streaming: true,
      };
      noteKeptPrefix(next, rows, rows.length - 1, true);
      expect(await cache.hydrateRows(next, 760, 1, "look")).toBe(0);
      rows = next;
    }
    expect(prefixTextReads).toBe(0);
    expect(disk.getCalls.length).toBe(1);

    // When the streaming row finishes, hydrateRows asks disk ONLY for that newly finished row.
    const finished = rows.slice();
    finished[finished.length - 1] = {
      id: "live",
      kind: "assistant",
      version: 62,
      text: "Done reply.",
      streaming: false,
    };
    noteKeptPrefix(finished, rows, rows.length - 1, true);
    await cache.hydrateRows(finished, 760, 1, "look");
    expect(disk.getCalls.length).toBe(2);
    expect(disk.getCalls[1]!.length).toBe(2);
  });
});

test("an oversized height batch does not evict and queue its own settled rows again on every token", async () => {
  const disk = createDisk();
  let enqueued = 0;
  const cache = new TurnRenderCache({ backend: disk.backend, l1MaxEntries: 3, now: () => ++enqueued });
  const heights = new WeakMap<object, RowHeight>();
  const finished = Array.from({ length: 12 }, (_, i) => {
    const row = { id: String(i), kind: "assistant", version: 1, text: "Reply " + i };
    heights.set(row, { width: 760, height: 50 + i });
    return row;
  });
  const live = { id: "live", version: 1, text: "a", streaming: true };
  const rows = [...finished, live];
  cache.putRowHeights(rows, heights, 760, 1, "look");
  await cache.flush();
  expect(enqueued).toBe(finished.length);
  const next = [...finished, { ...live, version: 2, text: "ab" }];
  noteKeptPrefix(next, rows, finished.length);
  cache.putRowHeights(next, heights, 760, 1, "look");
  expect(enqueued).toBe(finished.length);
  expect(cache.l1Size).toBe(3);

  const last = finished.at(-1)!;
  heights.set(last, { width: 760, height: 90 });
  const appended = [...finished, { id: "footer", version: 1 }];
  noteKeptPrefix(appended, next, finished.length);
  cache.putRowHeights(appended, heights, 760, 1, "look");
  expect(cache.getRowHeight(last, 760, 1, "look")?.height).toBe(90);
  await cache.flush();
  expect(disk.store.size).toBe(finished.length);
  const reopened = new TurnRenderCache({ backend: disk.backend });
  await reopened.hydrateRows(finished, 760, 1, "look");
  for (const row of finished) expect(reopened.getRowHeight(row, 760, 1, "look")).toEqual(heights.get(row));
});

test("rewinding an oversized chat rechecks the newly exposed edge and honors later trims", async () => {
  const disk = createDisk();
  const cache = new TurnRenderCache({ backend: disk.backend, l1MaxEntries: 2 });
  const heights = new WeakMap<object, RowHeight>();
  const rows = Array.from({ length: 12 }, (_, i) => {
    const row = { id: String(i), version: 1, text: "Reply " + i };
    heights.set(row, { width: 760, height: 50 });
    return row;
  });
  cache.putRowHeights(rows, heights, 760, 1, "look");
  const kept = rows.slice(0, 2);
  const edge = kept.at(-1)!;
  heights.set(edge, { width: 760, height: 72 });
  cache.putRowHeights(kept, heights, 760, 1, "look");
  for (const row of kept) expect(cache.getRowHeight(row, 760, 1, "look")).toEqual(heights.get(row));
  cache.trimL1(0, 0);
  cache.putRowHeights([...kept], heights, 760, 1, "look");
  for (const row of kept) expect(cache.getRowHeight(row, 760, 1, "look")).toEqual(heights.get(row));
  await cache.flush();
});

test("an exact remembered width wins over a nearby width and keeps the new state even at equal height", async () => {
  const disk = createDisk();
  const cache = new TurnRenderCache({ backend: disk.backend });
  const row = { id: "reply", version: 1, text: "Result" };
  const heights = new WeakMap<object, RowHeight>();
  heights.set(row, { width: 760, height: 80, scale: 1.25 });
  cache.putRowHeights([row], heights, 760, 1.25, "look");
  await cache.flush();

  const measured = {
    width: 760.25,
    height: 64,
    scale: 1.25,
    edge: "footer",
    open: "m",
    older: [
      { width: 710, height: 96 },
      { width: 760, height: 80 },
    ],
  };
  heights.set(row, measured);
  noteRemeasuredHeight(heights, 0, 760);
  cache.putRowHeights([row], heights, 760, 1.25, "look");
  await cache.flush();
  cache.clearMemory();
  await cache.hydrateRows([row], 760, 1.25, "look");
  expect(cache.getRowHeight(row, 760, 1.25, "look")).toEqual({
    width: 760,
    height: 80,
    scale: 1.25,
    edge: "footer",
    open: "m",
  });
  expect(heights.get(row)).toBe(measured);
  expect(measured.width).toBe(760.25);
});
