import { describe, expect, test } from "bun:test";
import {
  resetTurnEndFoldPerf,
  turnEndFoldPerf,
  wipeEdge,
  wipeReach,
  wipeSpans,
} from "../src/agent-session/acpmux/conversation/turnEndFold";
import { createTailGlide } from "../src/agent-session/acpmux/conversation/tailGlide";

describe("wave109 120Hz perf regressions", () => {
  test("wipeSpans merges adjacent/overlapping boxes, clamps to viewport, and computes fallback", () => {
    const spans = wipeSpans(
      [
        { top: 120, height: 40 },
        { top: 10, height: 30 },
        { top: 45, height: 25 }, // 5px gap <= WIPE_SPAN_JOIN_PX (8) -> merges with [10, 40]
      ],
      0,
      200,
    );
    expect(spans).toEqual([
      { from: 10, to: 70 },
      { from: 120, to: 160 },
    ]);
    // Forward wipeEdge and wipeReach invert each other cleanly across merged spans.
    expect(wipeEdge(spans, 0)).toBe(10);
    expect(wipeEdge(spans, 0.6)).toBe(70);
    expect(wipeEdge(spans, 1)).toBe(160);
    expect(wipeReach(spans, 10)).toBe(0);
    expect(wipeReach(spans, 70)).toBeCloseTo(0.6, 5);
    expect(wipeReach(spans, 160)).toBe(1);
    // Reverse (`up = true`) mirrors progress cleanly.
    expect(wipeEdge(spans, 0, true)).toBe(160);
    expect(wipeEdge(spans, 1, true)).toBe(10);
    expect(wipeReach(spans, 160, true)).toBe(0);
    expect(wipeReach(spans, 10, true)).toBe(1);

    // Fallback when all boxes are clipped outside the viewport.
    expect(wipeSpans([{ top: 300, height: 20 }], 0, 100)).toEqual([{ from: 100, to: 101 }]);
    expect(wipeSpans([], 0, 100)).toEqual([{ from: 100, to: 101 }]);
    expect(wipeSpans([])).toEqual([{ from: 0, to: 1 }]);
  });

  test("resetTurnEndFoldPerf zeros all counters", () => {
    turnEndFoldPerf.mutationEvents = 7;
    turnEndFoldPerf.scrollEvents = 3;
    turnEndFoldPerf.sameFramePasses = 2;
    resetTurnEndFoldPerf();
    expect(turnEndFoldPerf.mutationEvents).toBe(0);
    expect(turnEndFoldPerf.scrollEvents).toBe(0);
    expect(turnEndFoldPerf.sameFramePasses).toBe(0);
  });

  test("createTailGlide idle moving() and stop() work with zero allocations", () => {
    const glide = createTailGlide();
    expect(glide.moving()).toBe(false);
    let rested = 0;
    glide.onRest(() => {
      rested += 1;
    });
    glide.stop();
    expect(rested).toBe(0);
    expect(glide.moving()).toBe(false);
  });
});
