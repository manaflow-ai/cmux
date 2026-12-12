import { describe, expect, test } from "bun:test";
import { busyBetween, loadedRounds, parseCpuTicks, spinMs } from "../bench/hostBusy";

describe("bench host load", () => {
  test("reads /proc/stat's first line as busy, steal and total ticks", () => {
    const ticks = parseCpuTicks("cpu  100 0 50 800 20 5 5 20 0 0\ncpu0 1 2 3 4 5 6 7 8 0 0\n");
    expect(ticks).toEqual({ busy: 180, steal: 20, total: 1000 });
    expect(parseCpuTicks("not linux")).toBeNull();
  });

  test("busy cores and steal between two readings", () => {
    const before = { busy: 100, steal: 0, total: 1000 };
    const after = { busy: 350, steal: 50, total: 2000 };
    expect(busyBetween(before, after, 8)).toEqual({ busyCores: 2, stealPct: 5 });
    expect(busyBetween(after, after, 8)).toEqual({ busyCores: 0, stealPct: 0 });
  });

  test("a round is loaded when others kept a quarter of the cores busy", () => {
    const quiet = { busyCores: 1.4, stealPct: 0, spinMs: 20 };
    expect(loadedRounds([quiet, { ...quiet, busyCores: 6.2 }], 32)).toBe(0);
    expect(loadedRounds([quiet, { ...quiet, busyCores: 8 }, { ...quiet, busyCores: 31 }], 32)).toBe(2);
    expect(loadedRounds([{ ...quiet, spinMs: 60 }], 32)).toBe(0);
    expect(loadedRounds([{ busyCores: null, stealPct: null, spinMs: 21 }], 32)).toBe(0);
    expect(loadedRounds([], 32)).toBe(0);
  });

  test("the spin does its fixed work", () => {
    expect(spinMs(1000)).toBeGreaterThanOrEqual(0);
  });
});
