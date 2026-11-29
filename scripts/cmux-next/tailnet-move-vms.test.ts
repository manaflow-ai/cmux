import { describe, expect, test } from "bun:test";
import type { Exec } from "./cloud-journey";
import { againOnTransient, retryTransient } from "./tailnet-move-vms";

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
