import { afterAll, expect, test } from "bun:test";
import { copyFileSync, mkdirSync, readFileSync, readdirSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { ChatEvent, StoredEvent } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import { AcpHost, AcpProcess } from "../apps/machine/src/agents/acp.ts";
import { UpdateMapper, questionFields, toAcpPrompt } from "../apps/machine/src/agents/map.ts";
import { applyWant, pick, stateFrom, toOptions } from "../apps/machine/src/agents/options.ts";
import { ACP_KINDS, type AcpKind, HARNESSES, harnessCommand } from "../apps/machine/src/agents/registry.ts";
import type { StartOpts } from "../apps/machine/src/agents/types.ts";
import { compact } from "../server/control/src/db.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The agent-hosting core against the fake ACP agent (test/fake-acp.ts), one AcpHost per test:
// the harness registry, pickers, every chat event the composer renders, resume, queue, steering.

const FAKE = resolve(import.meta.dir, "fake-acp.ts");
const hosts: AcpHost[] = [];
const dirs: string[] = [];
const newDir = () => dirs[dirs.push(tempDir("harness")) - 1]!;
afterAll(() => {
  for (const h of hosts) h.shutdown();
  for (const s of opened) s.close();
  removeDir(...dirs);
});
const opened: { close(): void }[] = [];

function makeHost(flags = "", extra: Record<string, string> = {}, dir = newDir(), kind: AcpKind = "claude") {
  const h = new AcpHost(kind, join(dir, "chats"), {
    ...process.env,
    BUN_OPTIONS: "",
    [HARNESSES[kind].envVar]: `bun ${FAKE}`,
    FAKE_ACP_FLAGS: flags,
    FAKE_ACP_STATE: join(dir, "state"),
    FAKE_ACP_LOG: join(dir, "log"),
    ...extra,
  });
  hosts.push(h);
  return Object.assign(h, { dir });
}

async function open(h: AcpHost, opts: Partial<StartOpts> = {}) {
  const evs: ChatEvent[] = [];
  const { session, warmHit } = await h.start({ sessionId: newId("s"), ...opts }, (e) => evs.push(e));
  opened.push(session);
  return { session, evs, warmHit };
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

const of = <K extends ChatEvent["t"]>(evs: ChatEvent[], t: K) => evs.filter((e): e is Extract<ChatEvent, { t: K }> => e.t === t);
const said = (evs: ChatEvent[]) =>
  of(evs, "text")
    .filter((e) => !e.parent)
    .map((e) => e.text)
    .join("");
/** Runs one prompt to its end and returns the events of that turn. */
async function turn(s: Awaited<ReturnType<typeof open>>, text: string, opts?: Parameters<typeof s.session.prompt>[1]) {
  const from = s.evs.length;
  await s.session.prompt(text, opts);
  return s.evs.slice(from);
}

// ---------- registry ----------

test("every harness is one registry entry, with its adapter command", () => {
  expect(ACP_KINDS).toEqual(expect.arrayContaining(["claude", "codex", "gemini", "opencode", "pi", "cursor"]));
  for (const k of ACP_KINDS) expect(HARNESSES[k].id).toBe(k);
  expect(harnessCommand(HARNESSES.gemini, {})).toEqual(["gemini", "--acp"]);
  expect(harnessCommand(HARNESSES.opencode, {})).toEqual(["opencode", "acp"]);
  // The pinned adapters resolve to this checkout's node_modules.
  expect(harnessCommand(HARNESSES.codex, {})[0]).toEndWith("node_modules/.bin/codex-acp");
  expect(harnessCommand(HARNESSES.claude, {})[0]).toEndWith("node_modules/.bin/claude-agent-acp");
  expect(harnessCommand(HARNESSES.codex, { CLOUD_TS_CODEX_ACP: "my-codex --flag" })).toEqual(["my-codex", "--flag"]);
});

test("a machine reports a harness that is not installed as unavailable, and a start of it fails with the reason", async () => {
  const h = new AcpHost("cursor", newDir(), { PATH: "/nonexistent" });
  expect(h.info()).toMatchObject({ id: "cursor", name: "Cursor", available: false, command: "cursor-agent acp" });
  await expect(h.start({ sessionId: "s1" }, () => {})).rejects.toThrow();
  expect(h.info().error).toBeTruthy();
});

// ---------- pickers ----------

test("a session reports its models, efforts and modes, and the host keeps them for the composer", async () => {
  const h = makeHost();
  const s = await open(h);
  const cfg = of(s.evs, "config").at(-1)!.options;
  expect(cfg.model).toBe("alpha");
  expect(cfg.models!.map((m) => m.id)).toEqual(["alpha", "beta", "haiku"]);
  expect(cfg.models![0]).toEqual({ id: "alpha", name: "Alpha", description: "The default model" });
  expect(cfg.effort).toBe("medium");
  expect(cfg.efforts!.map((m) => m.id)).toEqual(["low", "medium", "high"]);
  expect(cfg.mode).toBe("default");
  expect(cfg.permissionMode).toBe("default");
  expect(cfg.modes!.map((m) => m.id)).toEqual(["default", "acceptEdits", "plan", "bypassPermissions"]);
  expect(cfg.modeAliases).toEqual({ default: "default", acceptEdits: "acceptEdits", plan: "plan", bypassPermissions: "bypassPermissions" });
  // Every setting the harness has, including the ones with no picker of their own.
  expect(cfg.config!.map((c) => [c.id, c.category, c.current])).toEqual([
    ["model", "model", "alpha"],
    ["effort", "thought_level", "medium"],
    ["fast", "speed", "off"],
    ["mode", "mode", "default"],
  ]);
  await until(() => of(s.evs, "commands").length);
  expect(of(s.evs, "commands").at(-1)!.commands).toEqual([
    { name: "compact", description: "Summarize the conversation" },
    { name: "review", description: "Review changes", hint: "optional instructions" },
  ]);
  const info = h.info();
  expect(info).toMatchObject({ id: "claude", available: true, version: "1.2.3", auth: "authenticated" });
  expect(info.options).toEqual(cfg);
  expect(info.commands).toHaveLength(2);
  expect(info.caps).toEqual({ images: true, audio: false, embeddedContext: true, load: true, resume: false, steer: false });
});

test("a warm session takes the thread's model, effort and mode before its first prompt, and the refill is clean", async () => {
  const h = makeHost("", { FAKE_ACP_INIT_MS: "300" });
  h.fill(1);
  await until(() => h.ready === 1);
  const t0 = performance.now();
  const s = await open(h, { model: "beta", effort: "high", mode: "plan", config: { fast: "on" } });
  expect(s.warmHit).toBe(true);
  expect(performance.now() - t0).toBeLessThan(250); // no spawn, no initialize
  expect(said(await turn(s, "!config"))).toBe("model=beta effort=high mode=plan fast=on");
  expect(of(s.evs, "config").at(-1)!.options).toMatchObject({ model: "beta", effort: "high", mode: "plan", permissionMode: "plan" });
  // The pool's next session has the harness's defaults, whatever the last thread chose.
  await until(() => h.ready === 1);
  const next = await open(h);
  expect(next.warmHit).toBe(true);
  expect(said(await turn(next, "!config"))).toBe("model=alpha effort=medium mode=default fast=off");
  // What the host reports for the composer is the defaults too, not the last thread's choice.
  await until(() => h.ready === 1);
});

test("a machine's ~/chats holds its one chat's folder: a warm session's own folder goes when the chat names another, and no refill makes one", async () => {
  // The chat names its folder (a folder of the person's computer brought over, a repository): the warm session's
  // `chat_...` folder was never a chat's, and the refill after the start makes no folder either.
  const h = makeHost();
  const chats = join(h.dir, "chats");
  const listed = () => readdirSync(chats).sort();
  h.fill(1);
  await until(() => h.ready === 1);
  expect(listed()).toHaveLength(1);
  expect(listed()[0]).toStartWith("chat_");
  const own = join(chats, "folders", "s_1", "project");
  mkdirSync(own, { recursive: true });
  const s = await open(h, { cwd: own });
  expect(s.warmHit).toBe(true);
  expect(s.session.cwd).toBe(own);
  await until(() => h.ready === 1); // the refill: a process, no folder
  expect(listed()).toEqual(["folders"]);
  expect(said(await turn(s, "hello"))).toBe("hello");
  // A fork of that chat starts in the chat's folder on the warm process: still no second chat folder.
  const fork = await open(h, { cwd: own });
  expect(fork.warmHit).toBe(true);
  expect(said(await turn(fork, "again"))).toBe("again");
  await until(() => h.ready === 1);
  expect(listed()).toEqual(["folders"]);

  // A chat that names no folder takes the warm session's folder as its own, and that is the only one.
  const bare = makeHost();
  bare.fill(1);
  await until(() => bare.ready === 1);
  const warmFolder = readdirSync(join(bare.dir, "chats"));
  const t = await open(bare);
  expect(t.warmHit).toBe(true);
  expect(t.session.cwd).toBe(join(bare.dir, "chats", warmFolder[0]!));
  await until(() => bare.ready === 1);
  expect(readdirSync(join(bare.dir, "chats"))).toEqual(warmFolder);

  // Warm sessions replaced before any chat (the machine's identity arrived) leave no folder behind.
  const early = makeHost();
  early.fill(1);
  await until(() => early.ready === 1);
  early.shutdown();
  expect(readdirSync(join(early.dir, "chats"))).toEqual([]);
});

test("a full model id picks the harness's alias for it", async () => {
  const s = await open(makeHost(), { model: "claude-haiku-5-5" });
  expect(said(await turn(s, "!config"))).toStartWith("model=haiku ");
  expect(pick([{ id: "opus", name: "Opus 5.5" }, { id: "haiku", name: "Haiku 5.5" }], "Haiku 5.5")?.id).toBe("haiku");
  expect(pick([{ id: "a", name: "A" }], "zzz")).toBeUndefined();
});

test("a start never runs on a setting the thread did not ask for: an unknown model fails it, and the pool recovers", async () => {
  const h = makeHost();
  h.fill(1);
  await until(() => h.ready === 1);
  await expect(open(h, { model: "nope" })).rejects.toThrow(/could not set model nope/);
  await expect(open(h, { mode: "nope" })).rejects.toThrow(/could not set mode nope: not one of default, acceptEdits, plan, bypassPermissions/);
  await until(() => h.ready === 1);
  expect(said(await turn(await open(h), "hello"))).toBe("hello");
});

test("model, effort, mode and other settings change mid-thread; a refused change is reported and nothing else moves", async () => {
  const s = await open(makeHost());
  await s.session.configure!({ mode: "acceptEdits", config: { fast: "on" } });
  expect(of(s.evs, "config").at(-1)!.options).toMatchObject({ mode: "acceptEdits", permissionMode: "acceptEdits" });
  await s.session.configure!({ model: "beta", effort: "low" });
  expect(said(await turn(s, "!config"))).toBe("model=beta effort=low mode=acceptEdits fast=on");
  await s.session.configure!({ effort: "ludicrous" });
  expect(of(s.evs, "error").at(-1)!.message).toMatch(/could not set effort ludicrous: not one of low, medium, high/);
  expect(said(await turn(s, "!config"))).toBe("model=beta effort=low mode=acceptEdits fast=on");
  expect(s.session.resumeInfo!()).toMatchObject({ model: "beta", effort: "low", mode: "acceptEdits", config: { fast: "on" } });
});

test("a setting changes while a turn runs", async () => {
  const s = await open(makeHost());
  const running = s.session.prompt("!slow 12");
  await until(() => said(s.evs).includes("tick2"));
  await s.session.configure!({ mode: "bypassPermissions" });
  expect(of(s.evs, "config").at(-1)!.options.mode).toBe("bypassPermissions");
  expect(of(s.evs, "turn_end")).toHaveLength(0); // the turn is still going
  await running;
  expect(of(s.evs, "turn_end").map((e) => e.stop)).toEqual(["end_turn"]);
});

test("a mode the agent changes itself reaches the pickers", async () => {
  const s = await open(makeHost());
  await turn(s, "!mode plan");
  expect(of(s.evs, "config").at(-1)!.options).toMatchObject({ mode: "plan", permissionMode: "plan" });
});

test("an adapter with modes and model[effort] ids (no config options) gets the same three pickers", async () => {
  const h = makeHost("legacy");
  const s = await open(h, { model: "beta", effort: "low", mode: "plan" });
  const cfg = of(s.evs, "config").at(-1)!.options;
  expect(cfg.models!.map((m) => m.id)).toEqual(["alpha", "beta", "haiku"]);
  expect(cfg.models![1]!.name).toBe("Beta");
  expect(cfg.efforts!.map((m) => m.id)).toEqual(["low", "medium", "high"]);
  expect(cfg).toMatchObject({ model: "beta", effort: "low", mode: "plan" });
  expect(cfg.config).toBeUndefined();
  expect(said(await turn(s, "!config"))).toBe("model=beta effort=low mode=plan fast=off");
  await s.session.configure!({ effort: "high", mode: "default" });
  expect(said(await turn(s, "!config"))).toBe("model=beta effort=high mode=default fast=off");
});

test("composer modes map to a harness's own ids, and Codex plans through its collaboration setting", () => {
  // What codex-acp 2.12 answers session/new with (trimmed).
  const st = {
    modes: { currentModeId: "agent", availableModes: [{ id: "read-only", name: "Read-only" }, { id: "workspace-write", name: "Workspace access" }, { id: "agent", name: "Auto review" }, { id: "agent-full-access", name: "Full access" }] },
    configOptions: [
      { id: "model", category: "model", type: "select", currentValue: "gpt-6.2-sol", options: [{ value: "gpt-6.2-sol", name: "6.2 Sol" }] },
      { id: "reasoning_effort", category: "thought_level", type: "select", currentValue: "high", options: [{ value: "low", name: "Low" }, { value: "high", name: "High" }] },
      { id: "mode", category: "mode", type: "select", currentValue: "agent", options: [{ value: "read-only", name: "Read-only" }, { value: "workspace-write", name: "Workspace access" }, { value: "agent", name: "Auto review" }, { value: "agent-full-access", name: "Full access" }] },
      { id: "collaboration_mode", category: "collaboration_mode", type: "select", currentValue: "default", options: [{ value: "default", name: "Default" }, { value: "plan", name: "Plan" }] },
    ],
  };
  const o = toOptions(st, HARNESSES.codex);
  expect(o).toMatchObject({ model: "gpt-6.2-sol", effort: "high", mode: "agent", permissionMode: "default" });
  expect(o.modeAliases).toEqual({ default: "agent", acceptEdits: "workspace-write", plan: "collaboration_mode=plan", bypassPermissions: "agent-full-access" });
  st.configOptions[3]!.currentValue = "plan";
  expect(toOptions(st, HARNESSES.codex).permissionMode).toBe("plan");
  // OpenCode: build / plan.
  const oc = toOptions({ configOptions: [{ id: "mode", category: "mode", type: "select", currentValue: "build", options: [{ value: "build", name: "build" }, { value: "plan", name: "plan" }] }] }, HARNESSES.opencode);
  expect(oc.modeAliases).toEqual({ default: "build", plan: "plan" });
  expect(oc.permissionMode).toBe("default");
});

test("an effort sent with a model that has no effort levels is not applied, and the chat's settings do not fail", async () => {
  // Claude Code with one of a plan's included models: choosing it takes the effort setting away, and the composer
  // sends an effort with every start. That ended the chat "could not set effort medium: this harness has no effort
  // picker".
  const model = { id: "model", category: "model", type: "select", currentValue: "default", options: [{ value: "default", name: "Default" }, { value: "particle-ai/particle-1", name: "Particle-1" }] };
  const effort = { id: "effort", category: "thought_level", type: "select", currentValue: "medium", options: [{ value: "low", name: "Low" }, { value: "medium", name: "Medium" }] };
  const session = () => {
    const sent: Array<{ configId: string; value: unknown }> = [];
    const st = { configOptions: [structuredClone(model), structuredClone(effort)] as never[] };
    const set = {
      sessionId: "s1",
      request: async <T,>(_method: string, params: Record<string, unknown>) => {
        sent.push({ configId: String(params.configId), value: params.value });
        // The adapter answers the options that remain: no effort for the included model.
        const chosen = { ...structuredClone(model), currentValue: params.configId === "model" ? params.value : "default" };
        return { configOptions: params.configId === "model" && params.value !== "default" ? [chosen] : [chosen, structuredClone(effort)] } as T;
      },
    };
    return { st, set, sent };
  };
  const a = session();
  expect(await applyWant(a.set as never, a.st as never, HARNESSES.claude, { model: "particle-ai/particle-1", effort: "medium" })).toEqual([]);
  expect(a.sent).toEqual([{ configId: "model", value: "particle-ai/particle-1" }]);
  // A model that keeps its efforts: the effort is set, and one it does not offer is still refused.
  const b = session();
  expect(await applyWant(b.set as never, b.st as never, HARNESSES.claude, { model: "default", effort: "low" })).toEqual([]);
  expect(b.sent.map((x) => x.configId)).toEqual(["model", "effort"]);
  const c = session();
  expect(await applyWant(c.set as never, c.st as never, HARNESSES.claude, { model: "default", effort: "max" })).toEqual(["Claude Code: could not set effort max: not one of low, medium"]);
  // The effort sent after the start, on its own (as the control plane sends it): the same.
  const e = session();
  expect(await applyWant(e.set as never, e.st as never, HARNESSES.claude, { model: "particle-ai/particle-1" })).toEqual([]);
  expect(await applyWant(e.set as never, e.st as never, HARNESSES.claude, { effort: "medium" })).toEqual([]);
  expect(e.sent).toEqual([{ configId: "model", value: "particle-ai/particle-1" }]);
  // A harness whose efforts go with the model (a session that never had them, as a resumed one): still no error.
  const d = { st: { configOptions: [structuredClone(model)] as never[] }, set: a.set };
  expect(await applyWant(d.set as never, d.st as never, HARNESSES.claude, { effort: "medium" })).toEqual([]);
  // Any other harness that never had efforts still says so when one is asked for.
  const plain = { ...HARNESSES.claude, effortsByModel: undefined } as never;
  const f = { st: { configOptions: [structuredClone(model)] as never[] }, set: a.set };
  expect(await applyWant(f.set as never, f.st as never, plain, { effort: "medium" })).toEqual(["Claude Code: could not set effort medium: this harness has no effort picker"]);
});

// ---------- what the composer renders ----------

test("a turn's thinking, plan, tool calls with diff and terminal output, subagent, usage and info all arrive; nothing is dropped", async () => {
  const s = await open(makeHost());
  const evs = await turn(s, "!rich");
  expect(of(evs, "turn_start")).toHaveLength(1);
  expect(of(evs, "thinking")).toEqual([{ t: "thinking", text: "thinking hard", messageId: "m1" }]);
  expect(of(evs, "plan").map((p) => p.entries.map((e) => e.status))).toEqual([
    ["in_progress", "pending"],
    ["completed", "completed"],
  ]);
  expect(of(evs, "plan")[0]!.entries[0]).toEqual({ content: "Write the file", status: "in_progress", priority: "high" });

  // Each tool event is the call's full state; the last one has everything.
  const edit = of(evs, "tool").filter((e) => e.id === "e1");
  expect(edit.map((e) => e.status)).toEqual(["pending", "pending", "pending", "done"]); // an update without a status keeps it
  expect(edit.at(-1)).toMatchObject({
    title: "Edit note.txt",
    kind: "edit",
    name: "Edit",
    status: "done",
    content: [{ type: "diff", path: "/w/note.txt", oldText: "one", newText: "two" }],
    locations: [{ path: "/w/note.txt", line: 1 }],
    input: { file_path: "/w/note.txt", old_string: "one", new_string: "two" },
    output: "updated",
    // What the event has no field for stays in raw.
    raw: { _meta: { claudeCode: { toolResponse: { structuredPatch: [{ lines: ["-one", "+two"] }] } } } },
  });

  const bash = of(evs, "tool").filter((e) => e.id === "b1");
  expect(bash.at(-1)).toMatchObject({ title: "echo hi", kind: "execute", name: "Bash", status: "done", content: [{ type: "terminal", terminalId: "b1" }], exit: { code: 0, signal: null }, input: { command: "echo hi" } });
  expect(of(evs, "tool_output")).toEqual([
    { t: "tool_output", id: "b1", terminalId: "b1", data: "hi\n" },
    { t: "tool_output", id: "b1", terminalId: "b1", data: "there\n" },
  ]);
  expect(bash).toHaveLength(3); // output-only updates send only the delta

  // Subagent activity names the call it runs under.
  expect(of(evs, "text").find((e) => e.parent)).toEqual({ t: "text", text: "sub says hi", parent: "task1" });
  expect(of(evs, "tool").find((e) => e.id === "sub-read")).toMatchObject({ parent: "task1", name: "Read", status: "done", content: [{ type: "text", text: "file body" }] });
  expect(of(evs, "tool").filter((e) => e.id === "task1").at(-1)).toMatchObject({ title: "Explore the repo", status: "done", name: "Task" });

  expect(of(evs, "info")).toEqual([{ t: "info", title: "A rich turn", raw: { updatedAt: "2026-12-01T00:00:00Z" } }]);
  expect(of(evs, "usage")).toEqual([
    { t: "usage", usage: { used: 1200, size: 200000, cost: { amount: 0.01, currency: "USD" }, model: "alpha-1" } },
    { t: "usage", usage: { turn: { input: 10, output: 20, cachedRead: 5, total: 35 } }, raw: { _meta: { quota: { n: 1 } } } },
  ]);
  // No mapping: kept whole.
  expect(of(evs, "raw")).toEqual([
    { t: "raw", kind: "weird_update", data: { sessionUpdate: "weird_update", payload: { a: 1 } } },
    { t: "raw", kind: "_fake/notice", data: { sessionId: expect.any(String), note: "kept" } },
  ]);
  expect(said(evs)).toBe("rich done");
  expect(evs.at(-2)).toEqual({ t: "turn_end", id: of(evs, "turn_start")[0]!.id, stop: "end_turn" });
  expect(evs.at(-1)).toEqual({ t: "status", status: "idle" });
});

test("a tool update without a status keeps the status it had (regression: it fell back to pending)", () => {
  const m = new UpdateMapper();
  m.map({ sessionUpdate: "tool_call", toolCallId: "x", title: "Run", status: "in_progress" });
  expect(m.map({ sessionUpdate: "tool_call_update", toolCallId: "x", rawInput: { a: 1 } })).toEqual([{ t: "tool", id: "x", title: "Run", status: "running", input: { a: 1 } }]);
  // A non-text message block has no field: it is kept in raw.
  const img = { type: "image", mimeType: "image/png", data: "AAAA" };
  expect(m.map({ sessionUpdate: "agent_message_chunk", content: img })).toEqual([{ t: "text", text: "", raw: { content: img } }]);
});

test("a permission card carries the tool call's details, and its answer or cancel is recorded", async () => {
  const s = await open(makeHost());
  const first = s.session.prompt("!perm");
  const card = await until(() => of(s.evs, "permission")[0]);
  expect(card).toMatchObject({
    title: "Write secret.txt",
    toolCallId: "perm1",
    options: [
      { id: "allow", label: "Allow", kind: "allow_once" },
      { id: "always", label: "Always allow", kind: "allow_always" },
      { id: "reject", label: "Reject", kind: "reject_once" },
    ],
    tool: { kind: "edit", input: { file_path: "secret.txt" }, locations: [{ path: "secret.txt" }], content: [{ type: "diff", path: "secret.txt", oldText: null, newText: "s3" }] },
  });
  s.session.answerPermission(card.id, "always");
  await first;
  expect(said(s.evs)).toBe("perm:always");
  expect(of(s.evs, "resolved")).toEqual([{ t: "resolved", id: card.id, kind: "permission", outcome: "always" }]);

  const from = s.evs.length;
  const second = s.session.prompt("!perm");
  const card2 = await until(() => of(s.evs.slice(from), "permission")[0]);
  s.session.cancel();
  await second;
  expect(said(s.evs.slice(from))).toBe("perm:cancelled");
  expect(of(s.evs.slice(from), "resolved")).toEqual([{ t: "resolved", id: card2.id, kind: "permission", outcome: "cancelled" }]);
});

test("an ask-user question arrives as fields to fill in, and the answer goes back to the agent", async () => {
  const s = await open(makeHost());
  const running = s.session.prompt("!ask");
  const q = await until(() => of(s.evs, "question")[0]);
  expect(q).toMatchObject({ message: "Which database?", toolCallId: "ask1" });
  expect(q.fields).toEqual([
    { key: "question_0", kind: "select", title: "Database", options: [{ value: "Postgres", label: "Postgres", description: "Relational" }, { value: "SQLite", label: "SQLite" }] },
    { key: "question_0_custom", kind: "text", title: "Other" },
    { key: "question_1", kind: "multiselect", title: "Extras", description: "Pick any", options: [{ value: "Cache", label: "Cache" }, { value: "Queue", label: "Queue" }] },
  ]);
  s.session.answerQuestion!(q.id, "accept", { question_0: "SQLite", question_1: ["Cache"] });
  await running;
  expect(said(s.evs)).toBe('ask:accept:{"question_0":"SQLite","question_1":["Cache"]}');
  expect(of(s.evs, "resolved")).toEqual([{ t: "resolved", id: q.id, kind: "question", outcome: "accept", content: { question_0: "SQLite", question_1: ["Cache"] } }]);
  // Declining answers without content.
  const from = s.evs.length;
  const again = s.session.prompt("!ask");
  const q2 = await until(() => of(s.evs.slice(from), "question")[0]);
  s.session.answerQuestion!(q2.id, "decline");
  await again;
  expect(said(s.evs.slice(from))).toBe("ask:decline:null");
  expect(questionFields({ properties: { ok: { type: "boolean" }, n: { type: "integer" }, c: { type: "string", enum: ["a", "b"] } }, required: ["ok"] })).toEqual([
    { key: "ok", kind: "boolean", required: true },
    { key: "n", kind: "number" },
    { key: "c", kind: "select", options: [{ value: "a", label: "a" }, { value: "b", label: "b" }] },
  ]);
});

test("images and files in a prompt reach the agent as ACP blocks; a harness without images says so", async () => {
  const content = [
    { type: "text" as const, text: "!parts" },
    { type: "image" as const, mimeType: "image/png", data: "iVBORw0KGgo=" },
    { type: "file" as const, name: "notes.md", mimeType: "text/markdown", text: "# hi" },
    { type: "file" as const, name: "big.bin", uri: "file:///tmp/big.bin" },
  ];
  const s = await open(makeHost());
  expect(said(await turn(s, "!parts", { content }))).toBe("images=1 resources=1 links=1");
  const no = await open(makeHost("noimage"));
  const evs = await turn(no, "!parts", { content });
  expect(said(evs)).toBe("images=0 resources=1 links=1");
  expect(of(evs, "error")[0]!.message).toMatch(/does not take an image/);
  expect(toAcpPrompt("hi", undefined, {}).blocks).toEqual([{ type: "text", text: "hi" }]);
  // Without embedded context a text file is inlined.
  expect(toAcpPrompt("", [{ type: "file", name: "a.txt", text: "body" }], {}).blocks).toEqual([{ type: "text", text: '<file name="a.txt">\nbody\n</file>' }]);
});

test("an adapter's error reaches the chat with its readable reason", async () => {
  const s = await open(makeHost());
  const evs = await turn(s, "!fail");
  expect(of(evs, "error")).toEqual([{ t: "error", message: "usage limit reached" }]);
  expect(of(evs, "turn_end")).toEqual([{ t: "turn_end", id: of(evs, "turn_start")[0]!.id, stop: "error" }]);
});

// ---------- cancel, queue, steering ----------

test("cancel stops the running turn", async () => {
  const s = await open(makeHost());
  const running = s.session.prompt("!slow 400");
  await until(() => said(s.evs).includes("tick1"));
  s.session.cancel();
  await running;
  expect(of(s.evs, "turn_end")).toEqual([{ t: "turn_end", id: of(s.evs, "turn_start")[0]!.id, stop: "cancelled" }]);
  expect(said(s.evs)).not.toContain("tick399");
});

test("prompts sent during a turn queue behind it, run in order, and can be dropped", async () => {
  const s = await open(makeHost());
  const running = s.session.prompt("!slow 6", { promptId: "p1" });
  await until(() => said(s.evs).includes("tick1"));
  void s.session.prompt("second", { promptId: "p2" });
  void s.session.prompt("third", { promptId: "p3" });
  void s.session.prompt("fourth", { promptId: "p4" });
  expect(of(s.evs, "queue").at(-1)!.items).toEqual([{ id: "p2", text: "second" }, { id: "p3", text: "third" }, { id: "p4", text: "fourth" }]);
  s.session.unqueue!("p3");
  expect(of(s.evs, "queue").at(-1)!.items.map((i) => i.id)).toEqual(["p2", "p4"]);
  await running;
  expect(of(s.evs, "turn_start").map((e) => e.id)).toEqual(["p1", "p2", "p4"]);
  expect(of(s.evs, "turn_end").map((e) => e.id)).toEqual(["p1", "p2", "p4"]);
  expect(of(s.evs, "turn_end").map((e) => e.stop)).toEqual(["end_turn", "end_turn", "end_turn"]);
  expect(of(s.evs, "error")).toEqual([]); // the agent never saw two turns at once
  expect(said(s.evs)).toEndWith("secondfourth");
  expect(of(s.evs, "queue").at(-1)!.items).toEqual([]);
  // One busy stretch: working once, idle once.
  expect(of(s.evs, "status").map((e) => e.status)).toEqual(["working", "idle"]);
  // Cancel drops the queue with the turn.
  const from = s.evs.length;
  const again = s.session.prompt("!slow 400");
  void s.session.prompt("never");
  await until(() => said(s.evs.slice(from)).includes("tick1"));
  s.session.cancel();
  await again;
  expect(said(s.evs)).not.toContain("never");
  expect(of(s.evs.slice(from), "turn_end")).toEqual([{ t: "turn_end", id: of(s.evs.slice(from), "turn_start")[0]!.id, stop: "cancelled" }]);
});

test("a cancel that arrives before the prompt reached the agent still stops that turn", async () => {
  const s = await open(makeHost());
  const running = s.session.prompt("!slow 400");
  s.session.cancel(); // same tick: the prompt request has not been written yet
  await running;
  expect(of(s.evs, "turn_end")).toEqual([{ t: "turn_end", id: of(s.evs, "turn_start")[0]!.id, stop: "cancelled" }]);
  expect(said(s.evs)).toBe("");
  expect(said(await turn(s, "still works"))).toBe("still works");
});

test("steering goes into the running turn when the adapter has the steering extension", async () => {
  const s = await open(makeHost("steer"));
  const running = s.session.prompt("!slow 10");
  await until(() => said(s.evs).includes("tick1"));
  await s.session.prompt("go left", { steer: true });
  await running;
  expect(said(s.evs)).toContain("steered:go left");
  expect(of(s.evs, "turn_end").map((e) => e.stop)).toEqual(["end_turn"]); // one turn
});

test("steering an adapter without the extension interrupts the turn and runs the prompt next, ahead of the queue", async () => {
  const s = await open(makeHost());
  const running = s.session.prompt("!slow 400", { promptId: "p1" });
  await until(() => said(s.evs).includes("tick1"));
  void s.session.prompt("queued", { promptId: "p2" });
  void s.session.prompt("go left", { promptId: "p3", steer: true });
  await running;
  expect(of(s.evs, "turn_start").map((e) => e.id)).toEqual(["p1", "p3", "p2"]);
  expect(of(s.evs, "turn_end").map((e) => e.stop)).toEqual(["cancelled", "end_turn", "end_turn"]);
  expect(said(s.evs)).toEndWith("go leftqueued");
});

// ---------- resume ----------

test("after the agent process crashes, the next prompt loads the session again with its settings; the replay is not shown twice", async () => {
  const h = makeHost();
  const s = await open(h, { model: "beta", mode: "plan" });
  await turn(s, "remember this");
  const crash = await turn(s, "!crash");
  expect(of(crash, "error")).toEqual([{ t: "error", message: "agent process exited" }]);
  expect(of(crash, "turn_end")).toEqual([{ t: "turn_end", id: of(crash, "turn_start")[0]!.id, stop: "error" }]);
  const evs = await turn(s, "!history");
  expect(of(evs, "resumed")).toEqual([{ t: "resumed", how: "load", reason: "the agent process exited" }]);
  expect(said(evs)).toBe("history=2"); // the agent still has the earlier prompts
  expect(evs.some((e) => e.t === "text" && e.text.startsWith("replayed:"))).toBe(false);
  expect(of(evs, "raw")).toEqual([]);
  // A new process starts from the harness's defaults: the thread's choice is applied again.
  expect(said(await turn(s, "!config"))).toBe("model=beta effort=medium mode=plan fast=off");
  expect(of(evs, "config").at(-1)!.options).toMatchObject({ model: "beta", mode: "plan" });
});

for (const kind of ["claude", "codex", "gemini"] as const) {
  test(`${kind}: releasing a chat during adapter restart leaves only the destination to run the next prompt`, async () => {
    const source = makeHost(kind === "codex" ? "resume" : "", {}, newDir(), kind);
    const s = await open(source);
    await turn(s, "first");
    const id = s.session.agentSessionId!;
    await turn(s, "!crash");

    // Move only the fake transcript to a second host. Release the source exactly when
    // its real replacement process has answered initialize, before the session gets it.
    const dest = makeHost("", {}, newDir(), kind);
    mkdirSync(join(dest.dir, "state"));
    const transcript = (dir: string) => join(dir, "state", id + ".json");
    copyFileSync(transcript(source.dir), transcript(dest.dir));
    const stopped = Promise.withResolvers<void>();
    const spawn = source.spawnInitialized.bind(source);
    source.spawnInitialized = async (...args) => {
      const replacement = await spawn(...args);
      void replacement.proc.exited.then(() => stopped.resolve());
      s.session.close();
      return replacement;
    };
    const stale = await turn(s, "continue");
    const moved = await open(dest, { load: { agentSessionId: id, skipUserTurns: 2 } });
    expect(of(moved.evs, "user")).toEqual([]);
    expect(said(await turn(moved, "continue"))).toBe("continue");
    const prompts = (dir: string) => JSON.parse(readFileSync(transcript(dir), "utf8")).prompts;
    expect(prompts(dest.dir)).toEqual(["first", "!crash", "continue"]);
    expect(prompts(source.dir)).toEqual(["first", "!crash"]);
    expect(of(stale, "resumed")).toEqual([]);
    expect(of(stale, "turn_start")).toEqual([]);
    expect(of(stale, "turn_end")).toMatchObject([{ stop: "error" }]);
    await stopped.promise;
    expect(readFileSync(join(source.dir, "log"), "utf8").split("initialize\n").slice(2)).toEqual([""]);
  });
}

test("releasing a chat stops a replacement that is still waiting for initialize", async () => {
  const gate = join(newDir(), "hold");
  const h = makeHost("", { FAKE_ACP_HOLD_INIT: gate });
  const s = await open(h);
  await turn(s, "!crash");
  writeFileSync(gate, "");
  const pending = turn(s, "stale");
  try {
    await until(() => readFileSync(join(h.dir, "log"), "utf8").split("initialize\n").length === 3);
    s.session.close();
    expect(of(await pending, "turn_end")).toMatchObject([{ stop: "error" }]);
  } finally {
    unlinkSync(gate);
  }
});

test("release cancels the turn and reaps only the restarting adapter even if it ignores SIGTERM", async () => {
  const gate = join(newDir(), "hold");
  const h = makeHost("ignoreterm", { FAKE_ACP_HOLD_INIT: gate });
  const sibling = await open(h);
  const s = await open(h);
  await turn(s, "!crash");
  const log = () => readFileSync(join(h.dir, "log"), "utf8");
  const before = log().length;
  // Observe the real child through the load reporter, without waiting for initialize to return.
  const started = Promise.withResolvers<AcpProcess>();
  const spawn = h.spawnInitialized.bind(h);
  h.spawnInitialized = (cwd, env, _, signal) => spawn(cwd, env, {
    step(_, program) { if (program instanceof AcpProcess) started.resolve(program); },
    end() {},
  }, signal);
  writeFileSync(gate, "");
  let settled: ChatEvent[] | undefined;
  void turn(s, "stale").then((events) => { settled = events; });
  const adapter = await started.promise;
  h.spawnInitialized = spawn;
  try {
    await until(() => log().slice(before).endsWith("initialize\n"));
    s.session.close();
    await until(() => log().slice(before).includes("SIGTERM\n"));
    const stale = await until(() => settled, 6500);
    expect(of(stale, "error")).toEqual([{ t: "error", message: "session closed" }]);
    expect(of(stale, "turn_end")).toMatchObject([{ stop: "error" }]);
    expect(of(stale, "turn_start")).toEqual([]);
    expect(of(stale, "resumed")).toEqual([]);
    expect(adapter.exited).toBe(false); // cancellation did not wait for the grace period
    await adapter.proc.exited;
    expect(adapter.proc.signalCode).toBe("SIGKILL");
    expect(log().slice(before).split("initialize\n").slice(1)).toEqual(["SIGTERM\n"]);
    const live = await turn(sibling, "still here");
    expect(of(live, "resumed")).toEqual([]);
    expect(said(live)).toBe("still here");
  } finally {
    if (!adapter.exited) adapter.proc.kill("SIGKILL");
    await adapter.proc.exited;
    unlinkSync(gate);
  }
}, 10_000);

test("session/resume is used when the adapter has it; without load or resume the thread says its context is gone", async () => {
  const r = await open(makeHost("resume"));
  await turn(r, "one");
  await turn(r, "!crash");
  const evs = await turn(r, "!history");
  expect(of(evs, "resumed")[0]).toMatchObject({ how: "resume" });
  expect(said(evs)).toBe("history=2");
  expect(readFileSync(join((hosts.at(-1) as unknown as { dir: string }).dir, "log"), "utf8")).not.toContain("session/load");

  const n = await open(makeHost("noload"));
  await turn(n, "one");
  await turn(n, "!crash");
  const lost = await turn(n, "!history");
  expect(of(lost, "resumed")[0]).toMatchObject({ how: "new" });
  expect(said(lost)).toBe("history=0");
});

test("Gemini cannot replace a saved chat with a new one in another profile", async () => {
  const a = makeHost("", {}, newDir(), "gemini");
  const original = await open(a);
  await turn(original, "only in the first profile");
  const resume = original.session.resumeInfo!()!;
  original.session.close();

  // Same project, separate CLI stores. The other profile even has its own chat in this folder.
  const b = makeHost("", {}, newDir(), "gemini");
  const other = await open(b, { cwd: resume.cwd });
  await turn(other, "unrelated");
  const separate = other.session.resumeInfo!()!;
  other.session.close();
  const before = readFileSync(join(b.dir, "log"), "utf8");
  await expect(open(b, { resume })).rejects.toThrow("Gemini CLI");
  const methods = readFileSync(join(b.dir, "log"), "utf8").slice(before.length);
  expect(methods).toContain("session/load");
  expect(methods).not.toContain("session/new");
  expect(methods).not.toContain("session/prompt");
  expect(said(await turn(await open(b, { resume: separate }), "!history"))).toBe("history=1");

  const back = await open(makeHost("", {}, a.dir, "gemini"), { resume });
  expect(back.session.resumeInfo!()).toEqual(resume);
  expect(of(back.evs, "resumed")).toMatchObject([{ how: "load" }]);
  expect(of(back.evs, "user")).toHaveLength(0);
  expect(said(back.evs)).toBe("");
  expect(said(await turn(back, "!history"))).toBe("history=1");
});

test("Gemini keeps the original session after a failed reload and sends only the next explicit prompt", async () => {
  const h = makeHost("", {}, newDir(), "gemini");
  const s = await open(h);
  await turn(s, "before the crash");
  const resume = s.session.resumeInfo!()!;
  await turn(s, "!crash");
  const path = join(h.dir, "state", `${resume.acpSessionId}.json`);
  renameSync(path, path + ".away");
  const failed = await turn(s, "do not send", { promptId: "blocked" });
  expect(of(failed, "turn_end")).toEqual([{ t: "turn_end", id: "blocked", stop: "error" }]);
  expect(of(failed, "error")[0]?.message).toContain("Gemini CLI");
  expect(of(failed, "resumed")).toHaveLength(0);
  expect(s.session.resumeInfo!()).toEqual(resume);

  renameSync(path + ".away", path);
  expect(said(await turn(s, "!history"))).toBe("history=2");
  expect(s.session.resumeInfo!()).toEqual(resume);
  expect(JSON.parse(readFileSync(path, "utf8")).prompts).toEqual(["before the crash", "!crash", "!history"]);
  const methods = readFileSync(join(h.dir, "log"), "utf8").split("\n");
  expect(methods.filter((m) => m === "session/new")).toHaveLength(1);
  expect(methods.filter((m) => m === "session/prompt")).toHaveLength(3);
});

test("Gemini refuses a restart without load support or a valid session reply", async () => {
  const h = makeHost("", {}, newDir(), "gemini");
  const s = await open(h);
  const resume = s.session.resumeInfo!()!;
  s.session.close();
  for (const flags of ["wrongid", "resume,wrongid", "noload", "emptyreply"]) {
    await expect(open(makeHost(flags, {}, h.dir, "gemini"), { resume })).rejects.toThrow("Gemini CLI");
  }
});

for (const kind of ["antigravity", "gemini"] as const) {
  test(`${kind} requires the original harness, profile and project before continuing a saved session`, async () => {
    // Fake ACP owns access to a pre-existing store. No provider login or checkpoint is transferred.
    const store = newDir();
    const env = { FAKE_ACP_STATE: store, FAKE_ACP_PROFILE: "owner" };
    const source = makeHost("", env, newDir(), kind);
    const first = await open(source);
    await turn(first, "known first turn");
    const resume = first.session.resumeInfo!()!;
    expect(resume.agent).toBe(kind);
    first.session.close();

    const other = kind === "gemini" ? "antigravity" : "gemini";
    const wrong = makeHost("", env, newDir(), other);
    await expect(open(wrong, { resume })).rejects.toThrow("harness");
    expect(readdirSync(wrong.dir)).not.toContain("log");

    for (const fault of ["profile", "project", "signedout", "noload", "interruptload"]) {
      const target = makeHost(fault, { ...env, FAKE_ACP_PROFILE: fault === "profile" ? "someone-else" : "owner" }, newDir(), kind);
      const cwd = fault === "project" ? newDir() : resume.cwd;
      await expect(open(target, { resume: { ...resume, cwd } })).rejects.toThrow(HARNESSES[kind].name);
      const log = readFileSync(join(target.dir, "log"), "utf8");
      expect(log.includes("session/load")).toBe(fault !== "noload");
      expect(log).not.toContain("session/new");
      expect(log).not.toContain("session/prompt");
    }

    const target = makeHost("", env, newDir(), kind);
    const next = await open(target, { resume });
    expect(next.session.resumeInfo!()).toEqual(resume);
    await first.session.prompt("stale sender");
    expect(said(await turn(next, "!previous"))).toBe("known first turn");
    expect(JSON.parse(readFileSync(join(store, `${resume.acpSessionId}.json`), "utf8")).prompts).toEqual(["known first turn", "!previous"]);
    for (const h of [source, target]) expect(readFileSync(join(h.dir, "log"), "utf8").match(/session\/prompt/g)).toHaveLength(1);
  });
}

test("a machine that restarted loads a thread's session from what the first one recorded", async () => {
  const a = makeHost();
  const s = await open(a, { effort: "high" });
  await turn(s, "before the restart");
  const info = s.session.resumeInfo!()!;
  expect(info).toMatchObject({ agent: "claude", effort: "high", cwd: s.session.cwd });
  s.session.close();
  // A new machine process: a new host over the same disk, with one warm instance.
  const b = makeHost("", {}, a.dir);
  b.fill(1);
  await until(() => b.ready === 1);
  const evs: ChatEvent[] = [];
  const { session, warmHit } = await b.start({ sessionId: "s-again", effort: info.effort, resume: info }, (e) => evs.push(e));
  opened.push(session);
  expect(warmHit).toBe(true); // loaded on the warm process: no spawn
  expect(of(evs, "resumed")).toEqual([{ t: "resumed", how: "load", reason: "the machine restarted" }]);
  expect(session.cwd).toBe(s.session.cwd);
  const from = evs.length;
  await session.prompt("!history");
  expect(said(evs.slice(from))).toBe("history=1");
  await session.prompt("!config");
  expect(said(evs.slice(from))).toContain("effort=high");
});

// ---------- warm pool ----------

test("what a warm session learned while it waited (its commands, a mode change) reaches the thread that takes it (regression)", async () => {
  const h = makeHost("", { FAKE_ACP_COMMANDS_MS: "60" });
  h.fill(1);
  await until(() => h.ready === 1);
  expect(h.info().commands).toBeUndefined(); // warm, and the adapter has not sent them yet
  await until(() => h.info().commands);
  const s = await open(h);
  expect(of(s.evs, "commands")).toEqual([{ t: "commands", commands: h.info().commands! }]);
});

test("a start in its own folder reuses the warm process: a new session there, no spawn or initialize", async () => {
  const h = makeHost("", { FAKE_ACP_INIT_MS: "300" });
  h.fill(1);
  await until(() => h.ready === 1);
  const cwd = join(h.dir, "repo");
  const t0 = performance.now();
  const s = await open(h, { cwd, model: "beta" });
  expect(performance.now() - t0).toBeLessThan(250);
  expect(s.warmHit).toBe(true);
  expect(s.session.cwd).toBe(cwd);
  expect(said(await turn(s, "!config"))).toStartWith("model=beta ");
  const log = readFileSync(join(h.dir, "log"), "utf8").split("\n");
  expect(log.filter((l) => l === "initialize").length).toBeLessThanOrEqual(2); // the warm one and its refill
  expect(log).toContain("session/close"); // the unused warm session is freed
});

test("a start with its own env runs on the warm process where the adapter takes a session's env; elsewhere it gets its own process", async () => {
  // Claude's adapter takes it at session/new (`_meta.claudeCode.options.env`): no spawn, no initialize.
  const h = makeHost("", { FAKE_ACP_INIT_MS: "300" });
  h.fill(1);
  await until(() => h.ready === 1);
  const t0 = performance.now();
  const s = await open(h, { env: { ROUTE_TOKEN: "t", ROUTE_URL: "u" } });
  expect(performance.now() - t0).toBeLessThan(250);
  expect(s.warmHit).toBe(true);
  expect(said(await turn(s, "hi"))).toBe("hi");
  const log = readFileSync(join(h.dir, "log"), "utf8").split("\n");
  expect(log.filter((l) => l.startsWith("session-env ")).map((l) => l.split(" ")[2])).toEqual(["ROUTE_TOKEN,ROUTE_URL"]);
  expect(log).toContain("session/close"); // the warm session it replaced is freed

  // An adapter with no such field (env is fixed when it is spawned): its own process, the warm one stays.
  const dir = newDir();
  const codex = new AcpHost("codex", join(dir, "chats"), { ...process.env, BUN_OPTIONS: "", CLOUD_TS_CODEX_ACP: `bun ${FAKE}`, FAKE_ACP_STATE: join(dir, "state"), FAKE_ACP_LOG: join(dir, "log") });
  hosts.push(codex);
  codex.fill(1);
  await until(() => codex.ready === 1);
  const own = await open(codex, { env: { FAKE_ACP_FLAGS: "steer" } });
  expect(own.warmHit).toBe(false);
  expect(codex.ready).toBe(1);
  expect(said(await turn(own, "hi"))).toBe("hi");
  expect(readFileSync(join(dir, "log"), "utf8")).not.toContain("session-env ");
});

test("a start whose env the machine already runs with takes the warm session as it is: no new session", async () => {
  // A machine passes its machine env with every start; the agent was launched with that same env.
  const h = makeHost("", { ROUTE_TOKEN: "t" });
  h.fill(1);
  await until(() => h.ready === 1);
  const s = await open(h, { env: { ROUTE_TOKEN: "t" } });
  expect(s.warmHit).toBe(true);
  expect(said(await turn(s, "hi"))).toBe("hi");
  let log = readFileSync(join(h.dir, "log"), "utf8").split("\n");
  expect(log.filter((l) => l === "session/new").length).toBe(1); // the warm one only
  expect(log).not.toContain("session/close");
  expect(log.some((l) => l.startsWith("session-env "))).toBe(false);

  // Only what differs is the session's own env.
  await until(() => h.ready === 1);
  const t = await open(h, { env: { ROUTE_TOKEN: "t", ROUTE_URL: "u" } });
  expect(said(await turn(t, "hi"))).toBe("hi");
  log = readFileSync(join(h.dir, "log"), "utf8").split("\n");
  expect(log.filter((l) => l.startsWith("session-env ")).map((l) => l.split(" ")[2])).toEqual(["ROUTE_URL"]);
});

test("a start that arrives while the warm instance is still being made waits for it: one adapter, not two", async () => {
  const h = makeHost("", { FAKE_ACP_INIT_MS: "300" });
  h.fill(1);
  expect(h.ready).toBe(0);
  const s = await open(h, { env: { ROUTE_TOKEN: "t" } });
  expect(s.warmHit).toBe(true);
  expect(said(await turn(s, "hi"))).toBe("hi");
  // The one it waited for; the refill that follows is the second, and there is no third.
  await until(() => h.ready === 1);
  const log = readFileSync(join(h.dir, "log"), "utf8").split("\n");
  expect(log.filter((l) => l === "initialize").length).toBe(2);
});

test("the refill after a start waits where the machine says so, so it takes nothing from the first prompt", async () => {
  const h = makeHost("", { CLOUD_TS_WARM_REFILL_MS: "400" });
  h.fill(1);
  await until(() => h.ready === 1);
  await open(h);
  await new Promise((r) => setTimeout(r, 150));
  expect(readFileSync(join(h.dir, "log"), "utf8").split("\n").filter((l) => l === "initialize").length).toBe(1);
  await until(() => h.ready === 1);
  expect(readFileSync(join(h.dir, "log"), "utf8").split("\n").filter((l) => l === "initialize").length).toBe(2);
});

// ---------- the log ----------

test("compaction merges deltas of one message only, and replaces superseded state", () => {
  const ev = (seq: number, e: ChatEvent): StoredEvent => ({ seq, ts: 0, ev: e });
  const out = compact([
    ev(1, { t: "text", text: "a" }),
    ev(2, { t: "text", text: "b" }),
    ev(3, { t: "text", text: "sub", parent: "task1" }),
    ev(4, { t: "text", text: "c" }),
    ev(5, { t: "tool_output", id: "b1", data: "x" }),
    ev(6, { t: "tool_output", id: "b1", data: "y" }),
    ev(7, { t: "usage", usage: { used: 1, size: 9 } }),
    ev(8, { t: "usage", usage: { used: 2 } }),
    ev(9, { t: "queue", items: [{ id: "p", text: "t" }] }),
    ev(10, { t: "queue", items: [] }),
    ev(11, { t: "plan", entries: [{ content: "x", status: "pending" }] }),
    ev(12, { t: "plan", entries: [{ content: "x", status: "completed" }] }),
    ev(13, { t: "tool", id: "e1", title: "Edit", status: "pending" }),
    ev(14, { t: "tool", id: "e1", title: "Edit a", status: "done", output: "ok" }),
  ]);
  expect(out.map((e) => e.seq)).toEqual([2, 3, 4, 6, 8, 10, 12, 14]);
  expect(out.map((e) => e.ev)).toEqual([
    { t: "text", text: "ab" },
    { t: "text", text: "sub", parent: "task1" },
    { t: "text", text: "c" },
    { t: "tool_output", id: "b1", data: "xy" },
    { t: "usage", usage: { used: 2, size: 9 } },
    { t: "queue", items: [], leftIds: ["p"] },
    { t: "plan", entries: [{ content: "x", status: "completed" }] },
    { t: "tool", id: "e1", title: "Edit a", status: "done", output: "ok" },
  ]);
});

test("the default mode on a harness with no modes is nothing to do; any other mode still fails", async () => {
  const calls: string[] = [];
  const set = { sessionId: "s", request: async (m: string) => (calls.push(m), {}) as never };
  expect(await applyWant(set, stateFrom({}), HARNESSES.gemini, { mode: "default" })).toEqual([]);
  expect(await applyWant(set, stateFrom({}), HARNESSES.gemini, { mode: "plan" })).toEqual(["Gemini CLI: could not set mode plan: this harness has no modes"]);
  expect(calls).toEqual([]);
});
