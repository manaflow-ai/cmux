import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, rmSync } from "node:fs";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { gitRepoOf, promptText, repoOf, splitModel } from "../apps/cmux-bridge/src/bridge.ts";
import { start } from "../server/control/src/main.ts";

// The cmux bridge as cmux runs it: a harness process speaking ACP on stdio, here against a real
// control plane on the local driver. The test plays cmux's agent daemon (the ACP client).

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = `/tmp/cloud-ts-bridge-test-${process.pid}`;
let app: Awaited<ReturnType<typeof start>>;
const kept: Record<string, string | undefined> = {};

beforeAll(async () => {
  for (const [k, v] of Object.entries({ ECHO_TOKEN_MS: "15", CLOUD_TS_CLAUDE_ACP: `bun ${resolve(import.meta.dir, "fake-acp-cards.ts")}` })) {
    kept[k] = process.env[k];
    process.env[k] = v;
  }
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
});
afterAll(() => {
  app.stop();
  for (const [k, v] of Object.entries(kept)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  rmSync(dir, { recursive: true, force: true });
});

type Update = { sessionUpdate: string; content?: { text?: string }; toolCallId?: string; status?: string; title?: string };

/** One bridge process and the ACP client side of its stdio. */
function bridge(env: Record<string, string> = {}) {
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
      CMUX_CLOUD_V2_STATE: `${dir}/state`,
      ...env,
    },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  const updates: Update[] = [];
  /** What cmux answers a permission card with; undefined leaves it unanswered. */
  const answers: { pick?: string; asked: Json[] } = { asked: [] };
  peer.onNotify = (method, params) => {
    if (method === "session/update") updates.push(params.update as Update);
  };
  peer.onRequest = (method, params) => {
    if (method !== "session/request_permission") throw new Error(`unexpected ${method}`);
    answers.asked.push(params);
    return answers.pick ? { outcome: { outcome: "selected", optionId: answers.pick } } : new Promise(() => {});
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  const text = (kind = "agent_message_chunk") =>
    updates
      .filter((u) => u.sessionUpdate === kind)
      .map((u) => u.content?.text ?? "")
      .join("");
  return { peer, proc, updates, answers, text, stop: () => proc.kill() };
}

async function until<T>(f: () => T | undefined | false, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

const prompt = (b: ReturnType<typeof bridge>, sessionId: string, text: string) =>
  b.peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });

test("a chat starts with its first prompt, streams the reply, takes a follow-up and a cancel, and reloads its history", async () => {
  const b = bridge();
  const init = await b.peer.request<{ agentCapabilities: { loadSession: boolean } }>("initialize", { protocolVersion: 1, clientCapabilities: {} });
  expect(init.agentCapabilities.loadSession).toBe(true);

  // A new chat is no thread yet: nothing is placed until the first prompt.
  const before = app.control.listThreads().length;
  const made = await b.peer.request<{ sessionId: string; modes: { currentModeId: string } }>("session/new", { cwd: "/Users/me/src/paint", mcpServers: [] });
  expect(made.modes.currentModeId).toBe("default");
  expect(app.control.listThreads().length).toBe(before);

  // First prompt: one thread, the prompt pipelined into its start, the reply streamed.
  const first = await prompt(b, made.sessionId, "Reply with exactly: hello from the cloud");
  expect(first.stopReason).toBe("end_turn");
  expect(b.text()).toBe("hello from the cloud");
  expect(b.updates.filter((u) => u.sessionUpdate === "agent_message_chunk").length).toBeGreaterThan(1);
  expect(b.updates.some((u) => u.sessionUpdate === "user_message_chunk")).toBe(false);
  const cloud = first._meta["cmux.cloud"] as { threadId: string; machineId: string };
  const thread = app.control.getThread(cloud.threadId)!;
  expect(thread.agent).toBe("echo");
  expect(thread.marks.prompt_sent!).toBeLessThanOrEqual(thread.marks.session_ready!);
  expect(app.control.listThreads().length).toBe(before + 1);

  // Follow-up in the same thread, on the same machine.
  b.updates.length = 0;
  expect((await prompt(b, made.sessionId, "Reply with exactly: second answer")).stopReason).toBe("end_turn");
  expect(b.text()).toBe("second answer");
  expect(app.control.listThreads().length).toBe(before + 1);

  // Follow-up after the machine paused: the prompt resumes it.
  await app.control.pauseMachine(cloud.machineId);
  expect(app.control.getMachine(cloud.machineId)!.state).toBe("paused");
  b.updates.length = 0;
  expect((await prompt(b, made.sessionId, "Reply with exactly: awake again")).stopReason).toBe("end_turn");
  expect(b.text()).toBe("awake again");
  expect(app.control.getMachine(cloud.machineId)!.state).toBe("ready");

  // Cancel a running turn: it ends as cancelled, short of its reply.
  b.updates.length = 0;
  const long = Array.from({ length: 400 }, (_, i) => `w${i}`).join(" ");
  const running = prompt(b, made.sessionId, long);
  await until(() => b.text().length > 0);
  b.peer.notify("session/cancel", { sessionId: made.sessionId });
  expect((await running).stopReason).toBe("cancelled");
  expect(b.text().length).toBeLessThan(`echo: ${long}`.length);
  b.stop();

  // Reopen: a new bridge process loads the same chat and replays the thread's log in order.
  const again = bridge();
  await again.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await again.peer.request("session/load", { sessionId: made.sessionId, cwd: "/Users/me/src/paint", mcpServers: [] });
  const kinds = again.updates.map((u) => u.sessionUpdate);
  expect(kinds.filter((k) => k === "user_message_chunk")).toHaveLength(4);
  expect(again.updates[0]).toMatchObject({ sessionUpdate: "user_message_chunk", content: { text: "Reply with exactly: hello from the cloud" } });
  expect(again.updates[1]).toMatchObject({ sessionUpdate: "agent_message_chunk", content: { text: "hello from the cloud" } });
  expect(again.text()).toStartWith("hello from the cloudsecond answerawake again");

  // And goes on in the same thread; the replayed log is not sent twice.
  again.updates.length = 0;
  expect((await prompt(again, made.sessionId, "Reply with exactly: after reload")).stopReason).toBe("end_turn");
  expect(again.text()).toBe("after reload");
  expect(app.control.listThreads().length).toBe(before + 1);
  again.stop();
}, 30_000);

test("the chat's picks ride in the thread's start: agent, model, effort, mode, size, repository", async () => {
  const b = bridge({ CMUX_CLOUD_V2_MODELS: "model-a,model-b" });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const made = await b.peer.request<{
    sessionId: string;
    models: { currentModelId: string; availableModels: { modelId: string }[] };
    configOptions: { id: string; currentValue: string }[];
  }>("session/new", { cwd: "github:acme/paint@main", mcpServers: [] });
  expect(made.models.availableModels.map((m) => m.modelId)).toEqual(["model-a", "model-b"]);
  expect(made.configOptions.map((o) => o.id)).toEqual(["effort", "cloud_machine_size"]);
  const sessionId = made.sessionId;
  // A model id may name the agent too: the last pick before the first prompt is what runs.
  await b.peer.request("session/set_model", { sessionId, modelId: "claude/default" });
  await b.peer.request("session/set_model", { sessionId, modelId: "echo/model-b" });
  await b.peer.request("session/set_mode", { sessionId, modeId: "plan" });
  await b.peer.request("session/set_config_option", { sessionId, configId: "effort", value: "high" });
  await b.peer.request("session/set_config_option", { sessionId, configId: "cloud_machine_size", value: "md" });
  const r = await prompt(b, sessionId, "Reply with exactly: ok");
  const t = app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;
  expect(t).toMatchObject({ agent: "echo", model: "model-b", effort: "high", mode: "plan", repo: { owner: "acme", name: "paint", ref: "main" } });
  expect(app.control.getMachine(t.machineId!)!.size).toBe("md");
  // Once the thread exists its agent and machine size are fixed, and no longer offered.
  const after = await b.peer.request<{ configOptions: { id: string }[] }>("session/set_mode", { sessionId, modeId: "default" });
  expect(after.configOptions.map((o) => o.id)).toEqual(["effort"]);
  await expect(b.peer.request("session/set_config_option", { sessionId, configId: "cloud_machine_size", value: "lg" })).rejects.toThrow(/fixed/);
  await expect(b.peer.request("session/set_model", { sessionId, modelId: "codex/other" })).rejects.toThrow(/start a new chat for codex/);
  b.stop();
}, 30_000);

test("thinking, a tool call and a permission card reach cmux, and the answer reaches the machine", async () => {
  const b = bridge({ CMUX_CLOUD_V2_AGENT: "claude" });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  b.answers.pick = "allow";
  expect((await prompt(b, sessionId, "write the notes")).stopReason).toBe("end_turn");
  expect(b.text("agent_thought_chunk")).toBe("considering");
  expect(b.answers.asked).toHaveLength(1);
  expect(b.answers.asked[0]).toMatchObject({
    sessionId,
    toolCall: { title: "Write notes.txt" },
    options: [
      { optionId: "allow", name: "Allow", kind: "allow_once" },
      { optionId: "reject", name: "Reject", kind: "reject_once" },
    ],
  });
  expect(b.updates.find((u) => u.sessionUpdate === "tool_call")).toMatchObject({ toolCallId: "t1", title: "Write notes.txt", status: "pending" });
  expect(b.updates.find((u) => u.sessionUpdate === "tool_call_update")).toMatchObject({ toolCallId: "t1", status: "completed" });
  expect(b.text()).toBe("picked allow");

  // A card left unanswered when the turn is cancelled: the machine's wait ends, the turn ends cancelled.
  b.answers.pick = undefined;
  b.updates.length = 0;
  const running = prompt(b, sessionId, "write them again");
  await until(() => b.answers.asked.length === 2);
  b.peer.notify("session/cancel", { sessionId });
  expect((await running).stopReason).toBe("cancelled");
  b.stop();
}, 30_000);

test("a control plane that is not there fails the prompt in words, and the chat can try again", async () => {
  const b = bridge({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:1" });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  await expect(prompt(b, sessionId, "hi")).rejects.toThrow(/not reachable at http:\/\/127\.0\.0\.1:1/);
  await expect(prompt(b, sessionId, "hi")).rejects.toThrow(/not reachable/);
  b.stop();
});

test("a wrong token is refused in words", async () => {
  const b = bridge({ CMUX_CLOUD_V2_TOKEN: "nope" });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  await expect(prompt(b, sessionId, "hi")).rejects.toThrow(/refused the sign-in/);
  b.stop();
});

test("prompt blocks become one text; a github: folder names the repository to clone", () => {
  expect(
    promptText([
      { type: "text", text: "look at " },
      { type: "resource_link", uri: "file:///a/b.ts", name: "b.ts" },
      { type: "resource", resource: { uri: "file:///c.md", text: "hello" } },
    ]),
  ).toBe('look at @file:///a/b.ts\n<file path="file:///c.md">\nhello\n</file>\n');
  expect(repoOf("github:acme/paint")).toEqual({ owner: "acme", name: "paint" });
  expect(repoOf("github:acme/paint@feat/x")).toEqual({ owner: "acme", name: "paint", ref: "feat/x" });
  expect(repoOf("/Users/me/src/paint")).toBeUndefined();
  expect(splitModel("claude/sonnet")).toEqual(["claude", "sonnet"]);
  expect(splitModel("codex/default")).toEqual(["codex", undefined]);
  expect(splitModel("zai/glm")).toEqual([undefined, "zai/glm"]);
  expect(splitModel("sonnet")).toEqual([undefined, "sonnet"]);
});

test("a chat started in a checkout names its GitHub repository and pushed branch for the machine to clone", async () => {
  const repo = `${dir}/checkout`;
  mkdirSync(repo, { recursive: true });
  const run = (...args: string[]) => Bun.spawnSync(["git", "-C", repo, ...args], { stdout: "ignore", stderr: "ignore" });
  run("init", "-q");
  expect(gitRepoOf(repo)).toBeUndefined();
  run("remote", "add", "origin", "git@github.com:acme/paint.git");
  expect(gitRepoOf(repo)).toEqual({ owner: "acme", name: "paint" });
  run("remote", "set-url", "origin", "https://github.com/acme/paint");
  expect(gitRepoOf(repo)).toEqual({ owner: "acme", name: "paint" });
  expect(gitRepoOf(`${dir}/not-there`)).toBeUndefined();

  const b = bridge();
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [] });
  const r = await prompt(b, sessionId, "Reply with exactly: ok");
  const t = app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;
  expect(t.repo).toEqual({ owner: "acme", name: "paint" });
  // The folder is this computer's: the machine is never told to work in it.
  expect(t.cwd).toBeNull();
  b.stop();
});
