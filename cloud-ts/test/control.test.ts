import { expect, test } from "bun:test";
import { compact } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { controlSuite } from "./control-suite.ts";
import { removeDir, tempDir } from "./tmp.ts";

function workloadTestDriver(onPause: () => void): MachineDriver {
  return {
    name: "workload-test",
    capabilities: { pause: true, snapshot: true, resize: false, exec: false },
    async create() {
      return { providerId: "workload-test-provider" };
    },
    async pause() {
      onPause();
    },
    async resume() {},
    async snapshot() {
      return { snapshotId: "workload-test-snapshot" };
    },
    async destroy() {},
  };
}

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

test("an idle workload result from a replaced link cannot pause the machine", async () => {
  const dataDir = tempDir("test-workload-link");
  let pauses = 0;
  const app = await start({
    port: 0,
    dataDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 1_000,
    development: false,
    driver: () => workloadTestDriver(() => pauses++),
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_LINK_PING_MS: "0" },
  });
  try {
    const c = app.control;
    const m = await c.createMachine({ size: "sm" });
    const sentA: { op: string; reqId?: string }[] = [];
    const linkA = c.onMachineOpen(m.id, (msg) => sentA.push(msg as { op: string; reqId?: string }));
    c.onMachineMessage(m.id, linkA, { op: "hello", machineId: m.id, version: 1, warm: {}, workload: true });
    c.machines.get(m.id)!.lastActiveAt = Date.now() - 10_000;
    (c as unknown as { o: { workloadProbeMs?: number } }).o.workloadProbeMs = 20;

    const sweep = (c as unknown as { pauseIdle: () => Promise<void> }).pauseIdle();
    const request = sentA.find((msg) => msg.op === "workload")!;
    expect(request.reqId).toBeDefined();

    const linkB = c.onMachineOpen(m.id, () => {});
    c.onMachineMessage(m.id, linkB, { op: "hello", machineId: m.id, version: 1, warm: {}, workload: true });
    c.onMachineMessage(m.id, linkA, { op: "workload.result", reqId: request.reqId!, busy: false });

    await sweep;
    expect(pauses).toBe(0);
    expect(c.getMachine(m.id)?.state).toBe("ready");
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});

test("an idle workload probe send failure never pauses the machine", async () => {
  const dataDir = tempDir("test-workload-send-failure");
  let pauses = 0;
  const app = await start({
    port: 0,
    dataDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 1_000,
    development: false,
    driver: () => workloadTestDriver(() => pauses++),
    env: { ...process.env, CLOUD_TS_WARM: "", CLOUD_TS_LINK_PING_MS: "0" },
  });
  try {
    const c = app.control;
    const m = await c.createMachine({ size: "sm" });
    const link = c.onMachineOpen(m.id, (msg) => {
      if (msg.op === "workload") throw new Error("link closed");
    });
    c.onMachineMessage(m.id, link, { op: "hello", machineId: m.id, version: 1, warm: {}, workload: true });
    c.machines.get(m.id)!.lastActiveAt = Date.now() - 10_000;

    await (c as unknown as { pauseIdle: () => Promise<void> }).pauseIdle();
    expect(pauses).toBe(0);
    expect(c.getMachine(m.id)?.state).toBe("ready");
  } finally {
    app.stop();
    removeDir(dataDir);
  }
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
