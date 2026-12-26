import { afterEach, expect, test } from "bun:test";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { Control, SPARE_LINK_MS, SPARE_MAKE_MS, type SpareSilent } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { BunSql } from "../server/control/src/sql.ts";

// A spare whose agent never dials in, on a clock that moves only when a test moves it. A move to Cloud that was given
// one failed after a minute, and a new chat waited two minutes and failed. Each now gets another machine.

class Clock {
  at = 0;
  private timers: { at: number; fn: () => void }[] = [];
  now = () => this.at;
  after(ms: number, fn: () => void) {
    const t = { at: this.at + ms, fn };
    this.timers.push(t);
    return () => void (this.timers = this.timers.filter((x) => x !== t));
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
    await settled();
  }
}
const settled = async () => {
  for (let i = 0; i < 100; i++) await Promise.resolve();
};

let control: Control | undefined;
afterEach(() => {
  control?.shutdown();
  control = undefined;
});

/** A plane whose machines dial in only when a test says so (`dial`); a create waits for `hold` when one is set. */
function plane(store = new Store(new BunSql(":memory:"), { syncAppend: true }), pool: { sm?: number } = {}) {
  const clock = new Clock();
  const made: string[] = [];
  const destroyed: string[] = [];
  const said: SpareSilent[] = [];
  const p = { hold: undefined as Promise<void> | undefined };
  const driver = {
    name: "fake",
    capabilities: {},
    async create() {
      const id = `vm-${made.length + 1}`;
      made.push(id);
      await p.hold;
      return { providerId: id };
    },
    async destroy(id: string) {
      destroyed.push(id);
    },
  } as unknown as MachineDriver;
  const c = (control = new Control({ store, driver, controlUrl: () => "ws://plane/v1/machine", pool, warmAgents: "", idlePauseMs: 0, spareClock: clock, onSpareSilent: (what) => said.push(what), features: [] }));
  const dial = (id: string) => c.onMachineMessage(id, c.onMachineOpen(id, () => {}), { op: "hello", machineId: id, version: 1, warm: {} });
  const spare = () => c.createMachine({ size: "sm", pooled: true, name: "standby-sm" });
  const forMove = (by: string) => c.machineForChat({ by, agent: "claude", teamId: null, ownerId: null }, null);
  const chat = async () => {
    const t = c.createThread({ agent: "echo" }, null);
    await settled();
    return t;
  };
  const now = (t: ThreadInfo) => c.getThread(t.id)!;
  return Object.assign(p, { c, clock, made, destroyed, said, dial, spare, forMove, chat, now });
}

test("a new chat whose spare never connects gets a machine of its own, and the spare is deleted", async () => {
  const p = plane();
  const silent = await p.spare();
  const t = await p.chat();
  expect(p.now(t)).toMatchObject({ machineId: silent.id, marks: { path: "pool" } });
  await p.clock.forward(SPARE_LINK_MS - 1);
  expect(p.now(t).machineId).toBe(silent.id);
  await p.clock.forward(1);
  const own = p.now(t).machineId!;
  expect(own).not.toBe(silent.id);
  expect(p.now(t).marks.path).toBe("cold");
  expect(p.destroyed).toEqual(["vm-1"]);
  expect(p.c.getMachine(silent.id)).toBeUndefined();
  p.dial(own);
  await settled();
  expect(p.now(t).status).not.toBe("error");
  expect(p.now(t).marks.session_sent).toBeDefined();
  expect(p.clock.pending).toBe(0);
  expect(p.said).toEqual([{ for: "chat", waited_ms: SPARE_LINK_MS }]);
});

test("a new chat whose spare never connects takes another spare that is connected", async () => {
  const p = plane();
  const silent = await p.spare();
  const t = await p.chat();
  const good = await p.spare();
  p.dial(good.id);
  await p.clock.forward(SPARE_LINK_MS);
  expect(p.now(t)).toMatchObject({ machineId: good.id, marks: { path: "pool" } });
  expect(p.made.length).toBe(2);
  expect(p.c.getMachine(silent.id)).toBeUndefined();
});

test("a spare whose making hangs is waited for 20 s, and deleted when the provider answers after all", async () => {
  const p = plane();
  let answer!: () => void;
  p.hold = new Promise<void>((r) => (answer = r));
  p.spare().catch(() => {});
  await settled();
  const t = await p.chat();
  const spare = p.now(t).machineId!;
  p.hold = undefined;
  await p.clock.forward(SPARE_MAKE_MS - 1);
  expect(p.now(t).machineId).toBe(spare);
  await p.clock.forward(1);
  expect(p.now(t).machineId).not.toBe(spare);
  expect(p.destroyed).toEqual([]);
  answer();
  await settled();
  expect(p.destroyed).toEqual(["vm-1"]);
  expect(p.c.getMachine(spare)).toBeUndefined();
  expect(p.said).toEqual([{ for: "chat", waited_ms: SPARE_MAKE_MS }]);
});

test("a move whose spare never connects gets another machine, and the next person is not given that spare", async () => {
  const p = plane();
  const silent = await p.spare();
  const first = p.forMove("one");
  await p.clock.forward(SPARE_LINK_MS);
  const a = await first;
  expect(a).toMatchObject({ spare: false });
  expect(a.machine.id).not.toBe(silent.id);
  // Its agent dials in after all, too late: it is going, and another person is not given it.
  p.dial(silent.id);
  const b = await p.forMove("two");
  expect(b).toMatchObject({ spare: false });
  expect(p.destroyed).toEqual(["vm-1"]);
  expect(p.c.getMachine(silent.id)).toBeUndefined();
  expect(p.said).toEqual([{ for: "move", waited_ms: SPARE_LINK_MS }]);
});

test("after a move met a silent spare, the pool has a fresh one, and the next move takes it", async () => {
  const p = plane(undefined, { sm: 1 });
  const spares = () => p.c.listMachines(null).filter((m) => m.pooled);
  p.c.refillPool();
  await settled();
  const [silent] = spares();
  const first = p.forMove("one");
  await p.clock.forward(SPARE_LINK_MS);
  expect(await first).toMatchObject({ spare: false });
  await settled();
  expect(p.destroyed).toEqual(["vm-1"]);
  const [fresh, ...more] = spares();
  expect(more).toEqual([]);
  expect(fresh!.id).not.toBe(silent!.id);
  p.dial(fresh!.id);
  expect(await p.forMove("two")).toMatchObject({ spare: true, machine: { id: fresh!.id } });
});

test("a spare the provider is slow to make is kept while nobody waits for it", async () => {
  const p = plane();
  let answer!: () => void;
  p.hold = new Promise<void>((r) => (answer = r));
  const asked = p.spare();
  await p.clock.forward(10 * SPARE_MAKE_MS);
  expect(p.c.listMachines(null)).toMatchObject([{ pooled: true, state: "creating" }]);
  answer();
  const made = await asked;
  p.dial(made.id);
  expect(await p.forMove("one")).toMatchObject({ spare: true, machine: { id: made.id } });
  expect(p.destroyed).toEqual([]);
  expect(p.said).toEqual([]);
});
