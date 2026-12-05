import { expect } from "bun:test";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { OpError, Ops } from "../packages/client/src/ops.ts";
import { afterAll, beforeAll, type Plane, start, test } from "./plane.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A chat whose Cloud side is gone or silent, as cmux meets it when it wakes the chat: the bridge
// answers every request in words and in time. cmux gives an agent's start 90 s; a bridge that
// waited for ever on a deleted machine made the chat one that never opened ("agent_start did not
// finish within 90s", again and again).

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-gone-test");
let app: Plane;
const kept: Record<string, string | undefined> = {};
const stops: (() => void)[] = [];

beforeAll(async () => {
  for (const [k, v] of Object.entries({ ECHO_TOKEN_MS: "5" })) {
    kept[k] = process.env[k];
    process.env[k] = v;
  }
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, linkWaitMs: 400, development: false, apiToken: "tok-test" });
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

type Update = { sessionUpdate: string; content?: { text?: string } } & Json;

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
  const updates: Update[] = [];
  peer.onNotify = (method, params) => {
    if (method === "session/update") updates.push(params.update as Update);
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
  const text = () => updates.filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content?.text ?? "").join(""); // prettier-ignore
  stops.push(() => proc.kill());
  return { peer, updates, text, stop: () => proc.kill() };
}

const prompt = (b: ReturnType<typeof bridge>, sessionId: string, text: string) =>
  b.peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
const init = (b: ReturnType<typeof bridge>) => b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
const failure = (p: Promise<unknown>) => p.then(() => "answered", (e: Error) => e.message); // prettier-ignore
const GONE = "This chat's machine was deleted, and the chat ended with it. Start a new chat to go on.";

/** A chat that has had one turn, with its thread and machine. */
async function started() {
  const b = bridge();
  await init(b);
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const r = await prompt(b, sessionId, "one");
  expect(r.stopReason).toBe("end_turn");
  const threadId = (r._meta["cmux.cloud"] as { threadId: string }).threadId;
  return { b, sessionId, threadId, machineId: app.control.getThread(threadId)!.machineId! };
}

test("a chat whose machine was deleted: a prompt and a pick are answered at once, and the chat says it ended", async () => {
  const { b, sessionId, threadId, machineId } = await started();
  await app.control.deleteMachine(machineId);
  // The thread is in its end state, and says why.
  expect(app.control.getThread(threadId)!.status).toBe("error");
  expect(app.control.events(threadId).at(-1)!.ev).toMatchObject({ t: "error", code: "cloud_machine_deleted", message: GONE });

  // The routes that reach the machine answer, with the code: they waited for ever for a machine that never dials in.
  const t0 = Date.now();
  for (const [route, body] of [["prompt", { text: "x" }], ["config", { mode: "plan" }], ["steer", { text: "x" }]] as const) { // prettier-ignore
    const res = await fetch(`${app.url}/v1/threads/${threadId}/${route}`, { method: "POST", headers: { authorization: "Bearer tok-test", "content-type": "application/json" }, body: JSON.stringify(body) });
    expect(res.status).toBe(410);
    expect(await res.json()).toMatchObject({ error: GONE, code: "cloud_machine_deleted" });
  }
  await expect(app.control.exec(machineId, ["true"])).rejects.toThrow(GONE);
  expect(Date.now() - t0).toBeLessThan(2000);
  // The command line's send says the same, with the code (it said "the chat failed to start").
  const sent = await new Ops(new CloudClient({ baseUrl: app.url, token: "tok-test" })).chatSend({ thread: threadId, text: "x", wait: true }).then(() => undefined, (e: OpError) => e); // prettier-ignore
  expect(sent).toMatchObject({ message: GONE, details: { status: 410, backend_code: "cloud_machine_deleted" } });
  // Said once in the chat, however often it is asked.
  expect(app.control.events(threadId).filter((e) => e.ev.t === "error")).toHaveLength(1);

  // The open chat: the prompt's answer is Cloud's words, as a turn that ended.
  const before = b.text();
  expect((await prompt(b, sessionId, "two")).stopReason).toBe("end_turn");
  expect(b.text().slice(before.length)).toBe(GONE);
  // A pick the chat has already is no request at all; another one fails in the same words.
  await b.peer.request("session/set_mode", { sessionId, modeId: "default" });
  expect(await failure(b.peer.request("session/set_mode", { sessionId, modeId: "plan" }))).toBe(GONE);
  b.stop();

  // cmux wakes the chat (a new bridge, `session/load`): it opens, with its history and its last word.
  const again = bridge();
  await init(again);
  const t1 = Date.now();
  await again.peer.request("session/load", { sessionId, cwd: "/tmp", mcpServers: [] });
  await again.peer.request("session/set_mode", { sessionId, modeId: "default" });
  expect(Date.now() - t1).toBeLessThan(5000);
  expect(again.text()).toEndWith(GONE);
  expect((await prompt(again, sessionId, "three")).stopReason).toBe("end_turn");
  expect(again.text()).toEndWith(GONE + GONE);
  again.stop();
}, 30_000);

test("a machine that never dials in again: the request is refused in words, not left waiting", async () => {
  const { b, threadId, machineId } = await started();
  // A machine with a record and no agent on the line (one that did not come back from pause).
  const inner = app.control as unknown as { machines: Map<string, { id: string }> };
  inner.machines.set("m_ghost", { ...inner.machines.get(machineId)!, id: "m_ghost" });
  (app.control.getThread(threadId) as { machineId: string }).machineId = "m_ghost";
  const res = await fetch(`${app.url}/v1/threads/${threadId}/config`, { method: "POST", headers: { authorization: "Bearer tok-test", "content-type": "application/json" }, body: JSON.stringify({ mode: "plan" }) });
  expect(res.status).toBe(503);
  expect(await res.json()).toMatchObject({ code: "cloud_machine_unreachable", error: "This chat's machine did not answer. Try again in a moment." });
  b.stop();
  inner.machines.delete("m_ghost");
}, 30_000);

test("a Cloud that never answers, and a thread it no longer has: opening the chat fails in words within the wait", async () => {
  // A plane that takes every request and answers none; `/v1/threads/th_none` it answers 404.
  const held: (() => void)[] = [];
  const silent = Bun.serve({
    port: 0,
    fetch(req) {
      if (new URL(req.url).pathname === "/v1/threads/th_none") return Response.json({ error: "not found" }, { status: 404 });
      return new Promise<Response>((r) => held.push(() => r(new Response("late"))));
    },
  });
  try {
    const state = `${dir}/state-silent`;
    await Bun.write(
      `${state}/sessions.json`,
      JSON.stringify({
        cv2_silent: { agent: "echo", mode: "default", size: "sm", createdAt: 1, threadId: "th_silent" },
        cv2_none: { agent: "echo", mode: "default", size: "sm", createdAt: 1, threadId: "th_none" },
      }),
    );
    const b = bridge({ CMUX_CLOUD_V2_URL: `http://127.0.0.1:${silent.port}`, CMUX_CLOUD_V2_STATE: state, CMUX_CLOUD_V2_LOAD_WAIT_MS: "300" });
    await init(b);
    const t0 = Date.now();
    expect(await failure(b.peer.request("session/load", { sessionId: "cv2_silent", cwd: "/tmp", mcpServers: [] }))).toBe("Cloud did not answer within 0 s (the chat's thread). Try again.");
    expect(await failure(b.peer.request("session/load", { sessionId: "cv2_none", cwd: "/tmp", mcpServers: [] }))).toBe("This Cloud chat no longer exists. Start a new chat to go on.");
    expect(Date.now() - t0).toBeLessThan(5000);
    b.stop();
  } finally {
    for (const h of held) h();
    await silent.stop(true);
  }
}, 30_000);
