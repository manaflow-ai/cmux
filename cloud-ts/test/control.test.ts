import { expect, test } from "bun:test";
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
