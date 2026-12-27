import { expect, test } from "bun:test";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import type { Control } from "../server/control/src/control.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The control plane is restarted (a deploy) while it wakes a chat's machine. The machine was stored as "resuming" and
// the wake lived in memory only, so it stayed "resuming" for good: every later wake did nothing, the chat was told "did
// not answer" each time, and no idle clock ran for a machine that did run.

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

/** A machine's side of a link the test holds. */
function fakeLink(c: Control, machineId: string) {
  const got: ToMachine[] = [];
  const self = { got, say: (_m: FromMachine) => {}, close: () => {}, prompts: () => got.filter((m) => m.op === "session.prompt").map((m) => (m as { text: string }).text) };
  const link = c.onMachineOpen(machineId, (m) => {
    got.push(m);
    if (m.op === "ping") queueMicrotask(() => self.say({ op: "pong", at: m.at }));
  });
  self.say = (m) => c.onMachineMessage(machineId, link, m);
  self.close = () => c.onMachineClose(machineId, link);
  self.say({ op: "hello", machineId, version: 1, warm: {} });
  return self;
}

/** A provider that outlives the plane, and what it was asked. */
function provider() {
  const p = {
    state: "running" as string | undefined,
    error: undefined as { code: string; message: string } | undefined,
    wakes: 0,
    destroys: 0,
    onWake: async (_started: () => void) => {},
    onPause: async () => {},
    onState: async () => {},
    driver: (): MachineDriver => ({
      name: "outlives",
      capabilities: { pause: true, snapshot: false, resize: false, exec: false, pausesIdle: true },
      create: async () => ({ providerId: "p-1" }),
      pause: () => p.onPause(),
      resume: async (_id, _boot, _owner, o) => {
        p.wakes++;
        await p.onWake(() => o?.started?.(1));
      },
      state: async () => (await p.onState(), p.state === undefined ? undefined : { state: p.state, ...(p.error ? { error: p.error } : {}) }),
      snapshot: async () => ({ snapshotId: "" }),
      destroy: async () => void p.destroys++,
    }),
  };
  return p;
}
type Provider = ReturnType<typeof provider>;

const life = (dataDir: string, p: Provider, wakeLimitMs = 5_000) =>
  start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, linkWaitMs: 1_000, wakeLimitMs, development: false, features: [], driver: p.driver, env: { ...process.env, CLOUD_TS_LINK_PROBE_MS: "300" } });

async function chatPaused(c: Control) {
  const t = c.createThread({ agent: "echo", prompt: "hi" });
  const machineId = await until(() => c.getThread(t.id)!.machineId);
  const first = fakeLink(c, machineId);
  await until(() => first.got.some((m) => m.op === "session.start"));
  first.say({ op: "session.ready", sessionId: t.sessionId, warmHit: false, ms: 5 });
  await c.pauseMachine(machineId);
  first.close(); // the agent's socket ends with the pause
  return { t, machineId };
}

const NEVER = () => new Promise<void>(() => {});
const state = (c: Control, id: string) => c.getMachine(id)?.state;

/** A chat whose plane went away in the middle of its machine's wake, and the plane after it. `before` runs in between. */
async function restarted(p: Provider, before: (c: Control, machineId: string) => void = () => {}) {
  const dataDir = tempDir("wake-after-restart");
  const one = await life(dataDir, p);
  const { t, machineId } = await chatPaused(one.control);
  p.onWake = NEVER;
  void one.control.resumeMachine(machineId).catch(() => {});
  await until(() => p.wakes === 1);
  expect(state(one.control, machineId)).toBe("resuming");
  before(one.control, machineId);
  one.stop();
  p.wakes = 0;
  p.onWake = async () => {};
  return { t, machineId, next: () => life(dataDir, p), done: () => removeDir(dataDir) };
}
/** Asked for so long ago that nobody waits for it. */
const old = (c: Control, id: string) => void c.updateMachine(id, { wakeAt: Date.now() - 3_600_000 } as never);

test("restarted in the middle of a wake: the machine is woken again, and a message then gets its answer", async () => {
  for (const seen of ["paused", "running", undefined]) {
    const p = provider();
    const r = await restarted(p);
    p.state = seen;
    let link: ReturnType<typeof fakeLink> | undefined;
    let c!: Control;
    p.onWake = async (started) => {
      started();
      setTimeout(() => (link = fakeLink(c, r.machineId)), 30);
    };
    const two = await r.next();
    c = two.control;
    try {
      await c.prompt(r.t.id, "still there?");
      expect(link!.prompts()).toEqual(["still there?"]);
      expect(p.wakes).toBe(1);
      expect(state(c, r.machineId)).toBe("ready");
    } finally {
      two.stop();
      r.done();
    }
  }
}, 30_000);

test("an old wake: a machine that runs gets its idle clock, one that is paused stays paused, and nobody is woken for it", async () => {
  for (const [seen, is] of [["running", "ready"], ["paused", "paused"], [undefined, "ready"]] as const) {
    const p = provider();
    const r = await restarted(p, old);
    p.state = seen;
    const two = await r.next();
    const c = two.control;
    try {
      await until(() => state(c, r.machineId) !== "resuming");
      expect(state(c, r.machineId)).toBe(is);
      expect(p.wakes).toBe(0);
      // The next message wakes it.
      let link: ReturnType<typeof fakeLink> | undefined;
      p.onWake = async () => void setTimeout(() => (link = fakeLink(c, r.machineId)), 30);
      await c.prompt(r.t.id, "hello");
      expect(link!.prompts()).toEqual(["hello"]);
      expect(p.wakes).toBe(1);
    } finally {
      two.stop();
      r.done();
    }
  }
}, 30_000);

test("a machine the provider no longer has is gone, and its chat is told so", async () => {
  const p = provider();
  const r = await restarted(p);
  p.state = "gone";
  const two = await r.next();
  try {
    await until(() => !two.control.getMachine(r.machineId));
    expect(p.wakes).toBe(0);
    await expect(two.control.prompt(r.t.id, "hello")).rejects.toThrow("deleted");
  } finally {
    two.stop();
    r.done();
  }
}, 30_000);

test("a machine the provider calls failed is kept: the reason is told, and a later message wakes it", async () => {
  // Somebody waits for the wake the restart cut off; or it is old, and nobody does.
  for (const before of [undefined, old]) {
    const p = provider();
    const r = await restarted(p, before);
    p.state = "failed";
    p.error = { code: "cloud.provider.unavailable", message: "no room for this machine now" };
    let say = () => {};
    if (!before) p.onState = () => new Promise<void>((res) => (say = res));
    const two = await r.next();
    const c = two.control;
    try {
      if (!before) {
        const asked = c.prompt(r.t.id, "still there?");
        setTimeout(() => say(), 50);
        await expect(asked).rejects.toThrow("no room for this machine now");
      }
      await until(() => state(c, r.machineId) === "paused");
      await Bun.sleep(50); // nothing more comes of it
      expect(state(c, r.machineId)).toBe("paused");
      expect([p.destroys, p.wakes]).toEqual([0, 0]);
      let link: ReturnType<typeof fakeLink> | undefined;
      p.onWake = async () => void setTimeout(() => (link = fakeLink(c, r.machineId)), 30);
      await c.prompt(r.t.id, "hello");
      expect(link!.prompts()).toEqual(["hello"]);
      expect([p.destroys, p.wakes]).toEqual([0, 1]);
    } finally {
      two.stop();
      r.done();
    }
  }
}, 30_000);

test("two requests at once start one machine", async () => {
  const dataDir = tempDir("wake-after-restart");
  const p = provider();
  const app = await life(dataDir, p);
  const c = app.control;
  try {
    const { t, machineId } = await chatPaused(c);
    let link: ReturnType<typeof fakeLink> | undefined;
    p.onWake = async () => void setTimeout(() => (link = fakeLink(c, machineId)), 50);
    await Promise.all([c.prompt(t.id, "one"), c.resumeMachine(machineId), c.prompt(t.id, "two")]);
    expect(p.wakes).toBe(1);
    expect(link!.prompts().sort()).toEqual(["one", "two"]);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
}, 30_000);

test("a wake nobody answers ends, and the next message asks again", async () => {
  // "provider": it never answers. "agent": the machine starts, its agent never dials.
  for (const silent of ["provider", "agent"]) {
    const dataDir = tempDir("wake-after-restart");
    const p = provider();
    const app = await life(dataDir, p, 200);
    const c = app.control;
    try {
      const { t, machineId } = await chatPaused(c);
      p.onWake = silent === "provider" ? NEVER : async (started) => started();
      await c.resumeMachine(machineId).catch(() => {});
      expect(state(c, machineId)).toBe("ready");
      expect(p.wakes).toBe(1);
      let link: ReturnType<typeof fakeLink> | undefined;
      p.onWake = async () => void setTimeout(() => (link = fakeLink(c, machineId)), 30);
      await c.prompt(t.id, "again");
      expect(p.wakes).toBe(2);
      expect(link!.prompts()).toEqual(["again"]);
    } finally {
      app.stop();
      removeDir(dataDir);
    }
  }
}, 30_000);

test("a wake the provider refused leaves the machine paused; whoever waited is told at once", async () => {
  const dataDir = tempDir("wake-after-restart");
  const p = provider();
  const app = await life(dataDir, p);
  const c = app.control;
  try {
    const { t, machineId } = await chatPaused(c);
    p.onWake = async () => {
      await Bun.sleep(50);
      throw new Error("provider said no");
    };
    const asked = Date.now();
    const both = await Promise.allSettled([c.prompt(t.id, "one"), c.prompt(t.id, "two")]);
    expect(both.map((b) => b.status)).toEqual(["rejected", "rejected"]);
    expect(Date.now() - asked).toBeLessThan(900);
    expect(p.wakes).toBe(1);
    expect(state(c, machineId)).toBe("paused");
  } finally {
    app.stop();
    removeDir(dataDir);
  }
}, 30_000);

test("a machine that did start, though the rest of its wake failed, is not held as paused", async () => {
  const dataDir = tempDir("wake-after-restart");
  const p = provider();
  const app = await life(dataDir, p);
  const c = app.control;
  try {
    const { t, machineId } = await chatPaused(c);
    p.onWake = async (started) => {
      started();
      throw new Error("the boot could not be written");
    };
    await expect(c.resumeMachine(machineId)).rejects.toThrow("boot could not");
    expect(state(c, machineId)).toBe("ready"); // it runs: its idle clock does too
    let link: ReturnType<typeof fakeLink> | undefined;
    p.onWake = async () => void setTimeout(() => (link = fakeLink(c, machineId)), 30);
    await c.prompt(t.id, "again");
    expect(link!.prompts()).toEqual(["again"]);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
}, 30_000);

test("a pause that failed, or that a restart interrupted, does not hold the machine", async () => {
  const dataDir = tempDir("wake-after-restart");
  const p = provider();
  const one = await life(dataDir, p);
  const { t, machineId } = await chatPaused(one.control);
  one.control.updateMachine(machineId, { state: "ready" });
  p.onPause = async () => Promise.reject(new Error("not now"));
  await expect(one.control.pauseMachine(machineId)).rejects.toThrow("not now");
  expect(state(one.control, machineId)).toBe("ready");
  p.onPause = NEVER;
  void one.control.pauseMachine(machineId);
  expect(state(one.control, machineId)).toBe("pausing");
  one.stop();
  p.state = "paused";
  const two = await life(dataDir, p);
  const c = two.control;
  try {
    await until(() => state(c, machineId) === "paused");
    expect(p.wakes).toBe(0);
    let link: ReturnType<typeof fakeLink> | undefined;
    p.onWake = async () => void setTimeout(() => (link = fakeLink(c, machineId)), 30);
    await c.prompt(t.id, "hello");
    expect(link!.prompts()).toEqual(["hello"]);
  } finally {
    two.stop();
    removeDir(dataDir);
  }
}, 30_000);
