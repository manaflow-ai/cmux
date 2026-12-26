import { afterEach, beforeEach, expect, setSystemTime, test } from "bun:test";
import type { FromControl, FromMachine, Principal, ToControl, ToMachine } from "@cloud-ts/protocol";
import { Control, type Subscriber } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { handleLive } from "../server/control/src/live.ts";
import type { EveryOpts, Runtime } from "../server/control/src/runtime.ts";
import { BunSql } from "../server/control/src/sql.ts";

// A person's connection breaks off for a moment (another Wi-Fi, a proxy that drops it) while a program runs in their
// terminal. The control plane took that for a closed tab and hung the program up. It waits 30 s for them now. Time is
// virtual: the clock and the runtime's timers move only when a test moves them.

const START = 1_800_000_000_000;
beforeEach(() => void setSystemTime(START));
let plane: ReturnType<typeof world> | undefined;
afterEach(() => {
  plane?.control.shutdown();
  plane = undefined;
  setSystemTime();
});

const settled = async () => {
  for (let i = 0; i < 50; i++) await Promise.resolve();
};
const b64 = (s: string) => Buffer.from(s).toString("base64");
const ANN: Principal = { kind: "user", userId: "u_ann", teamId: "t_1", role: "member" };

function world(o: { idlePauseMs?: number; termMeetMs?: number } = {}) {
  let now = START;
  const tasks = new Set<{ ms: number; at: number; fn: () => unknown; when?: () => boolean }>();
  let held = 0;
  const runtime: Runtime = {
    name: "bun",
    timers: {
      every(ms: number, fn: () => unknown, opts?: EveryOpts) {
        const t = { ms, at: now + ms, fn, when: opts?.when };
        tasks.add(t);
        return () => void tasks.delete(t);
      },
    },
    waitUntil(p) {
      held++;
      void p.catch(() => {}).finally(() => held--);
    },
  };
  const paused: string[] = [];
  const woken: string[] = [];
  let made = 0;
  const driver = {
    name: "fake",
    capabilities: { pause: true },
    create: async () => ({ providerId: `vm-${++made}` }),
    pause: async (id: string) => void paused.push(id),
    resume: async (id: string) => void woken.push(id),
    destroy: async () => {},
  } as unknown as MachineDriver;
  const control = new Control({ store: new Store(new BunSql(":memory:"), { syncAppend: true }), driver, controlUrl: () => "ws://plane", pool: {}, warmAgents: "", idlePauseMs: o.idlePauseMs ?? 0, termMeetMs: o.termMeetMs, runtime });

  const forward = async (ms: number) => {
    for (const end = now + ms; ; ) {
      await settled();
      const next = [...tasks].filter((t) => t.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!next) {
        now = end;
        setSystemTime(now);
        return settled();
      }
      now = Math.max(now, next.at);
      setSystemTime(now);
      next.at = now + next.ms;
      if (!next.when || next.when()) await next.fn();
    }
  };
  /** A machine with its agent's side in the test's hands. */
  const machine = async (teamId = "t_1") => {
    const m = await control.createMachine({ size: "sm", teamId });
    const got: ToMachine[] = [];
    let link: ReturnType<Control["onMachineOpen"]>;
    const say = (x: FromMachine) => control.onMachineMessage(m.id, link, x);
    /** Its agent dials in, as it does after a start and after a wake. */
    const dial = () => {
      link = control.onMachineOpen(m.id, (x) => {
        got.push(x);
        if (x.op === "ping") queueMicrotask(() => say({ op: "pong", at: x.at }));
      });
      say({ op: "hello", machineId: m.id, version: 1, warm: {} });
    };
    dial();
    /** Paused: its connection goes with it, and what it was sent so far is not looked at any more. */
    const sleep = async () => {
      await control.pauseMachine(m.id);
      control.onMachineClose(m.id, link);
      got.length = 0;
    };
    let at = 0;
    const print = (termId: string, s: string) => {
      say({ op: "term.data", termId, data: b64(s), seq: ["s1", at] });
      at += Buffer.byteLength(s);
    };
    const ops = (op: ToMachine["op"], termId?: string) => got.filter((x) => x.op === op && (termId === undefined || (x as { termId?: string }).termId === termId)).length;
    return { id: m.id, got, say, print, ops, dial, sleep };
  };
  /** One connection of a person. */
  const connect = (principal: Principal | null = ANN) => {
    const got: FromControl[] = [];
    const sub: Subscriber = { principal, send: (m) => void got.push(m) };
    const send = (m: ToControl) => handleLive(control, sub, m);
    return {
      got,
      send,
      /** Back after a lost connection with nothing typed, as apps/cmux-bridge/src/term.ts asks then. */
      back: async (machineId: string, termId = "t1") => {
        send({ op: "term.open", machineId, termId, cols: 80, rows: 24, wake: false });
        for (const rows of [23, 24]) send({ op: "term.resize", termId, cols: 80, rows, wake: false });
        await settled();
      },
      open: async (machineId: string, termId = "t1") => {
        send({ op: "term.open", machineId, termId, cols: 80, rows: 24 });
        await settled();
      },
      type: (s: string, termId = "t1") => send({ op: "term.input", termId, data: b64(s) }),
      closeTab: (termId = "t1") => send({ op: "term.close", termId }),
      /** The connection is gone, however it was closed. */
      gone: () => control.dropSubscriber(sub),
      text: () => got.map((m) => (m.op === "term.data" ? Buffer.from(m.data, "base64").toString() : "")).join(""),
      errors: () => got.filter((m) => m.op === "error").map((m) => (m as { message: string }).message),
      exits: () => got.filter((m) => m.op === "term.exit").length,
    };
  };
  return { control, forward, machine, connect, paused, woken, held: () => held };
}
const typed = (m: { got: ToMachine[] }) => m.got.map((x) => (x.op === "term.input" ? Buffer.from(x.data, "base64").toString() : "")).join("");

/** A terminal in use. */
async function open(o: { idlePauseMs?: number; termMeetMs?: number } = {}) {
  const w = (plane = world(o));
  const m = await w.machine();
  const a = w.connect();
  await a.open(m.id);
  m.print("t1", "$ ");
  a.type("top\n");
  await settled();
  return { w, m, a };
}

test("a connection that broke off for less than 30 s finds its program, and what it printed meanwhile, once", async () => {
  const { w, m, a } = await open();
  a.gone();
  m.print("t1", "one ");
  await w.forward(29_000);
  m.print("t1", "two ");
  expect(m.ops("term.close")).toBe(0);
  const b = w.connect();
  await b.open(m.id);
  expect(b.text()).toBe("one two ");
  m.print("t1", "three");
  b.type("q");
  await settled();
  expect(b.text()).toBe("one two three");
  expect(a.text()).toBe("$ ");
  expect(typed(m)).toBe("top\nq");
  // Nothing is left that would end it later, and nothing keeps the control plane in memory.
  await w.forward(3_600_000);
  expect(m.ops("term.close")).toBe(0);
  expect(w.held()).toBe(0);
});

test("after 30 s without its client the program is hung up, once, as a closed tab's is", async () => {
  const { w, m, a } = await open();
  a.gone();
  await w.forward(29_999);
  expect(m.ops("term.close")).toBe(0);
  await w.forward(5_001);
  expect(m.got.filter((x) => x.op === "term.close")).toEqual([{ op: "term.close", termId: "t1" }]);
  await w.forward(3_600_000);
  expect(m.ops("term.close")).toBe(1);
  expect(w.held()).toBe(0);
});

test("a closed tab ends the program at once, and once", async () => {
  const { m, a, w } = await open();
  a.closeTab();
  expect(m.ops("term.close")).toBe(1);
  a.gone();
  await w.forward(60_000);
  expect(m.ops("term.close")).toBe(1);
  expect(w.held()).toBe(0);
});

test("only the same person with the same role in the same team gets it back", async () => {
  const others: [string, Principal | null, string][] = [
    ["a colleague", { ...ANN, userId: "u_bob" }, "terminal id taken"],
    ["the same person in another team", { ...ANN, teamId: "t_2" }, "no machine"],
    ["the same person with another role", { ...ANN, role: "admin" }, "terminal id taken"],
    ["a service of the team", { ...ANN, kind: "service" }, "terminal id taken"],
    ["nobody known", null, "terminal id taken"],
  ];
  const { w, m, a } = await open();
  a.gone();
  m.print("t1", "secret");
  for (const [who, principal, answer] of others) {
    const b = w.connect(principal);
    await b.open(m.id);
    b.type("rm\n");
    await settled();
    expect([who, b.errors(), b.text()]).toEqual([who, [answer], ""]);
  }
  expect(typed(m)).toBe("top\n");
  const own = w.connect();
  await own.open(m.id);
  expect(own.text()).toBe("secret");
});

test("a client that cannot be told from another gets no wait", async () => {
  const w = (plane = world());
  const m = await w.machine();
  const a = w.connect(null);
  await a.open(m.id);
  a.gone();
  expect(m.ops("term.close")).toBe(1);
});

test("access lost meanwhile ends it at once, for that person only", async () => {
  const { w, m, a } = await open();
  const bob = w.connect({ ...ANN, userId: "u_bob" });
  await bob.open(m.id, "t2");
  a.gone();
  bob.gone();
  w.control.endTermsOf("t_1", "u_ann");
  expect([m.ops("term.close", "t1"), m.ops("term.close", "t2")]).toEqual([1, 0]);
});

test("a second connection takes the terminal over while the first still lives: the first ends, and only one has it", async () => {
  const { w, m, a } = await open();
  const b = w.connect();
  await b.open(m.id);
  expect(a.exits()).toBe(1);
  a.type("lost");
  b.type("kept");
  await settled();
  expect(typed(m)).toBe("top\nkept");
  m.print("t1", "out");
  expect([a.text(), b.text()]).toEqual(["$ ", "out"]);
  // The end of the first connection, however late, is nothing to the terminal.
  a.gone();
  await w.forward(60_000);
  expect(m.ops("term.close")).toBe(0);
});

test("output past 256 KiB: the newest stays, in order, and the limit holds", async () => {
  const { w, m, a } = await open();
  a.gone();
  for (let i = 0; i < 400; i++) m.print("t1", `${String(i).padStart(4, "0")}${"x".repeat(2_996)}`);
  const b = w.connect();
  await b.open(m.id);
  const text = b.text();
  expect(text.length).toBeLessThanOrEqual((256 * 1024 * 3) / 4);
  expect(text.length).toBeGreaterThan(150_000);
  const seen = text.match(/\d{4}/g)!.map(Number);
  expect(seen.at(-1)).toBe(399);
  expect(seen).toEqual(Array.from({ length: seen.length }, (_, i) => 400 - seen.length + i));
  // One piece larger than all of it: its end stays.
  b.gone();
  m.print("t1", `${"y".repeat(600_000)}end`);
  const c = w.connect();
  await c.open(m.id);
  expect(c.text().length).toBeLessThanOrEqual((256 * 1024 * 3) / 4);
  expect(c.text().endsWith("yend")).toBe(true);
});

test("a program that ended meanwhile: its client hears its last words and its end, and gets no new shell", async () => {
  const { w, m, a } = await open();
  a.gone();
  m.print("t1", "bye");
  m.say({ op: "term.exit", termId: "t1", code: 3 });
  const opens = m.ops("term.open");
  const b = w.connect();
  await b.open(m.id);
  expect(b.text()).toBe("bye");
  expect(b.got.at(-1)).toEqual({ op: "term.exit", termId: "t1", code: 3 });
  expect(m.ops("term.open")).toBe(opens);
  expect(w.held()).toBe(0);
});

test("one that ended and was never asked for again is forgotten without a word to the machine", async () => {
  const { w, m, a } = await open();
  a.gone();
  m.say({ op: "term.exit", termId: "t1", code: 0 });
  await w.forward(60_000);
  expect(m.ops("term.close")).toBe(0);
  expect(w.control.termOwner("t1")).toBeUndefined();
  expect(w.held()).toBe(0);
});

test("at most eight wait on one machine: a ninth ends the one that has waited longest", async () => {
  const w = (plane = world());
  const [m, other] = [await w.machine(), await w.machine()];
  const x = w.connect();
  await x.open(other.id, "elsewhere");
  x.gone();
  for (let i = 1; i <= 9; i++) {
    const c = w.connect();
    await c.open(m.id, `n${i}`);
    c.gone();
    await w.forward(1_000);
  }
  expect(m.got.filter((g) => g.op === "term.close")).toEqual([{ op: "term.close", termId: "n1" }]);
  expect(other.ops("term.close")).toBe(0);
});

test("the wait does not count as use: the machine is paused when it would have been, and the terminal ends without a wake", async () => {
  const { w, m, a } = await open({ idlePauseMs: 10_000 });
  a.gone();
  await w.forward(21_000);
  expect(w.paused).toHaveLength(1);
  await w.forward(60_000);
  expect(w.control.getMachine(m.id)!.state).toBe("paused");
  expect(w.control.termOwner("t1")).toBeUndefined();
  expect(w.held()).toBe(0);
});

test("a machine deleted meanwhile takes the wait with it", async () => {
  const { w, m, a } = await open();
  a.gone();
  await w.control.deleteMachine(m.id);
  expect(w.control.termOwner("t1")).toBeUndefined();
  await settled();
  expect(w.held()).toBe(0);
  const b = w.connect();
  await b.open(m.id);
  expect(b.errors()).toEqual(["no machine"]);
});

test("the same id on another machine is another terminal: the one that waited ends", async () => {
  const { w, m, a } = await open();
  const other = await w.machine();
  a.gone();
  m.print("t1", "not yours");
  const b = w.connect();
  await b.open(other.id);
  expect(m.ops("term.close", "t1")).toBe(1);
  expect(other.ops("term.open", "t1")).toBe(1);
  expect(b.text()).toBe("");
});

test("back on a new connection with nothing typed, the machine sleeps on; the first key wakes it, in the same shell, once", async () => {
  const { w, m, a } = await open();
  await m.sleep();
  a.gone();
  await w.forward(5_000);
  const b = w.connect();
  await b.back(m.id);
  // Its own redraw after a new size is not a person's key either.
  b.send({ op: "term.input", termId: "t1", data: b64("\x0c"), wake: false });
  await w.forward(3_600_000);
  expect([w.control.getMachine(m.id)!.state, w.woken, m.got]).toEqual(["paused", [], []]);
  expect(w.held()).toBe(0);
  b.type("ls\n");
  await settled();
  expect(w.woken).toHaveLength(1);
  m.dial();
  await settled();
  // The terminal first, then its size. The keys wait for its first word: the shell may be one that is just ending.
  const asked = () => m.got.map((x) => x.op).filter((op) => op.startsWith("term."));
  expect(asked()).toEqual(["term.open", "term.resize", "term.input"]);
  expect(typed(m)).toBe("\x0c");
  m.print("t1", "$ ");
  await settled();
  expect(asked()).toEqual(["term.open", "term.resize", "term.input", "term.input"]);
  expect(typed(m)).toBe("\x0cls\n");
  expect(b.text()).toBe("$ ");
  expect(b.errors()).toEqual([]);
});

test("back later than 30 s, its shell is gone: a new one is asked for when the machine wakes, for the key that woke it", async () => {
  const { w, m, a } = await open();
  await m.sleep();
  a.gone();
  await w.forward(60_000);
  const b = w.connect();
  await b.back(m.id);
  expect(w.woken).toEqual([]);
  b.type("ls\n");
  await settled();
  m.dial();
  m.print("t1", "$ ");
  await settled();
  expect([m.ops("term.open"), typed(m)]).toEqual([1, "ls\n"]);
});

test("under a program that says nothing the first keys wait a moment, not for ever", async () => {
  const { w, m, a } = await open({ termMeetMs: 5 });
  await m.sleep();
  a.gone();
  const b = w.connect();
  await b.back(m.id);
  b.type("q");
  await settled();
  m.dial();
  await settled();
  expect(typed(m)).toBe("");
  while (!typed(m)) await Bun.sleep(1);
  expect(typed(m)).toBe("q");
});

test("back with nothing typed on a machine that is awake: it is asked at once, and that is no use of it", async () => {
  const { w, m, a } = await open({ idlePauseMs: 60_000 });
  await w.forward(29_000);
  a.gone();
  const opens = m.ops("term.open");
  const b = w.connect();
  await b.back(m.id);
  expect(m.ops("term.open")).toBe(opens + 1);
  m.print("t1", "more");
  expect(b.text()).toBe("more");
  await w.forward(62_000);
  expect(w.paused).toHaveLength(1);
});

test("a machine whose connection is away for a moment is asked when it is there again; keys that wait still wake one", async () => {
  const { w, m, a } = await open();
  await m.sleep();
  a.type("vi\n");
  await settled();
  expect(w.woken).toHaveLength(1);
  a.gone();
  const b = w.connect();
  await b.back(m.id);
  m.dial();
  await settled();
  expect(typed(m)).toBe("vi\n");
});
