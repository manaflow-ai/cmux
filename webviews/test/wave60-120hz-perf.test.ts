import { describe, expect, test } from "bun:test";
import { ActionTrace } from "../src/agent-session/acpmux/actionTrace";
import { FlickerLog, type FlickerEvent } from "../src/agent-session/acpmux/flickerLog";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";
import { AcpmuxPerf } from "../src/agent-session/acpmux/perf";
import { PerfReporter, type PerfReporterEnv } from "../src/agent-session/acpmux/perfReporter";
import { KeptRowKeys } from "../src/agent-session/acpmux/rows/keptKeys";
import { AcpWireLog } from "../src/agent-session/acpmux/wire";

function makeRow(id: string, text: string, kind: AcpmuxRow["kind"] = "assistant"): AcpmuxRow {
  return { id, kind, text, version: 1, at: 0 };
}

describe("Wave 60 — O(1) bounded rings & zero-shift row key matching across acpmux", () => {
  test("KeptRowKeys: matches duplicate rows in FIFO order with 0 Array.shift() and returns input array unchanged when no keys apply", () => {
    const keys = new KeptRowKeys();
    const before: AcpmuxRow[] = [];
    const after: AcpmuxRow[] = [];
    for (let i = 0; i < 40; i += 1) {
      before.push(makeRow(`store-${i}`, "same-reply"));
      after.push(makeRow(`v1-${i}`, "same-reply"));
    }
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      const drawn = keys.draw("chat-1", after, before);
      expect(shifts).toBe(0);
      expect(drawn.length).toBe(40);
      for (let i = 0; i < 40; i += 1) {
        expect(drawn[i]!.frame).toBe(`store-${i}`);
      }
      // Subsequent frame with unrelated rows returns the exact input array reference (no output array allocation).
      const fresh = [makeRow("new-1", "brand-new"), makeRow("new-2", "another")];
      expect(keys.draw("chat-1", fresh)).toBe(fresh);
      // Frame where rows already carry frames also returns the exact input array reference.
      expect(keys.draw("chat-1", drawn)).toBe(drawn);
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("FlickerLog: circular ring preserves newest MAX_HELD events in oldest-first order with exact dropped count and 0 Array.shift()", () => {
    const batches: FlickerEvent[][] = [];
    let flushFn: (() => void) | undefined;
    let tick = 1000;
    const log = new FlickerLog(
      (events) => batches.push(events),
      () => (tick += 1),
      (run) => {
        flushFn = run;
      },
    );
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      for (let i = 0; i < 100; i += 1) {
        log.record("long-frame", { seq: i });
      }
      expect(shifts).toBe(0);
      expect(flushFn).toBeDefined();
      flushFn!();
      expect(batches.length).toBe(1);
      const events = batches[0]!;
      expect(events.length).toBe(64);
      expect(events[0]!.seq).toBe(36);
      expect(events[0]!.dropped).toBe(36);
      expect(events[63]!.seq).toBe(99);
      // Subsequent cycle after flush starts fresh without stale dropped counts.
      log.record("long-frame", { seq: 100 });
      flushFn!();
      expect(batches.length).toBe(2);
      expect(batches[1]!.length).toBe(1);
      expect(batches[1]![0]!.seq).toBe(100);
      expect(batches[1]![0]!.dropped).toBeUndefined();
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("ActionTrace: circular ring wraps cleanly past HELD_SPANS (256) in oldest-first order with 0 Array.shift()", async () => {
    const trace = new ActionTrace();
    const sent: Array<{ spans: Array<{ name: string }> }> = [];
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      for (let i = 0; i < 310; i += 1) {
        trace.pageMark(`stage-${i}`, 1000 + i);
      }
      expect(shifts).toBe(0);
      trace.connect(async (method, params) => {
        if (method === "_acpmux/trace/status") return { enabled: true };
        if (method === "_acpmux/trace/spans") sent.push(params as { spans: Array<{ name: string }> });
        return {};
      });
      await Promise.resolve();
      await Promise.resolve();
      await Promise.resolve();
      expect(sent.length).toBe(1);
      const spans = sent[0]!.spans;
      expect(spans.length).toBe(256);
      expect(spans[0]!.name).toBe("page_open.origin_to_stage-54");
      expect(spans[255]!.name).toBe("page_open.origin_to_stage-309");
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("PerfReporter: circular ring holds newest 256 frames in FIFO order with 0 Array.shift() and zero-alloc tokenCame()", () => {
    const perf = new AcpmuxPerf();
    const wire = new AcpWireLog(
      () => 0,
      () => 0,
    );
    let nowMs = 100;
    const env: PerfReporterEnv = {
      perf,
      wire,
      now: () => nowMs,
      wall: () => 1_700_000_000_000 + nowMs,
      every: () => 1,
      stopEvery: () => {},
      frame: (run) => {
        run(nowMs);
        return 1;
      },
      cancelFrame: () => {},
      afterPaint: (run) => run(),
      observe: () => undefined,
    };
    const reporter = new PerfReporter(env);
    reporter.setOn(true);
    const origShift = Array.prototype.shift;
    const origFilter = Array.prototype.filter;
    let shifts = 0;
    let filters = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      for (let i = 1; i <= 300; i += 1) {
        reporter.longFrame(100 + i);
      }
      expect(shifts).toBe(0);
      // Streaming tokens with no waiting sends allocate 0 arrays via Array.prototype.filter.
      Array.prototype.filter = function (
        this: unknown[],
        predicate: Parameters<typeof origFilter>[0],
        thisArg?: unknown,
      ) {
        filters += 1;
        return origFilter.call(this, predicate, thisArg);
      } as typeof Array.prototype.filter;
      for (let i = 0; i < 50; i += 1) reporter.tokenCame(nowMs + i);
      expect(filters).toBe(0);
      Array.prototype.filter = origFilter;

      nowMs += 500;
      const report = reporter.buildReport();
      expect(report).toBeDefined();
      expect(report!.frames.length).toBe(256);
      expect(report!.frames[0]).toBe(145);
      expect(report!.frames[255]).toBe(400);
      reporter.setOn(false);
    } finally {
      Array.prototype.shift = origShift;
      Array.prototype.filter = origFilter;
    }
  });
});
