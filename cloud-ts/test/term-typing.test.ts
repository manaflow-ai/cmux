import { afterEach, expect, setSystemTime, test } from "bun:test";
import type { FromControl, FromMachine, Principal, ToControl, ToMachine } from "@cloud-ts/protocol";
import { runTerm, type TermIo } from "../apps/cmux-bridge/src/term.ts";
import { TypedOnce } from "../apps/machine/src/typed.ts";
import { TYPING_NOTES } from "../packages/client/src/typing.ts";
import { Control, type Subscriber } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { handleLive } from "../server/control/src/live.ts";
import { BunSql } from "../server/control/src/sql.ts";

// What a person types into the app's terminal while its connection dies: typed into the machine's shell once, or the
// person is told. The app's terminal program and the control plane are the real ones; the machine is a shell that keeps
// what was typed into it, and the clock is the test's.

const ANN: Principal = { kind: "user", userId: "u_ann", teamId: "t_1", role: "member" };
let control: Control | undefined;
afterEach(() => {
  control?.shutdown();
  control = undefined;
  setSystemTime();
});
const settled = async () => {
  for (let i = 0; i < 80; i++) await Promise.resolve();
};

/** `numbers`: the machine's agent numbers input. `repeats`: the control plane says it takes repeats. */
async function world(o: { numbers?: boolean; repeats?: boolean } = {}) {
  const woken: string[] = [];
  const driver = {
    name: "fake",
    capabilities: { pause: true },
    create: async () => ({ providerId: "vm-1" }),
    pause: async () => {},
    resume: async (id: string) => void woken.push(id),
    destroy: async () => {},
  } as unknown as MachineDriver;
  const c = (control = new Control({ store: new Store(new BunSql(":memory:"), { syncAppend: true }), driver, controlUrl: () => "ws://plane", pool: {}, warmAgents: "", idlePauseMs: 0, termMeetMs: 1 }));
  const m = await c.createMachine({ size: "sm", teamId: "t_1" });

  let link: ReturnType<Control["onMachineOpen"]> | undefined;
  let typed = new TypedOnce();
  let shell = "";
  const inputs: Extract<ToMachine, { op: "term.input" }>[] = [];
  const opens: Extract<ToMachine, { op: "term.open" }>[] = [];
  const say = (x: FromMachine) => link && c.onMachineMessage(m.id, link, x);
  const handle = (x: ToMachine) => {
    if (x.op === "ping") say({ op: "pong", at: x.at });
    if (x.op === "term.open") {
      opens.push(x);
      if (x.typed && o.numbers !== false) say({ op: "term.typed", termId: x.termId, w: x.typed.w, at: typed.open(x.typed) });
      say({ op: "term.data", termId: x.termId, data: Buffer.from("$ ").toString("base64") });
    }
    if (x.op !== "term.input") return;
    inputs.push(x);
    const d = Buffer.from(x.data, "base64");
    if (!x.typed) return void (shell += d);
    const { type, at } = typed.take(x.typed.w, x.typed.at, d);
    if (type) shell += Buffer.from(type).toString();
    say({ op: "term.typed", termId: x.termId, w: x.typed.w, at });
  };
  const dial = () => {
    const l = c.onMachineOpen(m.id, (x) => queueMicrotask(() => l === link && handle(x)));
    link = l;
    say({ op: "hello", machineId: m.id, version: 1, warm: {}, ...(o.numbers === false ? {} : { typesOnce: true }) });
  };
  dial();

  /** The app: each connection is a subscriber of its own. `up`, `down`: whether what is sent that way arrives. */
  let screen = "";
  let now = 1_800_000_000_000;
  setSystemTime(now);
  const start = now;
  const line = { up: true, down: true };
  let run: ReturnType<typeof runTerm>;
  const connection = (): Subscriber => {
    const sub: Subscriber = {
      principal: ANN,
      send: (x: FromControl) => {
        if (sub !== at || !line.down) return;
        const { repeats: _, ...old } = x as FromControl & { repeats?: true };
        run.message(o.repeats === false ? (old as FromControl) : x);
      },
    };
    return sub;
  };
  let at = connection();
  const sent: ToControl[] = [];
  const io: TermIo = { tty: true, out: (d) => void (screen += Buffer.from(d as string).toString()), err: () => {}, size: () => ({ cols: 80, rows: 24 }), exit: () => {} };
  run = runTerm({
    io,
    send: (x) => {
      sent.push(x);
      if (line.up) handleLive(c, at, x);
    },
    machineId: m.id,
    newTermId: () => "t1",
    state: "ready",
  });
  run.socket("open");
  await settled();
  return {
    c, id: m.id, woken, inputs, opens, sent, line, dial,
    shell: () => shell,
    screen: () => screen,
    type: async (s: string) => {
      run.input(Buffer.from(s));
      await settled();
    },
    /** The connection is gone, and the next one is there. */
    again: async () => {
      const old = at;
      run.socket("closed");
      at = connection();
      line.up = line.down = true;
      c.dropSubscriber(old);
      run.socket("open");
      await settled();
    },
    later: async (ms: number) => {
      for (let t = 0; t < ms; t += 500) {
        setSystemTime((now += 500));
        run.tick(now - start);
        await settled();
      }
    },
    /** Paused by the plane; the machine's connection goes with it. */
    pause: async () => {
      await c.pauseMachine(m.id);
      c.onMachineClose(m.id, link!);
      link = undefined;
      await settled();
    },
    /** Another shell, or the machine as it was before all this. */
    forget: () => {
      typed = new TypedOnce();
      shell = "";
    },
  };
}

test("typed into a connection that is dead already: it is in the shell once the next one is there, once and in order", async () => {
  const w = await world();
  await w.type("a");
  w.line.up = false;
  await w.type("b");
  await w.type("c");
  expect(w.shell()).toBe("a");
  await w.again();
  await w.type("d");
  await w.later(20_000);
  expect(w.shell()).toBe("abcd");
});

test("it had arrived and only the word of that was lost: not typed a second time", async () => {
  const w = await world();
  w.line.down = false;
  await w.type("b");
  expect(w.shell()).toBe("b");
  await w.again();
  await w.type("c");
  await w.later(20_000);
  expect(w.shell()).toBe("bc");
  expect(w.screen()).not.toContain(TYPING_NOTES.lost);
});

test("typed while there is no connection: it waits for the next one", async () => {
  const w = await world();
  w.line.up = w.line.down = false;
  await w.type("b");
  await w.later(3_000);
  await w.type("c");
  await w.again();
  await w.later(3_000);
  expect(w.shell()).toBe("bc");
});

test("a person's key wakes the machine; sending it again does not", async () => {
  const w = await world();
  w.line.up = false;
  await w.type("b");
  await w.pause();
  w.line.up = true;
  // The connection lives, the key was lost on it, and the machine went to sleep: what is sent now is a repeat.
  await w.later(20_000);
  expect(w.sent.filter((x) => x.op === "term.input" && x.typed?.again).length).toBeGreaterThan(1);
  expect(w.woken).toEqual([]);
  // A key of now does, and brings the one before it.
  await w.type("c");
  expect(w.woken).toEqual(["vm-1"]);
  w.dial();
  await settled();
  await w.later(12_000);
  expect(w.shell()).toBe("bc");
});

test("back on a new connection with a key that never arrived: that is somebody typing, and the machine wakes for it", async () => {
  const w = await world();
  w.line.up = false;
  await w.type("b");
  await w.pause();
  await w.again();
  expect(w.woken).toEqual(["vm-1"]);
  w.dial();
  await settled();
  await w.later(12_000);
  expect(w.shell()).toBe("b");
});

test("older than a minute: it is never typed, and the person is told without it", async () => {
  const w = await world();
  w.line.up = false;
  await w.type("hunter2");
  await w.later(61_000);
  w.line.up = true;
  await w.later(30_000);
  expect(w.shell()).toBe("");
  expect(w.screen()).toContain(TYPING_NOTES.lost);
  expect(w.screen()).not.toContain("hunter2");
  await w.type("c");
  await w.later(3_000);
  expect(w.shell()).toBe("c");
});

test("given up twice while nothing gets through: the machine hears that both names are over", async () => {
  const w = await world();
  await w.type("a");
  const first = w.inputs[0]!.typed!.w;
  w.line.up = false;
  await w.type("b");
  await w.later(61_000);
  await w.type("c");
  await w.later(61_000);
  await w.again();
  await w.type("d");
  const last = w.opens.at(-1)!.typed!;
  expect([last.instead === first, last.also]).toEqual([false, [first]]);
  expect(w.shell()).toBe("ad");
});

test("the machine is back at an earlier state: the person is told, and typing goes on", async () => {
  const w = await world();
  await w.type("a");
  w.line.up = false;
  await w.type("b");
  w.forget();
  await w.again();
  await w.later(30_000);
  expect(w.shell()).toBe("");
  expect(w.screen().split(TYPING_NOTES.lost)).toHaveLength(2);
  await w.type("c");
  expect(w.shell()).toBe("c");
});

test("a machine or a control plane that does not number input: everything is as it was", async () => {
  for (const o of [{ numbers: false }, { repeats: false }]) {
    const w = await world(o);
    await w.type("a");
    w.line.up = false;
    await w.type("b");
    await w.again();
    await w.type("c");
    await w.later(20_000);
    expect([o, w.shell()]).toEqual([o, "ac"]);
    expect(w.inputs.some((x) => x.typed)).toBe(false);
    control!.shutdown();
  }
});
