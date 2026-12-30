import { afterEach, beforeEach, expect, setSystemTime, test } from "bun:test";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import { Control } from "../server/control/src/control.ts";
import { Store } from "../server/control/src/db.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { modelRoute } from "../server/control/src/features/model-route.ts";
import type { Feature } from "../server/control/src/features/types.ts";
import { Refused } from "../server/control/src/refusal.ts";
import type { EveryOpts, Runtime } from "../server/control/src/runtime.ts";
import { BunSql } from "../server/control/src/sql.ts";

// A chat on the person's own model login holds its runtime's memory from its start to the end of its turn. Time is
// virtual: the clock and the runtime's timers move only when a test moves them.

const START = 1_800_000_000_000;
let control: Control | undefined;
beforeEach(() => void setSystemTime(START));
afterEach(() => {
  control?.shutdown();
  control = undefined;
  setSystemTime();
});
const settled = async () => {
  for (let i = 0; i < 100; i++) await Promise.resolve();
};

function world(o: { features?: Feature[]; making?: () => Promise<void> | undefined; resume?: () => Promise<void> } = {}) {
  let now = START;
  let held = 0;
  let made = 0;
  const tasks = new Set<{ ms: number; at: number; fn: () => unknown; when?: () => boolean }>();
  const runtime: Runtime = {
    name: "bun",
    timers: {
      every(ms: number, fn: () => unknown, opts?: EveryOpts) {
        const t = { ms, at: now + ms, fn, when: opts?.when };
        tasks.add(t);
        return () => void tasks.delete(t);
      },
    },
    waitUntil(p) {
      held++;
      void p.catch(() => {}).finally(() => held--);
    },
  };
  const driver = {
    name: "fake",
    capabilities: o.resume ? { pause: true } : {},
    create: async () => {
      const id = `vm-${++made}`;
      await o.making?.();
      return { providerId: id };
    },
    destroy: async () => {},
    ...(o.resume ? { pause: async () => {}, resume: async () => void (await o.resume!()) } : {}),
  } as unknown as MachineDriver;
  const c = (control = new Control({
    store: new Store(new BunSql(":memory:"), { syncAppend: true }),
    driver,
    controlUrl: () => "ws://plane",
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    runtime,
    env: { CLOUD_TS_ANTHROPIC_API_KEY: "platform-TEST" },
    features: [modelRoute(), ...(o.features ?? [])],
  }));
  const forward = async (ms: number) => {
    for (const end = now + ms; ; ) {
      await settled();
      const next = [...tasks].filter((t) => t.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!next) {
        now = end;
        setSystemTime(now);
        return settled();
      }
      now = Math.max(now, next.at);
      setSystemTime(now);
      next.at = now + next.ms;
      if (!next.when || next.when()) await next.fn();
    }
  };
  /** The chat's machine dials in; `say` is its agent's side. */
  const dial = async (id: string) => {
    const got: ToMachine[] = [];
    const link = c.onMachineOpen(id, (x) => void got.push(x));
    const say = (m: FromMachine) => c.onMachineMessage(id, link, m);
    say({ op: "hello", machineId: id, version: 1, warm: {} });
    await settled();
    return { say, got };
  };
  const start = async (prompt?: string) => {
    await c.init();
    const t = c.createThread({ agent: "claude", ...(prompt ? { prompt } : {}), credentials: { env: { CLAUDE_CODE_OAUTH_TOKEN: "own-TEST" } } } as never, null);
    await settled();
    return { id: t.id, now: () => c.getThread(t.id)! };
  };
  const event = (say: (m: FromMachine) => void, id: string, ev: unknown) => say({ op: "session.event", sessionId: c.getThread(id)!.sessionId, ev } as unknown as FromMachine);
  return { c, forward, dial, start, event, held: () => held };
}

test("held while the harness comes up, through the turn, and let go when it ends", async () => {
  const w = world();
  const t = await w.start("build it");
  const { say, got } = await w.dial(t.now().machineId!);
  expect(got.some((m) => m.op === "session.start")).toBe(true);
  await w.forward(5 * 60_000);
  expect(w.held()).toBe(1);
  w.event(say, t.id, { t: "status", status: "ready" });
  w.event(say, t.id, { t: "turn_start" });
  w.event(say, t.id, { t: "status", status: "working" });
  await w.forward(5 * 60_000);
  expect(w.held()).toBe(1);
  w.event(say, t.id, { t: "turn_end", stop: "end_turn" });
  await settled();
  expect(w.held()).toBe(0);
});

test("held while a start waits for another machine, and on that one", async () => {
  let refuse = true;
  let made!: () => void;
  let making: Promise<void> | undefined;
  const picky: Feature = {
    name: "picky",
    async beforeSessionStart() {
      if (!refuse) return;
      refuse = false;
      making = new Promise<void>((done) => (made = done));
      throw new Refused("other_machine", "this machine cannot serve the chat", { replace_machine: true });
    },
  };
  const w = world({ features: [picky], making: () => making });
  const t = await w.start("build it");
  await w.dial(t.now().machineId!);
  expect(t.now().machineId).toBeNull();
  await w.forward(5 * 60_000);
  made();
  await settled();
  const { say, got } = await w.dial(t.now().machineId!);
  expect(got.some((m) => m.op === "session.start")).toBe(true);
  expect(w.held()).toBe(1);
  w.event(say, t.id, { t: "turn_start" });
  w.event(say, t.id, { t: "turn_end", stop: "end_turn" });
  await settled();
  expect(w.held()).toBe(0);
});

/** The harness is up, as an agent says it: no status goes with it. */
const up = (w: ReturnType<typeof world>, say: (m: FromMachine) => void, id: string) =>
  say({ op: "session.ready", sessionId: w.c.getThread(id)!.sessionId, warmHit: false, ms: 1 } as unknown as FromMachine);

test("a start without a prompt is let go once the harness is up, which no status says", async () => {
  const w = world();
  const t = await w.start();
  const { say } = await w.dial(t.now().machineId!);
  await w.forward(5 * 60_000);
  expect(w.held()).toBe(1);
  up(w, say, t.id);
  expect(t.now().status).toBe("starting");
  await w.forward(60_000);
  expect(w.held()).toBe(0);
});

test("held while a prompt waits: behind a slow harness, and one sent as the turn before it ends", async () => {
  const w = world();
  const t = await w.start("build it");
  const { say, got } = await w.dial(t.now().machineId!);
  const first = (got.find((m) => m.op === "session.start") as { promptId?: string }).promptId!;
  // Up, but its settings still take their time: the prompt has not begun.
  up(w, say, t.id);
  w.event(say, t.id, { t: "status", status: "ready" });
  await w.forward(3 * 60_000);
  expect(w.held()).toBe(1);
  // "working" comes before the turn.
  w.event(say, t.id, { t: "status", status: "working" });
  await w.forward(10 * 60_000);
  expect(w.held()).toBe(1);
  w.event(say, t.id, { t: "turn_start", id: first });
  const second = await w.c.prompt(t.id, "and test it");
  w.event(say, t.id, { t: "turn_end", stop: "end_turn" });
  w.event(say, t.id, { t: "status", status: "idle" });
  await w.forward(2 * 60_000);
  expect(w.held()).toBe(1);
  w.event(say, t.id, { t: "status", status: "working" });
  w.event(say, t.id, { t: "turn_start", id: second });
  w.event(say, t.id, { t: "turn_end", stop: "end_turn" });
  await settled();
  expect(w.held()).toBe(0);
});

test("a prompt the running turn took in is not waited for once the chat is at rest", async () => {
  const w = world();
  const t = await w.start("build it");
  const { say, got } = await w.dial(t.now().machineId!);
  up(w, say, t.id);
  w.event(say, t.id, { t: "status", status: "working" });
  w.event(say, t.id, { t: "turn_start", id: (got.find((m) => m.op === "session.start") as { promptId?: string }).promptId });
  await w.c.prompt(t.id, "faster", { steer: true });
  await w.forward(20 * 60_000);
  expect(w.held()).toBe(1);
  w.event(say, t.id, { t: "turn_end", stop: "end_turn" });
  w.event(say, t.id, { t: "status", status: "idle" });
  await w.forward(7 * 60_000);
  expect(w.held()).toBe(0);
});

test("a prompt to a paused machine: held from its wake on, through a sweep", async () => {
  let wake!: () => void;
  const woken = new Promise<void>((done) => (wake = done));
  const w = world({ resume: () => woken });
  const t = await w.start("build it");
  const { say, got } = await w.dial(t.now().machineId!);
  up(w, say, t.id);
  w.event(say, t.id, { t: "status", status: "working" });
  w.event(say, t.id, { t: "turn_start", id: (got.find((m) => m.op === "session.start") as { promptId?: string }).promptId });
  w.event(say, t.id, { t: "turn_end", stop: "end_turn" });
  w.event(say, t.id, { t: "status", status: "idle" });
  await w.c.pauseMachine(t.now().machineId!);
  expect(w.held()).toBe(0);
  const sent = w.c.prompt(t.id, "go on");
  await settled();
  expect(w.c.getMachine(t.now().machineId!)!.state).toBe("resuming");
  wake();
  const again = await w.dial(t.now().machineId!);
  const id = await sent;
  // The agent has not begun it yet.
  await w.forward(2 * 60_000);
  expect(w.c.getMachine(t.now().machineId!)!.state).toBe("ready");
  expect(w.held()).toBe(1);
  w.event(again.say, t.id, { t: "status", status: "working" });
  w.event(again.say, t.id, { t: "turn_start", id });
  w.event(again.say, t.id, { t: "turn_end", stop: "end_turn" });
  await settled();
  expect(w.held()).toBe(0);
});

test("a start that failed is let go with the next sweep", async () => {
  const broken = world({ features: [{ name: "broken", beforeSessionStart: async () => Promise.reject(new Error("no")) }] });
  const f = await broken.start("build it");
  await broken.dial(f.now().machineId!);
  expect(f.now().status).toBe("error");
  await broken.forward(60_000);
  expect(broken.held()).toBe(0);
});
