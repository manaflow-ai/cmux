import { expect, test } from "bun:test";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import type { Control } from "../server/control/src/control.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A wake puts the host's current agent on the machine and ends the one that ran there, which was in the machine's memory
// and dialed in first. A message sent on that one's link went with it: the chat said "working" and never answered.

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}

const NOW = "b".repeat(64);

/** An agent process on the machine: what it was told, and its link. Ended, it hears nothing more. */
function agent(c: Control, machineId: string, build?: string, more: { makesRoom?: boolean; version?: number } = {}) {
  const prompts: string[] = [];
  const link = c.onMachineOpen(machineId, (m: ToMachine) => {
    if (m.op === "ping") return queueMicrotask(() => say({ op: "pong", at: m.at }));
    if (m.op === "session.start") return queueMicrotask(() => say({ op: "session.ready", sessionId: m.sessionId, warmHit: false, ms: 1, acpSessionId: "acp-1" }));
    if (m.op === "session.prompt") prompts.push(m.text);
  });
  const say = (m: FromMachine) => c.onMachineMessage(machineId, link, m);
  say({ op: "hello", machineId, version: 1, warm: {}, takesOnce: true, ...(build ? { build } : {}), ...more });
  return { prompts, end: () => c.onMachineClose(machineId, link) };
}

/** A clock that moves only when a test moves it. */
class Clock {
  private at = 0;
  private timers = new Set<{ at: number; fn: () => void }>();
  now = () => this.at;
  after = (ms: number, fn: () => void) => {
    const t = { at: this.at + ms, fn };
    this.timers.add(t);
    return () => void this.timers.delete(t);
  };
  async forward(ms: number) {
    this.at += ms;
    for (const t of [...this.timers].filter((t) => t.at <= this.at).sort((a, b) => a.at - b.at)) if (this.timers.delete(t)) t.fn();
    await Bun.sleep(30); // what that let go is on its way
  }
}

/** A chat on a paused machine, whose wake runs `onWake`. */
async function asleep(build: string | undefined, onWake: (c: Control, machineId: string) => Promise<void>, olderClock?: Clock, agentBeside = false) {
  const dataDir = tempDir("older-agent");
  let wake = async () => {};
  const driver = (): MachineDriver => ({
    name: "installs",
    capabilities: { pause: true, snapshot: false, resize: false, exec: false, pausesIdle: true },
    create: async () => ({ providerId: "p-1" }),
    pause: async () => {},
    resume: () => wake(),
    state: async () => ({ state: "running" }),
    snapshot: async () => ({ snapshotId: "" }),
    destroy: async () => {},
  });
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver, agentBuild: NOW, agentBeside, olderClock });
  const c = app.control;
  const t = c.createThread({ agent: "echo", prompt: "hi" });
  const machineId = await until(() => c.getThread(t.id)!.machineId);
  const first = agent(c, machineId, build);
  await until(() => c.getThread(t.id)!.marks.session_ready !== undefined);
  await c.pauseMachine(machineId);
  first.end();
  wake = () => onWake(c, machineId);
  const say = (text: string) => fetch(`${app.url}/v1/threads/${t.id}/prompt`, { method: "POST", body: JSON.stringify({ text }) });
  return { say, stop: () => (app.stop(), removeDir(dataDir)) };
}

for (const [what, build] of [["of before agents said which they are", undefined], ["of another version", "a".repeat(64)]] as const)
  test(`the message that wakes a machine with an agent ${what} goes to the one that replaces it, once`, async () => {
    let old: ReturnType<typeof agent> | undefined;
    let now: ReturnType<typeof agent> | undefined;
    const { say, stop } = await asleep(build, async (c, machineId) => {
      old = agent(c, machineId, build); // it was in the machine's memory
      await Bun.sleep(60); // the install
      setTimeout(() => {
        old!.end();
        setTimeout(() => (now = agent(c, machineId, NOW)), 30);
      }, 10);
    });
    try {
      expect((await say("hello")).ok).toBe(true);
      await until(() => now?.prompts.length);
      await Bun.sleep(50);
      expect({ old: old!.prompts, now: now!.prompts }).toEqual({ old: [], now: ["hello"] });
    } finally {
      stop();
    }
  });

test("a machine that already has this version's agent is not held up by the install", async () => {
  let up: ReturnType<typeof agent> | undefined;
  let installed = false;
  const { say, stop } = await asleep(NOW, async (c, machineId) => {
    up = agent(c, machineId, NOW);
    await Bun.sleep(400);
    installed = true;
  });
  try {
    expect((await say("hello")).ok).toBe(true);
    await until(() => up?.prompts.length);
    expect(installed).toBe(false);
    expect(up!.prompts).toEqual(["hello"]);
  } finally {
    stop();
  }
});

test("an older agent that nothing replaces is used after all", async () => {
  const clock = new Clock();
  let old: ReturnType<typeof agent> | undefined;
  const { say, stop } = await asleep(
    undefined,
    async (c, machineId) => {
      old = agent(c, machineId);
    },
    clock,
  );
  try {
    const said = say("hello");
    await until(() => old);
    await clock.forward(4_900);
    expect(old!.prompts).toEqual([]);
    await clock.forward(200);
    expect((await said).ok).toBe(true);
    expect(old!.prompts).toEqual(["hello"]);
  } finally {
    stop();
  }
});

test("an install of 25 s: the message waits for it and goes to the new agent only, once", async () => {
  const clock = new Clock();
  let old: ReturnType<typeof agent> | undefined;
  let now: ReturnType<typeof agent> | undefined;
  let installed!: () => void;
  const { say, stop } = await asleep(
    undefined,
    async (c, machineId) => {
      old = agent(c, machineId);
      await new Promise<void>((r) => (installed = r));
      old.end();
      now = agent(c, machineId, NOW);
    },
    clock,
  );
  try {
    const said = say("hello");
    await until(() => old);
    await clock.forward(25_000);
    expect(old!.prompts).toEqual([]);
    installed();
    expect((await said).ok).toBe(true);
    await until(() => now?.prompts.length);
    await clock.forward(60_000);
    expect({ old: old!.prompts, now: now!.prompts }).toEqual({ old: [], now: ["hello"] });
  } finally {
    stop();
  }
});

test("an install that never ends: the older agent gets the message after 45 s, and the next one at once", async () => {
  const clock = new Clock();
  let old: ReturnType<typeof agent> | undefined;
  const { say, stop } = await asleep(
    undefined,
    (c, machineId) => {
      old = agent(c, machineId);
      return new Promise<void>(() => {});
    },
    clock,
  );
  try {
    const said = say("hello");
    await until(() => old);
    await clock.forward(44_900);
    expect(old!.prompts).toEqual([]);
    await clock.forward(200);
    expect((await said).ok).toBe(true);
    expect((await say("and on")).ok).toBe(true);
    await until(() => old!.prompts.length === 2);
    expect(old!.prompts).toEqual(["hello", "and on"]);
  } finally {
    stop();
  }
});

for (const [what, version, waits] of [["is used at once, whatever the install takes", 1, false], ["that speaks another protocol is waited out", 0, true]] as const)
  test(`with an install that leaves a running agent alone, an older one ${what}`, async () => {
    const clock = new Clock();
    let old: ReturnType<typeof agent> | undefined;
    const { say, stop } = await asleep(
      "a".repeat(64),
      (c, machineId) => {
        old = agent(c, machineId, "a".repeat(64), { makesRoom: true, version });
        return new Promise<void>(() => {});
      },
      clock,
      true,
    );
    try {
      const said = say("hello");
      await until(() => old);
      await Bun.sleep(200);
      expect(old!.prompts).toEqual(waits ? [] : ["hello"]);
      await clock.forward(45_100);
      expect((await said).ok).toBe(true);
    } finally {
      stop();
    }
  });

test("a boot written again to a running machine leaves the link of an agent that makes room, and takes that of one that does not", async () => {
  for (const makesRoom of [true, false]) {
    let old: ReturnType<typeof agent> | undefined;
    let plane: Control | undefined;
    let id = "";
    const { say, stop } = await asleep(NOW, async (c, machineId) => {
      [plane, id] = [c, machineId];
      old = agent(c, machineId, "a".repeat(64), { makesRoom });
    }, new Clock(), true);
    try {
      if (makesRoom) expect((await say("hello")).ok).toBe(true);
      else void say("hello").catch(() => {}); // it waits; the plane is stopped under it
      await until(() => old);
      const again = (plane as unknown as { driverResume(m: unknown, boot: unknown): Promise<void> }).driverResume(plane!.getMachine(id), {});
      expect(plane!.isLinked(id)).toBe(makesRoom);
      await again;
    } finally {
      stop();
    }
  }
});
