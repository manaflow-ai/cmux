import { expect } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { gitRepoOf, promptText, repoOf, splitModel, promptParts } from "../apps/cmux-bridge/src/bridge.ts";
import { passwordSession } from "../packages/client/src/auth.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";
import { makeRepo } from "./repo-fixture.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The cmux bridge as cmux runs it: a harness process speaking ACP on stdio, here against a real
// control plane on the local driver. The test plays cmux's agent daemon (the ACP client).
//
// Harnesses on the machine: `claude` is the small cards agent; `pi` and `muse` are the full fake
// adapter (test/fake-acp.ts: pickers, rich tool calls, questions, images), `muse` with the
// steering extension. `acme/paint` is a local repository the machine clones.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-test");
let app: Plane;
const kept: Record<string, string | undefined> = {};

beforeAll(async () => {
  const fake = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`;
  makeRepo(`${dir}/src`, "acme", "paint");
  for (const [k, v] of Object.entries({
    ECHO_TOKEN_MS: "15",
    CLOUD_TS_CLAUDE_ACP: `bun ${resolve(import.meta.dir, "fake-acp-cards.ts")}`,
    CLOUD_TS_PI_ACP: fake,
    CLOUD_TS_MUSE_ACP: `env FAKE_ACP_FLAGS=steer ${fake}`,
    FAKE_ACP_STATE: `${dir}/fake-acp`,
    CLOUD_TS_REPO_URL_TEMPLATE: `file://${dir}/src/{owner}/{name}`,
  })) {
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
  removeDir(dir);
});

type Update = { sessionUpdate: string; content?: { text?: string }; toolCallId?: string; status?: string; title?: string } & Json;
type Pickers = {
  sessionId: string;
  modes: { currentModeId: string; availableModes: { id: string; name: string }[] };
  models: { currentModelId: string; availableModels: { modelId: string; name: string; description?: string }[] };
  configOptions: { id: string; category: string; currentValue: string; options: { value: string }[] }[];
};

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
      // This computer's own GitHub login never rides into a test (test/cmux-moves.test.ts covers the ride).
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      // Nor this computer's settings file (a test names its own: Default Machine Size below).
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
      ...env,
    },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  const updates: Update[] = [];
  /** Notifications that are not session updates (an adapter's own, passed through). */
  const notices: { method: string; params: Json }[] = [];
  /** What cmux answers a permission card (`pick`) or a question form (`form`) with; undefined leaves it unanswered. */
  const answers: { pick?: string; form?: Json; asked: Json[]; forms: Json[] } = { asked: [], forms: [] };
  peer.onNotify = (method, params) => {
    if (method === "session/update") updates.push(params.update as Update);
    else notices.push({ method, params });
  };
  peer.onRequest = (method, params) => {
    if (method === "elicitation/create") {
      answers.forms.push(params);
      return answers.form ? { action: "accept", content: answers.form } : new Promise(() => {});
    }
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
  return { peer, proc, updates, notices, answers, text, stop: () => proc.kill() };
}

async function until<T>(f: () => T | undefined | false | Promise<T | undefined | false>, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

const prompt = (b: ReturnType<typeof bridge>, sessionId: string, text: string, blocks: Json[] = []) =>
  b.peer.request<{ stopReason: string; usage?: Json; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text }, ...blocks] });

/** A bridge whose chats run `agent`, initialized as a client that shows question forms unless `forms` is false. */
async function chat(agent: string, forms = true) {
  const b = bridge({ CMUX_CLOUD_V2_AGENT: agent });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: forms ? { elicitation: { form: {} } } : {} });
  const made = await b.peer.request<Pickers>("session/new", { cwd: "/tmp", mcpServers: [] });
  return { b, sessionId: made.sessionId, made };
}

const threadOf = (r: { _meta: Json }) => app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;

// What reaches the bridge in one read goes on to cmux as one update. A loaded computer reads late, so a test of the
// single steps asks again when it saw them joined; if they always come joined, it is red.
const TRIES = 8;

test("a reply reaches cmux in pieces as it is written", async () => {
  const b = bridge();
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const made = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  let pieces = 0;
  for (let i = 0; i < TRIES && pieces < 2; i++) {
    b.updates.length = 0;
    await prompt(b, made.sessionId, "Reply with exactly: one two three four five six");
    expect(b.text()).toBe("one two three four five six");
    pieces = b.updates.filter((u) => u.sessionUpdate === "agent_message_chunk").length;
  }
  expect(pieces).toBeGreaterThan(1);
  b.stop();
}, 60_000);

test("a chat starts with its first prompt, streams the reply, takes a follow-up and a cancel, and reloads its history", async () => {
  const b = bridge();
  const init = await b.peer.request<{ agentCapabilities: { loadSession: boolean }; _meta: Json }>("initialize", { protocolVersion: 1, clientCapabilities: {} });
  expect(init.agentCapabilities.loadSession).toBe(true);
  expect(init._meta).toMatchObject({ acpmux: { features: ["inferenceMode"] } });

  // A new chat is no thread yet: nothing is placed until the first prompt.
  const before = app.control.listThreads().length;
  const made = await b.peer.request<{ sessionId: string; modes: { currentModeId: string } }>("session/new", { cwd: "/Users/me/src/paint", mcpServers: [] });
  expect(made.modes.currentModeId).toBe("default");
  expect(app.control.listThreads().length).toBe(before);

  // First prompt: one thread, the prompt pipelined into its start, the reply streamed.
  const first = await prompt(b, made.sessionId, "Reply with exactly: hello from the cloud");
  expect(first.stopReason).toBe("end_turn");
  expect(b.text()).toBe("hello from the cloud");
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
  // The models are the harnesses' own, as the machines report them: one entry per installed
  // harness until its list is known. The configured ids only stand in while none is reported.
  expect(made.models.availableModels.map((m) => m.modelId)).toEqual(expect.arrayContaining(["echo/default", "claude/default", "pi/default"]));
  expect(made.models.availableModels.map((m) => m.modelId)).not.toContain("model-a");
  expect(made.models.currentModelId).toBe("echo/default");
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
  // The chat's word says what kind of machine it is on, for the page's machine card.
  expect((r._meta["cmux.cloud"] as { size: unknown }).size).toEqual({ id: "md", vcpu: 4, memGiB: 8, diskGiB: 32 });
  // Once the thread exists its agent and machine size are fixed, and no longer offered.
  const after = await b.peer.request<{ configOptions: { id: string }[] }>("session/load", { sessionId, cwd: "github:acme/paint@main", mcpServers: [] });
  expect(after.configOptions.map((o) => o.id)).toEqual(["effort"]);
  // A pick on a running thread goes to the machine; a harness with nothing to set says so.
  await expect(b.peer.request("session/set_mode", { sessionId, modeId: "default" })).rejects.toThrow(/no settings to change/);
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

test("a backend with Cloud switched off, or an API that does not carry it, says Cloud is not available, with no address", async () => {
  for (const body of [{ error: "cloud v2 is off", code: "cloud_v2.off" }, { code: "route.not_found", message: "no route" }, { error: { code: "route.not_found", message: "no route" } }]) {
    const api = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => Response.json(body, { status: 404 }) });
    const b = bridge({ CMUX_CLOUD_V2_URL: `http://127.0.0.1:${api.port}/v1/cloud/v2` });
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    const said = await prompt(b, sessionId, "hi").then(
      (r) => JSON.stringify(r) + JSON.stringify(b.updates),
      (e: Error) => e.message,
    );
    expect(said, JSON.stringify(body)).toContain("Cloud is not available right now");
    expect(said).not.toMatch(/127\.0\.0\.1|cloud v2|cloud_v2|no route/i);
    expect(said).toContain('"code":"cloud_start_failed"');
    b.stop();
    api.stop(true);
  }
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
    promptParts([
      { type: "text", text: "look at " },
      { type: "resource_link", uri: "file:///a/b.ts", name: "b.ts" },
      { type: "resource", resource: { uri: "file:///c.md", text: "hello", mimeType: "text/markdown" } },
      { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
      { type: "text", text: "cmux's own context", _meta: { acpmux: { context: true } } },
    ]),
  ).toEqual({
    text: "look at @file:///a/b.ts",
    content: [
      { type: "file", name: "c.md", text: "hello", uri: "file:///c.md", mimeType: "text/markdown" },
      { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
    ],
  });
  expect(promptText([{ type: "text", text: "a" }, { type: "text", text: "b" }])).toBe("ab"); // prettier-ignore
  expect(repoOf("github:acme/paint")).toEqual({ owner: "acme", name: "paint" });
  expect(repoOf("github:acme/paint@feat/x")).toEqual({ owner: "acme", name: "paint", ref: "feat/x" });
  expect(repoOf("/Users/me/src/paint")).toBeUndefined();
  expect(splitModel("claude/sonnet")).toEqual(["claude", "sonnet"]);
  expect(splitModel("codex/default")).toEqual(["codex", undefined]);
  expect(splitModel("zai/glm")).toEqual([undefined, "zai/glm"]);
  expect(splitModel("sonnet")).toEqual([undefined, "sonnet"]);
});

test("with folders off, a chat started in a checkout names its GitHub repository and pushed branch for the machine to clone", async () => {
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

  // With folders on (the default) the folder itself goes: test/folders.test.ts.
  const b = bridge({ CMUX_CLOUD_V2_FOLDERS: "off" });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [] });
  const r = await prompt(b, sessionId, "Reply with exactly: ok");
  const t = app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;
  expect(t.repo).toMatchObject({ owner: "acme", name: "paint", ref: "main" });
  // The folder is this computer's: the machine works in its own clone, never in that path.
  expect(t.cwd).not.toBe(repo);
  expect(t.cwd!.endsWith("/repos/acme/paint")).toBe(true);
  // The thread carries the chat's id, so the chat finds it again without its local map.
  expect(t.clientRef).toBe(sessionId);
  const found = (await (await fetch(`${app.url}/v1/threads?clientRef=${sessionId}`, { headers: { authorization: "Bearer tok-test" } })).json()) as { threads: { id: string }[] };
  expect(found.threads.map((x) => x.id)).toEqual([t.id]);
  // The start said which stage it was in.
  const stages = app.store.events(t.id).flatMap((e) => (e.ev.t === "status" && e.ev.status === "starting" ? [e.ev.detail] : []));
  expect(stages).toEqual(["machine", "clone", "harness"]);

  // A bridge with no state file (another computer) loads the chat by its id and goes on in the same thread.
  const other = bridge({ CMUX_CLOUD_V2_STATE: `${dir}/state-other` });
  await other.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const loaded = await other.peer.request<{ _meta: Record<string, { threadId: string }> }>("session/load", { sessionId, cwd: repo, mcpServers: [] });
  expect(loaded._meta["cmux.cloud"]!.threadId).toBe(t.id);
  expect((await prompt(other, sessionId, "Reply with exactly: again")).stopReason).toBe("end_turn");
  expect(app.store.events(t.id).filter((e) => e.ev.t === "user")).toHaveLength(2);
  other.stop();
  b.stop();
});

test("the bridge signs in with an account's API token: the thread is that person's, in their team", async () => {
  const me = await passwordSession({ baseUrl: app.url, email: `bridge-${process.pid}@example.com`, password: "correct horse battery staple", signup: true });
  const { token } = await me.client().call<{ token: string }>("POST", "/v1/tokens", { name: "bridge" });
  await me.end();
  expect(token).toStartWith("cmux_pat_");
  const b = bridge({ CMUX_CLOUD_V2_TOKEN: token });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const r = await prompt(b, sessionId, "Reply with exactly: mine");
  expect(b.text()).toBe("mine");
  const t = app.control.getThread((r._meta["cmux.cloud"] as { threadId: string }).threadId)!;
  expect(t).toMatchObject({ teamId: me.team.id, createdBy: me.user.id, clientRef: sessionId });
  b.stop();

  // A token for one team cannot act in another by naming it.
  const wrong = bridge({ CMUX_CLOUD_V2_TOKEN: token, CMUX_CLOUD_V2_TEAM: "team_someone_else" });
  await wrong.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const w = await wrong.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  await expect(prompt(wrong, w.sessionId, "hello")).rejects.toThrow(/sign-in/);
  wrong.stop();
});

// ---------- what the harness work connected: pickers, rich events, questions, parts, steering ----------

test("the pickers are the harness's own: its models, modes, efforts and other settings, from GET /v1/harnesses", async () => {
  const { b } = await chat("pi");
  // No machine has started the harness yet: one entry, and the bridge asks a machine to start it.
  const made = await until(async () => {
    const m = await b.peer.request<Pickers>("session/new", { cwd: "/tmp", mcpServers: [] });
    return m.models.availableModels.some((x) => x.modelId === "pi/beta") && m;
  });
  expect(made.models.availableModels.filter((m) => m.modelId.startsWith("pi/"))).toEqual([
    { modelId: "pi/alpha", name: "Alpha", description: "The default model" },
    { modelId: "pi/beta", name: "Beta" },
    { modelId: "pi/haiku", name: "Haiku" },
  ]);
  expect(made.models.currentModelId).toBe("pi/alpha");
  expect(made.modes.availableModes.map((m) => [m.id, m.name])).toEqual([["default", "Manual"], ["acceptEdits", "Accept edits"], ["plan", "Plan"], ["bypassPermissions", "Bypass permissions"]]); // prettier-ignore
  expect(made.configOptions.map((o) => [o.id, o.category, o.currentValue, o.options.map((x) => x.value).join()])).toEqual([
    ["effort", "thought_level", "medium", "low,medium,high"],
    ["fast", "speed", "off", "off,on"],
    ["cloud_machine_size", "cloud", "sm", "sm,md,lg,xl,2xl"],
  ]);
  b.stop();
}, 30_000);

test("a new chat's machine size is the person's Default Machine Size setting, unless the environment names one", async () => {
  // Settings > Machines > Default Machine Size was the first Cloud's only: a Cloud v2 chat that picked no size
  // started on the bridge's own default whatever the person had set.
  const settings = `${dir}/settings-size.json`;
  writeFileSync(settings, `{\n  // the person's default\n  "cloud.defaultMachineSize": "lg",\n}\n`);
  const sizeOf = async (env: Record<string, string>) => {
    const b = bridge(env);
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const made = await b.peer.request<Pickers>("session/new", { mcpServers: [] });
    b.stop();
    return made.configOptions.find((o) => o.id === "cloud_machine_size")?.currentValue;
  };
  expect(await sizeOf({ CMUX_NEXT_CONFIG_FILE: settings })).toBe("lg");
  expect(await sizeOf({ CMUX_NEXT_CONFIG_FILE: settings, CMUX_CLOUD_V2_SIZE: "md" })).toBe("md");
  // Auto, or a value that is no size, leaves the bridge's own default.
  writeFileSync(settings, `{ "cloud": { "defaultMachineSize": "auto" } }`);
  expect(await sizeOf({ CMUX_NEXT_CONFIG_FILE: settings })).toBe("sm");
  expect(await sizeOf({})).toBe("sm");
}, 30_000);

test("a Claude chat lists Claude Code's Auto before any machine reports its modes, so cmux can start it there", async () => {
  // The composer's Mode chip reads Auto for a Cloud chat with no mode picked (what the current Cloud starts Claude
  // in); the page sets it right after session/new, and a mode the bridge does not list was never in effect.
  const { b, sessionId, made } = await chat("claude");
  expect(made.modes.availableModes.map((m) => m.id)).toEqual(["default", "acceptEdits", "plan", "auto", "bypassPermissions"]);
  expect((await b.peer.request<Pickers>("session/set_mode", { sessionId, modeId: "auto" })).modes.currentModeId).toBe("auto");
  b.stop();
  // Any other agent's list is the composer's four.
  const pi = await chat("pi");
  expect(pi.made.modes.availableModes.map((m) => m.id)).not.toContain("auto");
  pi.b.stop();
}, 30_000);

test("picks made before the start and mid-thread reach the harness; a refused pick is said and nothing moves; the agent's own mode change shows", async () => {
  const { b, sessionId } = await chat("pi");
  await b.peer.request("session/set_model", { sessionId, modelId: "pi/beta" });
  await b.peer.request("session/set_mode", { sessionId, modeId: "plan" });
  await b.peer.request("session/set_config_option", { sessionId, configId: "effort", value: "high" });
  await b.peer.request("session/set_config_option", { sessionId, configId: "fast", value: "on" });
  const r = await prompt(b, sessionId, "!config");
  expect(b.text()).toBe("model=beta effort=high mode=plan fast=on");
  expect(threadOf(r)).toMatchObject({ agent: "pi", model: "beta", effort: "high", mode: "plan", config: { fast: "on" } });

  // Mid-thread: each pick is on the machine when its call answers, and the answer is what is in effect.
  const m = await b.peer.request<Pickers>("session/set_model", { sessionId, modelId: "pi/haiku" });
  expect(m.models.currentModelId).toBe("pi/haiku");
  expect(m.models.availableModels.map((x) => x.modelId)).toEqual(["pi/alpha", "pi/beta", "pi/haiku"]);
  expect((await b.peer.request<Pickers>("session/set_mode", { sessionId, modeId: "acceptEdits" })).modes.currentModeId).toBe("acceptEdits");
  await b.peer.request("session/set_config_option", { sessionId, configId: "effort", value: "low" });
  const f = await b.peer.request<Pickers>("session/set_config_option", { sessionId, configId: "fast", value: "off" });
  expect(f.configOptions.map((o) => [o.id, o.currentValue])).toEqual([["effort", "low"], ["fast", "off"]]); // prettier-ignore
  b.updates.length = 0;
  await prompt(b, sessionId, "!config");
  expect(b.text()).toBe("model=haiku effort=low mode=acceptEdits fast=off");
  expect(threadOf(r).options).toMatchObject({ model: "haiku", effort: "low", mode: "acceptEdits" });

  // A model the harness does not have: the reason comes back, and the picker stays.
  await expect(b.peer.request("session/set_model", { sessionId, modelId: "pi/nope" })).rejects.toThrow(/could not set model nope/);
  const still = await b.peer.request<Pickers>("session/load", { sessionId, cwd: "/tmp", mcpServers: [] });
  expect(still.models.currentModelId).toBe("pi/haiku");

  // The agent changes its own mode (a plan it left): cmux's chip follows.
  b.updates.length = 0;
  await prompt(b, sessionId, "!mode plan");
  await until(() => b.updates.find((u) => u.sessionUpdate === "current_mode_update"));
  expect(b.updates.find((u) => u.sessionUpdate === "current_mode_update")).toMatchObject({ currentModeId: "plan" });
  const opts = await until(() => b.updates.find((u) => u.sessionUpdate === "config_option_update"));
  expect((opts.configOptions as { id: string }[]).map((o) => o.id)).toEqual(["effort", "fast"]);
  b.stop();
}, 30_000);

test("a rich turn reaches cmux whole: plan, tool calls with diff, locations and terminal output, a subagent, usage, commands, and what has no mapping", async () => {
  let { b, sessionId } = await chat("pi");
  let r = await prompt(b, sessionId, "!rich");
  for (let i = 1; i < TRIES && !b.updates.some((u) => u.sessionUpdate === "tool_call_update" && u.toolCallId === "e1"); i++) {
    b.stop();
    ({ b, sessionId } = await chat("pi"));
    r = await prompt(b, sessionId, "!rich");
  }
  expect(r.stopReason).toBe("end_turn");
  // Token counts of the turn, and the adapter's own `_meta`, ride on the prompt's result.
  expect(r.usage).toEqual({ inputTokens: 10, outputTokens: 20, cachedReadTokens: 5, totalTokens: 35 });
  expect(r._meta).toMatchObject({ quota: { n: 1 } });
  const of = (kind: string, id?: string) => b.updates.filter((u) => u.sessionUpdate === kind && (id === undefined || u.toolCallId === id));

  expect(of("agent_thought_chunk")[0]).toMatchObject({ content: { type: "text", text: "thinking hard" }, messageId: "m1" });
  expect(of("plan").at(0)!.entries).toEqual([{ content: "Write the file", status: "in_progress", priority: "high" }, { content: "Run it", status: "pending", priority: "medium" }]); // prettier-ignore
  expect((of("plan").at(-1)!.entries as { status: string }[]).every((e) => e.status === "completed")).toBe(true);

  // The edit: one tool_call, then updates that end with the diff, its location, input and output.
  expect(of("tool_call", "e1")).toHaveLength(1);
  expect(of("tool_call", "e1")[0]).toMatchObject({ kind: "edit", status: "pending", title: "Edit", _meta: { claudeCode: { toolName: "Edit" } } });
  expect(of("tool_call_update", "e1").at(-1)).toMatchObject({
    status: "completed",
    title: "Edit note.txt",
    kind: "edit",
    content: [{ type: "diff", path: "/w/note.txt", oldText: "one", newText: "two" }],
    locations: [{ path: "/w/note.txt", line: 1 }],
    rawInput: { file_path: "/w/note.txt", old_string: "one", new_string: "two" },
    rawOutput: "updated",
    _meta: { claudeCode: { toolName: "Edit", toolResponse: { structuredPatch: [{ lines: ["-one", "+two"] }] } } },
  });

  // The command: its terminal, the output as it ran, and how it exited.
  expect(of("tool_call", "b1")[0]).toMatchObject({ kind: "execute", content: [{ type: "terminal", terminalId: "b1" }], _meta: { terminal_info: { terminal_id: "b1" } } });
  const b1 = of("tool_call_update", "b1");
  expect(b1.map((u) => ((u._meta as Json | undefined)?.terminal_output as { data: string } | undefined)?.data ?? "").join("")).toBe("hi\nthere\n");
  expect(b1.at(-1)).toMatchObject({ status: "completed", rawInput: { command: "echo hi" }, _meta: { terminal_exit: { terminal_id: "b1", exit_code: 0, signal: null } } });

  // The subagent's text and tool call name the Task call they run under.
  expect(of("agent_message_chunk").find((u) => u.content?.text === "sub says hi")).toMatchObject({ _meta: { claudeCode: { parentToolUseId: "task1" } } });
  expect(of("tool_call", "sub-read")[0]).toMatchObject({ kind: "read", status: "completed", content: [{ type: "content", content: { type: "text", text: "file body" } }], _meta: { claudeCode: { toolName: "Read", parentToolUseId: "task1" } } }); // prettier-ignore

  expect(of("usage_update")[0]).toMatchObject({ used: 1200, size: 200000, cost: { amount: 0.01, currency: "USD" }, _meta: { "_claude/model": "alpha-1" } });
  // (The bridge's own `session_info_update`s say where the thread is and carry no title: cmux-bridge-auth.test.ts.)
  expect(of("session_info_update").find((u) => u.title !== undefined)).toMatchObject({ title: "A rich turn", updatedAt: "2026-12-01T00:00:00Z" });
  expect(of("available_commands_update").at(-1)!.availableCommands).toEqual([
    { name: "compact", description: "Summarize the conversation", input: null },
    { name: "review", description: "Review changes", input: { hint: "optional instructions" } },
  ]);
  // Raw passthrough: an update kind the machine has no event for arrives as the harness sent
  // it, and an adapter's own notification under its own method, for this chat.
  expect(of("weird_update")[0]).toEqual({ sessionUpdate: "weird_update", payload: { a: 1 } });
  expect(b.notices).toEqual([{ method: "_fake/notice", params: { sessionId, note: "kept" } }]);
  expect(of("agent_message_chunk").at(-1)).toMatchObject({ content: { text: "rich done" }, messageId: "m2" });

  // A reload replays the same picture from the thread's log.
  b.stop();
  const again = bridge({ CMUX_CLOUD_V2_AGENT: "pi" });
  await again.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  await again.peer.request("session/load", { sessionId, cwd: "/tmp", mcpServers: [] });
  const e1 = again.updates.filter((u) => u.toolCallId === "e1");
  expect(e1[0]!.sessionUpdate).toBe("tool_call");
  expect(e1.at(-1)).toMatchObject({ status: "completed", content: [{ type: "diff", path: "/w/note.txt" }] });
  expect(again.updates.filter((u) => u.toolCallId === "b1").map((u) => ((u._meta as Json | undefined)?.terminal_output as { data: string } | undefined)?.data ?? "").join("")).toBe("hi\nthere\n"); // prettier-ignore
  again.stop();
}, 30_000);

test("a permission card carries the tool call's kind, diff, location and input, and the harness's own option kinds", async () => {
  const { b, sessionId } = await chat("pi");
  b.answers.pick = "always";
  expect((await prompt(b, sessionId, "!perm")).stopReason).toBe("end_turn");
  expect(b.answers.asked).toEqual([
    {
      sessionId,
      toolCall: {
        toolCallId: "perm1",
        title: "Write secret.txt",
        kind: "edit",
        status: "pending",
        content: [{ type: "diff", path: "secret.txt", oldText: null, newText: "s3" }],
        locations: [{ path: "secret.txt" }],
        rawInput: { file_path: "secret.txt" },
      },
      options: [
        { optionId: "allow", name: "Allow", kind: "allow_once" },
        { optionId: "always", name: "Always allow", kind: "allow_always" },
        { optionId: "reject", name: "Reject", kind: "reject_once" },
      ],
    },
  ]);
  expect(b.text()).toBe("perm:always");
  b.stop();
}, 30_000);

test("an ask-user question reaches cmux as a form and its answer reaches the agent; a client without forms gets the choices as a card", async () => {
  const { b, sessionId } = await chat("pi");
  b.answers.form = { question_0: "Postgres", question_1: ["Cache"] };
  expect((await prompt(b, sessionId, "!ask")).stopReason).toBe("end_turn");
  expect(b.answers.forms).toHaveLength(1);
  expect(b.answers.forms[0]).toMatchObject({
    sessionId,
    mode: "form",
    message: "Which database?",
    toolCallId: "ask1",
    requestedSchema: { properties: { question_0: { title: "Database", oneOf: [{ const: "Postgres", title: "Postgres", description: "Relational" }, { const: "SQLite", title: "SQLite" }] } } },
  });
  expect(b.text()).toBe('ask:accept:{"question_0":"Postgres","question_1":["Cache"]}');
  expect(b.answers.asked).toHaveLength(0);

  // A form left unanswered when the turn is cancelled: the machine's wait ends with it.
  b.answers.form = undefined;
  b.updates.length = 0;
  const running = prompt(b, sessionId, "!ask");
  await until(() => b.answers.forms.length === 2);
  b.peer.notify("session/cancel", { sessionId });
  expect((await running).stopReason).toBe("cancelled");
  b.stop();

  const plain = await chat("pi", false);
  plain.b.answers.pick = "SQLite";
  await prompt(plain.b, plain.sessionId, "!ask");
  expect(plain.b.answers.forms).toHaveLength(0);
  expect(plain.b.answers.asked[0]).toMatchObject({
    toolCall: { toolCallId: "ask1", title: "Which database?: Database" },
    options: [{ optionId: "Postgres", name: "Postgres" }, { optionId: "SQLite", name: "SQLite" }],
  });
  expect(plain.b.text()).toBe('ask:accept:{"question_0":"SQLite"}');
  plain.b.stop();
}, 30_000);

test("an image and a file in a prompt reach the agent as ACP blocks, in the first prompt and in a follow-up; cmux's context blocks stay here", async () => {
  const { b, sessionId } = await chat("pi");
  const blocks: Json[] = [
    { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
    { type: "resource", resource: { uri: "file:///Users/me/notes.md", text: "# hi", mimeType: "text/markdown" } },
    { type: "text", text: "this computer's tool servers", _meta: { acpmux: { context: true } } },
  ];
  const r = await prompt(b, sessionId, "!parts", blocks);
  expect(b.text()).toBe("images=1 resources=1 links=0");
  const users = () => app.store.events(threadOf(r).id).map((e) => e.ev).filter((e) => e.t === "user"); // prettier-ignore
  expect(users()[0]).toMatchObject({
    text: "!parts",
    content: [
      { type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" },
      { type: "file", name: "notes.md", text: "# hi", uri: "file:///Users/me/notes.md" },
    ],
  });
  b.updates.length = 0;
  await prompt(b, sessionId, "!parts", blocks.slice(0, 1));
  expect(b.text()).toBe("images=1 resources=0 links=0");
  expect(users()[1]).toMatchObject({ text: "!parts", content: [{ type: "image" }] });
  b.stop();
}, 30_000);

test("a steer goes into the running turn when the harness can take it; otherwise the turn is interrupted and the chat's prompt goes on with the steered one", async () => {
  // muse: the adapter has the steering extension.
  const into = await chat("muse");
  const probe = bridge();
  const init = await probe.peer.request<{ _meta: Json }>("initialize", { protocolVersion: 1, clientCapabilities: {} });
  expect(init._meta).toMatchObject({ steering: { supported: true } });
  probe.stop();
  const steering = (c: Awaited<ReturnType<typeof chat>>, text: string) =>
    c.b.peer.request<{ outcome: string }>("_session/steering", { sessionId: c.sessionId, prompt: [{ type: "text", text }], _meta: { steering: { idleBehavior: "promptRequired" } } });
  // No turn runs: cmux is told to send a prompt instead.
  expect(await steering(into, "too early")).toEqual({ outcome: "promptRequired" });
  const running = prompt(into.b, into.sessionId, "!slow 30");
  await until(() => into.b.text().includes("tick1"));
  expect(await steering(into, "go left")).toEqual({ outcome: "injected" });
  const done = await running;
  expect(done.stopReason).toBe("end_turn");
  expect(into.b.text()).toContain("steered:go left");
  const turns = (r: { _meta: Json }) => app.store.events(threadOf(r).id).map((e) => e.ev).filter((e) => e.t === "turn_end").map((e) => (e as { stop: string }).stop); // prettier-ignore
  expect(turns(done)).toEqual(["end_turn"]);
  into.b.stop();

  // pi: no extension. The machine cancels the turn and runs the steer next; cmux sees one prompt through both.
  const around = await chat("pi");
  const slow = prompt(around.b, around.sessionId, "!slow 400");
  await until(() => around.b.text().includes("tick1"));
  expect(await steering(around, "go right")).toEqual({ outcome: "injected" });
  const end = await slow;
  expect(end.stopReason).toBe("end_turn");
  expect(around.b.text()).toEndWith("go right");
  expect(around.b.text()).not.toContain("tick399");
  expect(turns(end)).toEqual(["cancelled", "end_turn"]);
  // And the chat takes its next prompt as usual.
  around.b.updates.length = 0;
  expect((await prompt(around.b, around.sessionId, "!history")).stopReason).toBe("end_turn");
  expect(around.b.text()).toBe("history=2");
  around.b.stop();
}, 30_000);

test("a chat started in no folder is told the repository picker unasked; a chat in a folder is told nothing", async () => {
  // gh that has one account and one repository.
  const gh = `${dir}/picker-gh`;
  await Bun.write(
    gh,
    `#!/bin/sh
if [ "$1 $2 $3" = "auth status --json" ]; then echo '{"hosts":{"github.com":[{"active":true,"host":"github.com","login":"octocat"}]}}'; exit 0; fi
if [ "$1 $2" = "auth token" ]; then echo ghp_person; exit 0; fi
if [ "$1" = "api" ]; then echo '[{"full_name":"octocat/hello","private":true,"default_branch":"main"}]'; exit 0; fi
exit 1
`,
  );
  Bun.spawnSync(["chmod", "+x", gh]);
  const home = `${dir}/agent-home-1`;
  await Bun.write(`${home}/.cmux-agent-home`, "");
  const b = bridge({ CMUX_CLOUD_V2_GH: gh, CMUX_CLOUD_V2_GITHUB_LOGIN: "on", CMUX_CLOUD_V2_STATE: `${dir}/picker-state/state` });
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const pickerOf = (u: Update) => ((u as unknown as { _meta?: Json })._meta?.["cmux.cloud"] as Json | undefined)?.githubPicker as Json | undefined;
  const made = await b.peer.request<Pickers & { _meta: Json }>("session/new", { cwd: home, mcpServers: [] });
  // Not in the answer: after it, as the chat's own update, and with no thread made.
  expect((made._meta["cmux.cloud"] as Json).githubPicker).toBeUndefined();
  const told = await until(() => b.updates.map(pickerOf).find((p) => p && !p.pending));
  expect(told).toMatchObject({
    accounts: [{ host: "github.com", user: "octocat", active: true }],
    carried: true,
    repos: [{ full_name: "octocat/hello", private: true, default_branch: "main" }],
  });
  expect(JSON.stringify(b.updates)).not.toContain("ghp_");
  expect((made._meta["cmux.cloud"] as Json).threadId).toBeNull();
  // The next such chat is told at once from what was kept.
  const before = b.updates.length;
  await b.peer.request("session/new", { cwd: home, mcpServers: [] });
  await until(() => b.updates.slice(before).map(pickerOf).find((p) => p && !p.pending));
  // A chat in a folder: nothing.
  const count = b.updates.filter(pickerOf).length;
  await b.peer.request("session/new", { cwd: "/tmp", mcpServers: [] });
  await Bun.sleep(300);
  expect(b.updates.filter(pickerOf).length).toBe(count);
  b.stop();
});
