import { afterAll, afterEach, expect, spyOn, test } from "bun:test";
import type { FromControl, FromMachine, Principal, TermSeq, ToControl, ToMachine } from "@cloud-ts/protocol";
import { Ring } from "../apps/machine/src/ext/term.ts";
import { Control, type Subscriber } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { runTerm } from "../apps/cmux-bridge/src/term.ts";
import { handleLive } from "../server/control/src/live.ts";
import { BunSql } from "../server/control/src/sql.ts";

// A connection dies without a word, and what a program prints goes into it until somebody notices. The control plane took
// that for shown: on the next connection it was missing. The client says how far it has it now, and the machine, which
// keeps the last 2 MiB, sends the rest again. Nothing here sleeps.

const settled = async () => {
  for (let i = 0; i < 80; i++) await Promise.resolve();
};
const KEEP = 2 << 20;
const ANN: Principal = { kind: "user", userId: "u_ann", teamId: "t_1", role: "member" };
let control: Control | undefined;
const said = spyOn(console, "log");
const backs = () => said.mock.calls.map((c) => String(c[0])).filter((l) => l.startsWith("terminal client back"));
afterEach(() => {
  said.mockClear();
  control?.shutdown();
  control = undefined;
});
afterAll(() => said.mockRestore());

async function world(o: { seqs?: boolean } = {}) {
  const woken: string[] = [];
  const driver = {
    name: "fake",
    capabilities: { pause: true },
    create: async () => ({ providerId: "vm-1" }),
    pause: async () => {},
    resume: async (id: string) => void woken.push(id),
    destroy: async () => {},
  } as unknown as MachineDriver;
  const c = (control = new Control({ store: new Store(new BunSql(":memory:"), { syncAppend: true }), driver, controlUrl: () => "ws://plane", pool: {}, warmAgents: "", idlePauseMs: 0, termMeetMs: 5 }));
  const m = await c.createMachine({ size: "sm", teamId: "t_1" });

  /** The machine's side as apps/machine/src/main.ts has it: one shell, the last 2 MiB of its output, answers in order. */
  const got: ToMachine[] = [];
  let shell: { name: string; ring: Ring; ended?: number } | undefined;
  let shells = 0;
  let link: ReturnType<Control["onMachineOpen"]> | undefined;
  let slow: ToMachine[] | undefined;
  /** What reached the machine, with the number of the link it came on. */
  const wire: string[] = [];
  let links = 0;
  const say = (x: FromMachine) => link && c.onMachineMessage(m.id, link, x);
  const data = (at: number, d: Uint8Array) => say({ op: "term.data", termId: "t1", data: Buffer.from(d).toString("base64"), ...(o.seqs === false ? {} : { seq: [shell!.name, at] as TermSeq }) });
  const print = (s: string) => {
    const d = Buffer.from(s);
    const at = shell!.ring.head;
    shell!.ring.write(d);
    data(at, d);
  };
  const end = (code: number) => {
    shell!.ended = code;
    say({ op: "term.exit", termId: "t1", code });
  };
  const handle = (x: ToMachine) => {
    got.push(x);
    if (x.op.startsWith("term.")) wire.push(`${links}:${x.op === "term.input" ? Buffer.from(x.data, "base64") : x.op}`);
    if (x.op === "ping") say({ op: "pong", at: x.at });
    if (x.op === "term.open" && (!shell || shell.ended !== undefined)) shell = { name: `s${++shells}`, ring: new Ring(KEEP) };
    const has = x.op === "link.seq" && o.seqs !== false ? (x.terms?.t1 as TermSeq | undefined) : undefined;
    if (!has || !shell || (has[0] && has[0] !== shell.name)) return;
    for (let at = Math.max(has[1], shell.ring.start); at < shell.ring.head; ) {
      const d = new Uint8Array(Math.min(shell.ring.head - at, 64 * 1024));
      shell.ring.read(at, at + d.length, d);
      data(at, d);
      at += d.length;
    }
    if (shell.ended !== undefined) say({ op: "term.exit", termId: "t1", code: shell.ended });
  };
  const dial = () => {
    slow = undefined;
    const no = ++links;
    // What goes into a link that is gone reaches nobody.
    link = c.onMachineOpen(m.id, (x) => (slow && no === links ? slow.push(x) : queueMicrotask(() => no === links && link && handle(x))));
    say({ op: "hello", machineId: m.id, version: 1, warm: {} });
  };
  dial();
  /** What the machine is told waits until the end of it: messages under way cross. */
  const late = () => {
    slow = [];
    return async () => {
      const all = slow!;
      slow = undefined;
      for (const x of all) handle(x);
      await settled();
    };
  };
  /** The machine's link is gone, with what was on it. */
  const drops = async () => {
    c.onMachineClose(m.id, link!);
    link = undefined;
    await settled();
  };
  const sleep = async () => {
    await c.pauseMachine(m.id);
    c.onMachineClose(m.id, link!);
    link = undefined;
    got.length = 0;
  };

  /** The app's side: what is on its screen, counted. */
  let screen = "";
  let has: TermSeq = ["", 0];
  const connect = (counts = true, principal: Principal = ANN) => {
    let dead = false;
    const heard: FromControl[] = [];
    const sub: Subscriber = {
      principal,
      send: (x) => {
        if (dead) return;
        heard.push(x);
        if (x.op !== "term.data") return;
        const d = Buffer.from(x.data, "base64");
        if (x.seq && x.seq[0] === has[0]) {
          if (x.seq[1] < has[1]) throw new Error("twice");
          if (x.seq[1] > has[1]) screen += "<redraw>";
        }
        if (x.seq) has = [x.seq[0], x.seq[1] + d.length];
        screen += d.toString();
      },
    };
    const send = (x: ToControl) => handleLive(c, sub, x);
    return {
      heard,
      open: async (o: { wake?: false } = {}) => {
        send({ op: "term.open", machineId: m.id, termId: "t1", cols: 80, rows: 24, ...o, ...(counts ? { has } : {}) });
        await settled();
      },
      type: async (s: string) => {
        send({ op: "term.input", termId: "t1", data: Buffer.from(s).toString("base64") });
        await settled();
      },
      /** The line is dead: nobody is told. */
      dies: () => void (dead = true),
      gone: () => c.dropSubscriber(sub),
      close: () => send({ op: "term.close", termId: "t1" }),
      exits: () => heard.filter((x) => x.op === "term.exit"),
    };
  };
  return { c, driver, id: m.id, got, wire, drops, pong: (at: number) => say({ op: "pong", at }), print, end, dial, late, sleep, woken, connect, screen: () => screen, shells: () => shells, waits: () => slow ?? [], opens: () => got.filter((x) => x.op === "term.open").length };
}

/** A terminal that shows "a". */
async function running(counts = true) {
  const w = await world();
  const a = w.connect(counts);
  await a.open();
  w.print("a");
  return { w, a };
}

test("what was printed into a dead connection is there on the next one, once, whether or not the old one's end was seen", async () => {
  for (const seen of [false, true]) {
    const { w, a } = await running();
    a.dies();
    w.print("b");
    if (seen) a.gone();
    w.print("c");
    const b = w.connect();
    await b.open({ wake: false });
    w.print("d");
    expect([seen, w.screen()]).toEqual([seen, "abcd"]);
    // The word that this was all, and one shell.
    expect(b.heard.filter((x) => x.op === "term.data" && !x.data)).toHaveLength(1);
    expect(w.shells()).toBe(1);
    control!.shutdown();
  }
});

test("output on its way while the machine is asked is neither lost nor shown twice", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  const b = w.connect();
  const arrive = w.late();
  await b.open({ wake: false });
  w.print("c");
  w.print("d");
  expect(w.screen()).toBe("a");
  await arrive();
  w.print("e");
  expect(w.screen()).toBe("abcde");
});

test("the log says how much a client lacked and whether it has it now, and never what", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("secret");
  await w.connect().open({ wake: false });
  expect(w.screen()).toBe("asecret");
  expect(backs()).toEqual(["terminal client back: 6 bytes behind, 6 lost in its dead connection, all sent again"]);
  // Nothing missing: no line.
  await w.connect().open({ wake: false });
  expect(backs()).toHaveLength(1);
  w.print("x".repeat(KEEP + 1));
  await w.connect().open({ wake: false });
  expect(backs()).toHaveLength(1);
});

test("the log says so when more is missing than the machine keeps", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("x".repeat(KEEP + 1));
  await w.connect().open({ wake: false });
  expect(backs()).toEqual([`terminal client back: ${KEEP + 1} bytes behind, ${KEEP + 1} lost in its dead connection, not all sent again`]);
});

test("nothing missing: nothing is shown", async () => {
  const { w, a } = await running();
  a.gone();
  const b = w.connect();
  await b.open({ wake: false });
  expect(w.screen()).toBe("a");
  expect(b.heard).toEqual([{ op: "term.data", termId: "t1", data: "", seq: ["s1", 1] }]);
});

test("up to 2 MiB comes back whole; more is a redraw, not half of it", async () => {
  for (const [bytes, want] of [[KEEP, "whole"], [KEEP + 1, "redraw"]] as const) {
    const { w, a } = await running();
    a.dies();
    for (let left = bytes; left > 0; left -= 100_000) w.print("x".repeat(Math.min(left, 100_000)));
    const b = w.connect();
    await b.open({ wake: false });
    w.print("z");
    expect(w.screen() === (want === "whole" ? `a${"x".repeat(KEEP)}z` : "a<redraw>z")).toBe(true);
    control!.shutdown();
  }
});

test("a paused machine sleeps on: what the control plane kept is shown, the rest when somebody wakes it", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  a.gone();
  w.print("c");
  await w.sleep();
  const b = w.connect();
  await b.open({ wake: false });
  expect([w.screen(), w.woken]).toEqual(["a", []]);
  await b.type("k");
  expect(w.woken).toHaveLength(1);
  w.dial();
  await settled();
  expect(w.screen()).toBe("abc");
  while (!w.got.some((x) => x.op === "term.input")) await Bun.sleep(1);
  expect(w.got.map((x) => x.op).filter((op) => op.startsWith("term."))).toEqual(["term.open", "term.input"]);

  const kept = await running();
  kept.a.gone();
  kept.w.print("b");
  await kept.w.sleep();
  await kept.w.connect().open({ wake: false });
  expect([kept.w.screen(), kept.w.woken]).toEqual(["ab", []]);
});

test("a machine that wakes on the connection it kept: a terminal nobody types into gets its output again", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  a.gone();
  // Paused, and its connection stays open: it says no hello when it wakes.
  await w.c.pauseMachine(w.id);
  const b = w.connect();
  await b.open({ wake: false });
  expect([w.screen(), w.woken]).toEqual(["a", []]);
  // Another terminal is typed into.
  await w.c.resumeMachine(w.id);
  await settled();
  w.print("c");
  expect(w.screen()).toBe("abc");
  expect(w.shells()).toBe(1);
});

test("the plane lost its memory and the machine kept its connection: its next output brings the rest", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  a.gone();
  // As the edge has it from its sockets: a terminal asked for without waking, and nothing heard of it yet.
  const heard: FromControl[] = [];
  w.c.adoptSubscriber({ principal: ANN, send: (x) => void heard.push(x) }, { terms: [{ termId: "t1", machineId: w.id, out: ["s1", 1], ask: { cols: 80, rows: 24 }, counts: true }] });
  w.print("c");
  await settled();
  w.print("d");
  expect(heard.map((x) => (x.op === "term.data" ? Buffer.from(x.data, "base64").toString() : x.op)).join("")).toBe("bcd");
});

test("a hundred pieces of output while the machine is asked: one question, and all of it once", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  a.gone();
  let screen = "";
  const sub: Subscriber = { principal: ANN, send: (x) => void (x.op === "term.data" && (screen += Buffer.from(x.data, "base64").toString())) };
  w.c.adoptSubscriber(sub, { terms: [{ termId: "t1", machineId: w.id, out: ["s1", 1], ask: { cols: 80, rows: 24 }, counts: true }] });
  // The question is on its way all the while.
  const arrive = w.late();
  for (let i = 0; i < 100; i++) {
    w.print("x");
    await settled();
  }
  expect(w.waits().map((x) => x.op)).toEqual(["link.seq", "ping"]);
  expect(screen).toBe("");
  await arrive();
  for (let i = 0; i < 100; i++) w.print("y");
  await settled();
  expect(screen).toBe(`b${"x".repeat(100)}${"y".repeat(100)}`);
  expect(w.got.filter((x) => x.op === "link.seq" && x.terms?.t1)).toHaveLength(1);
});

test("a pause that failed: a terminal asked for meanwhile gets its output again", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  a.gone();
  let refuse!: (e: Error) => void;
  w.driver.pause = () => new Promise<void>((_, rej) => (refuse = rej));
  const pausing = w.c.pauseMachine(w.id).catch(() => "failed");
  await w.connect().open({ wake: false });
  refuse(new Error("provider said no"));
  expect(await pausing).toBe("failed");
  await settled();
  w.print("c");
  expect(w.screen()).toBe("abc");
});

/** Somebody types while the machine is asked for what the screen lacks; the question is still on its way. */
async function askedAndTyped() {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  const b = w.connect();
  w.late();
  w.wire.length = 0;
  await b.open({ wake: false });
  await b.type("k");
  expect(w.wire).toEqual([]);
  return { w, b };
}
const keys = async (w: { wire: string[] }) => {
  while (!w.wire.some((x) => x.endsWith(":k"))) await Bun.sleep(1);
  return w.wire;
};

test("the machine's link is replaced during the question: the key goes on the new one, once, after the terminal", async () => {
  const { w } = await askedAndTyped();
  w.dial();
  await settled();
  expect(await keys(w)).toEqual(["2:term.open", "2:k"]);
  w.print("c");
  expect(w.screen()).toBe("abc");
});

test("the link goes away during the question and is there again later: the key waits for it", async () => {
  const { w } = await askedAndTyped();
  await w.drops();
  await settled();
  expect(w.wire).toEqual([]);
  w.dial();
  await settled();
  expect(await keys(w)).toEqual(["2:term.open", "2:k"]);
  w.print("c");
  expect(w.screen()).toBe("abc");
});

test("the same for a terminal opened with a key waiting, which wakes its machine", async () => {
  for (const away of [false, true]) {
    const { w, a } = await running();
    a.dies();
    w.print("b");
    const b = w.connect();
    w.late();
    w.wire.length = 0;
    await b.open();
    await b.type("k");
    if (away) await w.drops();
    w.dial();
    await settled();
    expect([away, await keys(w)]).toEqual([away, ["2:term.open", "2:k"]]);
    expect(w.screen()).toBe("ab");
    control!.shutdown();
  }
});

test("the link goes away while the first key waits for the shell's word: the key goes on the next one", async () => {
  const { w, a } = await running();
  a.gone();
  await w.sleep();
  const b = w.connect();
  await b.open({ wake: false });
  await b.type("k");
  w.dial();
  await settled();
  w.wire.length = 0;
  await w.drops();
  await Bun.sleep(10);
  expect(w.wire).toEqual([]);
  w.dial();
  await settled();
  expect(await keys(w)).toEqual(["3:term.open", "3:k"]);
});

test("a tab closed during the question ends its shell", async () => {
  const { w, b } = await askedAndTyped();
  b.close();
  w.dial();
  await settled();
  expect(w.wire.filter((x) => x.endsWith("term.close"))).toHaveLength(1);
  expect(w.wire.some((x) => x.endsWith(":k"))).toBe(false);
});

test("only the answer to this question, on the link it was asked on, says that this was all", async () => {
  const { w, a } = await running();
  a.dies();
  w.print("b");
  const b = w.connect();
  const arrive = w.late();
  await b.open({ wake: false });
  const asked = w.waits().find((x) => x.op === "ping") as { at: number };
  const other = await w.c.createMachine({ size: "sm", teamId: "t_1" });
  const link = w.c.onMachineOpen(other.id, () => {});
  w.c.onMachineMessage(other.id, link, { op: "hello", machineId: other.id, version: 1, warm: {} });
  w.c.onMachineMessage(other.id, link, { op: "pong", at: asked.at });
  for (const at of [-1, asked.at + 1, asked.at - 1]) w.pong(at);
  await settled();
  expect(b.heard).toEqual([]);
  await arrive();
  expect(w.screen()).toBe("ab");
  // A plane that starts again does not count from the same place.
  await Bun.sleep(2);
  const again = await running();
  again.w.late();
  await again.w.connect().open({ wake: false });
  expect((again.w.waits().find((x) => x.op === "ping") as { at: number }).at).toBeLessThan(asked.at);
});

test("somebody else of the team who says how far they have it gets nothing of it", async () => {
  const { w, a } = await running();
  a.gone();
  w.print("secret");
  const bob = w.connect(true, { ...ANN, userId: "u_bob" });
  for (const o of [{}, { wake: false as const }]) await bob.open(o);
  expect(bob.heard).toEqual([
    { op: "error", message: "terminal id taken" },
    { op: "error", message: "terminal id taken" },
  ]);
  expect(w.screen()).toBe("a");
  await w.connect().open({ wake: false });
  expect(w.screen()).toBe("asecret");
});

test("a machine that says no places, with an app that counts: as before, and the repaint still comes", async () => {
  const w = await world({ seqs: false });
  let screen = "";
  let run: ReturnType<typeof runTerm>;
  const socket = () => {
    const sub: Subscriber = { principal: ANN, send: (x) => sub === now && run.message(x) };
    return sub;
  };
  let now = socket();
  const io = { tty: true, out: (d: string | Uint8Array) => void (screen += Buffer.from(d as string).toString()), err: () => {}, size: () => ({ cols: 80, rows: 24 }), exit: () => {} };
  run = runTerm({ io, send: (x) => handleLive(w.c, now, x), machineId: w.id, newTermId: () => "t1", state: "ready" });
  run.socket("open");
  await settled();
  w.print("a");
  const old = now;
  now = socket();
  run.socket("closed");
  w.c.dropSubscriber(old);
  w.got.length = 0;
  run.socket("open");
  await settled();
  run.tick(500);
  await settled();
  expect(screen).toBe("a");
  expect(w.got.filter((x) => x.op === "term.resize").map((x) => (x as { rows: number }).rows)).toEqual([23, 24]);
  run.input(Buffer.from("k"));
  w.print("b");
  await settled();
  expect(screen).toBe("ab");
  expect(w.wire.at(-1)).toBe("1:k");
});

test("a program that ended meanwhile: its last words and its end, and no new shell", async () => {
  for (const seen of [false, true]) {
    const { w, a } = await running();
    a.dies();
    w.print("b");
    if (seen) a.gone();
    w.print("bye");
    w.end(3);
    const b = w.connect();
    await b.open({ wake: false });
    expect([seen, w.screen(), b.exits(), w.shells()]).toEqual([seen, "abbye", [{ op: "term.exit", termId: "t1", code: 3 }], 1]);
    control!.shutdown();
  }
});

test("a client that does not count gets what it got before, without places", async () => {
  const { w, a } = await running(false);
  a.gone();
  w.print("b");
  const b = w.connect(false);
  await b.open();
  w.print("c");
  expect(w.screen()).toBe("abc");
  expect(b.heard.every((x) => x.op === "term.data" && !("seq" in x))).toBe(true);
});

test("a place that is none is taken for no word of it", async () => {
  const { w } = await running();
  const b = w.connect();
  for (const has of [["s1", -1], ["s1", 0.5], ["s".repeat(65), 1], [1, 1], "s1", { 0: "s1" }])
    handleLive(w.c, { principal: ANN, send: () => {} }, { op: "term.open", machineId: w.id, termId: "t1", cols: 80, rows: 24, has } as unknown as ToControl);
  await settled();
  await b.open({ wake: false });
  w.print("b");
  expect(w.screen()).toBe("ab");
});
