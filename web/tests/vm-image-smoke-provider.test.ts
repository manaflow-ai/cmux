import { describe, expect, test } from "bun:test";
import { CLONE_KEEPALIVE_COMMAND, daemonListening, imageLatency, keepClonesAwake, lateListeners, measureCloneRetrying, providerLatency, providerStall, ProviderUnfinished } from "../scripts/cmux-vm-image/smoke";
import type { Vm } from "../scripts/cmux-vm-image/guest";

const clone = (vmId: string) => ({ vm: {} as Vm, vmId, name: `cmuxnp-dev-vmimg-t-smoke-${vmId}` });
const row = (createApiMs: number, listening: number, ready: number) => ({ vmId: "vm", createApiMs, createDoneToListeningMs: listening, createDoneToReadyMs: ready });

describe("smoke daemon-listening judges the image, not the provider", () => {
  test("a slow create call does not fail the check", () => {
    // Roll 43953739384: createApi raw 40323/7132/25760/4371/2866 ms.
    const rows = [row(40323, 900, 1200), row(7132, 800, 1100), row(25760, 950, 1300), row(4371, 700, 1000), row(2866, 750, 1050)];
    expect(daemonListening(rows)).toBe(true);
    expect((providerLatency(rows, []).createApi as { p95: number }).p95).toBe(40323);
    expect(imageLatency(rows)).not.toHaveProperty("createApi");
  });

  test("a daemon that never listened on a finished clone fails it", () => {
    expect(daemonListening([row(500, 900, 1200), row(500, -1, -1)])).toBe(false);
    expect(daemonListening([row(500, 900, -1)])).toBe(false);
    expect(daemonListening([])).toBe(false);
  });

  test("a daemon that listened after the 30 s poll but came ready passes, named as late", () => {
    // Roll 46562866885 clone 3: listen poll ran out (guestWait 30002 ms), ready at 42198 ms.
    const rows = [row(64332, 11219, 11629), row(3707, -1, 42198)];
    expect(daemonListening(rows)).toBe(true);
    expect(lateListeners(rows)).toEqual(["vm ready at 42198 ms"]);
    expect(lateListeners([row(500, 900, 1200)])).toEqual([]);
  });
});

describe("providerStall", () => {
  test("roll 43953739384 clone 3: a guest stalled 13.8 s before its first exec is the provider's", () => {
    expect(providerStall(25760, 39606, 1)).toContain("first exec 13846 ms after the create returned");
  });

  test("roll 46265509897: guests stalled 7.1 s and 9.4 s before their first exec are the provider's", () => {
    expect(providerStall(1000, 8081, 1)).toContain("first exec 7081 ms after the create returned");
    expect(providerStall(1000, 10371, 1)).toContain("first exec 9371 ms after the create returned");
  });

  test("roll 46224219811: the slowest healthy first exec (3.4 s) with no daemon is still the image's", () => {
    expect(providerStall(1000, 4363, 1)).toBeUndefined();
  });

  test("a guest that answered promptly and has no daemon is the image's", () => {
    expect(providerStall(4371, 5037, 1)).toBeUndefined();
  });

  test("rolls 46720613237 and 46766938096: no daemon after a 134 s or 74 s create is the provider's overload", () => {
    expect(providerStall(134189, 136660, 1)).toContain("create call took 134189 ms");
    expect(providerStall(73657, 75742, 1)).toContain("create call took 73657 ms");
  });

  test("a create under 30 s whose guest answered promptly and has no daemon is still the image's", () => {
    expect(providerStall(25270, 25413, 1)).toBeUndefined();
  });

  test("a slow create whose daemon listened is never a stall", () => {
    expect(providerStall(77865, 78384, 0)).toBeUndefined();
  });

  test("a listening daemon is never a stall", () => {
    expect(providerStall(25760, 39606, 0)).toBeUndefined();
  });
});

describe("measureCloneRetrying", () => {
  test("replaces a clone the provider never finished and deletes it", async () => {
    const deleted: string[] = [];
    const budget = { left: 3, unfinished: [] as string[] };
    const result = await measureCloneRetrying(
      async (attempt) => {
        if (attempt === 0) throw new ProviderUnfinished(clone("vm-a"), "first exec: guest never answered an exec");
        return { clone: clone("vm-b"), row: row(500, 900, 1200) };
      },
      async (c) => void deleted.push(c.vmId),
      budget,
      0,
    );
    expect(result.clone.vmId).toBe("vm-b");
    expect(deleted).toEqual(["vm-a"]);
    expect(budget).toEqual({ left: 2, unfinished: ["first exec: guest never answered an exec"] });
  });

  test("a failed create has no clone to delete", async () => {
    const deleted: string[] = [];
    const budget = { left: 1, unfinished: [] as string[] };
    await measureCloneRetrying(
      async (attempt) => {
        if (attempt === 0) throw new ProviderUnfinished(undefined, "create: 429");
        return { clone: clone("vm-b"), row: row(500, 900, 1200) };
      },
      async (c) => void deleted.push(c.vmId),
      budget,
      0,
    );
    expect(deleted).toEqual([]);
  });

  test("stops at the budget, naming the provider", async () => {
    const budget = { left: 1, unfinished: [] as string[] };
    const run = measureCloneRetrying(async () => { throw new ProviderUnfinished(clone("vm-x"), "create: 500"); }, async () => {}, budget, 0);
    await expect(run).rejects.toThrow("provider never finished 2 clones: create: 500; create: 500");
  });

  test("never retries an image failure", async () => {
    let calls = 0;
    const budget = { left: 3, unfinished: [] as string[] };
    const run = measureCloneRetrying(async () => { calls++; throw new Error("image broke"); }, async () => {}, budget, 0);
    await expect(run).rejects.toThrow("image broke");
    expect(calls).toBe(1);
    expect(budget.left).toBe(3);
  });
});

describe("keepClonesAwake", () => {
  test("rolls 46731406561 and 46720613237: every kept clone gets outbound traffic each interval, so none reaches the 300 s idle pause", async () => {
    const sent: string[] = [];
    const kept = [clone("a"), clone("b")];
    const k = keepClonesAwake(kept, new Set(), { everyMs: 5, exec: async (vm, command) => { sent.push(`${kept.find((c) => c.vm === vm)?.vmId}:${command}`); } });
    await new Promise((r) => setTimeout(r, 30));
    await k.stop();
    expect(sent.filter((x) => x.startsWith("a:")).length).toBeGreaterThanOrEqual(2);
    expect(sent.filter((x) => x.startsWith("b:")).length).toBeGreaterThanOrEqual(2);
    expect(sent.every((x) => x.endsWith(CLONE_KEEPALIVE_COMMAND))).toBe(true);
  });

  test("a clone in its measured idle window is left alone, and clones added later are kept awake", async () => {
    const sent: string[] = [];
    const a = { vm: { id: "a" } as unknown as Vm, vmId: "a", name: "a" };
    const b = { vm: { id: "b" } as unknown as Vm, vmId: "b", name: "b" };
    const kept = [a];
    const k = keepClonesAwake(kept, new Set(["a"]), { everyMs: 5, exec: async (vm) => { sent.push((vm as unknown as { id: string }).id); } });
    kept.push(b);
    await new Promise((r) => setTimeout(r, 30));
    await k.stop();
    expect(sent).not.toContain("a");
    expect(sent).toContain("b");
  });

  test("a failed keepalive is logged, not thrown, and stop returns at once", async () => {
    const logs: string[] = [];
    const k = keepClonesAwake([clone("a")], new Set(), { everyMs: 5, exec: async () => { throw new Error("placement rejected"); }, log: (l) => logs.push(l) });
    await new Promise((r) => setTimeout(r, 20));
    const t = Date.now();
    await k.stop();
    expect(Date.now() - t).toBeLessThan(1000);
    expect(logs.some((l) => l.includes("WARN keepalive a: Error: placement rejected"))).toBe(true);
  });

  test("stop before the first interval sends nothing", async () => {
    let n = 0;
    const k = keepClonesAwake([clone("a")], new Set(), { everyMs: 60_000, exec: async () => { n++; } });
    await k.stop();
    expect(n).toBe(0);
  });
});
