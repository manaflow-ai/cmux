import { afterEach, expect, test } from "bun:test";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { Control, MACHINE_DELETED, SPARE_LINK_MS, SPARE_MAKE_MS, type SpareSilent } from "../server/control/src/control.ts";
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
  const p: { hold?: Promise<void>; deleting?: Promise<void> } = {};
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
      await p.deleting;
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

test("a chat's own machine after a silent spare has the whole time of a start: none is claimed until it is made, and that once", async () => {
  const p = plane();
  const silent = await p.spare();
  const good = await p.spare();
  const t = await p.chat();
  const first = p.now(t).marks.machine_claimed;
  expect(first).toBeDefined();
  // Another spare is no new start: the time goes on.
  p.dial([silent, good].find((m) => m.id !== p.now(t).machineId)!.id);
  await p.clock.forward(SPARE_LINK_MS);
  expect(p.now(t)).toMatchObject({ marks: { path: "pool", machine_claimed: first } });

  const q = plane();
  await q.spare();
  const u = await q.chat();
  let answer!: () => void;
  q.hold = new Promise<void>((r) => (answer = r));
  await q.clock.forward(SPARE_LINK_MS);
  // Minutes of making, as a start without a spare may take.
  await q.clock.forward(5 * 60_000);
  expect(q.now(u).machineId).toBeNull();
  expect(q.now(u).marks.machine_claimed).toBeUndefined();
  answer();
  await settled();
  const claimed = q.now(u).marks.machine_claimed;
  expect(claimed).toBeDefined();
  // That one is the last: however long it is silent, no other is made and the time does not start again.
  await q.clock.forward(5 * 60_000);
  expect(q.now(u).marks.machine_claimed).toBe(claimed!);
  expect(q.made.length).toBe(2);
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

test("a spare whose making hangs is waited for until 40 s after it was begun, and deleted when the provider answers after all", async () => {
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
  expect(p.c["linkWaiters"].has(spare)).toBe(false); // The provider still has not answered.
  expect(p.destroyed).toEqual([]);
  answer();
  await settled();
  expect(p.destroyed).toEqual(["vm-1"]);
  expect(p.c.getMachine(spare)).toBeUndefined();
  expect(p.said).toEqual([{ for: "chat", waited_ms: SPARE_MAKE_MS }]);
});

test("a spare begun 5 s before the ask and made 30 s after it is the chat's: no second machine", async () => {
  const p = plane();
  let answer!: () => void;
  p.hold = new Promise<void>((r) => (answer = r));
  const asked = p.spare();
  await p.clock.forward(5_000);
  const t = await p.chat();
  const spare = p.now(t).machineId!;
  await p.clock.forward(30_000);
  expect(p.now(t).machineId).toBe(spare);
  answer();
  expect((await asked).id).toBe(spare);
  p.dial(spare);
  await settled();
  expect(p.now(t)).toMatchObject({ machineId: spare, marks: { path: "pool" } });
  expect(p.now(t).marks.session_sent).toBeDefined();
  expect(p.said).toEqual([]);
  expect(p.destroyed).toEqual([]);
  expect(p.made.length).toBe(1);
});

test("a spare whose making is past its time at the ask is not waited for", async () => {
  const p = plane();
  p.hold = new Promise<void>(() => {});
  p.spare().catch(() => {});
  await p.clock.forward(SPARE_MAKE_MS + 1);
  p.hold = undefined;
  const t = await p.chat();
  await p.clock.forward(0);
  expect(p.now(t).marks.path).toBe("cold");
  expect(p.made.length).toBe(2);
  expect(p.said).toEqual([{ for: "chat", waited_ms: 0 }]);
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

for (const deletion of ["pending", "refused"]) {
  test(`a move stops waiting for its silent spare while deletion is ${deletion}, without dropping other callers`, async () => {
    const p = plane();
    const silent = await p.spare();
    const destroy = Promise.withResolvers<void>();
    p.deleting = destroy.promise;
    // Independent callers on both sides of the move wait for the same hello.
    const before = p.c.waitLink(silent.id);
    const move = p.forMove("one");
    await settled();
    const others = Promise.allSettled([before, p.c.waitLink(silent.id), p.c.waitLink(silent.id)]);
    await p.clock.forward(SPARE_LINK_MS - 1);
    expect(p.c["linkWaiters"].get(silent.id)).toHaveLength(4);
    await p.clock.forward(1);
    expect((await move).machine.id).not.toBe(silent.id);
    expect(p.made).toEqual(["vm-1", "vm-2"]);
    expect(p.destroyed).toEqual(["vm-1"]);
    if (deletion === "refused") {
      destroy.reject(new Error("try later"));
      await settled();
    }
    expect(p.c["linkWaiters"].get(silent.id)).toHaveLength(3);
    if (deletion === "pending") {
      destroy.resolve();
      for (const result of await others) expect(result).toMatchObject({ status: "rejected", reason: { code: MACHINE_DELETED, status: 410 } });
    } else {
      p.dial(silent.id);
      for (const result of await others) expect(result.status).toBe("fulfilled");
    }
    expect(p.c["linkWaiters"].has(silent.id)).toBe(false);
  });
}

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
