import { describe, expect, test } from "bun:test";
import {
  FrameBudgetState,
  HEALTHY_FOR,
  MISSED_ENTER_MS,
  SUSTAINED_MS,
  WINDOW,
} from "../src/agent-session/acpmux/conversation/frameBudget";
import { createDocumentPump } from "../src/agent-session/acpmux/documentPump";
import { AcpmuxPerf } from "../src/agent-session/acpmux/perf";
import { createLanes, type LanesEnv } from "../src/agent-session/acpmux/schedule/lanes";

describe("Wave 59 — O(1) circular ring buffers and head-cursor queues across acpmux", () => {
  test("AcpmuxPerf: spanFrames circular ring wraps cleanly past ring.capacity with 0 Array.shift()", () => {
    const perf = new AcpmuxPerf();
    perf.enabled = true;
    const cap = perf.ring.capacity;
    perf.resetFrames();
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      perf.markFrame(0, false);
      for (let i = 1; i <= cap + 25; i += 1) {
        if (i === cap + 25) perf.span("hot.step", 4.5);
        perf.markFrame(i * 16, false);
      }
      expect(shifts).toBe(0);
      const stats = perf.stats(true) as {
        frames: number;
        spans: Record<string, { max_ms: number }>;
        samples: Array<{ spans: Record<string, number> }>;
      };
      expect(stats.frames).toBe(cap);
      expect(stats.spans["hot.step"]?.max_ms).toBe(4.5);
      expect(stats.samples[stats.samples.length - 1]?.spans["hot.step"]).toBe(4.5);
      expect(stats.samples[0]?.spans["hot.step"]).toBeUndefined();
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("FrameBudgetState: head-cursor window evicts expired misses and enters/exits minimal mode with 0 Array.shift()", () => {
    const budget = new FrameBudgetState();
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Push 50 tiny misses below MISSED_ENTER_MS across the sliding window, exercising head-cursor eviction & compaction.
      let t = 0;
      for (let i = 0; i < 50; i += 1) {
        t += 50;
        budget.frame(35, t);
      }
      // Jump past WINDOW so all 50 expire in O(N) without any shift.
      t += WINDOW + 100;
      expect(budget.frame(8, t)).toBe(false);
      expect(budget.minimal).toBe(false);

      // Sustained misses push over MISSED_ENTER_MS across >= SUSTAINED_MS -> enters minimal.
      const gapMs = Math.ceil(MISSED_ENTER_MS / 3) + 40;
      const dt = Math.ceil(SUSTAINED_MS / 3) + 10;
      let entered = false;
      for (let i = 0; i < 6; i += 1) {
        t += dt;
        if (budget.frame(gapMs, t)) entered = true;
      }
      expect(entered).toBe(true);
      expect(budget.minimal).toBe(true);

      // Healthy frames for HEALTHY_FOR exit minimal mode.
      t += 16;
      budget.frame(8, t);
      t += HEALTHY_FOR + 16;
      expect(budget.frame(8, t)).toBe(true);
      expect(budget.minimal).toBe(false);
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("documentPump: drains 80 queued batches in FIFO order with deduplication and 0 Array.shift()", () => {
    const applied: number[] = [];
    const taken: number[] = [];
    let scheduledFrame: (() => void) | undefined;
    const env: LanesEnv = {
      now: () => 0,
      requestFrame: (cb) => {
        scheduledFrame = cb;
      },
      postTask: (cb) => cb(),
      setTimer: () => () => {},
      hidden: () => false,
      listen: () => () => {},
      reportError: (err) => {
        throw err;
      },
    };
    const lanes = createLanes(env);
    type Batch = { id: number; changes: number[] };
    const pump = createDocumentPump<Batch, number, { items: number[] }, number[]>({
      globalKey: "__wave59TestPump",
      frameKey: "wave59",
      key: (b) => b.id,
      parse: (line) => line as number,
      makePart: () => [],
      route: (change, hosts, parts) => {
        for (const host of hosts) {
          let list = parts.get(host);
          if (!list) parts.set(host, (list = []));
          list.push(change);
        }
      },
      commit: (host, part) => {
        host.items.push(...part);
        applied.push(...part);
      },
      take: (_post, batch) => {
        taken.push(batch.id);
      },
    });
    const host = { items: [] as number[] };
    pump.add(host, async () => undefined);
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      for (let i = 1; i <= 80; i += 1) {
        pump.receive({ id: i, changes: [i] }, lanes);
      }
      // Duplicate of a queued batch must be ignored.
      pump.receive({ id: 40, changes: [40] }, lanes);
      scheduledFrame?.();
      expect(applied.length).toBe(80);
      expect(applied[0]).toBe(1);
      expect(applied[79]).toBe(80);
      expect(taken.length).toBe(80);
      expect(shifts).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      pump.reset();
      lanes.dispose();
    }
  });
});
