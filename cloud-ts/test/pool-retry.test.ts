import { AsyncLocalStorage } from "node:async_hooks";
import { afterEach, expect, test } from "bun:test";
import { Control } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { POOL_RETRY_MAX_MS, POOL_RETRY_MS, type PoolClock } from "../server/control/src/pool-retry.ts";
import { Refused } from "../server/control/src/refusal.ts";
import { BunSql } from "../server/control/src/sql.ts";

// A pool spare whose create fails, on a clock that moves only when a test moves it. Production on 2026-12-25 asked
// about 2,300 times a minute for spares that had been refused: every plane asked again each 10 s, for ever.

class Clock implements PoolClock {
  at = 0;
  spread = 0.5; // the middle: no spread
  private timers: { at: number; fn: () => void }[] = [];
  after(ms: number, fn: () => void) {
    const t = { at: this.at + ms, fn };
    this.timers.push(t);
    return () => void (this.timers = this.timers.filter((x) => x !== t));
  }
  now() {
    return this.at;
  }
  random() {
    return this.spread;
  }
  get pending() {
    return this.timers.length;
  }
  async forward(ms: number) {
    const end = this.at + ms;
    for (;;) {
      await settled();
      const next = this.timers.filter((t) => t.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!next) break;
      this.timers = this.timers.filter((t) => t !== next);
      this.at = next.at;
      next.fn();
    }
    this.at = end;
  }
}
/** The creates under way have answered (they wait on nothing but promises here). */
const settled = async () => {
  for (let i = 0; i < 50; i++) await Promise.resolve();
};

/** A hosted driver's refusal: its own word on whether the same ask may go through later. */
class HostRefusal extends Refused {
  constructor(
    code: string,
    readonly retryable: boolean,
  ) {
    super(code, code);
  }
}
const statusError = (status: number) => Object.assign(new Error(`HTTP ${status}`), { status });

const HOUR = 3_600_000;
let control: Control | undefined;
afterEach(() => {
  control?.shutdown();
  control = undefined;
});

/** A plane that keeps one spare, whose creates `answer` decides. `asks`: when each spare was asked for, and by whom. */
const plane = (answer: (n: number, signIn: string | undefined) => unknown, size: Record<string, number> = { sm: 1 }) => {
  const clock = new Clock();
  const requests = new AsyncLocalStorage<string>();
  const asks: { at: number; by: string | undefined; pooled: boolean }[] = [];
  const driver = {
    name: "fake",
    capabilities: {},
    async create(o: { owner?: { teamId: string | null } }) {
      const by = requests.getStore();
      asks.push({ at: clock.at, by, pooled: !o.owner?.teamId });
      const error = answer(asks.length, by);
      if (error) throw error;
      return { providerId: `vm-${asks.length}` };
    },
    async destroy() {},
  } as unknown as MachineDriver;
  const c = (control = new Control({
    store: new Store(new BunSql(":memory:"), { syncAppend: true }),
    driver,
    controlUrl: () => "ws://plane/v1/machine",
    pool: size,
    warmAgents: "",
    idlePauseMs: 0,
    signIn: () => requests.getStore(),
    poolClock: clock,
  }));
  /** A person's request with this sign-in, as the edge object ends each one. */
  const request = async (signIn: string) => {
    requests.run(signIn, () => c.poolAsked());
    await settled();
  };
  const first = async (signIn = "a") => {
    requests.run(signIn, () => c.refillPool());
    await settled();
  };
  return { clock, asks, control: c, request, first };
};

for (const [name, error] of [
  ["the plan's no", new HostRefusal("cloud.quota.exceeded", false)],
  ["401", statusError(401)],
  ["403", statusError(403)],
] as const)
  test(`a final refusal (${name}) is asked exactly once`, async () => {
    const p = plane(() => error);
    await p.first();
    await p.clock.forward(24 * HOUR);
    expect(p.asks.length).toBe(1);
    expect(p.clock.pending).toBe(0);
    // The same sign-in again, however often the app asks, is not a new reason.
    for (let i = 0; i < 100; i++) await p.request("a");
    expect(p.asks.length).toBe(1);
  });

test("a new sign-in is tried once, and two devices do not take turns", async () => {
  const p = plane(() => statusError(401));
  await p.first("a");
  await p.request("b");
  expect(p.asks.map((x) => x.by)).toEqual(["a", "b"]);
  for (let i = 0; i < 50; i++) {
    await p.request("a");
    await p.request("b");
  }
  await p.clock.forward(HOUR);
  expect(p.asks.length).toBe(2);
});

test("a sign-in renewed every minute does not ask every minute: the tries wait up to 10 minutes", async () => {
  const p = plane(() => statusError(403));
  await p.first("token-0");
  for (let minute = 1; minute <= 24 * 60; minute++) {
    await p.clock.forward(60_000);
    await p.request(`token-${minute}`);
  }
  // 10 minutes apart from the seventh on: 6 an hour while the app is used, where the old rule asked 360 times.
  expect(p.asks.length).toBeGreaterThan(140);
  expect(p.asks.length).toBeLessThanOrEqual(150);
  expect(p.asks.at(-1)!.at - p.asks.at(-2)!.at).toBe(POOL_RETRY_MAX_MS);
});

test("a new sign-in that is let in fills the pool", async () => {
  const p = plane((_, by) => (by === "expired" ? statusError(401) : undefined));
  await p.first("expired");
  await p.request("fresh");
  expect(p.asks.map((x) => x.by)).toEqual(["expired", "fresh"]);
  expect(p.control.listMachines(null).filter((m) => m.pooled).length).toBe(1);
});

test("work with no person behind it (an alarm, a machine's socket) does not start a refused pool again", async () => {
  const p = plane(() => statusError(403));
  await p.first();
  p.control.poolAsked();
  await settled();
  expect(p.asks.length).toBe(1);
});

test("a temporary error is asked again after 10 s, doubling up to 10 minutes", async () => {
  const p = plane(() => new HostRefusal("cloud.capacity.unavailable", true));
  await p.first();
  await p.clock.forward(HOUR);
  const waits = p.asks.slice(1).map((x, i) => (x.at - p.asks[i]!.at) / 1000);
  expect(waits).toEqual([10, 20, 40, 80, 160, 320, 600, 600, 600, 600]);
  expect(p.clock.pending).toBe(1);
});

test("the waits are spread by a fifth either side", async () => {
  for (const [random, first, longest] of [
    [0, 0.8 * POOL_RETRY_MS, 0.8 * POOL_RETRY_MAX_MS],
    [1, 1.2 * POOL_RETRY_MS, 1.2 * POOL_RETRY_MAX_MS],
  ] as const) {
    const p = plane(() => new Error("no answer"));
    p.clock.spread = random;
    await p.first();
    await p.clock.forward(2 * HOUR);
    expect(p.asks[1]!.at).toBe(first);
    expect(p.asks.at(-1)!.at - p.asks.at(-2)!.at).toBe(longest);
    p.control.shutdown();
  }
});

test("one plane has one retry, whoever else asks meanwhile", async () => {
  const p = plane(() => new Error("no answer"), { sm: 2 });
  await p.first();
  expect(p.asks.length).toBe(2); // both spares, at once
  for (let i = 0; i < 20; i++) {
    await p.request(`device-${i}`);
    p.control.refillPool();
  }
  expect(p.asks.length).toBe(2);
  expect(p.clock.pending).toBe(1);
  await p.clock.forward(POOL_RETRY_MS);
  expect(p.asks.length).toBe(4);
  expect(p.clock.pending).toBe(1);
});

test("a temporary error that becomes a final one ends there", async () => {
  const p = plane((n) => (n < 3 ? new Error("no answer") : statusError(401)));
  await p.first();
  await p.clock.forward(24 * HOUR);
  expect(p.asks.map((x) => x.at)).toEqual([0, 10_000, 30_000]);
});

test("a spare made starts the waits over", async () => {
  const p = plane((n) => (n === 3 ? undefined : new Error("no answer")));
  await p.first();
  await p.clock.forward(30_000);
  const spare = p.control.listMachines(null).find((m) => m.pooled)!;
  await p.control.deleteMachine(spare.id);
  await settled();
  expect(p.asks.length).toBe(4);
  await p.clock.forward(POOL_RETRY_MS);
  expect(p.asks.length).toBe(5);
});

test("a chat's own machine that is made ends a refusal; the chat itself is never held back", async () => {
  let full = true;
  const p = plane(() => (full ? new HostRefusal("cloud.quota.exceeded", false) : undefined));
  await p.first();
  await expect(p.control.createMachine({ size: "sm", teamId: "t" })).rejects.toThrow("cloud.quota.exceeded");
  await p.clock.forward(HOUR);
  expect(p.asks.map((x) => x.pooled)).toEqual([true, false]);
  full = false;
  await p.control.createMachine({ size: "sm", teamId: "t" });
  await settled();
  expect(p.asks.map((x) => x.pooled)).toEqual([true, false, false, true]);
});
