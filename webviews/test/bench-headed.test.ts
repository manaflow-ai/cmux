// bench/browsers.ts launches Chromium headed when BENCH_HEADED=1, so a bench run on a Mac holding a 120 Hz virtual
// main display (scripts/measure/webviews-bench-120hz.sh) draws its frames at 120 Hz, not the headless shell's 60.
import { describe, expect, test } from "bun:test";
import { withBenchHeaded } from "../bench/browsers";

describe("withBenchHeaded", () => {
  test("unset leaves the launch as it was", () => {
    expect(withBenchHeaded({ headless: true, args: ["--a"] }, {})).toEqual({ headless: true, args: ["--a"] });
    expect(withBenchHeaded(undefined, {})).toEqual({});
  });
  test("BENCH_HEADED=1 turns a headless launch headed and keeps its args", () => {
    expect(withBenchHeaded({ headless: true, args: ["--a"] }, { BENCH_HEADED: "1" })).toEqual({
      headless: false,
      args: ["--a"],
    });
    expect(withBenchHeaded(undefined, { BENCH_HEADED: "1" })).toEqual({ headless: false });
  });
  test("any other value is off", () => {
    expect(withBenchHeaded({ headless: true }, { BENCH_HEADED: "0" })).toEqual({ headless: true });
  });
});
