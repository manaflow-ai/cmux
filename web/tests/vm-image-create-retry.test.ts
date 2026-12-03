import { afterEach, describe, expect, spyOn, test } from "bun:test";
import { mkdtempSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { createVm, deleteLiveVms, Ledger, type Vm } from "../scripts/cmux-vm-image/guest";
import { measureClone, STALLED_READY_WAIT_S } from "../scripts/cmux-vm-image/smoke";

const ledgerIn = (tag: string) => new Ledger(path.join(mkdtempSync(path.join(os.tmpdir(), `cmux-${tag}-`)), "resources.tsv"));
const providerError = (status: number, message: string) => Object.assign(new Error(message), { name: "FreestyleApiError", status });

describe("image VM create retries a provider 5xx (rolls 46811592214, 46823768006: the bake's builder create answered 500)", () => {
  afterEach(async () => void (await deleteLiveVms()));

  test("a 500 on create is retried, and the VM the retry made is recorded and tracked", async () => {
    const ledger = ledgerIn("create-500");
    let calls = 0;
    const waits: number[] = [];
    const lines: string[] = [];
    const fs = {
      vms: {
        create: async () => {
          calls++;
          if (calls === 1) throw providerError(500, "Internal server error");
          return { vm: { delete: async () => {} } as unknown as Vm, vmId: "vm-after-500" };
        },
      },
    } as unknown as Parameters<typeof createVm>[0];
    const made = await createVm(fs, ledger, { name: "cmuxnp-dev-vmimg-t-500", snapshotId: "sh-t" }, { sleep: async (ms) => void waits.push(ms), log: (l) => void lines.push(l) });
    expect(made.vmId).toBe("vm-after-500");
    expect(calls).toBe(2);
    expect(waits).toEqual([10_000]);
    expect(lines[0]).toContain("PROVIDER CREATE 500: cmuxnp-dev-vmimg-t-500");
    expect(ledger.live()).toEqual([{ id: "vm-after-500", kind: "vm", name: "cmuxnp-dev-vmimg-t-500" }]);
  });

  test("a 5xx that never clears fails after the bounded retries", async () => {
    let calls = 0;
    const fs = { vms: { create: async () => { calls++; throw providerError(503, "unavailable"); } } } as unknown as Parameters<typeof createVm>[0];
    await expect(createVm(fs, ledgerIn("create-503"), { name: "cmuxnp-dev-vmimg-t-503", snapshotId: "sh-t" }, { sleep: async () => {}, delaysMs: [1, 1], log: () => {} })).rejects.toThrow("unavailable");
    expect(calls).toBe(3);
  });

  test("a 4xx or a timeout is not retried: the create may have run, or the request is wrong", async () => {
    for (const error of [providerError(400, "bad snapshot"), Object.assign(new Error("The operation timed out."), { name: "TimeoutError" })]) {
      let calls = 0;
      const fs = { vms: { create: async () => { calls++; throw error; } } } as unknown as Parameters<typeof createVm>[0];
      await expect(createVm(fs, ledgerIn("create-no-retry"), { name: "cmuxnp-dev-vmimg-t-x", snapshotId: "sh-t" }, { sleep: async () => {}, log: () => {} })).rejects.toThrow(error.message);
      expect(calls).toBe(1);
    }
  });
});

describe("a stalled smoke clone whose daemon still comes ready is a late listener, not a replacement (roll 46828651885)", () => {
  // A fake clock: the first exec answers 12 s after the create returned (a stall), the 30 s listen poll misses.
  function fakeClone(readyCode: number) {
    let now = 1_000_000;
    const clock = spyOn(Date, "now").mockImplementation(() => now);
    const commands: string[] = [];
    let execs = 0;
    const vm = {
      delete: async () => {},
      exec: async ({ command }: { command: string }) => {
        commands.push(command);
        if (command === "true") {
          execs++;
          if (execs === 1) now += 12_000;
          return { statusCode: 0, stdout: "", stderr: "" };
        }
        if (command.includes("guest-wait-ms")) {
          now += 30_000;
          return { statusCode: 1, stdout: "guest-wait-ms 30001\n", stderr: "" };
        }
        if (command.includes("daemon-ready")) {
          now += 40_000;
          return readyCode === 0 ? { statusCode: 0, stdout: "daemon-ready\n", stderr: "" } : { statusCode: 1, stdout: "", stderr: "not ready" };
        }
        return { statusCode: 0, stdout: "", stderr: "" };
      },
    } as unknown as Vm;
    const fs = { vms: { create: async () => ({ vm, vmId: "vm-stalled" }) } } as unknown as Parameters<typeof createVm>[0];
    return { fs, commands, restore: () => clock.mockRestore() };
  }

  afterEach(async () => void (await deleteLiveVms()));

  test("the stalled clone is waited on for the long ready wait and passes as late", async () => {
    const { fs, commands, restore } = fakeClone(0);
    try {
      const { row } = await measureClone(fs as never, ledgerIn("smoke-stall-ready"), "cmuxnp-dev-vmimg-t-smoke-1", "sh-t");
      expect(row.createDoneToFirstExecMs).toBe(12_000);
      expect(row.createToListeningMs).toBe(-1);
      expect(row.createToReadyMs as number).toBeGreaterThan(0);
      expect(commands.some((c) => c.includes(`seq 1 ${STALLED_READY_WAIT_S * 2}`))).toBe(true);
    } finally {
      restore();
    }
  });

  test("a stalled clone still not ready after the long wait is the provider's", async () => {
    const { fs, restore } = fakeClone(1);
    try {
      await expect(measureClone(fs as never, ledgerIn("smoke-stall-never"), "cmuxnp-dev-vmimg-t-smoke-2", "sh-t")).rejects.toThrow(
        `guest stalled: first exec 12000 ms after the create returned, then no daemon listening in the 30 s poll, nor ready in the ${STALLED_READY_WAIT_S} s wait after it`,
      );
    } finally {
      restore();
    }
  });
});
