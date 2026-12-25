import { expect, test } from "bun:test";
import type { ControlOpts, SentAgain } from "../server/control/src/control.ts";
import { compact } from "../server/control/src/db.ts";
import { start } from "../server/control/src/main.ts";
import { controlSuite } from "./control-suite.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The shared suite on the Bun runtime. The edge runtime runs the same suite from
// server/edge/test/edge.test.ts.
controlSuite("control plane on bun", async () => {
  const dataDir = tempDir("test-control");
  const app = await start({ port: 0, dataDir, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
  return {
    url: app.url,
    stop: () => {
      app.stop();
      removeDir(dataDir);
    },
  };
});

test("compact keeps the last seq of each merged run", () => {
  const out = compact([
    { seq: 1, ts: 0, ev: { t: "user", text: "q" } },
    { seq: 2, ts: 0, ev: { t: "text", text: "a" } },
    { seq: 3, ts: 0, ev: { t: "text", text: "b" } },
    { seq: 4, ts: 0, ev: { t: "tool", id: "x", title: "Read", status: "pending" } },
    { seq: 5, ts: 0, ev: { t: "tool", id: "x", title: "", status: "done" } },
  ]);
  expect(out.map((e) => e.seq)).toEqual([1, 3, 5]);
  expect(out[2]!.ev).toEqual({ t: "tool", id: "x", title: "Read", status: "done" });
});

test("a redialed machine is told the last session message taken, and one sent again is dropped", async () => {
  const app = await start({ port: 0, dataDir: `/tmp/cloud-ts-test-seq-${process.pid}`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  try {
    const c = app.control;
    const t = c.createThread({ agent: "echo", prompt: "Reply with exactly: ok" });
    for (let i = 0; i < 300 && c.getThread(t.id)!.marks.turn_end === undefined; i++) await Bun.sleep(50);
    const th = c.getThread(t.id)!;
    const texts = () => app.store.events(t.id).filter((e) => e.ev.t === "text").length;
    const before = texts();
    // A second socket of the same machine: what a redial after a lost link looks like.
    const got: unknown[] = [];
    const link = c.onMachineOpen(th.machineId!, (m) => got.push(m));
    c.onMachineMessage(th.machineId!, link, { op: "hello", machineId: th.machineId!, version: 1, warm: {} });
    const told = got.find((m) => (m as { op: string }).op === "link.seq") as { seq: [string, number] | null };
    expect(told.seq![1]).toBeGreaterThan(0); // the echo turn's messages were numbered and counted
    const [epoch, n] = told.seq!;
    const ev = (k: number) => ({ op: "session.event" as const, sessionId: th.sessionId!, ev: { t: "text" as const, text: "x" }, seq: [epoch, k] as [string, number] });
    c.onMachineMessage(th.machineId!, link, ev(n)); // taken before the link was lost
    expect(texts()).toBe(before);
    c.onMachineMessage(th.machineId!, link, ev(n + 1)); // lost in flight, sent again
    c.onMachineMessage(th.machineId!, link, ev(n + 1));
    expect(texts()).toBe(before + 1);
    c.onMachineMessage(th.machineId!, link, { ...ev(1), seq: ["another", 1] }); // the agent process started again
    expect(texts()).toBe(before + 2);
  } finally {
    await app.stop();
  }
});

test("only an agent that takes a message once gets one twice, and a word neither side knows is passed over", async () => {
  const app = await start({ port: 0, dataDir: tempDir("test-control-named"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  try {
    const c = app.control;
    const again: SentAgain[] = [];
    // A counter that throws costs no message: everything below holds with it.
    (c as unknown as { o: ControlOpts }).o.onSentAgain = (what) => {
      again.push(what);
      throw new Error("the host's counter failed");
    };
    const t = c.createThread({ agent: "echo", prompt: "Reply with exactly: ok" });
    for (let i = 0; i < 300 && c.getThread(t.id)!.marks.turn_end === undefined; i++) await Bun.sleep(50);
    const machineId = c.getThread(t.id)!.machineId!;
    type Said = { op: string; mid?: string; promptId?: string };
    /** A link of this machine whose agent is of this kind; what it is sent. */
    const linked = (takesOnce?: boolean) => {
      const got: Said[] = [];
      const link = c.onMachineOpen(machineId, (m) => got.push(m as Said));
      c.onMachineMessage(machineId, link, { op: "hello", machineId, version: 1, warm: {}, ...(takesOnce ? { takesOnce } : {}) });
      return { got, link, prompts: () => got.filter((m) => m.op === "session.prompt") };
    };
    // An agent from before `takesOnce`: what may have reached it is never sent again.
    const old = linked();
    await c.prompt(t.id, "first");
    expect(old.prompts().length).toBe(1);
    expect(linked().prompts().length).toBe(0);
    // An agent of now: again until it says it has it, in order with the Stop of something else, and not after.
    const a = linked(true);
    const id = await c.prompt(t.id, "second");
    expect(a.prompts().map((m) => m.mid)).toEqual([id]);
    const third = await c.prompt(t.id, "third"); // behind it, and lost with it
    const b = linked(true);
    expect(b.prompts().map((m) => m.mid)).toEqual([id, third]);
    c.onMachineMessage(machineId, b.link, { op: "session.got", mid: third });
    c.onMachineMessage(machineId, b.link, { op: "session.got", mid: id });
    expect(linked(true).prompts().length).toBe(0);
    expect(again).toEqual([id, third].map(() => ({ op: "session.prompt", sends: 2 }))); // told once for each that went twice
    // This is what an older control plane does with `session.got`: a word it does not know changes nothing.
    const seen = app.store.events(t.id).length;
    c.onMachineMessage(machineId, b.link, { op: "no.such.word", mid: id } as never);
    expect(app.store.events(t.id).length).toBe(seen);
  } finally {
    await app.stop();
  }
});

test("no two machines share a name: a name freed by a delete is not counted into, and a spare a chat took is named as a chat's machine", async () => {
  const dataDir = tempDir("test-control-names");
  const app = await start({ port: 0, dataDir, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
  try {
    const c = app.control;
    const a = await c.createMachine({ size: "sm" });
    const b = await c.createMachine({ size: "sm" });
    const third = await c.createMachine({ size: "sm" });
    expect([a.name, b.name, third.name]).toEqual(["machine-1", "machine-2", "machine-3"]);
    await c.deleteMachine(a.id);
    // Two machines are left, named 2 and 3: the next is 4, not a second machine-3.
    expect((await c.createMachine({ size: "sm" })).name).toBe("machine-4");
    // A chat takes the spare (pool-sm): it is the chat's machine now, with a machine's name.
    const t = c.createThread({ agent: "echo", prompt: "Reply with exactly: ok" });
    for (let i = 0; i < 200 && !c.getThread(t.id)!.machineId; i++) await Bun.sleep(25);
    const taken = c.getMachine(c.getThread(t.id)!.machineId!)!;
    expect(taken.name).toBe("machine-5");
    const names = c.listMachines().filter((m) => !m.pooled).map((m) => m.name);
    expect(new Set(names).size).toBe(names.length);
  } finally {
    await app.stop();
    removeDir(dataDir);
  }
});
