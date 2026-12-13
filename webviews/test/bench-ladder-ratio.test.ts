import { describe, expect, test } from "bun:test";
import {
  cycleEstimate,
  cycleRate,
  cyclesEarliestEnd,
  cyclesResolved,
  interpolate,
  majorGcEnds,
  marginalRatio,
  marginals,
  ratioInterval,
  rungSeTarget,
  rungShares,
  BOUND,
  steadyStart,
  leastSe,
  windowsShort,
} from "../bench/ladderRatio";

describe("sim-ladder marginal ratio", () => {
  test("a constant cost per item reads flat", () => {
    expect(marginalRatio("pss_mb", [1, 10, 100], [100, 190, 1090])).toBeCloseTo(1, 6);
  });
  test("a per-item cost that grows with the count reads above 1", () => {
    // 10 MB per item to 10, then 20 MB per item to 100.
    expect(marginalRatio("pss_mb", [1, 10, 100], [100, 190, 1990])).toBeCloseTo(2, 6);
  });
  test("both marginals under the noise floor read flat", () => {
    expect(marginalRatio("cpu_ms_per_s", [1, 10, 100], [30, 30, 31])).toBe(1);
  });
  test("a zero low marginal is divided by the floor, not by zero", () => {
    expect(marginalRatio("cpu_ms_per_s", [1, 10, 100], [30, 30, 120])).toBeCloseTo(1 / 0.5, 6);
  });
  test("a GC burst over the whole window reads far above flat (hq#21290: 52, 46, 1337 ms/s)", () => {
    expect(marginalRatio("cpu_window_ms_per_s", [1, 10, 100], [52, 46, 1337])).toBeGreaterThan(20);
  });
  test("heap after a full collection is judged per chat (42, 259, 1853 MB)", () => {
    expect(marginalRatio("heap_mb", [1, 10, 100], [42, 259, 1853])).toBeCloseTo(17.71 / 24.11, 2);
  });
  test("frame p95 is the top rung against the middle, never under one frame", () => {
    expect(marginalRatio("frame_p95_ms", [1, 10, 100], [16, 10, 33.4])).toBeCloseTo(2, 2);
  });
  // The CPU readings carry each rung's standard error (the spread of its 5 s windows over sqrt(n)): the interval is
  // printed beside the ratio and never changes it.
  test("a ratio two noises made keeps its number, and its interval shows it (114 / 68 / 117 +- 30 ms/s)", () => {
    const values = [114, 68, 117];
    expect(marginalRatio("cpu_window_ms_per_s", [10, 50, 100], values)).toBeCloseTo(0.98 / 0.5, 2);
    const ci = ratioInterval("cpu_window_ms_per_s", [10, 50, 100], values, [30, 30, 30]);
    expect(ci.lo).toBeLessThan(1);
    expect(ci.hi).toBeGreaterThan(1.96);
    expect(ci.lo).toBeLessThanOrEqual(1.96);
  });
  test("a measured growth reads above flat with an interval above flat: GC in step with the heap is a real cost", () => {
    // 1 ms/s per chat to 50, then 3 ms/s per chat to 100, each rung read to +- 2 ms/s.
    const values = [60, 100, 250];
    expect(marginalRatio("cpu_window_ms_per_s", [10, 50, 100], values)).toBeCloseTo(3, 6);
    const ci = ratioInterval("cpu_window_ms_per_s", [10, 50, 100], values, [2, 2, 2]);
    expect(ci.lo).toBeGreaterThan(2);
    expect(ci.hi).toBeLessThan(4);
  });
  test("the interval's ends use the same floor as the ratio", () => {
    // low 0 +- 0.1 per item: every corner divides by FLOOR (0.5).
    const ci = ratioInterval("cpu_window_ms_per_s", [10, 50, 100], [60, 60, 110], [1.4, 1.4, 1.4]);
    expect(ci.floor).toBe(0.5);
    expect(ci.lo).toBeCloseTo((1 - (2 * Math.hypot(1.4, 1.4)) / 50) / 0.5, 6);
    expect(ci.hi).toBeCloseTo((1 + (2 * Math.hypot(1.4, 1.4)) / 50) / 0.5, 6);
  });
  test("each marginal's error comes from its two rungs", () => {
    const m = marginals([10, 50, 100], [0, 0, 0], [3, 4, 0]);
    expect(m.lowSe).toBeCloseTo(5 / 40, 9);
    expect(m.highSe).toBeCloseTo(4 / 50, 9);
  });
});

describe("sim-ladder whole collection cycles", () => {
  // A heap that idles at 60 ms/s and pays a 1.3 s collection every 8 s: CPU sampled every 0.1 s.
  // A collection ends at offset + k * gcEvery: the cumulative CPU steps by gcMs there.
  const timeline = (seconds: number, gcEvery: number, gcMs: number, offset: number) => {
    const times: number[] = [];
    const values: number[] = [];
    for (let tenth = 0; tenth <= seconds * 10; tenth += 1) {
      const at = tenth / 10;
      const collections = Math.max(0, Math.floor((at - offset) / gcEvery + 1e-9) + (at >= offset ? 1 : 0) - 1);
      times.push(at);
      values.push(60 * at + gcMs * collections);
    }
    return { times, values };
  };
  test("a reading reads between samples linearly, and the end sample past either end", () => {
    expect(interpolate([0, 10], [0, 100], 2.5)).toBeCloseTo(25, 9);
    expect(interpolate([0, 10], [0, 100], -1)).toBe(0);
    expect(interpolate([0, 10], [0, 100], 11)).toBe(100);
  });
  test("whole cycles count every collection once, whatever the phase", () => {
    // The true rate: 60 + 1300 / 8 = 222.5 ms/s. Any phase reads it over whole cycles.
    for (const offset of [0, 2.3, 5.7]) {
      const { times, values } = timeline(60, 8, 1300, offset);
      const ends = [1, 2, 3, 4, 5].map((k) => offset + k * 8 + 0.05);
      const r = cycleRate(ends, times, values)!;
      expect(r.cycles).toBe(4);
      expect(r.rate).toBeCloseTo(222.5, 0);
      expect(r.se!).toBeLessThan(0.01);
    }
  });
  test("a fixed window does not: 20 s reads two or three collections by phase", () => {
    const { times, values } = timeline(60, 8, 1300, 0);
    const window = (from: number) => (interpolate(times, values, from + 20) - interpolate(times, values, from)) / 20;
    expect(window(0)).toBeLessThan(200);
    expect(window(7)).toBeGreaterThan(240);
  });
  test("cycles of uneven cost give an error; under two cycles none, under one no rate", () => {
    const times = [0, 10, 20, 30];
    const values = [0, 1000, 3000, 4000];
    const r = cycleRate([0, 10, 20, 30], times, values)!;
    expect(r.rate).toBeCloseTo(4000 / 30, 9);
    expect(r.se!).toBeGreaterThan(0);
    expect(cycleRate([0, 10], times, values)!.se).toBeNull();
    expect(cycleRate([5], times, values)).toBeNull();
  });
  test("collections are the largest heap's; ones close together are one episode", () => {
    const ends = majorGcEnds([
      { pid: 2, ts: 100, dur: 10, heapBefore: 5e6 },
      { pid: 1, ts: 300, dur: 50, heapBefore: 9e8 },
      { pid: 1, ts: 100, dur: 20, heapBefore: 8e8 },
      { pid: 1, ts: 340, dur: 30, heapBefore: 8e8 },
      { pid: 1, ts: 6_000_000, dur: 100_000, heapBefore: 8e8 },
      { pid: 1, ts: 6_700_000, dur: 100_000, heapBefore: 8e8 },
      { pid: 1, ts: 12_000_000, dur: 100_000, heapBefore: 8e8 },
    ]);
    expect(ends.pid).toBe(1);
    expect(ends.ends).toEqual([370, 6_800_000, 12_100_000]);
    expect(ends.heaps).toEqual([9e8, 8e8, 8e8]);
  });
});

describe("sim-ladder steady cycles after the forced collection", () => {
  test("the early tight cycle is left out: chats x100 ends 41.1, 84.2, 295.4 s read 97 ms/s, not 119", () => {
    // Cumulative CPU (ms) at each end: the tight cycle cost 227 ms/s over 43.1 s, the grown one 97 over 211.2 s.
    const ends = [41.1, 84.2, 295.4];
    const cpu = [0, 227 * 43.1, 227 * 43.1 + 97 * 211.2];
    expect(steadyStart(ends)).toBe(1);
    const all = cycleRate(ends, ends, cpu)!;
    const steady = cycleRate(ends.slice(steadyStart(ends)), ends, cpu)!;
    expect(all.rate).toBeCloseTo(119.3, 0);
    expect(steady.rate).toBeCloseTo(97, 6);
  });
  test("two tight cycles in a row both go: x50 ends 30.2, 39.5, 108.8, 205.3 s keep from 39.5", () => {
    expect(steadyStart([30.2, 39.5, 108.8, 205.3])).toBe(1);
    expect(steadyStart([0, 4, 15, 100, 200])).toBe(2);
  });
  test("cycles of even length all count (x10: 7.5, 16.3, 31.0, 50.0 s)", () => {
    expect(steadyStart([7.5, 16.3, 31.0, 50.0])).toBe(0);
  });
  test("one cycle always stays, and fewer than two ends leave nothing to drop", () => {
    expect(steadyStart([0, 1, 100])).toBe(1);
    expect(steadyStart([0, 100])).toBe(0);
    expect(steadyStart([5])).toBe(0);
    expect(steadyStart([])).toBe(0);
  });
});

test("rungSeTarget: the lowest rung resolves the floor; the higher ones keep a flat ladder's high end under BOUND", () => {
  // 10/50/100, x10: the 40-item span, 0.5 ms/s per item at 2 standard errors of two rungs in quadrature.
  expect(rungSeTarget("cpu_window_ms_per_s", [10, 50, 100], 10)).toBeCloseTo((0.5 * 40) / (2 * Math.SQRT2), 6);
  // x50 and x100: (1.2 - 0.5) x 0.5 ms/s per item over the 50-item top span at 3 errors in quadrature: 4.1 ms/s.
  const top = (0.7 * 0.5 * 50) / (3 * Math.SQRT2);
  expect(rungSeTarget("cpu_window_ms_per_s", [10, 50, 100], 50)).toBeCloseTo(top, 6);
  expect(rungSeTarget("cpu_window_ms_per_s", [10, 50, 100])).toBeCloseTo(top, 6);
  expect(rungSeTarget("script_ms_per_s", [1, 10, 100], 1)).toBeCloseTo((0.25 * 9) / (2 * Math.SQRT2), 6);
  // A flat ladder at half the floor read at that error: its interval's high end is under BOUND by one error.
  const se = [rungSeTarget("cpu_window_ms_per_s", [10, 50, 100], 10), top, top];
  const ci = ratioInterval("cpu_window_ms_per_s", [10, 50, 100], [100, 110, 122.5], se);
  expect(ci.hi).toBeLessThan(BOUND);
  expect(ci.hi + ci.highSe / 0.5).toBeCloseTo(BOUND, 6);
});

describe("the least window's error", () => {
  test("is (n - 1) / n of the gap from the least to the second least", () => {
    expect(leastSe([235, 78, 227, 89, 257, 67, 254, 87, 284, 99, 269, 280])).toBeCloseTo((11 / 12) * 11, 6);
  });
  test("ignores bursts above the quiet floor, unlike the mean's error", () => {
    const quiet = [87, 73, 68, 93, 92, 85, 113, 95, 84, 95, 82, 80, 80, 81, 90, 90, 73, 91];
    // Bursts move only n, not the gap: 21/22 of 5 here, where the mean's error reads 39.3 (base1 chats x50).
    expect(leastSe([...quiet, 763, 813, 737, 707])).toBeCloseTo((21 / 22) * 5, 6);
  });
  test("is none under two samples", () => {
    expect(leastSe([70])).toBeNull();
  });
  test("a flat chats ladder (baseline x10, x50 windows) reads at most 1.2 at its interval's high end", () => {
    // 67 +- 10.1 at 10, 68 +- 4.8 at 50 and 100 (base1 2026-11-29); the mean's errors (26.4, 39.3) read 3.4 up.
    const { hi } = ratioInterval("cpu_ms_per_s", [10, 50, 100], [67, 68, 68], [10.1, 4.8, 4.8]);
    expect(hi).toBeLessThanOrEqual(1.2);
    expect(ratioInterval("cpu_ms_per_s", [10, 50, 100], [67, 68, 68], [26.4, 39.3, 39.3]).hi).toBeGreaterThan(1.2);
  });
});

describe("sim-ladder windowsShort", () => {
  test("a mean on target with a wide least gap still reads more", () => {
    // Nine windows, mean se about 3.4 ms/s, the two quietest 18 ms/s apart: least se 16.
    const w = [100, 118, 120, 121, 122, 123, 124, 125, 126];
    const r = windowsShort(w, 7.1);
    expect(r.mean).toBeLessThan(7.1);
    expect(r.least!).toBeCloseTo(16, 0);
    expect(r.short).toBe(true);
  });
  test("both errors on target stop", () => {
    const w = [118, 119, 120, 121, 122, 123, 124, 125, 126];
    expect(windowsShort(w, 7.1).short).toBe(false);
  });
  test("a noisy mean reads more", () => {
    expect(windowsShort([60, 200, 61, 210, 62, 190, 63, 220, 64], 7.1).short).toBe(true);
  });
});

describe("sim-ladder cycle budget", () => {
  test("rungs share the budget in step with their count, each owed the base", () => {
    const shares = rungShares([10, 50, 100], 1_500_000);
    expect(shares.map(Math.round)).toEqual([240_000, 480_000, 780_000]);
    expect(shares.reduce((a, b) => a + b, 0)).toBeCloseTo(1_500_000, 6);
  });
  test("a budget under the bases splits evenly", () => {
    expect(rungShares([10, 50, 100], 300_000)).toEqual([100_000, 100_000, 100_000]);
  });
  test("the x100 cycles of the 06:43Z cron (160-205 s) fit its share; a fixed 300 s fit none", () => {
    // first steady end at 90 s, then 3 cycles of 200 s: done at 690 s
    const ends = [90, 290, 490, 690].map((s) => s * 1e6);
    expect(cyclesEarliestEnd(ends, 0, 700e6, 3)).toBe(690e6);
    expect(cyclesEarliestEnd(ends.slice(0, 2), 0, 300e6, 3)).toBe(690e6);
    expect(cyclesEarliestEnd(ends.slice(0, 2), 0, 300e6, 3) > 300e6).toBe(true);
    expect(cyclesEarliestEnd(ends.slice(0, 2), 0, 300e6, 3) < 780e6).toBe(true);
  });
  test("the earliest end never assumes a cycle shorter than the time already open", () => {
    // one end at 50 s, now 250 s: the open cycle is at least 200 s, so 3 cycles end at 650 s at the earliest
    expect(cyclesEarliestEnd([50e6], 0, 250e6, 3)).toBe(650e6);
    // no end yet at 120 s: the first may come now, then 3 cycles of at least 120 s
    expect(cyclesEarliestEnd([], 0, 120e6, 3)).toBe(480e6);
  });
  test("a metric resolves only when every rung closed the minimum cycles (3 / 1 / 0 did not)", () => {
    expect(cyclesResolved([3, 1, 0], 3)).toBe(false);
    expect(cyclesResolved([4, 3, null], 3)).toBe(false);
    expect(cyclesResolved([5, 3, 3], 3)).toBe(true);
  });
});

describe("sim-ladder cost per cycle from too few cycles", () => {
  // cumulative CPU ms at times in us
  const times = [0, 10e6, 20e6, 500e6];
  // x100, fleet 2026-12-13: a 9.7 s cycle at ~611 ms/s, then 480 s quiet at 22 ms/s.
  const values = [0, 5926, 5926 + 220, 5926 + 220 + 0.022 * 480e3];
  test("bounds the rate between the open cycle with no collection and with one charged now", () => {
    const est = cycleEstimate([0, 10e6], times, values, 500e6)!;
    expect(est.cycles).toBe(1);
    const lowMsPerS = est.low * 1e6;
    const highMsPerS = est.high * 1e6;
    expect(lowMsPerS).toBeCloseTo((5926 + 220 + 10560) / 500, 1);
    // one more collection: 5926 - 22 * 10 = 5706 ms over 500 s
    expect(highMsPerS - lowMsPerS).toBeCloseTo(5706 / 500, 1);
    expect(est.rate).toBeCloseTo((est.low + est.high) / 2, 12);
    expect(est.se * 1e6).toBeCloseTo((highMsPerS - lowMsPerS) / 2 / 2, 3);
  });
  test("adds the windows' noise in quadrature", () => {
    const a = cycleEstimate([0, 10e6], times, values, 500e6)!;
    const b = cycleEstimate([0, 10e6], times, values, 500e6, 3e-6)!;
    expect(b.se).toBeCloseTo(Math.hypot(a.se, 3e-6), 12);
  });
  test("no collection end or no open tail gives none", () => {
    expect(cycleEstimate([], times, values, 500e6)).toBeNull();
    expect(cycleEstimate([0, 10e6], times, values, 10e6)).toBeNull();
  });
  test("one end and no closed cycle charges that end's own collection (4 / 1 / 0, 11:30Z)", () => {
    // quiet 22 ms/s; a 5,000 ms collection over the 15 s before the end at 100 s; then 400 s quiet
    const t = [0, 85e6, 100e6, 500e6];
    const v = [0, 0.022 * 85e3, 0.022 * 100e3 + 5000, 0.022 * 500e3 + 5000];
    const est = cycleEstimate([100e6], t, v, 500e6)!;
    expect(est.cycles).toBe(0);
    expect(est.low * 1e6).toBeCloseTo(22, 3);
    expect(est.collection).toBeCloseTo(5000, 3);
    expect((est.high - est.low) * 1e6).toBeCloseTo(5000 / 400, 3);
  });
  test("a flat 10/50/100 ladder from one closed cycle each scores near flat, not floored", () => {
    const rung = (gcMs: number, quiet: number, cycleS: number, tailS: number) => {
      const t = [0, cycleS * 1e6, (cycleS + tailS) * 1e6];
      const v = [0, gcMs + quiet * cycleS, gcMs + quiet * (cycleS + tailS)];
      return cycleEstimate([0, cycleS * 1e6], t, v, (cycleS + tailS) * 1e6)!;
    };
    const r = [rung(1300, 20, 20, 200), rung(4000, 21, 145, 200), rung(5900, 22, 10, 480)];
    const ci = ratioInterval(
      "cpu_window_ms_per_s",
      [10, 50, 100],
      r.map((x) => x.rate * 1e6),
      r.map((x) => x.se * 1e6),
    );
    expect(ci.hi).toBeLessThan(BOUND);
  });
});
