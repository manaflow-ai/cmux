// The scroll budget gate's arithmetic (support/scrollBudget.ts): medians and p95s over rounds, and a
// metric fails only when its band row gates it and a run goes past budget + k x sigma.
import { describe, expect, test } from "bun:test";
import path from "node:path";
import { gateFailures, limitOf, parseBands, readBands, summarize } from "./support/scrollBudget";

const BANDS = [
  "# metric\tunit\tbudget\tk\tsigma\tn\thost\tgated\tmode",
  "reflows\tcount\t0\t3\t0\t8\tcmux-need-quiet-m\tyes\tratchet",
  "heap\tKB\t256\t3\t20\t8\tcmux-need-quiet-m\tyes\tbound",
  "frame\tms\t8.33\t3\t40\t8\tcmux-need-quiet-m\tno\tbound",
].join("\n");

describe("scroll budget gate", () => {
  test("summarize takes each metric's median and nearest-rank p95 over the rounds", () => {
    const [frame] = summarize([{ frame: 4 }, { frame: 1 }, { frame: 3 }, { frame: 2 }, { frame: 9 }]);
    expect(frame).toEqual({ metric: "frame", n: 5, values: [4, 1, 3, 2, 9], median: 3, p95: 9 });
    expect(summarize([{ a: 1 }, { a: 3 }])[0]!.median).toBe(2);
  });

  test("a gated count at budget 0 with no noise fails on one forced reflow, in the median or the p95", () => {
    const bands = parseBands(BANDS);
    const clean = summarize([0, 0, 0, 0, 0].map((reflows) => ({ reflows, heap: 0, frame: 0 })));
    expect(gateFailures(clean, bands)).toEqual([]);
    const once = summarize([0, 0, 0, 0, 1].map((reflows) => ({ reflows, heap: 0, frame: 0 })));
    expect(gateFailures(once, bands)).toEqual([expect.stringContaining("reflows: p95 1 count over its limit 0")]);
  });

  test("a gated metric passes inside budget + k x sigma and fails past it", () => {
    const bands = parseBands(BANDS);
    expect(limitOf(bands.get("heap")!)).toBe(316);
    const inside = summarize([300, 310, 316, 290, 305].map((heap) => ({ reflows: 0, heap, frame: 0 })));
    expect(gateFailures(inside, bands)).toEqual([]);
    const past = summarize([330, 340, 320, 350, 335].map((heap) => ({ reflows: 0, heap, frame: 0 })));
    expect(gateFailures(past, bands)).toEqual([
      expect.stringContaining("heap: median 335, p95 350 KB over its limit 316"),
    ]);
  });

  test("a ratchet row fails a run that got faster past its noise, until the budget is lowered; a bound row never does", () => {
    const bands = parseBands(BANDS.replace("reflows\tcount\t0\t", "reflows\tcount\t69\t"));
    const same = summarize([69, 69, 69, 69, 69].map((reflows) => ({ reflows, heap: 0, frame: 0 })));
    expect(gateFailures(same, bands)).toEqual([]);
    const fewer = summarize([60, 60, 60, 60, 60].map((reflows) => ({ reflows, heap: 0, frame: 0 })));
    expect(gateFailures(fewer, bands)).toEqual([
      expect.stringContaining("lower its budget in test/scroll-budget-bands.tsv to 60"),
    ]);
    const more = summarize([70, 70, 70, 70, 70].map((reflows) => ({ reflows, heap: 0, frame: 0 })));
    expect(gateFailures(more, bands)).toEqual([
      expect.stringContaining("reflows: median 70, p95 70 count over its limit 69"),
    ]);
  });

  test("a metric whose band is wide only prints, however far over its budget", () => {
    const run = summarize([{ reflows: 0, heap: 0, frame: 300 }]);
    expect(gateFailures(run, parseBands(BANDS))).toEqual([]);
  });

  test("a metric with no band row, or a gated row the run never measured, fails", () => {
    const bands = parseBands(BANDS);
    expect(gateFailures(summarize([{ reflows: 0, heap: 0, frame: 0, other: 1 }]), bands)).toEqual([
      expect.stringContaining("other: no row"),
    ]);
    expect(gateFailures(summarize([{ heap: 0, frame: 0 }]), bands)).toEqual([
      "reflows: gated, but the run measured nothing",
    ]);
  });

  test("a malformed band row is refused", () => {
    expect(() => parseBands("reflows\tcount\tzero\t3\t0\t8\thost\tyes\tratchet")).toThrow("bad row");
    expect(() => parseBands("reflows\tcount\t0\t3\t0\t8\thost\tyes\tsometimes")).toThrow("bad row");
  });

  test("the committed bands file parses, and gates the forced reflow count as a ratchet with no noise", () => {
    const bands = readBands(path.join(import.meta.dir, "scroll-budget-bands.tsv"));
    const reflows = bands.get("transcript_scroll.forced_reflows")!;
    expect(reflows).toMatchObject({ gated: true, mode: "ratchet", sigma: 0 });
    expect(reflows.n).toBeGreaterThanOrEqual(5);
  });
});
