import { afterEach, expect, test } from "bun:test";
import { Control } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver, ProviderState } from "../server/control/src/drivers/types.ts";
import { BunSql } from "../server/control/src/sql.ts";

// A machine that is being paused freezes with whatever it had begun. Its agent's dial can be under way then: the
// greeting arrives when the machine sleeps already. Taken as a machine that woke, the machine read "ready" for good
// while it slept, and what was sent on that connection woke it again.

let control: Control | undefined;
afterEach(() => {
  control?.shutdown();
  control = undefined;
});

const settled = async () => {
  for (let i = 0; i < 100; i++) await Promise.resolve();
};

/** A plane with one paused machine, and a provider that says `p.seen` when asked where the machine is. */
async function asleep() {
  const p = { seen: { state: "paused" } as ProviderState | undefined, hold: undefined as Promise<void> | undefined, asks: 0, resumes: 0 };
  const driver = {
    name: "fake",
    capabilities: { pause: true },
    create: async () => ({ providerId: "vm-1" }),
    pause: async () => {},
    resume: async () => void p.resumes++,
    destroy: async () => {},
    state: async () => {
      p.asks++;
      await p.hold;
      return p.seen;
    },
  } as unknown as MachineDriver;
  const c = (control = new Control({ store: new Store(new BunSql(":memory:"), { syncAppend: true }), driver, controlUrl: () => "ws://plane/v1/machine", pool: {}, warmAgents: "", idlePauseMs: 0, features: [] }));
  const m = await c.createMachine({ size: "sm", name: "m" });
  const dial = () => {
    const sent: string[] = [];
    const link = c.onMachineOpen(m.id, (msg) => void sent.push(msg.op));
    c.onMachineMessage(m.id, link, { op: "hello", machineId: m.id, version: 1, warm: {} });
    return { sent, link };
  };
  const first = dial();
  await settled();
  expect(c.getMachine(m.id)?.state).toBe("ready");
  await c.pauseMachine(m.id);
  c.onMachineClose(m.id, first.link);
  expect(c.getMachine(m.id)?.state).toBe("paused");
  return Object.assign(p, { c, id: m.id, dial, state: () => c.getMachine(m.id)?.state });
}

test("a dial begun before the pause does not make a sleeping machine ready, and nothing is sent to it", async () => {
  const p = await asleep();
  const late = p.dial();
  await settled();
  expect(p.state()).toBe("paused");
  expect(late.sent).toEqual([]);
});

test("a machine that really woke is ready with its dial", async () => {
  const p = await asleep();
  p.seen = { state: "running" };
  const back = p.dial();
  await settled();
  expect(p.state()).toBe("ready");
  expect(back.sent).toContain("link.seq");
});

test("a provider that cannot say: the dial counts, as before", async () => {
  const p = await asleep();
  p.seen = undefined;
  p.dial();
  await settled();
  expect(p.state()).toBe("ready");
});

test("a wake asked for on the held connection finds it: nobody waits for a second dial", async () => {
  const p = await asleep();
  const late = p.dial();
  await settled();
  await p.c.resumeMachine(p.id);
  await settled();
  expect(p.resumes).toBe(1);
  expect(p.state()).toBe("ready");
  expect(late.sent).toContain("link.seq");
});

test("the machine is heard again on that connection: it is asked about again", async () => {
  const p = await asleep();
  const late = p.dial();
  await settled();
  expect(p.state()).toBe("paused");
  p.seen = { state: "running" };
  p.c.onMachineMessage(p.id, late.link, { op: "warm", warm: {} });
  await settled();
  expect(p.state()).toBe("ready");
});

test("a connection that ends while the provider is asked is not taken", async () => {
  const p = await asleep();
  let answer!: () => void;
  p.hold = new Promise<void>((r) => (answer = r));
  p.seen = { state: "running" };
  const late = p.dial();
  p.c.onMachineClose(p.id, late.link);
  answer();
  await settled();
  expect(p.state()).toBe("paused");
  expect(p.c.isLinked(p.id)).toBe(false);
});
