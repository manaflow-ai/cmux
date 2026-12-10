import { describe, expect, test } from "bun:test";
import { EXEC_BUSY_WAITS_MS, wakeOnPaused } from "./forum-two-owner-run.ts";

const ok = { code: 0, stdout: "", stderr: "" };

describe("wakeOnPaused", () => {
  test("a paused machine is started and the exec asked once more (run 46485712574)", async () => {
    let calls = 0, wakes = 0;
    const exec = wakeOnPaused(async () => {
      if (++calls === 1) throw new Error('client-session: HTTP 409 "cloud.machine.paused"');
      return ok;
    }, async () => { wakes++; });
    expect(await exec("true")).toEqual(ok);
    expect([calls, wakes]).toEqual([2, 1]);
  });

  test("any other error fails at once, with no wake", async () => {
    let wakes = 0;
    const exec = wakeOnPaused(async () => { throw new Error("exec-await: HTTP 500"); }, async () => { wakes++; });
    await expect(exec("true")).rejects.toThrow("HTTP 500");
    expect(wakes).toBe(0);
  });

  test("a machine still paused after the wake fails the step", async () => {
    const exec = wakeOnPaused(async () => { throw new Error('HTTP 409 "cloud.machine.paused"'); }, async () => {});
    await expect(exec("true")).rejects.toThrow("cloud.machine.paused");
  });
});

import { signInRetryDelayMs } from "./cloud-journey.ts";

describe("signInRetryDelayMs (Stack sign-in 429, job 142442882203)", () => {
  test("Retry-After seconds are honored, at most 30 s", () => {
    expect(signInRetryDelayMs(1, "3")).toBe(3000);
    expect(signInRetryDelayMs(1, "600")).toBe(30_000);
  });
  test("no Retry-After backs off 2, 4, 8 s up to 30 s", () => {
    expect([1, 2, 3, 6].map((n) => signInRetryDelayMs(n, null))).toEqual([2000, 4000, 8000, 30_000]);
    expect(signInRetryDelayMs(2, "Wed, 21 Oct 2015 07:28:00 GMT")).toBe(4000);
  });
});

describe("wakeOnPaused on a busy host (run 46613600341)", () => {
  const busy = () => new Error('exec: HTTP 503 "vm_unavailable" (overloaded)');
  test("503 vm_unavailable waits and asks again, with no wake", async () => {
    let calls = 0, wakes = 0; const slept: number[] = [];
    const exec = wakeOnPaused(async () => { if (++calls < 3) throw busy(); return ok; }, async () => { wakes++; }, () => {}, async (ms) => { slept.push(ms); });
    expect(await exec("true")).toEqual(ok);
    expect([calls, wakes, slept]).toEqual([3, 0, [5000, 10000]]);
  });
  test("a host busy past every wait fails the step", async () => {
    let calls = 0;
    const exec = wakeOnPaused(async () => { calls++; throw busy(); }, async () => {}, () => {}, async () => {});
    await expect(exec("true")).rejects.toThrow("vm_unavailable");
    expect(calls).toBe(EXEC_BUSY_WAITS_MS.length + 1);
  });
  test("other 503s still fail at once", async () => {
    let calls = 0;
    const exec = wakeOnPaused(async () => { calls++; throw new Error("exec: HTTP 503 upstream"); }, async () => {}, () => {}, async () => {});
    await expect(exec("true")).rejects.toThrow("upstream");
    expect(calls).toBe(1);
  });
});
