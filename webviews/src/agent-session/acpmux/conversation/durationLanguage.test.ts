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
  expect(formatDuration(65_000, "zh-Hans")).toBe("1分钟5秒");
  expect(formatDuration(123_000, "ko")).toBe("2분 3초");
  // Russian, Arabic and Thai write their own unit; German and French narrow units are "s" too.
  expect(formatDuration(5_000, "ru")).toContain("с");
  expect(formatDuration(5_000, "ar")).toContain("ث");
  expect(formatDuration(5_000, "th")).toContain("วิ");
});

test("without Intl.DurationFormat (macOS 14's WebKit) the units are still the language's", () => {
  const intlWith = Intl as unknown as { DurationFormat?: unknown };
  const saved = intlWith.DurationFormat;
  delete intlWith.DurationFormat;
  try {
    // turns.ts reads the class once at load; load a fresh copy without it.
    const fresh = require.resolve("./turns");
    delete require.cache[fresh];
    const intlPath = require.resolve("../../../ui/intl");
    delete require.cache[intlPath];
    const { formatDuration: plain } = require("./turns") as typeof import("./turns");
    expect(plain(42_000, "ja")).toBe("42秒");
    expect(plain(65_000, "zh-Hans")).toBe("1分钟5秒");
    expect(plain(123_000, "ru")).toBe("2 мин 3 с");
    expect(plain(0, "ko")).toBe("0초");
    expect(plain(3_676_000, "en")).toBe("1h 1m 16s");
  } finally {
    intlWith.DurationFormat = saved;
  }
});
