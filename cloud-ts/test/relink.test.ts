import { expect, setSystemTime, test } from "bun:test";
import type { FromMachine, StoredEvent, ThreadInfo, ToMachine } from "@cloud-ts/protocol";
import { MODEL_LOGIN_EVENT, MODEL_LOGIN_NEEDED_CODE, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import type { Control } from "../server/control/src/control.ts";
import type { MachineDriver } from "../server/control/src/drivers/types.ts";
import { modelRoute } from "../server/control/src/features/model-route.ts";
import { start } from "../server/control/src/main.ts";
import { cloudContext } from "../apps/cmux-bridge/src/cli-cloud.ts";
import { removeDir, tempDir } from "./tmp.ts";

// What a chat needs again after its machine's link dropped, its agent restarted, or the control plane lost its
// memory (a restart; on the edge, a deploy or an eviction): the session's start, the last message taken from the
// machine, and the person's own model login.

/** A driver whose machines are whatever the test says on their links. */
const idle = (): MachineDriver => ({
  name: "idle",
  capabilities: { pause: false, snapshot: false, resize: false, exec: false },
  async create() {
    return { providerId: `p-${Math.random().toString(36).slice(2, 8)}` };
  },
  async pause() {},
  async resume() {},
  async snapshot() {
    return { snapshotId: "" };
  },
  async destroy() {},
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

/** A machine's side of a link the test holds: what the plane sent on it. */
function fakeLink(c: Control, machineId: string) {
  const got: ToMachine[] = [];
  const link = c.onMachineOpen(machineId, (m) => got.push(m));
  const say = (m: FromMachine) => c.onMachineMessage(machineId, link, m);
  return {
    got,
    link,
    say,
    hello: () => say({ op: "hello", machineId, version: 1, warm: {} }),
    close: () => c.onMachineClose(machineId, link),
    starts: () => got.filter((m) => m.op === "session.start"),
  };
}

const errors = (c: Control, id: string) => c.events(id).filter((e) => e.ev.t === "error") as (StoredEvent & { ev: { t: "error"; message: string; code?: string; details?: Record<string, unknown> } })[];

test("prompt delivery across overlapping links uses the same ID and expires after two minutes", async () => {
  const dataDir = tempDir("prompt-overlap");
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  try {
    const c = app.control;
    const { id, sessionId } = c.createThread({ agent: "echo" });
    const machineId = await until(() => c.getThread(id)?.machineId);
    const dial = () => {
      const socket = fakeLink(c, machineId);
      socket.say({ op: "hello", machineId, version: 1, warm: {}, takesOnce: true });
      return { ...socket, prompts: () => socket.got.flatMap((m) => m.op === "session.prompt" ? [m.mid] : []) };
    };
    const old = dial();
    await until(() => old.starts().length === 1);
    old.say({ op: "session.ready", sessionId, warmHit: false, ms: 1, seq: ["boot", 1] });
    const now = Date.now();
    setSystemTime(now);
    const first = await c.prompt(id, "first");
    expect(old.prompts()).toEqual([first]);
    // Lost confirmation. At the inclusive boundary a new socket gets the same
    // delivery. An acknowledgement arriving late makes subsequent dials quiet.
    setSystemTime(now + 120_000);
    const current = dial();
    expect(current.prompts()).toEqual([first]);
    old.say({ op: "session.got", mid: first });
    const began: FromMachine = { op: "session.event", sessionId, seq: ["boot", 2], ev: { t: "turn_start", id: first } };
    current.say(began);
    current.say({ op: "session.event", sessionId, seq: ["boot", 3], ev: { t: "text", text: "one" } });
    old.say(began);
    expect(c.events(id).filter(({ ev }) => ev.t === "turn_start")).toHaveLength(1);
    current.say({ op: "session.event", sessionId, seq: ["boot", 4], ev: { t: "turn_end", stop: "end_turn" } });
    old.close();
    const next = dial();
    expect(next.prompts()).toEqual([]);
    current.close();
    const last = await c.prompt(id, "last");
    expect(last).not.toBe(first);
    expect(next.prompts()).toEqual([last]);
    setSystemTime(now + 240_001);
    const back = dial();
    expect(back.prompts()).toEqual([]);
    expect(c.events(id).flatMap(({ ev }) => ev.t === "user" ? [ev.id] : [])).toEqual([first, last]);
  } finally {
    setSystemTime();
    await app.stop();
    removeDir(dataDir);
  }
});

test("a session start sent into a link that died goes again when the machine links again, and never after the session is ready", async () => {
  const dataDir = tempDir("relink-start");
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  try {
    const c = app.control;
    const t = c.createThread({ agent: "echo", prompt: "hi", env: { A: "1" } });
    const machineId = await until(() => c.getThread(t.id)!.machineId);
    const first = fakeLink(c, machineId);
    first.hello();
    await until(() => first.starts().length === 1);
    expect(c.getThread(t.id)!.marks.session_sent).toBeDefined();
    // The link died with the start in flight; the agent dials again and never saw it.
    first.close();
    const second = fakeLink(c, machineId);
    second.hello();
    expect(second.starts()).toEqual(first.starts());
    // A third link before the answer: once more, the same request.
    second.close();
    const third = fakeLink(c, machineId);
    third.hello();
    expect(third.starts()).toEqual(first.starts());
    third.say({ op: "session.ready", sessionId: t.sessionId, warmHit: false, ms: 5, seq: ["e1", 1] });
    expect(c.getThread(t.id)!.marks.session_ready).toBeDefined();
    third.close();
    const fourth = fakeLink(c, machineId);
    fourth.hello();
    expect(fourth.starts()).toEqual([]);
    // What the plane has of this machine's messages, said on each hello.
    expect(fourth.got.find((m) => m.op === "link.seq")).toEqual({ op: "link.seq", seq: ["e1", 1], terms: {} });
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});

test("the agent runs a start it is sent twice only once: joined while it starts, answered once it runs", async () => {
  const dataDir = tempDir("relink-agent");
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [] });
  try {
    const c = app.control;
    const starts: ToMachine[] = [];
    const sends = new Map<string, (m: ToMachine) => void>();
    const open = c.onMachineOpen.bind(c);
    // Every session start goes out twice in a row, as after a relink in the middle of one.
    c.onMachineOpen = (id, send, sendBin, close) => {
      sends.set(id, send);
      return open(
        id,
        (m) => {
          send(m);
          if (m.op !== "session.start") return;
          starts.push(m);
          send(m);
        },
        sendBin,
        close,
      );
    };
    const t = c.createThread({ agent: "echo", prompt: "Reply with exactly: once" });
    await until(() => c.getThread(t.id)!.marks.turn_end !== undefined, 20_000);
    await Bun.sleep(300);
    const turns = () => c.events(t.id).filter((e) => e.ev.t === "turn_end").length;
    const said = () =>
      c
        .events(t.id)
        .map((e) => (e.ev.t === "text" ? e.ev.text : ""))
        .join("");
    expect(starts).toHaveLength(1);
    expect(turns()).toBe(1);
    expect(said()).toBe("once");
    // And once more after the session runs (the plane never heard it was ready): answered, not run again.
    const readyBefore = c.getThread(t.id)!.marks.session_ready;
    await Bun.sleep(20);
    sends.get(c.getThread(t.id)!.machineId!)!(starts[0]!);
    await until(() => c.getThread(t.id)!.marks.session_ready !== readyBefore);
    await Bun.sleep(300);
    expect(turns()).toBe(1);
    expect(said()).toBe("once");
    // The session is the same one: a follow-up runs on it.
    await c.prompt(t.id, "Reply with exactly: twice");
    await until(() => turns() === 2);
    expect(said()).toBe("oncetwice");
  } finally {
    app.stop();
    removeDir(dataDir);
  }
}, 40_000);

test("a plane that restarted knows the last message it took from a machine, and ends a start it can no longer send", async () => {
  const dataDir = tempDir("relink-restart");
  let app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  try {
    let c = app.control;
    const t = c.createThread({ agent: "echo", prompt: "hi" });
    const machineId = await until(() => c.getThread(t.id)!.machineId);
    const a = fakeLink(c, machineId);
    a.hello();
    await until(() => a.starts().length === 1);
    a.say({ op: "session.event", sessionId: t.sessionId, ev: { t: "text", text: "a" }, seq: ["ep", 7] });
    app.stop();

    app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
    c = app.control;
    const b = fakeLink(c, machineId);
    b.hello();
    // The agent sends what came after 7 again, and nothing twice.
    expect(b.got.find((m) => m.op === "link.seq")).toEqual({ op: "link.seq", seq: ["ep", 7], terms: {} });
    b.say({ op: "session.event", sessionId: t.sessionId, ev: { t: "text", text: "a" }, seq: ["ep", 7] });
    b.say({ op: "session.event", sessionId: t.sessionId, ev: { t: "text", text: "b" }, seq: ["ep", 8] });
    expect(c.events(t.id).filter((e) => e.ev.t === "text")).toHaveLength(2);
    // The start's request is gone with the old plane's memory: nothing is sent again...
    expect(b.starts()).toEqual([]);
    const inner = c as unknown as { endLostStarts(graceMs?: number): void };
    // ...the agent may still answer on its own for a while...
    inner.endLostStarts(60_000);
    expect(c.getThread(t.id)!.status).toBe("starting");
    // ...and after that the thread says so in the code a client offers Retry for.
    inner.endLostStarts(1);
    expect(c.getThread(t.id)!.status).toBe("error");
    const [e] = errors(c, t.id);
    expect(e!.ev.code).toBe("cloud_start_failed");
    expect(e!.ev.details).toEqual({ retryable: true });
    // Once.
    inner.endLostStarts(1);
    expect(errors(c, t.id)).toHaveLength(1);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});

test("a session the agent answered after the plane restarted is ready, with its mark", async () => {
  const dataDir = tempDir("relink-ready");
  let app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  try {
    let c = app.control;
    const t = c.createThread({ agent: "echo" });
    const machineId = await until(() => c.getThread(t.id)!.machineId);
    const a = fakeLink(c, machineId);
    a.hello();
    await until(() => a.starts().length === 1);
    app.stop();
    app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
    c = app.control;
    const b = fakeLink(c, machineId);
    b.hello();
    b.say({ op: "session.ready", sessionId: t.sessionId, warmHit: false, ms: 5, seq: ["ep", 1] });
    expect(c.getThread(t.id)!.marks.session_ready).toBeGreaterThanOrEqual(0);
    (c as unknown as { endLostStarts(graceMs?: number): void }).endLostStarts(1);
    expect(c.getThread(t.id)!.status).not.toBe("error");
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});

// ---------- the person's own model login ----------

const OWN = "own-claude-login-SECRET-relink";
const seen: string[] = [];
let upstreamStatus = 200;
const upstream = Bun.serve({
  port: 0,
  async fetch(req) {
    if (req.method === "HEAD") return new Response(null, { status: 404 });
    seen.push(req.headers.get("authorization") ?? req.headers.get("x-api-key") ?? "");
    await req.text();
    if (upstreamStatus !== 200) return Response.json({ type: "error", error: { type: "authentication_error", message: "bad login" } }, { status: upstreamStatus });
    return Response.json({ type: "message", model: "claude-test", content: [{ type: "text", text: "ok" }], usage: { input_tokens: 1, output_tokens: 1 } });
  },
});

async function ownLoginPlane(dataDir: string, waitMs: number) {
  const mr = modelRoute();
  const env: Record<string, string | undefined> = { CLOUD_TS_ANTHROPIC_UPSTREAM: `http://127.0.0.1:${upstream.port}`, CLOUD_TS_MODEL_LOGIN_WAIT_MS: String(waitMs) };
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [mr], driver: idle, env });
  return { app, mr };
}
const call = (url: string, token: string, thread: ThreadInfo, signal?: AbortSignal) =>
  fetch(`${url}/v1/model/anthropic/v1/messages`, {
    method: "POST",
    headers: { "content-type": "application/json", authorization: `Bearer ${token}`, [MODEL_ROUTE_THREAD_HEADER]: thread.id },
    body: JSON.stringify({ model: "m" }),
    signal,
  });
const asked = (c: Control, id: string) => c.events(id).filter((e) => e.ev.t === "raw" && e.ev.kind === MODEL_LOGIN_EVENT);

/** A thread on the person's own login, its session started on a fake machine, and the route token that session got. */
async function ownThread(app: Awaited<ReturnType<typeof start>>) {
  const c = app.control;
  const r = (await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "claude", prompt: "hi", credentials: { env: { CLAUDE_CODE_OAUTH_TOKEN: OWN } } }) }).then((x) => x.json())) as {
    thread: ThreadInfo;
  };
  const t = r.thread;
  const machineId = await until(() => c.getThread(t.id)!.machineId);
  const m = fakeLink(c, machineId);
  m.hello();
  const sent = (await until(() => m.starts()[0])) as Extract<ToMachine, { op: "session.start" }>;
  m.say({ op: "session.ready", sessionId: t.sessionId, warmHit: false, ms: 1, seq: ["ep", 1] });
  return { thread: t, machineId, token: sent.env!.ANTHROPIC_AUTH_TOKEN!, link: m };
}

test("a plane that restarted asks for the chat's own model login on the thread, and the agent's model call goes on when it comes", async () => {
  const dataDir = tempDir("relink-login");
  let { app } = await ownLoginPlane(dataDir, 5000);
  try {
    const { thread, token, machineId } = await ownThread(app);
    seen.length = 0;
    expect((await call(app.url, token, thread)).status).toBe(200);
    expect(seen).toEqual([`Bearer ${OWN}`]);
    expect(asked(app.control, thread.id)).toHaveLength(0);
    app.stop();

    // The plane's memory is gone, and the login with it; the route token and the thread are in its store.
    ({ app } = await ownLoginPlane(dataDir, 5000));
    const c = app.control;
    fakeLink(c, machineId).hello();
    seen.length = 0;
    const pending = call(app.url, token, thread);
    const second = call(app.url, token, thread);
    const [ask] = await until(() => {
      const a = asked(c, thread.id);
      return a.length ? a : null;
    });
    expect((ask!.ev as { data: unknown }).data).toEqual({ state: "needed", family: "anthropic", reason: "missing" });
    expect(seen).toEqual([]);
    // A client that holds the login sends it again.
    const put = await fetch(`${app.url}/v1/model-route/threads/${thread.id}/credentials`, { method: "PUT", body: JSON.stringify({ env: { CLAUDE_CODE_OAUTH_TOKEN: OWN } }) });
    expect(put.status).toBe(200);
    expect((await pending).status).toBe(200);
    expect((await second).status).toBe(200);
    expect(seen).toEqual([`Bearer ${OWN}`, `Bearer ${OWN}`]);
    // Asked once for both calls, and nothing failed.
    expect(asked(c, thread.id)).toHaveLength(1);
    expect(errors(c, thread.id)).toEqual([]);
    // Nothing of the login is in the thread's log.
    expect(JSON.stringify(c.events(thread.id))).not.toContain(OWN);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});

test("a command waiting on the chat sends the login again when the plane asks, and the agent's call goes on", async () => {
  const dataDir = tempDir("relink-cli");
  let { app } = await ownLoginPlane(dataDir, 5000);
  try {
    const { thread, token, machineId } = await ownThread(app);
    app.stop();
    ({ app } = await ownLoginPlane(dataDir, 5000));
    const c = app.control;
    const m = fakeLink(c, machineId);
    m.hello();
    // The CLI's own context: its login is the one this process runs on (the environment source).
    const cli = cloudContext({ CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "local", CLAUDE_CODE_OAUTH_TOKEN: OWN, CMUX_CLOUD_V2_STATE: `${dataDir}/cli-state` });
    const waiting = cli.ops.chatSend({ thread: thread.id, text: "again", wait: true, timeout_s: 8 });
    const prompts = () => m.got.filter((x) => x.op === "session.prompt");
    // As a machine does: a turn's first word is that it took the prompt.
    const begins = (seq: number) => m.say({ op: "session.event", sessionId: thread.sessionId, ev: { t: "turn_start", id: prompts().at(-1)!.promptId }, seq: ["ep", seq] });
    await until(() => prompts().length === 1);
    begins(2);
    seen.length = 0;
    // The agent calls the model for that turn; the plane holds no login, asks on the thread, and the command answers.
    const res = await call(app.url, token, thread);
    expect(res.status).toBe(200);
    expect(seen).toEqual([`Bearer ${OWN}`]);
    expect(asked(c, thread.id)).toHaveLength(1);
    m.say({ op: "session.event", sessionId: thread.sessionId, ev: { t: "text", text: "done" }, seq: ["ep", 3] });
    m.say({ op: "session.event", sessionId: thread.sessionId, ev: { t: "turn_end", stop: "end_turn" }, seq: ["ep", 4] });
    const out = (await waiting) as { state?: string; reply?: string };
    expect(out.state).toBe("ended");
    expect(out.reply).toBe("done");
    expect(JSON.stringify(out)).not.toContain(OWN);

    // A command that begins to watch after the plane asked (the agent's call is already waiting) answers too.
    await fetch(`${app.url}/v1/model-route/threads/${thread.id}/credentials`, { method: "PUT", body: JSON.stringify({ env: { CLAUDE_CODE_OAUTH_TOKEN: OWN }, expiresAt: Date.now() - 1000 }) });
    await c.prompt(thread.id, "third");
    await until(() => prompts().length === 2);
    begins(5);
    seen.length = 0;
    const held = call(app.url, token, thread);
    await until(() => asked(c, thread.id).length === 2);
    const late = cli.ops.chatState({ thread: thread.id, wait_s: 8 });
    expect((await held).status).toBe(200);
    expect(seen).toEqual([`Bearer ${OWN}`]);
    m.say({ op: "session.event", sessionId: thread.sessionId, ev: { t: "turn_end", stop: "end_turn" }, seq: ["ep", 6] });
    expect(((await late) as { state?: string }).state).toBe("ended");
  } finally {
    app.stop();
    removeDir(dataDir);
  }
}, 20_000);

test("when no login comes the turn ends with a code a client acts on, instead of the agent sitting at its sign-in", async () => {
  const dataDir = tempDir("relink-nologin");
  let { app } = await ownLoginPlane(dataDir, 150);
  try {
    const { thread, token, machineId } = await ownThread(app);
    app.stop();
    ({ app } = await ownLoginPlane(dataDir, 150));
    const c = app.control;
    const m = fakeLink(c, machineId);
    m.hello();
    seen.length = 0;
    const t0 = Date.now();
    const res = await call(app.url, token, thread);
    expect(res.status).toBe(401);
    expect(Date.now() - t0).toBeGreaterThanOrEqual(140);
    expect(seen).toEqual([]);
    const [e] = errors(c, thread.id);
    expect(e!.ev.code).toBe(MODEL_LOGIN_NEEDED_CODE);
    expect(e!.ev.details).toEqual({ family: "anthropic", reason: "missing" });
    // The agent's turn is stopped: it would only ask again.
    expect(m.got.some((x) => x.op === "session.cancel" && x.sessionId === thread.sessionId)).toBe(true);
    // The agent's retries of the same turn fail at once and say nothing more.
    const t1 = Date.now();
    expect((await call(app.url, token, thread)).status).toBe(401);
    expect(Date.now() - t1).toBeLessThan(120);
    expect(errors(c, thread.id)).toHaveLength(1);
    // The login sent with the next prompt is taken, and calls go through again.
    await fetch(`${app.url}/v1/model-route/threads/${thread.id}/credentials`, { method: "PUT", body: JSON.stringify({ env: { CLAUDE_CODE_OAUTH_TOKEN: OWN } }) });
    expect((await call(app.url, token, thread)).status).toBe(200);
  } finally {
    app.stop();
    removeDir(dataDir);
  }
});

test("a call the agent gave up on stops waiting and ends no turn; a login the provider refuses is said on the thread and ends the turn", async () => {
  const dataDir = tempDir("relink-abort");
  let { app } = await ownLoginPlane(dataDir, 2000);
  try {
    const { thread, token, machineId } = await ownThread(app);
    upstreamStatus = 401;
    expect((await call(app.url, token, thread)).status).toBe(401);
    upstreamStatus = 200;
    expect((asked(app.control, thread.id)[0]!.ev as { data: { reason: string } }).data.reason).toBe("rejected");
    // The refused call ended the turn, saying whose login it was, with the code a client shows its sign-in for.
    expect(errors(app.control, thread.id).map((e) => [e.ev.code, e.ev.details])).toEqual([["cloud_model_login_needed", { family: "anthropic", reason: "rejected" }]]);
    app.stop();
    ({ app } = await ownLoginPlane(dataDir, 2000));
    const c = app.control;
    fakeLink(c, machineId).hello();
    const abort = new AbortController();
    const pending = call(app.url, token, thread, abort.signal).catch(() => null);
    await until(() => asked(c, thread.id).length === 2);
    abort.abort();
    await pending;
    await Bun.sleep(100);
    expect(errors(c, thread.id)).toHaveLength(1); // the refusal's, and none for the call given up on
  } finally {
    app.stop();
    upstream.stop(true);
    removeDir(dataDir);
  }
});
test("a superseded link cannot reset the replacement's cursor or change its session", async () => {
  const dataDir = tempDir("stale-link");
  const app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  try {
    const c = app.control;
    const { id, sessionId } = c.createThread({ agent: "echo" });
    const machineId = await until(() => c.getThread(id)?.machineId);
    const old = fakeLink(c, machineId);
    old.hello();
    await until(() => old.starts().length === 1);
    old.say({ op: "session.ready", sessionId, warmHit: false, ms: 1, seq: ["old", 1] });
    const first = await c.prompt(id, "first");
    const began: FromMachine = { op: "session.event", sessionId, seq: ["old", 2], ev: { t: "turn_start", id: first } };
    old.say(began);
    const current = fakeLink(c, machineId);
    current.hello();
    current.say({ op: "session.ready", sessionId, warmHit: false, ms: 1, acpSessionId: "current", resumed: true, seq: ["new", 1] });
    const text: FromMachine = { op: "session.event", sessionId, seq: ["new", 2], ev: { t: "text", text: "one" } };
    current.say(text);
    old.say(began);
    old.say({ op: "session.ready", sessionId, warmHit: false, ms: 1, acpSessionId: "stale", seq: ["old", 3] });
    old.say({ op: "session.event", sessionId, ev: { t: "turn_end", stop: "cancelled" } });
    old.close();
    current.say(text);
    current.say({ op: "session.event", sessionId, seq: ["new", 3], ev: { t: "turn_end", stop: "end_turn" } });
    const log = c.events(id).map(({ ev }) => ev);
    expect(log.filter((e) => e.t === "turn_start")).toHaveLength(1);
    expect(log.filter((e) => e.t === "text")).toEqual([{ t: "text", text: "one" }]);
    expect(log.filter((e) => e.t === "turn_end")).toEqual([{ t: "turn_end", stop: "end_turn" }]);
    expect(c.getThread(id)?.acpSessionId).toBe("current");
  } finally {
    await app.stop();
    removeDir(dataDir);
  }
});

test("a submission receipt survives restart without a turn result and ends with its thread", async () => {
  const dataDir = tempDir("submission-restart");
  const boot = () => start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  let app = await boot();
  try {
    const { id, sessionId } = app.control.createThread({ agent: "echo" });
    const machine = await until(() => app.control.getThread(id)?.machineId);
    const a = fakeLink(app.control, machine);
    a.hello();
    await until(() => a.starts().length === 1);
    a.say({ op: "session.ready", sessionId, warmHit: false, ms: 1 });
    const content = [{ type: "text" as const, text: "part" }];
    const extra = { submissionId: "one", content };
    const first = await app.control.prompt(id, "retry", extra);
    expect(a.got.filter((m) => m.op === "session.prompt")).toHaveLength(1);
    await app.stop();
    app = await boot();
    const back = fakeLink(app.control, machine);
    back.hello();
    const c = app.control;
    expect(await c.prompt(id, "retry", extra)).toBe(first);
    await expect(c.prompt(id, "retry", { ...extra, content: [] })).rejects.toThrow("different prompt");
    await expect(c.prompt(id, "retry", { ...extra, steer: true })).rejects.toThrow("different prompt");
    await expect(c.prompt(id, "retry", { submissionId: "" })).rejects.toThrow("invalid submissionId");
    expect(back.got.filter((m) => m.op === "session.prompt")).toHaveLength(0);
    expect(c.events(id).filter(({ ev }) => ev.t === "user")).toHaveLength(1);
    // Legacy sends without an operation ID still mean two intentional prompts.
    expect(await c.prompt(id, "retry")).not.toBe(await c.prompt(id, "retry"));
    back.say({ op: "session.event", sessionId, ev: { t: "status", status: "idle" } });
    expect(c.deleteThread(id)).toBe("deleted");
    expect(app.store.submission(id, "one")).toBeUndefined();
    expect(app.sql.get("SELECT seq FROM prompt_submissions WHERE thread_id = ?", id)).toBeFalsy();
  } finally {
    await app.stop();
    removeDir(dataDir);
  }
});

test("only the dispatching process may receive an unconfirmed submission again", async () => {
  const dataDir = tempDir("submission-epoch");
  const boot = () => start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [], driver: idle });
  let app = await boot();
  try {
    const { id, sessionId } = app.control.createThread({ agent: "echo" });
    const machineId = await until(() => app.control.getThread(id)?.machineId);
    const dial = (epoch?: string) => {
      const socket = fakeLink(app.control, machineId);
      socket.say({ op: "hello", machineId, version: 1, warm: {}, takesOnce: true, epoch });
      return { ...socket, sent: () => socket.got.flatMap((m) => m.op === "session.prompt" ? [m.mid] : []) };
    };
    const old = dial("one");
    await until(() => old.starts().length === 1);
    old.say({ op: "session.ready", sessionId, warmHit: false, ms: 1, seq: ["one", 1] });
    const key = { submissionId: "committed" };
    const first = await app.control.prompt(id, "write", key);
    expect(old.sent()).toEqual([first]);
    const current = dial("one");
    expect(current.sent()).toEqual([first]);
    expect(current.got.find((m) => m.op === "session.prompt")).toMatchObject({ retryEpoch: "one" });
    // No receipt reached Control. The process might have finished the tool.
    await app.stop();
    app = await boot();
    const replacement = dial("two");
    expect(replacement.sent()).toEqual([]);
    replacement.say({ op: "session.event", sessionId, seq: ["one", 2], ev: { t: "text", text: "old" } });
    replacement.say({ op: "session.event", sessionId, seq: ["two", 1], ev: { t: "text", text: "new" } });
    expect(app.control.events(id).flatMap(({ ev }) => ev.t === "text" ? [ev.text] : [])).toEqual(["new"]);
    expect(await app.control.prompt(id, "write", key)).toBe(first);
    expect(replacement.sent()).toEqual([]);
    const next = await app.control.prompt(id, "write", { submissionId: "intentional" });
    expect(replacement.sent()).toEqual([next]);
    expect(dial().sent()).toEqual([]);
  } finally {
    await app.stop();
    removeDir(dataDir);
  }
});
