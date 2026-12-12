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
  const self = { got, alive: true, link: undefined as unknown as ReturnType<Control["onMachineOpen"]>, say: (_m: FromMachine) => {}, prompts: () => got.filter((m) => m.op === "session.prompt") };
  const link = c.onMachineOpen(machineId, (m) => {
    got.push(m);
    if (m.op === "ping" && self.alive) queueMicrotask(() => self.say({ op: "pong", at: m.at }));
    if (m.op === "session.prompt" && self.alive) {
      const p = m;
      later(() => self.say({ op: "session.event", sessionId: p.sessionId, ev: { t: "turn_start", id: p.promptId } }), turnMs);
    }
  });
  self.link = link;
  self.say = (m) => c.onMachineMessage(machineId, link, m);
  self.say({ op: "hello", machineId, version: 1, warm: {} });
  return self;
}

/**
 * A plane on a fake provider whose resume answers 20 ms after the ask. `pausesIdle`: a provider that pauses idle
 * machines by itself and says when the VM runs again (the `started` hook), as the production one does.
 */
async function plane(onResume: () => void, o: { pausesIdle?: boolean; onStarted?: () => void; resumeMs?: number; failAfter?: boolean; startedMs?: number } = {}) {
  const dataDir = tempDir("resume-census");
  const driver = (): MachineDriver => ({
    name: "resumes",
    capabilities: { pause: true, snapshot: false, resize: false, exec: false, ...(o.pausesIdle ? { pausesIdle: true } : {}) },
    async create() {
      return { providerId: "p-1" };
    },
    async pause() {},
    async resume(_providerId, _boot, _owner, hooks) {
      if (o.pausesIdle) {
        await Bun.sleep(o.startedMs ?? 2);
        hooks?.started?.(o.startedMs ?? 2);
        o.onStarted?.();
      }
      await Bun.sleep(o.resumeMs ?? 20);
      onResume();
      if (o.failAfter) throw new Error("provider bookkeeping failed");
    },
    async snapshot() {
      return { snapshotId: "" };
    },
    async destroy() {},
  });
  const seen: ResumeSample[] = [];
  const marked: ResumeSample[] = [];
  const app = await start({
    port: 0,
    dataDir,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [{ name: "resume-probe", onResume: (s) => void seen.push({ ...s, marks: { ...s.marks } }), onResumeMarked: (s) => void marked.push({ ...s, marks: { ...s.marks } }) }],
    driver,
    env: { ...process.env, CLOUD_TS_LINK_PROBE_MS: "300" },
  });
  return {
    app,
    seen,
    marked,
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

// A provider that pauses idle machines by itself leaves the plane a running machine with no link, and the plane wakes
// it itself (`wakeUnlinked`, and `wokenLink` for a machine asked for). Those wakes passed no `started` hook, so their
// samples had no `vm_started`; the agent dials in during the provider's call, so the sample was written before
// `provider_resumed` too, and the census could not split resume from link.

test("a machine its provider paused, woken because something waits on its link, marks vm_started before linked", async () => {
  let started = () => {};
  const { app, seen, stop } = await plane(() => {}, { pausesIdle: true, onStarted: () => started() });
  try {
    const c = app.control;
    const { machineId, first } = await chatOn(c);
    // The provider paused it: the agent closed its link, and the plane still holds the machine as running.
    first.alive = false;
    c.onMachineClose(machineId, first.link);
    expect(c.getMachine(machineId)!.state).toBe("ready");
    // The agent dials in as soon as its VM runs, before the provider's call answers (as with the production provider).
    started = () => void fakeLink(c, machineId);
    await c.waitLink(machineId);
    const s = await until(() => c.resumeSamples()[0]);
    expect(c.resumeSamples().length).toBe(1);
    expect(s).toMatchObject({ machineId, threadId: null, via: "machine" });
    expect(s.marks.vm_started).toBeDefined();
    expect(s.marks.vm_started).toBeLessThanOrEqual(s.marks.linked!);
    expect(s.marks.linked).toBe(s.marks.ready!);
    expect(seen[0]!.marks.vm_started).toBe(s.marks.vm_started!);
  } finally {
    stop();
  }
}, 30_000);

test("a prompt to a machine its provider paused, with no link, marks vm_started before linked", async () => {
  let wake = () => {};
  const { app, stop } = await plane(() => wake(), { pausesIdle: true });
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    first.alive = false;
    c.onMachineClose(machineId, first.link);
    let second: ReturnType<typeof fakeLink> | undefined;
    wake = () => void (second ??= fakeLink(c, machineId, 10));
    await c.prompt(t.id, "again");
    const s = await until(() => c.resumeSamples()[0]);
    expect(second!.prompts().length).toBe(1);
    expect(s).toMatchObject({ machineId, threadId: t.id, via: "prompt" });
    expect(s.marks.vm_started).toBeDefined();
    expect(s.marks.vm_started).toBeLessThanOrEqual(s.marks.linked!);
    expect(s.marks.linked).toBeLessThanOrEqual(s.marks.ready!);
  } finally {
    stop();
  }
}, 30_000);

// A request waited for the provider's whole resume call, then for the link. The agent redials as soon as its VM runs,
// so its hello came while that call still finished its own bookkeeping (and the boot write), and the request waited
// on that tail for nothing the link did not already prove. The wake now ends at the first of the two.

test("a resume answers at the agent's hello while the provider's call is still out, and the call's mark lands later", async () => {
  const { app, stop } = await plane(() => {}, { resumeMs: 1500 });
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    first.alive = false;
    let second: ReturnType<typeof fakeLink> | undefined;
    later(() => (second = fakeLink(c, machineId)), 5);
    const asked = Date.now();
    await c.resumeMachine(machineId);
    expect(Date.now() - asked).toBeLessThan(1000);
    expect(c.getMachine(machineId)!.state).toBe("ready");
    await c.prompt(t.id, "again");
    await until(() => second!.prompts().length === 1);
    expect(Date.now() - asked).toBeLessThan(1000);
    const s = await until(() => c.resumeSamples().find((r) => r.marks.provider_resumed !== undefined));
    expect(s.marks.provider_resumed).toBeGreaterThanOrEqual(1400);
    expect(s.marks.linked).toBeLessThan(1000);
  } finally {
    stop();
  }
}, 30_000);

test("a prompt to a paused chat reaches the agent at its hello, before the provider's call answers", async () => {
  const { app, stop } = await plane(() => {}, { resumeMs: 1500 });
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    first.alive = false;
    let second: ReturnType<typeof fakeLink> | undefined;
    later(() => (second = fakeLink(c, machineId)), 5);
    const asked = Date.now();
    await c.prompt(t.id, "again");
    await until(() => second?.prompts().length === 1);
    expect(Date.now() - asked).toBeLessThan(1000);
  } finally {
    stop();
  }
}, 30_000);

test("a prompt to a machine its provider paused reaches the agent at its hello, before the provider's call answers", async () => {
  let started = () => {};
  const { app, stop } = await plane(() => {}, { pausesIdle: true, onStarted: () => started(), resumeMs: 1500 });
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    first.alive = false;
    c.onMachineClose(machineId, first.link);
    let second: ReturnType<typeof fakeLink> | undefined;
    started = () => void (second ??= fakeLink(c, machineId));
    const asked = Date.now();
    await c.prompt(t.id, "again");
    await until(() => second?.prompts().length === 1);
    expect(Date.now() - asked).toBeLessThan(1000);
  } finally {
    stop();
  }
}, 30_000);

test("a provider call that fails after the agent linked leaves the machine ready", async () => {
  const { app, stop } = await plane(() => {}, { resumeMs: 200, failAfter: true });
  try {
    const c = app.control;
    const { machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    first.alive = false;
    later(() => fakeLink(c, machineId), 5);
    await c.resumeMachine(machineId);
    await Bun.sleep(300);
    expect(c.getMachine(machineId)!.state).toBe("ready");
  } finally {
    stop();
  }
}, 30_000);

// Production's agent dials in as soon as its VM runs, before the provider's call says so: the wake ends at the hello
// (cmux#78975), and the sample was written with neither vm_started nor provider_resumed. Every production resume after
// that read resume_s and link_s null in the census. Both marks now land on the written sample, and the features hear.

test("an agent that links before the provider says its VM runs still leaves vm_started on the sample, and the features hear", async () => {
  const { app, seen, marked, stop } = await plane(() => {}, { pausesIdle: true, startedMs: 200, resumeMs: 100 });
  try {
    const c = app.control;
    const { machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    first.alive = false;
    later(() => fakeLink(c, machineId), 5);
    await c.resumeMachine(machineId);
    const s = await until(() => c.resumeSamples().find((r) => r.marks.provider_resumed !== undefined));
    expect(c.resumeSamples().length).toBe(1);
    expect(seen[0]!.marks.vm_started).toBeUndefined();
    expect(s.marks.linked).toBeLessThan(s.marks.vm_started!);
    expect(s.marks.vm_started).toBeGreaterThanOrEqual(190);
    expect(s.marks.provider_resumed).toBeGreaterThanOrEqual(s.marks.vm_started!);
    expect(marked.map((m) => Object.keys(m.marks).filter((k) => k === "vm_started" || k === "provider_resumed").sort())).toEqual([
      ["vm_started"],
      ["provider_resumed", "vm_started"],
    ]);
    expect(marked[1]!.ready_ms).toBe(s.ready_ms);
  } finally {
    stop();
  }
}, 30_000);
