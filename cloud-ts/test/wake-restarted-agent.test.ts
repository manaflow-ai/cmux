import { expect, test } from "bun:test";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import type { Control } from "../server/control/src/control.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A provider whose wake starts the machine's agent again (it installs the agent anew, as the hosted platform
// does). The socket of the agent from before the pause is still open here for a moment after the wake answers.
// The prompt that woke the machine was sent on that socket: it reached nobody, the chat showed the person's
// message and never an answer, and the machine list said "ready". Seen on a hosted machine: paused, a prompt
// sent, the agent's unit restarted in the same second, and nothing after it.

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

/** A machine's side of a link the test holds. `alive`: whether an agent still answers on it. */
function fakeLink(c: Control, machineId: string) {
  const got: ToMachine[] = [];
  const self = { got, alive: true, say: (_m: FromMachine) => {}, prompts: () => got.filter((m) => m.op === "session.prompt") };
  const link = c.onMachineOpen(machineId, (m) => {
    got.push(m);
    if (m.op === "ping" && self.alive) queueMicrotask(() => self.say({ op: "pong", at: m.at }));
  });
  self.say = (m) => c.onMachineMessage(machineId, link, m);
  self.say({ op: "hello", machineId, version: 1, warm: {} });
  return self;
}

async function plane(onResume: () => void) {
  const dataDir = tempDir("wake-restarted-agent");
  const driver = (): MachineDriver => ({
    name: "restarts",
    capabilities: { pause: true, snapshot: false, resize: false, exec: false },
    async create() {
      return { providerId: "p-1" };
    },
    async pause() {},
    async resume() {
      onResume();
    },
    async snapshot() {
      return { snapshotId: "" };
    },
    async destroy() {},
  });
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver, env: { ...process.env, CLOUD_TS_LINK_PROBE_MS: "300" } });
  return { app, stop: () => (app.stop(), removeDir(dataDir)) };
}

async function chatOn(c: Control) {
  const t = c.createThread({ agent: "echo", prompt: "hi" });
  const machineId = await until(() => c.getThread(t.id)!.machineId);
  const first = fakeLink(c, machineId);
  await until(() => first.got.some((m) => m.op === "session.start"));
  first.say({ op: "session.ready", sessionId: t.sessionId, warmHit: false, ms: 5 });
  return { t, machineId, first };
}

test("a prompt that wakes a paused machine goes to the agent the wake started, not into the socket of the one before", async () => {
  let wake = () => {};
  const { app, stop } = await plane(() => wake());
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    let second: ReturnType<typeof fakeLink> | undefined;
    wake = () => {
      // The agent from before is gone; the new one dials in a moment after the provider answered.
      first.alive = false;
      setTimeout(() => (second = fakeLink(c, machineId)), 60);
    };
    await c.prompt(t.id, "again");
    expect(first.prompts()).toEqual([]);
    expect(second!.prompts().map((m) => (m as { text: string }).text)).toEqual(["again"]);
    expect(c.getMachine(machineId)!.state).toBe("ready");
  } finally {
    stop();
  }
}, 30_000);

test("an agent that kept its socket through the pause is used as it is", async () => {
  let wakes = 0;
  const { app, stop } = await plane(() => void wakes++);
  try {
    const c = app.control;
    const { t, machineId, first } = await chatOn(c);
    await c.pauseMachine(machineId);
    const asked = Date.now();
    await c.prompt(t.id, "again");
    expect(Date.now() - asked).toBeLessThan(250);
    expect(wakes).toBe(1);
    expect(first.prompts().length).toBe(1);
  } finally {
    stop();
  }
}, 30_000);
