import { expect, test } from "bun:test";
import { processRuntime } from "../server/control/src/runtime.ts";

test("a periodic task that throws does not take the process down, and stops when cancelled", async () => {
  const errors: string[] = [];
  const real = console.error;
  console.error = (m: unknown) => void errors.push(String(m));
  const uncaught: unknown[] = [];
  const onUncaught = (e: unknown) => void uncaught.push(e);
  process.on("uncaughtException", onUncaught);
  process.on("unhandledRejection", onUncaught);
  let whenCalls = 0;
  let syncRuns = 0;
  let asyncRuns = 0;
  try {
    // The three ways a sweep fails once its database file is gone: in `when`, in the sweep, in its promise.
    const stops = [
      processRuntime.timers.every(2, () => {}, { when: () => (whenCalls++, (() => { throw new Error("disk I/O error"); })()) }),
      processRuntime.timers.every(2, () => { syncRuns++; throw new Error("disk I/O error"); }),
      processRuntime.timers.every(2, async () => { asyncRuns++; throw new Error("disk I/O error"); }),
    ];
    // On a busy computer the first two ticks can take longer than any fixed wait.
    for (const end = Date.now() + 10_000; Math.min(whenCalls, syncRuns, asyncRuns) < 2 && Date.now() < end; ) await new Promise((r) => setTimeout(r, 2));
    expect(whenCalls).toBeGreaterThan(1); // it keeps ticking
    expect(syncRuns).toBeGreaterThan(1);
    expect(asyncRuns).toBeGreaterThan(1);
    for (const stop of stops) stop();
    const seen = [whenCalls, syncRuns, asyncRuns];
    await new Promise((r) => setTimeout(r, 20));
    expect([whenCalls, syncRuns, asyncRuns]).toEqual(seen); // nothing runs after the cancel
    expect(uncaught).toEqual([]);
    expect(errors.length).toBe(3); // each task reports once, not every tick
    expect(errors[0]).toContain("disk I/O error");
  } finally {
    console.error = real;
    process.off("uncaughtException", onUncaught);
    process.off("unhandledRejection", onUncaught);
  }
}, 20_000);
