import { expect, test } from "bun:test";
import type { FromMachine, ToMachine } from "@cloud-ts/protocol";
import type { Control } from "../server/control/src/control.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import type { Feature } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A person's message is sent on their machine's link and kept until the machine says it has it, because a machine that
// wakes may replace that link at once. The keeping was in memory only: a control plane restarted in that moment (a
// deploy) showed the message in the chat, had told the person it was sent, and never sent it again.

async function until<T>(f: () => T | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}

/** The machine's agent, which outlives the plane: what it has, each message once, and how often it was sent one. */
function agent() {
  const a = { has: [] as string[], got: [] as ToMachine[], mids: new Set<string>() };
  /** A link of it. `deaf`: what is written to it reaches nobody (a connection that is being replaced). */
  const dial = (c: Control, machineId: string, deaf = false) => {
    const link = c.onMachineOpen(machineId, (m: ToMachine) => {
      if (deaf) return;
      if (m.op === "ping") return queueMicrotask(() => say({ op: "pong", at: m.at }));
      if (m.op === "session.start") return queueMicrotask(() => say({ op: "session.ready", sessionId: m.sessionId, warmHit: false, ms: 1, acpSessionId: "acp-1" }));
      if (!("mid" in m) || !m.mid) return;
      const { mid } = m;
      a.got.push(m);
      if (!a.mids.has(mid)) {
        a.mids.add(mid);
        a.has.push(m.op === "session.prompt" ? m.text : m.op);
      }
      queueMicrotask(() => say({ op: "session.got", mid }));
    });
    const say = (m: FromMachine) => c.onMachineMessage(machineId, link, m);
    say({ op: "hello", machineId, version: 1, warm: {}, takesOnce: true });
    return () => c.onMachineClose(machineId, link);
  };
  return { a, dial };
}

/** A provider that outlives the plane. */
function provider() {
  const p = {
    onWake: async () => {},
    driver: (): MachineDriver => ({
      name: "outlives",
      capabilities: { pause: true, snapshot: false, resize: false, exec: false, pausesIdle: true },
      create: async () => ({ providerId: "p-1" }),
      pause: async () => {},
      resume: () => p.onWake(),
      state: async () => ({ state: "running" }),
      snapshot: async () => ({ snapshotId: "" }),
      destroy: async () => {},
    }),
  };
  return p;
}

/** Gives every session a variable, as an environment does. */
const withEnv: Feature = { name: "with-env", sessionEnv: () => ({ DATABASE_URL: "variable-value" }) };

const life = (dataDir: string, p: ReturnType<typeof provider>) =>
  start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, linkWaitMs: 1_000, wakeLimitMs: 2_000, development: false, features: [withEnv], driver: p.driver, env: { ...process.env, CLOUD_TS_LINK_PING_MS: "0", CLOUD_TS_API_TOKEN: undefined } });

/** A chat whose session runs on its machine. */
async function chat() {
  const dataDir = tempDir("message-after-restart");
  const p = provider();
  const { a, dial } = agent();
  const one = await life(dataDir, p);
  const c = one.control;
  const t = c.createThread({ agent: "echo", prompt: "hi" });
  const machineId = await until(() => c.getThread(t.id)!.machineId);
  const first = dial(c, machineId);
  await until(() => c.getThread(t.id)!.marks.session_ready !== undefined);
  return { dataDir, p, a, dial, one, c, t, machineId, first };
}

/** A message to a paused machine whose first link after the wake is replaced, and a restart `ms` after it was sent. */
async function restartedAfter(ms: number) {
  const { dataDir, p, a, dial, one, c, t, machineId, first } = await chat();
  await c.pauseMachine(machineId);
  first();
  let up = true;
  p.onWake = async () => {
    await Bun.sleep(20);
    if (!up) return;
    const gone = dial(c, machineId, true);
    await Bun.sleep(40);
    if (!up) return;
    gone();
    dial(c, machineId);
  };
  const text = `message ${ms}`;
  let told = false;
  void fetch(`${one.url}/v1/threads/${t.id}/prompt`, { method: "POST", body: JSON.stringify({ text }) }).then(
    (r) => void (told = r.ok),
    () => {},
  );
  await Bun.sleep(ms);
  up = false;
  one.stop();
  // The next plane: the machine's agent dials it as soon as it is there.
  p.onWake = async () => {};
  const two = await life(dataDir, p);
  try {
    dial(two.control, machineId);
    const inChat = two.control.events(t.id, 0).some((e) => e.ev.t === "user" && e.ev.text === text);
    if (inChat) await until(() => a.has.includes(text), 2_000).catch(() => {});
    await Bun.sleep(50); // a second one would come with the first
    return { ms, told, inChat, arrived: a.has.filter((x) => x === text).length };
  } finally {
    two.stop();
    removeDir(dataDir);
  }
}

test("a message the person was told is sent, or sees in the chat, reaches the machine once, whenever the plane restarts", async () => {
  // Before the first link, on the one that is replaced, and after it. All of 0 to 95 ms: MOMENTS=20.
  const moments = process.env.MOMENTS ? Array.from({ length: Number(process.env.MOMENTS) }, (_, i) => i * 5) : [0, 30, 40, 50, 80];
  const seen = [];
  for (const ms of moments) seen.push(await restartedAfter(ms));
  if (process.env.MOMENTS) console.log(seen.map((r) => `MOMENT ${JSON.stringify(r)}`).join("\n"));
  expect(seen.filter((r) => (r.told || r.inChat) && r.arrived !== 1)).toEqual([]);
  // It did meet the moment.
  expect(seen.some((r) => r.inChat)).toBe(true);
}, 120_000);

/** `act` while what is written to the machine reaches nobody, then a restart: what the machine gets from the next plane. */
async function acrossRestart(act: (c: Control, threadId: string) => Promise<unknown>) {
  const { dataDir, p, a, dial, one, c, t, machineId, first } = await chat();
  first();
  dial(c, machineId, true);
  await act(c, t.id);
  one.stop();
  const two = await life(dataDir, p);
  dial(two.control, machineId);
  await until(() => a.got.length > 0, 2_000).catch(() => {});
  await Bun.sleep(100);
  const got = a.got.splice(0);
  const left = two.control.ctx.sql.all("SELECT mid FROM unheard").length;
  two.stop();
  // And once more: what the machine has said it has does not come again.
  const three = await life(dataDir, p);
  dial(three.control, machineId);
  await Bun.sleep(100);
  three.stop();
  removeDir(dataDir);
  return { got, left, again: a.got.length };
}

test("a message with a file and the setting after it come whole and in order, once, and nothing is kept of them", async () => {
  const content = [{ type: "text" as const, text: "read this" }, { type: "file" as const, name: "a.txt", text: "the file" }];
  const r = await acrossRestart(async (c, id) => {
    await c.prompt(id, "read this", { content });
    await c.configure(id, { effort: "high" });
  });
  expect(r.got.map((m) => m.op)).toEqual(["session.prompt", "session.config"]);
  expect(r.got[0]).toMatchObject({ text: "read this", content });
  expect(r.got[1]).toMatchObject({ effort: "high" });
  expect([r.left, r.again]).toEqual([0, 0]);
}, 120_000);

test("a message stopped before the restart does not start after it; the Stop arrives", async () => {
  const r = await acrossRestart(async (c, id) => {
    await c.prompt(id, "never mind");
    c.cancel(id);
  });
  expect(r.got.map((m) => m.op)).toEqual(["session.cancel"]);
  expect([r.left, r.again]).toEqual([0, 0]);
}, 120_000);

const rows = (c: Control) => c.ctx.sql.all<{ json: string }>("SELECT json FROM unheard ORDER BY n").map((r) => r.json);

test("a session's variables and what was typed into a form are not written down; the message still comes with its variables", async () => {
  let written: string[] = [];
  const r = await acrossRestart(async (c, id) => {
    await c.prompt(id, "words of the message");
    await c.configure(id, { effort: "high" });
    c.answer(id, "ask-1", "accept", { password: "typed-value" });
    c.answer(id, "ask-2", "decline");
    written = rows(c);
  });
  // The message, the setting and the answer without a form.
  expect(written.length).toBe(3);
  expect(written.join("\n")).not.toMatch(/variable-value|typed-value|words of the message/);
  expect(r.got.map((m) => m.op)).toEqual(["session.prompt", "session.config", "session.answer"]);
  for (const m of r.got.slice(0, 2)) expect(m).toMatchObject({ resume: { acpSessionId: "acp-1", env: { DATABASE_URL: "variable-value" } } });
  expect(r.got[2]).toMatchObject({ requestId: "ask-2", action: "decline" });
}, 120_000);

test("a Stop and a setting left lying from long ago do not go out; what is new does", async () => {
  const r = await acrossRestart(async (c, id) => {
    c.cancel(id);
    await c.configure(id, { effort: "high" });
    c.ctx.sql.run("UPDATE unheard SET json = json_set(json, '$.at', ?)", Date.now() - 11 * 60_000);
    await c.configure(id, { effort: "low" });
  });
  expect(r.got).toMatchObject([{ op: "session.config", effort: "low" }]);
  expect([r.left, r.again]).toEqual([0, 0]);
}, 120_000);
