import { afterAll, beforeAll, expect, test } from "bun:test";
import { resolve } from "node:path";
import { CloudClient } from "@cloud-ts/client";
import type { ChatEvent } from "@cloud-ts/protocol";
import { forkModeForAgent, forkTranscript, normalizeModeForAgent } from "../apps/cmux-bridge/src/bridge.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { callTool } from "../packages/client/src/mcp.ts";
import { Ops } from "../packages/client/src/ops.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// One machine per chat. Every new Cloud chat gets a machine no other chat uses or used: from the composer (the
// bridge), from the CLI and from MCP (`Ops.chatStart`, which a chat Chief sends to Cloud goes through), with a
// warm pool or without one, started together or one after another. The one exception the person asked for is a
// fork, which stays on its parent's machine as it did on the first Cloud. A machine the person picks by hand in
// the composer's machine list is their own explicit choice (cmux-bridge-machines.test.ts).

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-machine-per-chat-test");
type App = Awaited<ReturnType<typeof start>>;
let cold: App; // no pool: every start makes its machine
let pooled: App; // a warm pool of two: starts claim from it

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "5";
  cold = await start({ port: 0, dataDir: `${dir}/cold`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
  pooled = await start({ port: 0, dataDir: `${dir}/pooled`, pool: { sm: 2 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
});
afterAll(() => {
  cold.stop();
  pooled.stop();
  removeDir(dir);
});

function bridge(app: App, state: string) {
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: app.url,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: `${dir}/${state}/state`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_AUTO: "off",
      CMUX_CLOUD_V2_FOLDERS: "off",
    },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  return { peer, stop: () => proc.kill() };
}

type Ran = { stopReason: string; _meta: Json };
const cloud = (r: { _meta?: Json } | undefined) => (r?._meta?.["cmux.cloud"] ?? {}) as Json;
const machineOf = (r: Ran) => String(cloud(r).machineId);
const live = (app: App) => app.control.listMachines().filter((m) => !m.pooled && m.state !== "deleted");

async function chat(b: ReturnType<typeof bridge>, text: string, cwd = "/tmp"): Promise<{ sessionId: string; ran: Ran }> {
  const s = await b.peer.request<{ sessionId: string }>("session/new", { cwd, mcpServers: [] });
  const ran = await b.peer.request<Ran>("session/prompt", { sessionId: s.sessionId, prompt: [{ type: "text", text }] });
  expect(ran.stopReason).toBe("end_turn");
  return { sessionId: s.sessionId, ran };
}

for (const [name, app] of [
  ["no pool", () => cold],
  ["a warm pool", () => pooled],
] as const) {
  test(`${name}: chats started together, and one started after another ended, each get a machine of their own`, async () => {
    const b = bridge(app(), `distinct-${name.replaceAll(" ", "-")}`);
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const before = live(app()).length;
    // Two at the same moment, in the same folder of this computer.
    const [one, two] = await Promise.all([chat(b, "one"), chat(b, "two")]);
    // A third once both are idle: an idle chat's machine is not handed on.
    const three = await chat(b, "three");
    // And one from a second bridge process (cmux may run one per chat).
    const other = bridge(app(), `distinct-${name.replaceAll(" ", "-")}`);
    await other.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const four = await chat(other, "four");
    const machines = [one, two, three, four].map((c) => machineOf(c.ran));
    expect(new Set(machines).size).toBe(4);
    expect(live(app()).length).toBe(before + 4);
    // Each machine holds exactly one thread.
    for (const m of machines) expect(app().control.listThreads().filter((t) => t.machineId === m)).toHaveLength(1);
    // A second prompt of a chat stays on that chat's machine.
    const again = await b.peer.request<Ran>("session/prompt", { sessionId: one.sessionId, prompt: [{ type: "text", text: "more" }] });
    expect(machineOf(again)).toBe(machines[0]!);
    b.stop();
    other.stop();
  });
}

test("a chat cmux opens and closes without a prompt (its picker reads) makes no thread and no machine", async () => {
  const b = bridge(cold, "probe");
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const machines = cold.control.listMachines().length;
  const threads = cold.control.listThreads().length;
  for (let i = 0; i < 5; i++) {
    const s = await b.peer.request<{ sessionId: string; _meta: Json }>("session/new", { mcpServers: [], _meta: { acpmux: { harness: "cloud-v2", noProject: true } } });
    expect(cloud(s).machineId ?? null).toBeNull();
    await b.peer.request("session/set_config_option", { sessionId: s.sessionId, configId: "cloud_machines", value: "list" });
  }
  b.stop();
  await Bun.sleep(200);
  expect(cold.control.listMachines().length).toBe(machines);
  expect(cold.control.listThreads().length).toBe(threads);
});

test("a fork of a Cloud chat stays on its parent's machine, in its folder, and its agent gets the conversation; a new chat does not", async () => {
  const b = bridge(cold, "fork");
  const init = await b.peer.request<{ agentCapabilities: Json }>("initialize", { protocolVersion: 1, clientCapabilities: {} });
  // cmux forks through the harness only when it says it can.
  expect((init.agentCapabilities.sessionCapabilities as Json).fork).toEqual({});
  const draft = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  // Nothing to fork before the chat ran.
  await expect(b.peer.request("session/fork", { sessionId: draft.sessionId, cwd: "/tmp", mcpServers: [] })).rejects.toThrow(/not started in Cloud/);
  const parent = await b.peer.request<Ran>("session/prompt", { sessionId: draft.sessionId, prompt: [{ type: "text", text: "Reply with exactly: PARENT-SAID-THIS" }] });
  const machine = machineOf(parent);
  const parentThread = cold.control.getThread(String(cloud(parent).threadId))!;
  const before = live(cold).length;

  const fork = await b.peer.request<{ sessionId: string; _meta: Json }>("session/fork", { sessionId: draft.sessionId, cwd: "/tmp", mcpServers: [] });
  expect(fork.sessionId).not.toBe(draft.sessionId);
  const ran = await b.peer.request<Ran>("session/prompt", { sessionId: fork.sessionId, prompt: [{ type: "text", text: "and then?" }] });
  expect(ran.stopReason).toBe("end_turn");
  expect(machineOf(ran)).toBe(machine);
  expect(live(cold).length).toBe(before);
  const forkThread = cold.control.getThread(String(cloud(ran).threadId))!;
  expect(forkThread.id).not.toBe(parentThread.id);
  expect(forkThread.cwd).toBe(parentThread.cwd);
  // Its agent was given the parent's conversation in front of the prompt (echo says back what it was sent)...
  const events = cold.store.events(forkThread.id).map((e) => e.ev);
  const said = events.filter((e): e is Extract<ChatEvent, { t: "text" }> => e.t === "text").map((e) => e.text).join("");
  expect(said).toContain("<forked_conversation>");
  expect(said).toContain("PARENT-SAID-THIS");
  expect(said).toContain("and then?");
  // ...and the person's own line in the fork's log is the prompt alone.
  expect(events.filter((e): e is Extract<ChatEvent, { t: "user" }> => e.t === "user").map((e) => e.text)).toEqual(["and then?"]);
  // The parent goes on by itself, on the same machine; what the fork said is not in it.
  const more = await b.peer.request<Ran>("session/prompt", { sessionId: draft.sessionId, prompt: [{ type: "text", text: "Reply with exactly: STILL-HERE" }] });
  expect(machineOf(more)).toBe(machine);
  expect(JSON.stringify(cold.store.events(parentThread.id))).not.toContain("and then?");

  // A fork survives the bridge's restart before its first prompt: the record names the parent's machine.
  const late = await b.peer.request<{ sessionId: string }>("session/fork", { sessionId: draft.sessionId, cwd: "/tmp", mcpServers: [] });
  b.stop();
  const b2 = bridge(cold, "fork");
  await b2.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await b2.peer.request("session/load", { sessionId: late.sessionId, cwd: "/tmp", mcpServers: [] });
  const lateRan = await b2.peer.request<Ran>("session/prompt", { sessionId: late.sessionId, prompt: [{ type: "text", text: "late" }] });
  expect(machineOf(lateRan)).toBe(machine);
  // A new chat beside them is not a fork: its own machine.
  const fresh = await chat(b2, "fresh");
  expect(machineOf(fresh.ran)).not.toBe(machine);
  expect(live(cold).length).toBe(before + 1);
  b2.stop();
});

test("a fork switching agent or model carries a compatible mode, drops stale effort, and runs on the parent's machine", async () => {
  const b = bridge(cold, "fork-switch");
  try {
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const draft = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    await b.peer.request("session/set_mode", { sessionId: draft.sessionId, modeId: "auto" });
    await b.peer.request("session/set_config_option", { sessionId: draft.sessionId, configId: "effort", value: "max" });
    const parent = await b.peer.request<Ran>("session/prompt", {
      sessionId: draft.sessionId,
      prompt: [{ type: "text", text: "Reply with exactly: PARENT-CONTEXT" }],
    });
    const machine = machineOf(parent);

    // Fork and switch to another agent + model: mode is canonicalized (never left on Claude-only `auto`),
    // stale `max` effort is dropped, and the answer reports the new model/modes/configOptions.
    const fork = await b.peer.request<{ sessionId: string }>("session/fork", {
      sessionId: draft.sessionId,
      cwd: "/tmp",
      mcpServers: [],
    });
    const switched = await b.peer.request<{
      models?: { currentModelId?: string };
      modes?: { currentModeId?: string };
      configOptions?: { id: string; currentValue?: string }[];
    }>("session/set_model", { sessionId: fork.sessionId, modelId: "codex/gpt-5.6" });
    expect(switched.models?.currentModelId).toBe("codex/gpt-5.6");
    expect(switched.modes?.currentModeId).toBe("default");
    expect(switched.configOptions?.find((o) => o.id === "effort")?.currentValue).not.toBe("max");

    // Local Codex mode ids (`agent`, `agent-full-access`, `auto-review`, `ask`) canonicalize cleanly so
    // Cloud machines running either codex-acp 0.x or 2.x resolve them without aborting thread start.
    const codexFull = await b.peer.request<{ modes?: { currentModeId?: string } }>("session/set_mode", {
      sessionId: fork.sessionId,
      modeId: "agent-full-access",
    });
    expect(codexFull.modes?.currentModeId).toBe("bypassPermissions");
    const codexAsk = await b.peer.request<{ modes?: { currentModeId?: string } }>("session/set_mode", {
      sessionId: fork.sessionId,
      modeId: "agent",
    });
    expect(codexAsk.modes?.currentModeId).toBe("default");

    // Synthetic composer-held `fast-mode` is rejected cleanly before start rather than poisoning `s.config`.
    await expect(
      b.peer.request("session/set_config_option", { sessionId: fork.sessionId, configId: "fast-mode", value: "on" }),
    ).rejects.toThrow(/no such setting/);

    // Switching to Claude with a full release id also sets the new agent/model cleanly.
    const claudeSwitched = await b.peer.request<{
      models?: { currentModelId?: string };
      modes?: { currentModeId?: string };
    }>("session/set_model", { sessionId: fork.sessionId, modelId: "claude/claude-fable-5-2" });
    expect(claudeSwitched.models?.currentModelId).toBe("claude/claude-fable-5-2");
    expect(claudeSwitched.modes?.currentModeId).toBe("default");

    // Same-agent model change directly on a fresh fork (without switching agents first) drops the parent's
    // `max` effort and starts on the parent's machine with its conversation.
    const sameAgentFork = await b.peer.request<{ sessionId: string }>("session/fork", {
      sessionId: draft.sessionId,
      cwd: "/tmp",
      mcpServers: [],
    });
    await b.peer.request("session/set_model", { sessionId: sameAgentFork.sessionId, modelId: "echo/custom-model" });
    const ran = await b.peer.request<Ran>("session/prompt", {
      sessionId: sameAgentFork.sessionId,
      prompt: [{ type: "text", text: "follow up" }],
    });
    expect(ran.stopReason).toBe("end_turn");
    expect(machineOf(ran)).toBe(machine);
    const forkThread = cold.control.getThread(String(cloud(ran).threadId))!;
    expect(cold.control.getThread(String(cloud(parent).threadId))!.effort).toBe("max");
    expect(forkThread.model).toBe("custom-model");
    expect(forkThread.effort ?? null).toBeNull();
    const events = cold.store.events(forkThread.id).map((e) => e.ev);
    const said = events.filter((e): e is Extract<ChatEvent, { t: "text" }> => e.t === "text").map((e) => e.text).join("");
    expect(said).toContain("PARENT-CONTEXT");
  } finally {
    b.stop();
  }

  // Explicit mode normalization keeps native agent modes (`claude` `auto`, `codex` `read-only`) and
  // canonicalizes local Codex/Gemini/composer aliases.
  expect(normalizeModeForAgent("auto", "claude")).toBe("auto");
  expect(normalizeModeForAgent("read-only", "codex")).toBe("read-only");
  expect(normalizeModeForAgent("agent", "codex")).toBe("default");
  expect(normalizeModeForAgent("auto-review", "codex")).toBe("default");
  expect(normalizeModeForAgent("ask", "codex")).toBe("default");
  expect(normalizeModeForAgent("agent-full-access", "codex")).toBe("bypassPermissions");
  expect(normalizeModeForAgent("full-access", "codex")).toBe("bypassPermissions");
  expect(normalizeModeForAgent("workspace-write", "codex")).toBe("acceptEdits");

  // Mode canonicalization across Cloud agents never escalates asking modes and never sends unknown harness modes.
  expect(forkModeForAgent("bypassPermissions", "codex")).toBe("bypassPermissions");
  expect(forkModeForAgent("agent-full-access", "claude")).toBe("bypassPermissions");
  expect(forkModeForAgent("full-access", "claude")).toBe("bypassPermissions");
  expect(forkModeForAgent("auto", "codex")).toBe("default");
  expect(forkModeForAgent("agent", "claude")).toBe("default");
  expect(forkModeForAgent("workspace-write", "claude")).toBe("acceptEdits");
  expect(forkModeForAgent("plan", "codex")).toBe("plan");
  expect(forkModeForAgent("bypassPermissions", "pi")).toBe("default");
  expect(forkModeForAgent("bypassPermissions", "opencode")).toBe("default");
  expect(forkModeForAgent("plan", "opencode")).toBe("plan");
  expect(forkModeForAgent("bypassPermissions", "gemini")).toBe("bypassPermissions");
});

test("the fork's conversation names who said what, keeps the newest when long, and is nothing for an empty chat", () => {
  expect(forkTranscript([])).toBeUndefined();
  const events: ChatEvent[] = [
    { t: "user", text: "first ask" },
    { t: "text", text: "first " },
    { t: "text", text: "answer" },
    { t: "tool", id: "t1", title: "Run ls", status: "running" } as ChatEvent,
    { t: "tool", id: "t1", title: "Run ls", status: "done" } as ChatEvent,
    { t: "text", text: "inside a subagent", parent: "t1" },
    { t: "user", text: "second ask" },
    { t: "text", text: "second answer" },
  ];
  const all = forkTranscript(events)!;
  expect(all).toContain("Person: first ask\n\nAgent: first answer\n\n[tool: Run ls]\n\nPerson: second ask\n\nAgent: second answer");
  expect(all).not.toContain("inside a subagent");
  expect(all).not.toContain("left out");
  const short = forkTranscript(events, 40)!;
  expect(short).toContain("Agent: second answer");
  expect(short).not.toContain("first ask");
  expect(short).toContain("The earlier part of the conversation is left out.");
});

test("the CLI's and MCP's chat start (Chief sending a chat to Cloud) makes a machine per chat; only a named machine is shared", async () => {
  const ops = new Ops(new CloudClient({ baseUrl: cold.url, token: "tok-test" }));
  const before = live(cold).length;
  const started = await Promise.all([
    ops.chatStart({ prompt: "a", agent: "echo", wait: true }),
    ops.chatStart({ prompt: "b", agent: "echo", wait: true }),
    callTool(ops, "chat_start", { prompt: "c", agent: "echo", wait: true }).then((r) => r.structuredContent as { machine_id: string }),
  ]);
  const ids = started.map((r) => String((r as { machine_id?: string }).machine_id));
  expect(ids.every((id) => id.startsWith("m_"))).toBe(true);
  expect(new Set(ids).size).toBe(3);
  expect(live(cold).length).toBe(before + 3);
  // Naming a machine is the caller's own choice to share it.
  const shared = (await ops.chatStart({ prompt: "d", agent: "echo", wait: true, machine: ids[0] })) as { machine_id?: string };
  expect(shared.machine_id).toBe(ids[0]);
  expect(live(cold).length).toBe(before + 3);
});
