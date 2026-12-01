import { describe, expect, test } from "bun:test";
import type { Exec } from "./cloud-journey";
import { againOnTransient, retryTransient, startRunning } from "./tailnet-move-vms";

const ok = { code: 0, stdout: "hi", stderr: "" };

describe("retryTransient", () => {
  test("sends a command again after staging's 503 vm_unavailable (run 46203051263)", async () => {
    let calls = 0;
    const exec: Exec = async () => {
      calls++;
      if (calls < 3) throw new Error('exec: HTTP 503 "vm_unavailable" (overloaded)');
      return ok;
    };
    expect(await retryTransient(exec, 10_000, 1)("echo hi", 1000)).toEqual(ok);
    expect(calls).toBe(3);
  });

  test("passes any other error through on the first try", async () => {
    let calls = 0;
    const exec: Exec = async () => {
      calls++;
      throw new Error("exec: HTTP 403 forbidden");
    };
    await expect(retryTransient(exec, 10_000, 1)("true", 1000)).rejects.toThrow("403");
    expect(calls).toBe(1);
  });

  test("never sends an answered command again, whatever its exit code", async () => {
    let calls = 0;
    const exec: Exec = async () => {
      calls++;
      return { code: 1, stdout: "", stderr: "503" };
    };
    expect((await retryTransient(exec, 10_000, 1)("false", 1000)).code).toBe(1);
    expect(calls).toBe(1);
  });

  test("gives up with the transient error once its budget runs out", async () => {
    let calls = 0;
    const exec: Exec = async () => {
      calls++;
      throw new Error("exec: HTTP 502 vm_unavailable");
    };
    await expect(retryTransient(exec, 30, 10)("true", 1000)).rejects.toThrow("vm_unavailable");
    expect(calls).toBeGreaterThan(1);
  });
});

describe("againOnTransient", () => {
  test("writes again after a 502 vm_unavailable, and passes other errors through", async () => {
    let n = 0;
    await againOnTransient("fs/write", async () => {
      if (++n === 1) throw new Error("b: fs/write key: HTTP 502 vm_unavailable");
    }, 10_000, 1);
    expect(n).toBe(2);
    await expect(againOnTransient("fs/write", async () => { throw new Error("b: fs/write key: HTTP 403 forbidden"); }, 10_000, 1)).rejects.toThrow("403");
  });
});

describe("startRunning", () => {
  const stuck = () => new Error("timed out after 240000 ms; last status provisioning host null");
  test("deletes a create stuck provisioning and makes a fresh one (runs 46235357004-1, -2)", async () => {
    const made: number[] = [];
    const removed: string[] = [];
    const id = await startRunning("B", 3, async (n) => { made.push(n); return `vm_${n}`; },
      async (vm) => { if (vm === "vm_1") throw stuck(); }, async (vm) => { removed.push(vm); });
    expect(id).toBe("vm_2");
    expect(made).toEqual([1, 2]);
    expect(removed).toEqual(["vm_1"]);
  });
  test("passes other errors through, and the last try's stuck error", async () => {
    await expect(startRunning("B", 3, async () => "vm", async () => { throw new Error("HTTP 403 forbidden"); }, async () => {})).rejects.toThrow("403");
    let n = 0;
    await expect(startRunning("B", 2, async () => `vm_${++n}`, async () => { throw stuck(); }, async () => { throw new Error("gone"); })).rejects.toThrow("host null");
    expect(n).toBe(2);
  });
});
