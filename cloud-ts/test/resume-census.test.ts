import { expect, test } from "bun:test";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import type { Control, ResumeSample } from "../server/control/src/control.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The census's resume time (NOW's cloud.resume_to_echo by_path.resume) counted only a new chat started on a named
// paused machine. A prompt to a chat whose machine idle-paused woke it through threadLink and left no time at all,
// so production showed resume n=0 while people waited on exactly that. Every wake for someone's work now leaves one
// sample: from the request to the agent taking the prompt, with the phases between (Control.resumeSamples).

// The fake agents' delayed dials and turns: cleared when a test's plane stops, so none lands in a stopped plane.
const timers = new Set<ReturnType<typeof setTimeout>>();
function later(f: () => void, ms: number) {
  const h = setTimeout(() => {
    timers.delete(h);
    f();
  }, ms);
  timers.add(h);
}

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

/** A machine's agent the test plays: it answers pings, and a prompt with its turn_start after `turnMs`. */
function fakeLink(c: Control, machineId: string, turnMs = 0) {
  const got: ToMachine[] = [];
  const self = { got, alive: true, say: (_m: FromMachine) => {}, prompts: () => got.filter((m) => m.op === "session.prompt") };
  const link = c.onMachineOpen(machineId, (m) => {
    got.push(m);
    if (m.op === "ping" && self.alive) queueMicrotask(() => self.say({ op: "pong", at: m.at }));
    if (m.op === "session.prompt" && self.alive) {
      const p = m;
      later(() => self.say({ op: "session.event", sessionId: p.sessionId, ev: { t: "turn_start", id: p.promptId } }), turnMs);
    }
  });
  self.say = (m) => c.onMachineMessage(machineId, link, m);
  self.say({ op: "hello", machineId, version: 1, warm: {} });
  return self;
}

async function plane(onResume: () => void) {
  const dataDir = tempDir("resume-census");
  const driver = (): MachineDriver => ({
    name: "resumes",
    capabilities: { pause: true, snapshot: false, resize: false, exec: false },
    async create() {
      return { providerId: "p-1" };
    },
    async pause() {},
    async resume() {
      await Bun.sleep(20);
      onResume();
    },
    async snapshot() {
      return { snapshotId: "" };
    },
    async destroy() {},
  });
  const seen: ResumeSample[] = [];
  const app = await start({
    port: 0,
    dataDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [{ name: "resume-probe", onResume: (s) => void seen.push(s) }],
    driver,
    env: { ...process.env, CLOUD_TS_LINK_PROBE_MS: "300" },
  });
  return {
    app,
    seen,
    stop: () => {
      for (const h of timers) clearTimeout(h);
      timers.clear();
      app.stop();
      removeDir(dataDir);
    },
  };
}

async function chatOn(c: Control) {
  const t = c.createThread({ agent: "echo", prompt: "hi" });
  const machineId = await until(() => c.getThread(t.id)!.machineId);
  const first = fakeLink(c, machineId);
  await until(() => first.got.some((m) => m.op === "session.start"));
  first.say({ op: "session.ready", sessionId: t.sessionId, warmHit: false, ms: 5 });
  return { t, machineId, first };
}

test("an idle-paused machine woken by a prompt yields one resume sample with ordered marks", async () => {
  let wake = () => {};
  const { app, seen, stop } = await plane(() => wake());
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    expect(c.resumeSamples()).toEqual([]);
    let second: ReturnType<typeof fakeLink> | undefined;
    wake = () => {
      first.alive = false;
      later(() => (second = fakeLink(c, machineId, 30)), 60);
    };
    const asked = Date.now();
    await c.prompt(t.id, "again");
    await until(() => c.resumeSamples().length > 0);
    const [s, ...more] = c.resumeSamples();
    if (!s) throw new Error("no resume sample");
    expect(more).toEqual([]);
    expect(second!.prompts().length).toBe(1);
    expect(s).toMatchObject({ machineId, threadId: t.id, via: "prompt" });
    expect(s.at).toBeGreaterThanOrEqual(asked - 5);
    const m = s.marks;
    expect(m.provider_resumed).toBeGreaterThanOrEqual(15);
    expect(m.linked).toBeGreaterThanOrEqual(m.provider_resumed!);
    expect(m.ready).toBeGreaterThanOrEqual(m.linked!);
    // ready is the agent taking the prompt: after the 60 ms link and the 30 ms turn.
    expect(m.ready).toBeGreaterThanOrEqual(80);
    expect(s.ready_ms).toBe(m.ready!);
    expect(seen.length).toBe(1);
    expect(seen[0]!.ready_ms).toBe(s.ready_ms);
  } finally {
    stop();
  }
}, 30_000);

test("a prompt to a machine that is already awake yields no resume sample", async () => {
  let wakes = 0;
  const { app, seen, stop } = await plane(() => void wakes++);
  try {
    const c = app.control;
    const { t, first } = await chatOn(c);
    await c.prompt(t.id, "again");
    await until(() => first.got.some((m) => m.op === "session.prompt"));
    await Bun.sleep(50);
    expect(wakes).toBe(0);
    expect(c.resumeSamples()).toEqual([]);
    expect(seen).toEqual([]);
  } finally {
    stop();
  }
}, 30_000);

test("a machine woken through the API yields one sample, ready at its link", async () => {
  let wake = () => {};
  const { app, stop } = await plane(() => wake());
  try {
    const c = app.control;
    const { machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    wake = () => {
      first.alive = false;
      later(() => fakeLink(c, machineId), 40);
    };
    await c.resumeMachine(machineId);
    const [s, ...more] = await until(() => (c.resumeSamples().length ? c.resumeSamples() : undefined));
    if (!s) throw new Error("no resume sample");
    expect(more).toEqual([]);
    expect(s).toMatchObject({ machineId, threadId: null, via: "machine" });
    expect(s.marks.linked).toBe(s.marks.ready!);
    expect(s.marks.provider_resumed).toBeLessThanOrEqual(s.marks.linked!);
  } finally {
    stop();
  }
}, 30_000);

test("an agent that dials in before the provider answers still leaves the provider's mark on the sample", async () => {
  const { app, stop } = await plane(() => {});
  try {
    const c = app.control;
    const { machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    // The agent dials in while the provider's resume call is still out (the fake answers 20 ms after the ask).
    first.alive = false;
    later(() => fakeLink(c, machineId), 5);
    await c.resumeMachine(machineId);
    const s = await until(() => c.resumeSamples().find((r) => r.marks.provider_resumed !== undefined));
    expect(c.resumeSamples().length).toBe(1);
    expect(s).toMatchObject({ machineId, threadId: null, via: "machine" });
    expect(s.marks.linked).toBe(s.marks.ready!);
    expect(s.marks.provider_resumed).toBeGreaterThanOrEqual(s.marks.linked!);
    expect(s.ready_ms).toBe(s.marks.ready!);
  } finally {
    stop();
  }
}, 30_000);
