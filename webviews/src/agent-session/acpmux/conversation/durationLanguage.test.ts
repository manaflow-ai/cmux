// A turn's time ("Worked for 42s", "Working for 1m 5s") reads in the pane's language: its own units
// and order, never English letters inside a Japanese or Chinese line (the person's report: "作業中 5s").
import { expect, test } from "bun:test";
import { formatDuration } from "./turns";

test("English keeps its short units", () => {
  expect(formatDuration(0, "en")).toBe("0s");
  expect(formatDuration(42_000, "en")).toBe("42s");
  expect(formatDuration(3_676_000, "en")).toBe("1h 1m 16s");
});

test("other languages use their own duration units", () => {
  expect(formatDuration(42_000, "ja")).toBe("42秒");
  expect(formatDuration(0, "ja")).toBe("0秒");
  expect(formatDuration(65_000, "zh-Hans")).toBe("1分 5秒");
  expect(formatDuration(3_900_000, "ja")).toBe("1時間5分");
  expect(formatDuration(180_000, "de")).toBe("3 min");
  expect(formatDuration(123_000, "ko")).toBe("2분 3초");
  // From the catalog, not the engine's ICU: Chrome and Bun disagree on Japanese ("42s" / "42秒").
  expect(formatDuration(5_000, "ru")).toContain("с");
  expect(formatDuration(5_000, "ar")).toContain("ث");
  expect(formatDuration(5_000, "th")).toContain("วิ");
});
