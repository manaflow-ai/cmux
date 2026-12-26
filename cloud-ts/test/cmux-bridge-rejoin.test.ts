import { expect } from "bun:test";
import { writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";
import { removeDir, tempDir } from "./tmp.ts";

// cmux relaunched: its agent daemon starts a new bridge for each chat and asks it to load the chat's
// session. A chat reopened in the app's first seconds found no sign-in to read, its load failed, and the
// daemon went on in a new session with the conversation as text: the chat's next prompt made a new
// thread on another machine, without its folder (seen in the cloud-v2-v15 dev build).

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-rejoin-test");
let app: Plane;
const kept: Record<string, string | undefined> = {};
const stops: (() => void)[] = [];

beforeAll(async () => {
  for (const [k, v] of Object.entries({ ECHO_TOKEN_MS: "5" })) {
    kept[k] = process.env[k];
    process.env[k] = v;
  }
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
});
afterAll(() => {
  for (const s of stops) s();
  app.stop();
  for (const [k, v] of Object.entries(kept)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  removeDir(dir);
});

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
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_GIT_IDENTITY: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
      ...env,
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
  stops.push(() => proc.kill());
  return { peer, stop: () => proc.kill() };
}

type B = ReturnType<typeof bridge>;
const init = (b: B) => b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
const prompt = (b: B, sessionId: string, blocks: Json[]) => b.peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: blocks });
const threadOf = (r: { _meta: Json }) => (r._meta["cmux.cloud"] as { threadId: string }).threadId;
const said = (threadId: string) => app.control.events(threadId).flatMap((e) => (e.ev.t === "user" ? [(e.ev as { text: string }).text] : []));
const RESTORED = { type: "text", text: '<restored_transcript note="acpmux restored this conversation on a new agent session; tool state was not restored">\nuser: one\n</restored_transcript>\n' };

/** A chat of cmux's (`chat` is the daemon's id for it) that has had one turn; its bridge is gone again. */
async function chatWithATurn(chat: string) {
  const b = bridge({ ACPMUX_SESSION_ID: chat });
  await init(b);
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const threadId = threadOf(await prompt(b, sessionId, [{ type: "text", text: "one" }]));
  b.stop();
  return { sessionId, threadId, machineId: app.control.getThread(threadId)!.machineId! };
}

test("a new bridge loads the chat's session, and the next prompt goes to the chat's own thread", async () => {
  const { sessionId, threadId, machineId } = await chatWithATurn("chat-load");
  const b = bridge({ ACPMUX_SESSION_ID: "chat-load" });
  await init(b);
  await b.peer.request("session/load", { sessionId, cwd: "/tmp", mcpServers: [] });
  expect(threadOf(await prompt(b, sessionId, [{ type: "text", text: "two" }]))).toBe(threadId);
  expect(said(threadId)).toEqual(["one", "two"]);
  expect(app.control.getThread(threadId)!.machineId).toBe(machineId);
});

test("a load asked before cmux's sign-in can be read waits for it", async () => {
  const { sessionId, threadId } = await chatWithATurn("chat-early");
  const ready = `${dir}/signed-in`;
  const b = bridge({ ACPMUX_SESSION_ID: "chat-early", CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["sh", "-c", `test -f ${ready} && echo tok-test`]) });
  await init(b);
  setTimeout(() => writeFileSync(ready, ""), 1500);
  await b.peer.request("session/load", { sessionId, cwd: "/tmp", mcpServers: [] });
  expect(threadOf(await prompt(b, sessionId, [{ type: "text", text: "two" }]))).toBe(threadId);
});

test("a chat cmux restored on a new session goes on in its own thread, on its machine, without the transcript", async () => {
  const { sessionId, threadId, machineId } = await chatWithATurn("chat-restored");
  const threads = app.control.listThreads().length;
  const b = bridge({ ACPMUX_SESSION_ID: "chat-restored" });
  await init(b);
  const fresh = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  expect(fresh.sessionId).not.toBe(sessionId);
  expect(threadOf(await prompt(b, fresh.sessionId, [RESTORED, { type: "text", text: "two" }]))).toBe(threadId);
  expect(said(threadId)).toEqual(["one", "two"]);
  expect(app.control.getThread(threadId)!.machineId).toBe(machineId);
  expect(app.control.listThreads()).toHaveLength(threads);
  // The session after that one is the chat's too.
  b.stop();
  const c = bridge({ ACPMUX_SESSION_ID: "chat-restored" });
  await init(c);
  await c.peer.request("session/load", { sessionId: fresh.sessionId, cwd: "/tmp", mcpServers: [] });
  expect(threadOf(await prompt(c, fresh.sessionId, [{ type: "text", text: "three" }]))).toBe(threadId);
});

test("another chat's restored transcript (a fork onto Cloud) starts a thread of its own", async () => {
  const { threadId } = await chatWithATurn("chat-parent");
  const b = bridge({ ACPMUX_SESSION_ID: "chat-fork" });
  await init(b);
  const fresh = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const forked = threadOf(await prompt(b, fresh.sessionId, [RESTORED, { type: "text", text: "two" }]));
  expect(forked).not.toBe(threadId);
  expect(said(forked)[0]).toContain("<restored_transcript");
});

test("an explicitly bound chat (_meta.acpmux.chatId) rejoins its original thread even without <restored_transcript>", async () => {
  const { sessionId, threadId, machineId } = await chatWithATurn("chat-bound-no-transcript");
  const threads = app.control.listThreads().length;

  // Simulate a detached replacement session that was later reopened after a daemon restart
  // without `<restored_transcript>` in the prompt (the exact restart-after-fallback bug).
  const b = bridge({ ACPMUX_SESSION_ID: "chat-bound-no-transcript" });
  await init(b);
  const fresh = await b.peer.request<{ sessionId: string }>("session/new", {
    cwd: "/tmp",
    mcpServers: [],
    _meta: { acpmux: { chatId: "chat-bound-no-transcript" } },
  });
  expect(fresh.sessionId).not.toBe(sessionId);
  b.stop();

  // Reopen in a fresh bridge via `session/resume`, then prompt with NO `<restored_transcript>`.
  const c = bridge({ ACPMUX_SESSION_ID: "chat-bound-no-transcript" });
  await init(c);
  await c.peer.request("session/resume", {
    sessionId: fresh.sessionId,
    cwd: "/tmp",
    mcpServers: [],
    _meta: { acpmux: { chatId: "chat-bound-no-transcript" } },
  });
  expect(threadOf(await prompt(c, fresh.sessionId, [{ type: "text", text: "two" }]))).toBe(threadId);
  expect(said(threadId)).toEqual(["one", "two"]);
  expect(app.control.getThread(threadId)!.machineId).toBe(machineId);
  expect(app.control.listThreads()).toHaveLength(threads);

  // A fork with its own explicit chatId still creates its own thread.
  const d = bridge({ ACPMUX_SESSION_ID: "chat-bound-fork" });
  await init(d);
  const fork = await d.peer.request<{ sessionId: string }>("session/new", {
    cwd: "/tmp",
    mcpServers: [],
    _meta: { acpmux: { chatId: "chat-bound-fork" } },
  });
  expect(threadOf(await prompt(d, fork.sessionId, [{ type: "text", text: "forked" }]))).not.toBe(threadId);
});

// Two bridges opened the same draft before either sent a prompt. One starts it and disconnects.
// A second start under the same clientRef returns the old thread without delivering the new prompt.
for (const method of ["session/load", "session/resume"]) {
  test(`${method}: a draft started by the other bridge answers the next prompt exactly once`, async () => {
    const original = bridge();
    const reopened = bridge();
    await Promise.all([init(original), init(reopened)]);
    const args = { cwd: "/tmp", mcpServers: [] };
    const { sessionId } = await original.peer.request<{ sessionId: string }>("session/new", args);
    await reopened.peer.request(method, { sessionId, ...args });

    const [first, second] = method === "session/load" ? [reopened, original] : [original, reopened];
    const threadId = threadOf(await prompt(first, sessionId, [{ type: "text", text: "one" }]));
    const machineId = app.control.getThread(threadId)!.machineId!;
    expect(machineId).toBeTruthy();
    first.stop();
    const threads = app.control.listThreads().length;
    // cmux repeats the mode when opening a chat. Saving it must not erase the other bridge's binding.
    if (method === "session/load") await second.peer.request("session/set_mode", { sessionId, modeId: "default" });
    let reply = "";
    second.peer.onNotify = (name, params) => {
      const update = params.update as { sessionUpdate: string; content?: { text?: string } };
      if (name === "session/update" && update.sessionUpdate === "agent_message_chunk") reply += update.content?.text ?? "";
    };
    const answer = await prompt(second, sessionId, [{ type: "text", text: "two" }]);
    expect(answer.stopReason).toBe("end_turn");
    expect(threadOf(answer)).toBe(threadId);
    expect(reply).toBe("echo: two");
    expect(said(threadId)).toEqual(["one", "two"]);
    expect(app.control.events(threadId).filter((e) => e.ev.t === "turn_end")).toHaveLength(2);
    expect(app.control.getThread(threadId)!.machineId).toBe(machineId);
    expect(app.control.listThreads()).toHaveLength(threads);
    const meta = answer._meta["cmux.cloud"] as { terminalArgv: string[] };
    expect(meta.terminalArgv.slice(-4)).toEqual(["--thread", threadId, "--machine", machineId]);
    second.stop();
  }, 30_000);
}
