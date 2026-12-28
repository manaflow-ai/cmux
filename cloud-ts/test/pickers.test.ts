import { afterAll, beforeAll, expect, test } from "bun:test";
import { readFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { ChatEvent, FromControl, HarnessInfo, ThreadInfo } from "@cloud-ts/protocol";
import { CloudClient } from "@cloud-ts/client";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Harnesses and pickers end to end: client -> control plane -> machine -> (fake) ACP agent and
// back, over the HTTP routes and the live socket.
let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
const dir = tempDir("pickers");
const keptState = process.env.FAKE_ACP_STATE;
beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  process.env.FAKE_ACP_STATE = join(dir, "fake-state");
  delete process.env.FAKE_ACP_INIT_MS;
  app = await start({ port: 0, dataDir: dir, pool: { sm: 1 }, warmAgents: "claude:1", idlePauseMs: 0, development: false });
  client = new CloudClient({ baseUrl: app.url });
});
afterAll(() => {
  app.stop();
  if (keptState === undefined) delete process.env.FAKE_ACP_STATE;
  else process.env.FAKE_ACP_STATE = keptState;
  removeDir(dir);
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

const events = (id: string) => app.store.events(id).map((e) => e.ev);
const of = <K extends ChatEvent["t"]>(evs: ChatEvent[], t: K) => evs.filter((e): e is Extract<ChatEvent, { t: K }> => e.t === t);
const said = (evs: ChatEvent[]) =>
  of(evs, "text")
    .map((e) => e.text)
    .join("");
const turns = (id: string) => of(events(id), "turn_end").length;
const idle = (id: string, n: number) => until(() => turns(id) >= n && app.control.getThread(id)!.status === "idle");

test("the composer can list harnesses with their models, efforts, modes and commands before any thread exists", async () => {
  const list = await until(async () => {
    const l = await client.harnesses();
    return l.find((h) => h.id === "claude")?.commands && l;
  });
  const claude = list.find((h) => h.id === "claude") as HarnessInfo;
  expect(claude).toMatchObject({ name: "Claude Code", available: true, version: "1.2.3" });
  expect(claude.options!.models!.map((m) => m.id)).toEqual(["alpha", "beta", "haiku"]);
  expect(claude.options!.efforts!.map((m) => m.id)).toEqual(["low", "medium", "high"]);
  expect(claude.options!.modes!.map((m) => m.id)).toEqual(["default", "acceptEdits", "plan", "bypassPermissions"]);
  expect(claude.options).toMatchObject({ model: "alpha", effort: "medium", mode: "default" });
  expect(claude.commands!.map((c) => c.name)).toEqual(["compact", "review"]);
  // Every registry harness is listed, installed or not.
  expect(list.map((h) => h.id)).toEqual(expect.arrayContaining(["claude", "codex", "gemini", "opencode", "pi", "cursor"]));
});

test("a thread starts on a warm agent with its model, effort and mode, and they change mid-thread", async () => {
  const m = await until(() => app.control.listMachines().find((x) => x.pooled && (app.control.warmCounts(x.id).claude ?? 0) > 0));
  const t = await client.createThread({ agent: "claude", prompt: "!config", model: "beta", effort: "high", mode: "plan", config: { fast: "on" } });
  await idle(t.id, 1);
  expect(said(events(t.id))).toBe("model=beta effort=high mode=plan fast=on");
  let th = app.control.getThread(t.id)!;
  expect(th.machineId).toBe(m.id);
  expect(th.marks.path).toBe("pool");
  expect(th.options).toMatchObject({ model: "beta", effort: "high", mode: "plan", permissionMode: "plan" });
  expect(th.options!.models).toHaveLength(3);
  expect(th.acpSessionId).toStartWith("fake-");
  // The first prompt is still pipelined, and it carries an id the turn names.
  const user = of(events(t.id), "user")[0]!;
  expect(of(events(t.id), "turn_start")[0]!.id).toBe(user.id!);

  await client.configure(t.id, { mode: "acceptEdits", effort: "low" });
  await until(() => app.control.getThread(t.id)!.options?.mode === "acceptEdits");
  th = app.control.getThread(t.id)!;
  expect(th).toMatchObject({ mode: "acceptEdits", effort: "low", model: "beta" });
  expect(th.options).toMatchObject({ mode: "acceptEdits", effort: "low", permissionMode: "acceptEdits" });
  await client.prompt(t.id, "!config");
  await idle(t.id, 2);
  expect(said(events(t.id))).toEndWith("model=beta effort=low mode=acceptEdits fast=on");

  // A refused change is an error event; the pickers keep what is in effect.
  await client.configure(t.id, { model: "nope" });
  await until(() => of(events(t.id), "error").length);
  expect(of(events(t.id), "error")[0]!.message).toMatch(/could not set model nope/);
  expect(app.control.getThread(t.id)!.options!.model).toBe("beta");
});

test("a thread whose model the harness does not have fails with the reason instead of running on another", async () => {
  const t = await client.createThread({ agent: "claude", prompt: "hi", model: "nope" });
  await until(() => app.control.getThread(t.id)!.status === "error");
  expect(of(events(t.id), "error")[0]!.message).toMatch(/could not set model nope/);
  expect(said(events(t.id))).toBe("");
});

test("over the live socket: a rich turn, a permission card, a question, a queued prompt, steering, usage on the thread", async () => {
  const t = await client.createThread({ agent: "claude", prompt: "!rich" });
  const seen: ChatEvent[] = [];
  let thread: ThreadInfo | undefined;
  const live = client.live((m: FromControl) => {
    if (m.op === "snapshot") seen.push(...m.events.map((e) => e.ev));
    if (m.op === "event") seen.push(m.e.ev);
    if (m.op === "thread") thread = m.thread;
  });
  live.send({ op: "sub", threadId: t.id });
  await idle(t.id, 1);
  await until(() => of(seen, "turn_end").length === 1);
  expect(of(seen, "plan").length).toBeGreaterThan(0);
  expect(of(seen, "tool").some((e) => e.id === "e1" && e.status === "done" && e.content?.[0]?.type === "diff")).toBe(true);
  expect(of(seen, "tool_output").map((e) => e.data).join("")).toBe("hi\nthere\n");
  expect(of(seen, "text").some((e) => e.parent === "task1")).toBe(true);
  expect(of(seen, "commands").at(-1)!.commands).toHaveLength(2);
  expect(app.control.getThread(t.id)!.usage).toEqual({ used: 1200, size: 200000, cost: { amount: 0.01, currency: "USD" }, model: "alpha-1", turn: { input: 10, output: 20, cachedRead: 5, total: 35 } });

  live.send({ op: "prompt", threadId: t.id, text: "!perm" });
  const card = await until(() => of(seen, "permission")[0]);
  live.send({ op: "permission", threadId: t.id, requestId: card.id, optionId: "allow" });
  await until(() => said(seen).includes("perm:allow"));

  await idle(t.id, 2);
  live.send({ op: "prompt", threadId: t.id, text: "!ask" });
  const q = await until(() => of(seen, "question")[0]);
  live.send({ op: "answer", threadId: t.id, requestId: q.id, action: "accept", content: { question_0: "Postgres" } });
  await until(() => said(seen).includes('ask:accept:{"question_0":"Postgres"}'));
  expect(of(seen, "resolved").map((e) => [e.kind, e.outcome])).toEqual([
    ["permission", "allow"],
    ["question", "accept"],
  ]);

  // A prompt during a turn queues; it can be dropped; a steer interrupts (the fake has no steering extension here).
  await idle(t.id, 3);
  live.send({ op: "prompt", threadId: t.id, text: "!slow 400" });
  await until(() => said(seen).includes("tick1"));
  live.send({ op: "prompt", threadId: t.id, text: "drop me" });
  const queued = await until(() => of(seen, "queue").at(-1)?.items[0]);
  expect(queued.text).toBe("drop me");
  expect(of(seen, "user").at(-1)!.id).toBe(queued.id);
  live.send({ op: "unqueue", threadId: t.id, promptId: queued.id });
  await until(() => of(seen, "queue").at(-1)?.items.length === 0);
  live.send({ op: "prompt", threadId: t.id, text: "go left", steer: true });
  await idle(t.id, 5);
  // The client's copy comes over the socket, each event on its own: the turn's end is the last of them.
  await until(() => of(seen, "turn_end").length === 5);
  expect(said(seen)).toEndWith("go left");
  expect(of(seen, "turn_end").map((e) => e.stop).slice(3)).toEqual(["cancelled", "end_turn"]);
  expect(said(seen)).not.toContain("drop me");
  expect(of(seen, "user").at(-1)).toMatchObject({ text: "go left", steer: true });

  // Pickers over the socket.
  live.send({ op: "config", threadId: t.id, mode: "bypassPermissions" });
  await until(() => thread?.options?.permissionMode === "bypassPermissions");
  live.close();
});

test("a prompt with an image and a file reaches the agent, and stays on the user's message", async () => {
  const content = [
    { type: "image" as const, mimeType: "image/png", data: "iVBORw0KGgo=" },
    { type: "file" as const, name: "notes.md", text: "# hi" },
  ];
  const t = await client.createThread({ agent: "claude", prompt: "!parts", content });
  await idle(t.id, 1);
  expect(said(events(t.id))).toBe("images=1 resources=1 links=0");
  expect(of(events(t.id), "user")[0]).toMatchObject({ text: "!parts", content });
  await client.prompt(t.id, "!parts", { content: [{ type: "image", mimeType: "image/jpeg", data: "/9j/" }] });
  await idle(t.id, 2);
  expect(said(events(t.id))).toEndWith("images=1 resources=0 links=0");
});

async function stopWithoutMemory(th: ThreadInfo) {
  // Kill the machine process (its agents die with their pipes), as a stop without memory does.
  const procs = (app.driver as unknown as { procs: Map<string, { kill(sig?: string): void; exited: Promise<number> }> }).procs;
  const providerId = app.control.providerId(th.machineId!)!;
  const proc = procs.get(providerId)!;
  proc.kill("SIGKILL");
  await proc.exited;
  await until(() => !app.control.isLinked(th.machineId!));
  await app.control.pauseMachine(th.machineId!);
  return join(dir, "machines", providerId, "chats", ".sessions.json");
}

test("a thread survives its machine restarting from disk: the next prompt loads the session, settings included", async () => {
  const t = await client.createThread({ agent: "claude", prompt: "remember", effort: "high" });
  await idle(t.id, 1);
  const th = app.control.getThread(t.id)!;
  await stopWithoutMemory(th);
  // A prompt resumes the machine (a cold boot here); the new machine process loads the session.
  await client.prompt(t.id, "!history");
  await idle(t.id, 2);
  const evs = events(t.id);
  expect(of(evs, "resumed")).toEqual([{ t: "resumed", how: "load", reason: "the machine restarted" }]);
  expect(said(evs)).toEndWith("history=1");
  expect(evs.some((e) => e.t === "text" && e.text.startsWith("replayed:"))).toBe(false);
  await client.prompt(t.id, "!config");
  await idle(t.id, 3);
  expect(said(evs.length ? events(t.id) : [])).toEndWith("model=alpha effort=high mode=default fast=off");
  expect(app.control.getThread(t.id)!.acpSessionId).toBe(th.acpSessionId!);
});

for (const source of ["disk", "controller", "pinned"] as const) {
  test(`a legacy model choice survives a cold restart (${source})`, async () => {
    const { id } = await client.createThread({ agent: "claude", prompt: "!config", model: source === "controller" ? undefined : "alpha", config: { fast: "on" } });
    await idle(id, 1);
    const th = app.control.getThread(id)!;
    const file = await stopWithoutMemory(th);
    // Old adapters applied the generic setting last. One called its model option "engine".
    const index = JSON.parse(readFileSync(file, "utf8"));
    const config = { model: "beta", fast: "on" };
    if (source === "controller") {
      delete index[th.sessionId];
      const options = th.options!.config!.map((o) => o.category === "model" ? { ...o, id: "engine", current: "beta" } : o);
      app.control.updateThread(id, { options: { ...th.options, model: "beta", config: options }, config: { engine: "beta", fast: "on" } });
    } else {
      index[th.sessionId].config = config;
      if (source === "pinned") {
        index[th.sessionId].model = "haiku"; // both the old dedicated and generic settings are stale
        app.control.updateThread(id, { inferenceMode: "zdr", config });
      }
    }
    writeFileSync(file, JSON.stringify(index));
    await client.prompt(id, "!config");
    await idle(id, 2);
    const expected = source === "pinned" ? "alpha" : "beta";
    expect(said(events(id))).toEndWith(`model=${expected} effort=medium mode=default fast=on`);
    const saved = JSON.parse(readFileSync(file, "utf8"))[th.sessionId];
    expect(saved.model).toBe(expected);
    expect(saved.config).toEqual({ fast: "on" });
    if (source !== "disk") {
      const current = await client.thread(id);
      expect(current.model).toBe(expected);
      expect(current.config).toEqual({ fast: "on" });
      expect(current.inferenceMode).toBe(source === "pinned" ? "zdr" : undefined);
    }
    await client.configure(id, { model: "haiku" });
    await until(() => app.control.getThread(id)?.options?.model === "haiku");
    expect((await client.thread(id)).model).toBe("haiku");
  });
}

test("editing an older chat migrates its saved model once and respects a later explicit choice", async () => {
  const { id } = await client.createThread({ agent: "claude", prompt: "!config", model: "beta" });
  await idle(id, 1);
  // An old controller stored the initial model in the dedicated field even after a successful settings change.
  app.control.updateThread(id, { model: "alpha", config: { model: "beta" } });
  await client.configure(id, { config: { fast: "on" } });
  await until(() => app.control.getThread(id)?.options?.config?.some((c) => c.id === "fast" && c.current === "on"));
  expect((await client.thread(id)).model).toBe("beta");
  expect((await client.thread(id)).config).toEqual({ fast: "on" });
  await client.configure(id, { model: "haiku" });
  await until(() => app.control.getThread(id)?.options?.model === "haiku");
  await client.prompt(id, "!config");
  await idle(id, 2);
  expect(said(events(id))).toEndWith("model=haiku effort=medium mode=default fast=on");
});

test("a harness that is not warm on any machine can be probed for its pickers", async () => {
  process.env.CLOUD_TS_CODEX_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  const m = await app.control.createMachine({ size: "sm", name: "probe" });
  await app.control.waitLink(m.id);
  expect((await client.harnesses(m.id)).find((h) => h.id === "codex")!.options).toBeUndefined();
  await client.call("POST", "/v1/harnesses/codex/probe", { machineId: m.id });
  const codex = await until(async () => (await client.harnesses(m.id)).find((h) => h.id === "codex" && h.options));
  expect(codex.options!.models!.map((x) => x.id)).toEqual(["alpha", "beta", "haiku"]);
  // The probe's instance is a warm one: the first Codex thread there skips the start.
  await until(() => (app.control.warmCounts(m.id).codex ?? 0) === 1);
  delete process.env.CLOUD_TS_CODEX_ACP;
});

test("a machine that is asleep still lists its harnesses and their pickers; a deleted one lists none", async () => {
  // The composer's model chip named the bridge ("Cloud V2") whenever no machine of the account was awake: the
  // list was the linked machines' only.
  process.env.CLOUD_TS_CODEX_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  const m = await app.control.createMachine({ size: "sm", name: "asleep" });
  await app.control.waitLink(m.id);
  await client.call("POST", "/v1/harnesses/codex/probe", { machineId: m.id });
  await until(async () => (await client.harnesses(m.id)).find((h) => h.id === "codex" && h.options));
  delete process.env.CLOUD_TS_CODEX_ACP;
  // The machine goes (as a paused VM's process does) and its link with it.
  const procs = (app.driver as unknown as { procs: Map<string, { kill(sig?: string): void; exited: Promise<number> }> }).procs;
  const proc = procs.get(app.control.providerId(m.id)!)!;
  proc.kill("SIGKILL");
  await proc.exited;
  await until(() => !app.control.isLinked(m.id));
  await app.control.pauseMachine(m.id);
  const asleep = (await client.harnesses(m.id)).find((h) => h.id === "codex")!;
  expect(asleep.available).toBe(true);
  expect(asleep.options!.models!.map((x) => x.id)).toEqual(["alpha", "beta", "haiku"]);
  await app.control.deleteMachine(m.id);
  expect(await client.harnesses(m.id)).toEqual([]);
});
