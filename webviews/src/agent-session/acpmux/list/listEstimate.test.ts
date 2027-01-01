// l10n-allow-file: unit tests for ListEstimator live partial resize and settle behavior.
import { describe, expect, test } from "bun:test";
import { importWithDom } from "../../../../test/support/importWithDom";
import type { AcpmuxRow } from "../model";
import type { DiskRecord } from "../conversation/turnRenderCache";
import type { NativeRegistry } from "../rows/rowProps";

const { ListEstimator } = await importWithDom(() => import("./listEstimate"));
const { layoutWork } = await importWithDom(() => import("../conversation/layoutCarry"));

function makeRows(count: number): AcpmuxRow[] {
  return Array.from({ length: count }, (_, i) => ({
    id: `r-${i}`,
    version: 1,
    at: 1000 + i,
    kind: i % 2 === 0 ? "user" : "assistant",
    text:
      i % 2 === 0
        ? `Question ${i}: what changed on the branch?`
        : `Answer ${i}: detailed response that wraps at narrow widths `.repeat(2 + (i % 3)),
  }));
}

function makeCountingRegistry() {
  let calls = 0;
  const measure = (_row: AcpmuxRow, width: number) => {
    calls += 1;
    return Math.ceil(12_000 / Math.max(100, width)) * 20;
  };
  const registry = {
    user: { measure },
    assistant: { measure },
  } as unknown as NativeRegistry;
  return {
    registry,
    get calls() {
      return calls;
    },
    reset() {
      calls = 0;
    },
  };
}

describe("ListEstimator live partial resize", () => {
  test("width changes with a mounted window measure only O(mounted) rows and settle cleanly", () => {
    const rows = makeRows(1000);
    const counter = makeCountingRegistry();
    const estimator = new ListEstimator();
    const source = { registry: counter.registry, sessionId: "chat-1", look: "default", attachments: "inline" };

    // Initial full layout at 900px measures all 1,000 rows.
    const initial = estimator.estimate(rows, 900, source, undefined, { settleToken: 0 });
    expect(counter.calls).toBe(rows.length);
    expect(estimator.isPartial()).toBe(false);

    // Record the mounted tail window (16 mounted rows -> ±24 buffer = 40 rows max).
    estimator.noteMounted("chat-1", rows, 984, 1000);

    // Drag across 10 widths: each frame must measure only the buffered window (~40 rows), not 1,000.
    counter.reset();
    const walkedBefore = layoutWork.walked;
    let lastLayout = initial;
    for (let step = 1; step <= 10; step += 1) {
      const width = 900 - step * 40;
      lastLayout = estimator.estimate(rows, width, source, undefined, { settleToken: 0 });
      expect(estimator.isPartial()).toBe(true);
    }
    const dragMeasures = counter.calls;
    const dragWalked = layoutWork.walked - walkedBefore;
    expect(dragMeasures).toBeLessThanOrEqual(10 * 40);
    expect(dragWalked).toBeLessThanOrEqual(10 * 40);

    // Repeated identical render during live resize (e.g. React StrictMode) reuses the partial layout.
    counter.reset();
    const repeated = estimator.estimate(rows, 500, source, undefined, { settleToken: 0 });
    expect(repeated).toBe(lastLayout);
    expect(counter.calls).toBe(0);
    expect(estimator.isPartial()).toBe(true);

    // Settle pass (settleToken increments): clears `partial`, never uses the partial layout as a
    // `previous` base, stays O(mounted) via `near.all` + `LayoutCarry`, and reuses measured near rows.
    counter.reset();
    const settleWalkedBefore = layoutWork.walked;
    const settled = estimator.estimate(rows, 500, source, undefined, { settleToken: 1 });
    expect(estimator.isPartial()).toBe(false);
    expect(counter.calls).toBe(0);
    expect(layoutWork.walked - settleWalkedBefore).toBeLessThanOrEqual(40);
    // Near rows reflect the settled 500px width; offscreen rows kept their prior heights.
    const expected500 = Math.ceil(12_000 / 500) * 20;
    const expected900 = Math.ceil(12_000 / 900) * 20;
    expect(settled.heights[999]).toBe(expected500);
    expect(settled.heights[0]).toBe(expected900);

    // Follow-up append at the settled width uses `previous` cleanly in O(1).
    counter.reset();
    const nextRows = [...rows, { id: "r-1000", version: 1, at: 2001, kind: "assistant", text: "New reply" }];
    const appended = estimator.estimate(nextRows, 500, source, undefined, { settleToken: 1 });
    expect(counter.calls).toBeLessThanOrEqual(2);
    expect(appended.heights[1000]).toBe(expected500);
  });

  test("short chats and callers without a mounted window still measure whole immediately", () => {
    const smallRows = makeRows(40);
    const counter = makeCountingRegistry();
    const estimator = new ListEstimator();
    const source = { registry: counter.registry, sessionId: "small", look: "default", attachments: "inline" };

    estimator.estimate(smallRows, 900, source);
    estimator.noteMounted("small", smallRows, 24, 40);
    counter.reset();
    estimator.estimate(smallRows, 500, source);
    expect(estimator.isPartial()).toBe(false);
    expect(counter.calls).toBe(smallRows.length);

    // Large chat without `noteMounted` also measures whole (backwards-compatible default).
    const largeRows = makeRows(400);
    const noWindow = new ListEstimator();
    const bigSource = { registry: counter.registry, sessionId: "large", look: "default", attachments: "inline" };
    noWindow.estimate(largeRows, 900, bigSource);
    counter.reset();
    noWindow.estimate(largeRows, 500, bigSource);
    expect(noWindow.isPartial()).toBe(false);
    expect(counter.calls).toBe(largeRows.length);
  });
});

test.each(["single", "repeated"])("a %s drag persists the open row at its settled width", async (drag) => {
  const { setMessageOpened } = await import("../conversation/incomingOpened");
  const { setTurnRenderCacheForTest, TurnRenderCache } = await import("../conversation/turnRenderCache");
  const { heightLook } = await import("./listEstimate");
  const { gridScale } = await import("../transcriptGrid");
  const disk = new Map<string, DiskRecord>();
  let writes = 0;
  const cache = new TurnRenderCache({
    l1MaxEntries: 32,
    backend: {
      async getMany(keys) {
        return keys.flatMap((key) => disk.get(key) ?? []);
      },
      async putMany(records) {
        writes += records.length;
        for (const record of records) disk.set(record.key, record);
      },
      async prune() {},
    },
  });
  const restore = setTurnRenderCacheForTest(cache);
  const estimator = new ListEstimator();
  const sessionId = "resize-open-message-" + drag;
  const source = { registry: {} as NativeRegistry, sessionId, look: "default", attachments: "inline" };
  const rows = makeRows(160);
  const text = Array.from({ length: 15 }, (_, i) => "Report line " + i).join("\n");
  const message: AcpmuxRow = {
    id: "message",
    version: 1,
    at: 1140,
    kind: "user",
    text,
    incoming: { kind: "message", message: { name: "worker", text, raw: text } },
  };
  rows[140] = message;
  const cached = () => cache.getRowHeight(message, 760, gridScale(), heightLook(source));
  try {
    const closed = estimator.estimate(rows, 760, source).heights[140]!;
    estimator.record();
    await cache.flush();
    expect(cached()?.height).toBe(closed);
    estimator.noteMounted(sessionId, rows, 136, 144);
    setMessageOpened(sessionId, message.id, true);
    // Persistence is deferred during a drag. A new turn lands before the width settles.
    estimator.estimate(rows, 710, source);
    estimator.record({ persist: false });
    const appended = [...rows, { id: "next", version: 1, at: 1160, kind: "user", text: "Next question" }];
    // A second return to 760 uses the older sample without promoting it.
    for (const width of drag === "single" ? [760] : [760, 690, 760]) {
      estimator.estimate(appended, width, source);
      estimator.record({ persist: false });
    }
    const open = estimator.estimate(appended, 760, source, undefined, { settleToken: 1 }).heights[140]!;
    writes = 0;
    estimator.persistHeights();
    await cache.flush();
    expect(open).toBeGreaterThan(closed);
    expect(cached()?.height).toBe(open);
    const expected = { width: 760, height: open, scale: gridScale(), open: "m", edge: "+before-reply-plain" };
    expect(cached()).toEqual(expected);
    expect(writes).toBeLessThanOrEqual(3);
    cache.clearMemory();
    await cache.hydrateRows([message], 760, gridScale(), heightLook(source));
    expect(cached()).toEqual(expected);
  } finally {
    setMessageOpened(sessionId, message.id, false);
    restore();
  }
});
