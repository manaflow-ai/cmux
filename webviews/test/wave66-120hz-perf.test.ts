import { describe, expect, test } from "bun:test";
import {
  judgeFrame,
  liveExpectations,
  newJudgeState,
  resetLayoutWatch,
  type WatchFrame,
} from "../src/agent-session/acpmux/conversation/layoutWatch";
import { pendingMessagesRow, withWaitingRows } from "../src/agent-session/acpmux/conversation/pendingMessages";
import { followTrace } from "../src/agent-session/acpmux/followTrace";
import type { AcpmuxRow } from "../src/agent-session/acpmux/model";

function makeFrame(frame: number, at: number, top: number): WatchFrame {
  return {
    frame,
    at,
    scrollTop: 0,
    order: ["r1"],
    rows: new Map([["r1", { top, height: 40, tag: "DIV" }]]),
    streaming: false,
  };
}

describe("Wave 66 — Zero-alloc 120Hz layoutWatch & O(1) rings across followTrace, pendingMessages, and chatSnapshot", () => {
  test("followTrace: circular rings wrap past cap with exact setsAgo and oldest-first snapshot order and 0 Array.shift()", () => {
    const origShift = Array.prototype.shift;
    let shifts = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    try {
      // Push 30 targets (> 16 cap) -> newest 16 are [1400..2900].
      for (let i = 0; i < 30; i += 1) followTrace.set(i * 100);
      // Match newest (2900) -> setsAgo 0; match 3 ago (2600) -> setsAgo 3; evicted (100) -> null.
      followTrace.stopped({ top: 2900, previous: 2800, latest: 2900, scrollHeight: 4000, clientHeight: 800 });
      followTrace.stopped({ top: 2600, previous: 2500, latest: 2900, scrollHeight: 4000, clientHeight: 800 });
      followTrace.stopped({ top: 100, previous: 0, latest: 2900, scrollHeight: 4000, clientHeight: 800 });
      for (let i = 0; i < 25; i += 1) followTrace.armed(`wave66-path-${i}`, null, i * 10);
      expect(shifts).toBe(0);
      const snap = followTrace.snapshot();
      const recentStops = snap.stops.slice(-3);
      expect(recentStops[0]!.setsAgo).toBe(0);
      expect(recentStops[1]!.setsAgo).toBe(3);
      expect(recentStops[2]!.setsAgo).toBeNull();
      expect(snap.arms.length).toBe(20);
      expect(snap.arms[0]!.path).toBe("wave66-path-5");
      expect(snap.arms[19]!.path).toBe("wave66-path-24");
    } finally {
      Array.prototype.shift = origShift;
    }
  });

  test("layoutWatch: liveExpectations and judgeFrame run with 0 Array.filter calls when no expectations are active", () => {
    resetLayoutWatch();
    const state = newJudgeState();
    const f1 = makeFrame(1, 100, 0);
    const f2 = makeFrame(2, 108, 0);
    const origFilter = Array.prototype.filter;
    let filters = 0;
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filters += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    try {
      expect(liveExpectations(108).length).toBe(0);
      const flags = judgeFrame(f1, f2, { inputAt: -Infinity, expects: [], state });
      expect(flags.length).toBe(0);
      expect(filters).toBe(0);
    } finally {
      Array.prototype.filter = origFilter;
      resetLayoutWatch();
    }
  });

  test("pendingMessages: withWaitingRows ring and pendingMessagesRow run with 0 Array.shift / Array.filter calls", () => {
    const waitingRow: AcpmuxRow = { id: "q1", kind: "queuedMessage", text: "hold on", version: 1, at: 1 };
    const baseRow: AcpmuxRow = { id: "u1", kind: "user", text: "hi", version: 1, at: 0 };
    const origShift = Array.prototype.shift;
    const origFilter = Array.prototype.filter;
    let shifts = 0;
    let filters = 0;
    Array.prototype.shift = function (...args: unknown[]) {
      shifts += 1;
      return origShift.apply(this, args as []);
    };
    Array.prototype.filter = function (this: unknown[], cb: Parameters<typeof origFilter>[0], thisArg?: unknown) {
      filters += 1;
      return origFilter.call(this, cb, thisArg);
    } as typeof Array.prototype.filter;
    try {
      for (let i = 0; i < 12; i += 1) {
        const rows = [baseRow, { id: `a-${i}`, kind: "assistant", text: `reply ${i}`, version: 1, at: i } as AcpmuxRow];
        const out = withWaitingRows(rows, [waitingRow]);
        expect(out[out.length - 1]).toBe(waitingRow);
      }
      const group = pendingMessagesRow([], [waitingRow]);
      expect(group).toBeDefined();
      expect(shifts).toBe(0);
      expect(filters).toBe(0);
    } finally {
      Array.prototype.shift = origShift;
      Array.prototype.filter = origFilter;
    }
  });
});
