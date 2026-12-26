import { expect } from "bun:test";
import { resolve } from "node:path";
import { type Json, RpcError, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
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
    const timeoutErr = await b.peer
      .request("session/load", { sessionId: "cv2_silent", cwd: "/tmp", mcpServers: [] })
      .then(() => undefined, (e: unknown) => e);
    expect(timeoutErr).toBeInstanceOf(RpcError);
    expect((timeoutErr as RpcError).message).toBe("Cloud did not answer within 0 s (the chat's thread). Try again.");
    expect((timeoutErr as RpcError).data).toMatchObject({ retryable: true, code: "cloud_timeout" });
    // Absent locally while Cloud times out on clientRef lookup -> retryable timeout, NOT `-32002 no session`.
    const missingTimeoutErr = await b.peer
      .request("session/load", { sessionId: "cv2_missing_offline", cwd: "/tmp", mcpServers: [] })
      .then(() => undefined, (e: unknown) => e);
    expect(missingTimeoutErr).toBeInstanceOf(RpcError);
    expect((missingTimeoutErr as RpcError).code).toBe(-32603);
    expect((missingTimeoutErr as RpcError).data).toMatchObject({ retryable: true, code: "cloud_timeout" });
    expect(await failure(b.peer.request("session/load", { sessionId: "cv2_none", cwd: "/tmp", mcpServers: [] }))).toBe("This Cloud chat no longer exists. Start a new chat to go on.");
    expect(Date.now() - t0).toBeLessThan(5000);
    b.stop();
  } finally {
    for (const h of held) h();
    await silent.stop(true);
  }
}, 30_000);

test("session/resume skips replaying prior history and still streams new turns live", async () => {
  const { b, sessionId, threadId } = await started();
  b.stop();

  const resumed = bridge();
  await init(resumed);
  await resumed.peer.request("session/resume", { sessionId, cwd: "/tmp", mcpServers: [] });
  // Zero replayed user or assistant messages from turn 1.
  expect(resumed.updates.filter((u) => u.sessionUpdate === "user_message_chunk" || u.sessionUpdate === "agent_message_chunk")).toHaveLength(0);
  // Next live turn still streams cleanly on the exact same thread.
  const r2 = await prompt(resumed, sessionId, "two");
  expect(r2.stopReason).toBe("end_turn");
  expect((r2._meta["cmux.cloud"] as { threadId: string }).threadId).toBe(threadId);
  expect(resumed.text()).toContain("two");
  resumed.stop();
}, 30_000);

test("timed-out session/load unsubscribes and ignores a late snapshot instead of streaming duplicates", async () => {
  const receivedOps: { op: string; threadId?: string; since?: number }[] = [];
  let pendingSocket: { send: (s: string) => void } | undefined;
  const slowSnap = Bun.serve({
    port: 0,
    fetch(req, server) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/live") {
        if (server.upgrade(req)) return undefined;
        return new Response("upgrade failed", { status: 400 });
      }
      if (url.pathname === "/v1/threads/th_slow") {
        return Response.json({
          thread: { id: "th_slow", agent: "echo", status: "idle", lastSeq: 20, createdAt: 1, updatedAt: 1 },
        });
      }
      return Response.json({ harnesses: [], offer: [] });
    },
    websocket: {
      message(ws, raw) {
        const msg = JSON.parse(String(raw)) as { op: string; threadId?: string; since?: number };
        receivedOps.push(msg);
        if (msg.op === "sub") {
          pendingSocket = ws;
        }
      },
    },
  });
  try {
    const state = `${dir}/state-late-snap`;
    await Bun.write(
      `${state}/sessions.json`,
      JSON.stringify({
        cv2_slow: { agent: "echo", mode: "default", size: "sm", createdAt: 1, threadId: "th_slow" },
      }),
    );
    const b = bridge({
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${slowSnap.port}`,
      CMUX_CLOUD_V2_STATE: state,
      CMUX_CLOUD_V2_LOAD_WAIT_MS: "250",
    });
    await init(b);
    const err = await b.peer
      .request("session/load", { sessionId: "cv2_slow", cwd: "/tmp", mcpServers: [] })
      .then(() => undefined, (e: unknown) => e);
    expect(err).toBeInstanceOf(RpcError);
    expect((err as RpcError).message).toContain("the chat's log");
    expect((err as RpcError).data).toMatchObject({ retryable: true, code: "cloud_timeout" });

    // Give the unsub frame a moment to arrive, then send a late snapshot over the socket anyway
    // (as if it was already in flight before the server processed `unsub`).
    await Bun.sleep(100);
    expect(receivedOps.some((m) => m.op === "unsub" && m.threadId === "th_slow")).toBe(true);
    pendingSocket!.send(
      JSON.stringify({
        op: "snapshot",
        threadId: "th_slow",
        thread: { id: "th_slow", agent: "echo", status: "idle", lastSeq: 20, createdAt: 1, updatedAt: 1 },
        events: [
          { seq: 1, at: 1, ev: { t: "user", text: "old prompt" } },
          { seq: 2, at: 2, ev: { t: "text", text: "old reply" } },
        ],
      }),
    );
    await Bun.sleep(150);
    // Late snapshot must be dropped, not streamed as live updates.
    expect(b.updates.filter((u) => u.sessionUpdate === "user_message_chunk" || u.sessionUpdate === "agent_message_chunk")).toHaveLength(0);

    // Now test `session/resume` against the same thread: it must subscribe near `lastSeq` (20), not from 0.
    receivedOps.length = 0;
    const resumeReq = b.peer.request("session/resume", { sessionId: "cv2_slow", cwd: "/tmp", mcpServers: [] });
    for (let i = 0; i < 40 && !receivedOps.some((m) => m.op === "sub"); i++) await Bun.sleep(10);
    const resumeSub = receivedOps.find((m) => m.op === "sub");
    expect(resumeSub).toMatchObject({ op: "sub", threadId: "th_slow", since: 12 });
    pendingSocket!.send(
      JSON.stringify({
        op: "snapshot",
        threadId: "th_slow",
        thread: { id: "th_slow", agent: "echo", status: "idle", lastSeq: 20, createdAt: 1, updatedAt: 1 },
        events: [],
      }),
    );
    await resumeReq;
    b.stop();
  } finally {
    await slowSnap.stop(true);
  }
}, 30_000);

test("SessionStore never clobbers another bridge process's threadId update on disk", () => {
  const path = `${dir}/store-race/sessions.json`;
  const storeA = new SessionStore(path);
  storeA.put("cv2_a", { agent: "claude", mode: "default", size: "sm", chat: "chat-a", createdAt: 1 });
  storeA.put("cv2_b", { agent: "claude", mode: "default", size: "sm", chat: "chat-b", createdAt: 2 });

  // Bridge B starts later, sees cv2_b without threadId, then updates cv2_b with its threadId.
  const storeB = new SessionStore(path);
  storeB.put("cv2_b", { agent: "claude", mode: "default", size: "sm", chat: "chat-b", threadId: "th_b", createdAt: 2 });

  // Bridge A (which cached the old cv2_b without threadId) writes its own cv2_a update.
  storeA.put("cv2_a", { agent: "claude", mode: "default", size: "sm", chat: "chat-a", threadId: "th_a", createdAt: 1 });

  // Bridge B's threadId for cv2_b must survive on disk and be visible to Bridge A.
  expect(storeA.get("cv2_b")?.threadId).toBe("th_b");
  expect(storeA.byChat("chat-b", "cv2_other")?.record.threadId).toBe("th_b");
  const storeC = new SessionStore(path);
  expect(storeC.get("cv2_a")?.threadId).toBe("th_a");
  expect(storeC.get("cv2_b")?.threadId).toBe("th_b");
});

const LOST = "Cloud lost your Claude sign-in while this was running, so the work stopped. Your message is still here.";
type Refused = { code: string; message: string; details: Json } | null;
const refusalIn = (meta: unknown) => (meta as { "cmux.cloud"?: { refusal: Refused } } | undefined)?.["cmux.cloud"]?.refusal;
/** What the bridge last said of the chat's refusal, in an answer or on its own. */
const saidRefusal = (b: ReturnType<typeof bridge>) => b.updates.map((u) => refusalIn(u._meta)).filter((r) => r !== undefined).at(-1);
/** This computer's own login, as a command prints it; without, it has none. */
const LOGIN = { CMUX_CLOUD_V2_CREDENTIALS_COMMAND: JSON.stringify(["echo", JSON.stringify({ env: { CLAUDE_CODE_OAUTH_TOKEN: "login-TEST" } })]) };
/** As the control plane ends a turn whose login it does not hold (model-route.ts failLogin). */
const loseLogin = (threadId: string) => {
  app.control.append(threadId, { t: "error", message: "no login", code: "cloud_model_login_needed", details: { family: "anthropic", reason: "missing" } });
  app.control.cancel(threadId);
};
/** The chat as Claude's, which is what a login here is for (the thread's own agent stays the echo). */
const asClaude = async (sessionId: string) => {
  const file = `${dir}/state/sessions.json`;
  const all = (await Bun.file(file).json()) as Record<string, Json>;
  all[sessionId] = { ...all[sessionId], agent: "claude" };
  await Bun.write(file, JSON.stringify(all));
};
async function reopened(sessionId: string, env: Record<string, string>, method = "session/load") {
  const b = bridge(env);
  await init(b);
  await b.peer.request(method, { sessionId, cwd: "/tmp", mcpServers: [] });
  return b;
}
/** A turn at work that ends for want of the login. */
async function lostUnder(b: ReturnType<typeof bridge>, sessionId: string, threadId: string) {
  const before = b.text().length;
  const running = prompt(b, sessionId, "word ".repeat(600));
  for (let i = 0; i < 200 && b.text().length === before; i++) await Bun.sleep(20);
  loseLogin(threadId);
  const r = await running;
  return { stop: r.stopReason, refusal: refusalIn(r._meta), text: b.text().slice(before) };
}

test("a turn that stopped for want of the login while nobody was here is said when the chat opens again on a computer that has it", async () => {
  const { b, sessionId, threadId } = await started();
  b.stop();
  await asClaude(sessionId);
  loseLogin(threadId);
  for (const method of ["session/load", "session/resume"]) {
    const again = await reopened(sessionId, LOGIN, method);
    for (let i = 0; i < 150 && !saidRefusal(again); i++) await Bun.sleep(20);
    expect(saidRefusal(again)).toEqual({ code: "cloud_setup_required", message: LOST, details: { family: "claude", reason: "missing", held: true } });
    if (method === "session/resume") expect(refusalIn((await prompt(again, sessionId, "Continue"))._meta)).toBeNull();
    again.stop();
  }
  // The chat went on: nothing is left to say.
  const later = await reopened(sessionId, LOGIN);
  await Bun.sleep(500);
  expect(saidRefusal(later) ?? null).toBeNull();
  later.stop();
}, 30_000);

test("a login lost under a turn: Continue where this computer has it; without one, Set up Cloud, also after Continue", async () => {
  const { b, sessionId, threadId } = await started();
  b.stop();
  await asClaude(sessionId);
  const has = await reopened(sessionId, LOGIN);
  const lost = await lostUnder(has, sessionId, threadId);
  expect([lost.stop, lost.refusal]).toEqual(["end_turn", { code: "cloud_setup_required", message: LOST, details: { family: "claude", reason: "missing", held: true } }]);
  expect(lost.text).toEndWith(`\n\n${LOST}`);
  has.stop();

  // Signed out since, or another computer: nothing promises that Continue helps, and a turn sent all the same ends in Set up Cloud.
  const none = await reopened(sessionId, {});
  await Bun.sleep(500);
  expect(saidRefusal(none) ?? null).toBeNull();
  const again = await lostUnder(none, sessionId, threadId);
  expect(again.refusal).toEqual({ code: "cloud_setup_required", message: "no login", details: { family: "claude", reason: "missing" } });
  expect(again.text).not.toContain("Cloud lost");
  none.stop();
}, 30_000);
