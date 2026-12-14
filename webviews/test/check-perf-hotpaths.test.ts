import { describe, expect, test } from "bun:test";
import { runCheck, scanPerfHotpathsSource } from "../scripts/check-perf-hotpaths";

describe("check-perf-hotpaths", () => {
  test("flags non-passive capture scroll, wheel, and pointermove listeners", () => {
    const src = `
      window.addEventListener("scroll", onScroll, true);
      doc.addEventListener("wheel", onWheel, { capture: true });
      doc.addEventListener("pointermove", onMove, { capture: true, passive: false });
    `;
    const hits = scanPerfHotpathsSource("src/example.ts", src);
    expect(hits.map((h) => h.rule)).toEqual(["capture-non-passive", "capture-non-passive", "capture-non-passive"]);
    expect(hits[0]!.message).toContain("{ capture: true, passive: true }");
  });

  test("allows passive capture listeners, unrelated events, and documented exemptions", () => {
    const src = `
      window.addEventListener("scroll", onScroll, { capture: true, passive: true });
      doc.addEventListener("wheel", onWheel, { passive: true });
      window.addEventListener("keydown", onKey, true);
      // perf-hotpath-ok: must call preventDefault during drag capture
      window.addEventListener("wheel", onDragWheel, { capture: true, passive: false });
    `;
    expect(scanPerfHotpathsSource("src/example.ts", src)).toEqual([]);
  });

  test("flags JSON.stringify structural equality comparisons", () => {
    const src = `
      const same = JSON.stringify(a) === JSON.stringify(b);
      if (JSON.stringify(prev.items) !== JSON.stringify(next.items)) rerender();
    `;
    const hits = scanPerfHotpathsSource("src/example.ts", src);
    expect(hits.map((h) => h.rule)).toEqual(["json-stringify-eq", "json-stringify-eq"]);
    expect(hits[0]!.message).toContain("shallow equality");
  });

  test("allows non-structural JSON.stringify and documented exemptions", () => {
    const src = `
      const isEmpty = JSON.stringify(payload) === "{}";
      // perf-hotpath-ok: one-time export diff on user click
      const unchanged = JSON.stringify(before) === JSON.stringify(after);
    `;
    expect(scanPerfHotpathsSource("src/example.ts", src)).toEqual([]);
  });

  test("passes on the live webviews/src baseline", () => {
    expect(runCheck()).toBe(0);
  });
});
