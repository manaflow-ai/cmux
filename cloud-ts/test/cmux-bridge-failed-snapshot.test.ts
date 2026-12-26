import { afterAll, expect, test } from "bun:test";
import { resolve } from "node:path";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A thread's snapshot can be the only word that a turn failed: the thread said `error` before the bridge subscribed, or
// while its socket was down, and no `thread` message follows a state that no longer changes. A bridge that took the
// snapshot and waited on showed a chat at work for good. The plane here answers what each test tells it to.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-failed-snapshot");
const stops: (() => void)[] = [];
afterAll(() => {
  for (const s of stops) s();
  removeDir(dir);
});

type Ev = { t: string } & Json;
type Sock = { send(s: string): void };

/** A plane with one thread, `th`, last at `seq` with `status`; `subbed` answers each subscription. */
async function chat(name: string, seq: number, status: string, subbed: (send: (m: Json) => void, since: number, n: number) => void) {
  const prompts: string[] = [];
  const raw: [number, Ev][] = [];
  const reads: number[] = [];
  let sock: Sock | undefined;
  let subs = 0;
  /** While set, a prompt's own answer waits for it. */
  const held: { until?: Promise<void> } = {};
  const thread = (st = status, last = seq) => ({ id: "th", agent: "echo", status: st, lastSeq: last, createdAt: 1, updatedAt: 1, marks: {} });
  const send = (m: Json) => sock!.send(JSON.stringify(m));
  const plane = Bun.serve({
    port: 0,
    async fetch(req, server) {
      const url = new URL(req.url);
      if (url.pathname === "/v1/threads/th/events") {
        const since = Number(url.searchParams.get("since"));
        reads.push(since);
        return Response.json({ events: raw.filter(([n]) => n > since).map(([seq, ev]) => ({ seq, ts: seq, ev })) });
      }
      if (url.pathname === "/v1/live") return server.upgrade(req) ? undefined : new Response("no upgrade", { status: 400 });
      if (url.pathname === "/v1/threads/th" && req.method === "GET") return Response.json({ thread: thread() });
      if (url.pathname === "/v1/threads" && req.method === "POST") return Response.json({ thread: thread("starting", 0) });
      if (url.pathname.startsWith("/v1/threads/th/") && req.method === "POST") {
        const body = (await req.json().catch(() => ({}))) as { text?: string };
        if (url.pathname.endsWith("/prompt")) {
          prompts.push(body.text ?? "");
          await held.until;
          return Response.json({ promptId: "p1" });
        }
        return Response.json({ ok: true });
      }
      return Response.json({ harnesses: [], offer: [] });
    },
    websocket: {
      message(ws, raw) {
        const m = JSON.parse(String(raw)) as { op: string; since?: number };
        if (m.op !== "sub") return;
        sock = ws;
        subbed(send, m.since ?? 0, ++subs);
      },
    },
  });
  const state = `${dir}/${name}`;
  await Bun.write(`${state}/sessions.json`, JSON.stringify({ cv2_x: { agent: "echo", mode: "default", size: "sm", createdAt: 1, threadId: "th" } }));
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "ignore",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${plane.port}`,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: state,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_GIT_IDENTITY: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
    },
  });
  stops.push(() => (proc.kill(), plane.stop(true)));
  const peer = new RpcPeer((line) => (proc.stdin.write(line), proc.stdin.flush()));
  const said: string[] = [];
  const idle = Promise.withResolvers<void>();
  peer.onNotify = (method, p) => {
    const u = p.update as { sessionUpdate?: string; content?: { text?: string }; _meta?: { "cmux.cloud"?: { status?: string } } } | undefined;
    if (u?.sessionUpdate === "session_info_update" && u._meta?.["cmux.cloud"]?.status === "idle") idle.resolve();
    if (method === "session/update" && u?.sessionUpdate === "agent_message_chunk") said.push(u.content?.text ?? "");
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (let r = await reader.read(); !r.done; r = await reader.read()) peer.feed(dec.decode(r.value, { stream: true }));
  })();
  await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const snapshot = (st: string, events: [number, Ev][]) =>
    send({ op: "snapshot", threadId: "th", thread: thread(st, events.at(-1)?.[0] ?? seq), events: events.map(([n, ev]) => ({ seq: n, at: n, ev })) });
  const event = (n: number, ev: Ev) => send({ op: "event", threadId: "th", e: { seq: n, at: n, ev } });
  const ask = (sessionId = "cv2_x") =>
    peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: "again" }] }).then(
      (r) => r.stopReason,
      (e: Error) => `failed: ${e.message}`,
    );
  const open = (how: "load" | "resume") => peer.request(`session/${how}`, { sessionId: "cv2_x", cwd: "/tmp", mcpServers: [] });
  const fresh = async () => (await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] })).sessionId;
  return { prompts, raw, reads, said, idle: idle.promise, snapshot, event, ask, open, fresh, held, drop: () => (sock as unknown as { close(): void }).close() };
}

const within = <T>(p: Promise<T>, ms = 8000) => Promise.race([p, Bun.sleep(ms).then(() => "still at work" as const)]);
async function until(f: () => boolean, ms = 8000) {
  for (const end = Date.now() + ms; !f(); await Bun.sleep(5)) if (Date.now() > end) throw new Error("timeout");
}

test("a new chat refused before the bridge listens: the snapshot ends the prompt in Cloud's words", async () => {
  const c = await chat("refused", 0, "starting", () =>
    c.snapshot("error", [
      [1, { t: "user", text: "again" }],
      [2, { t: "error", message: "Claude is not set up for Cloud.", code: "cloud_setup_required", details: { family: "claude" } }],
    ]),
  );
  expect(await within(c.ask(await c.fresh()))).toBe("end_turn");
  expect(c.said.join("")).toContain("Claude is not set up for Cloud");
}, 20_000);

test("a failure told by the snapshot after a lost connection ends the prompt with its reason", async () => {
  const c = await chat("dropped", 2, "idle", (_send, _since, n) =>
    n === 1 ? c.snapshot("idle", []) : c.snapshot("error", [[4, { t: "error", message: "the machine was lost" }]]),
  );
  await c.open("resume");
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  c.event(3, { t: "user", text: "again" });
  c.drop();
  expect(await within(ended)).toBe("failed: the machine was lost");
}, 20_000);

test("a chat that failed before can be asked again: its old error does not end the new prompt", async () => {
  let subs = 0;
  const c = await chat("again", 4, "error", (_send, _since, n) => {
    subs = n;
    c.snapshot("error", []);
  });
  await c.open("resume");
  let release = () => {};
  c.held.until = new Promise((r) => (release = r));
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  c.drop(); // back before Cloud has the prompt: the thread still says its old error
  await until(() => subs === 2);
  expect(await within(ended, 300)).toBe("still at work");
  release();
  c.event(5, { t: "text", text: "hello" });
  c.event(6, { t: "turn_end", stop: "end_turn" });
  c.event(7, { t: "status", status: "idle" });
  expect(await within(ended)).toBe("end_turn");
  expect(c.said.join("")).toBe("hello");
}, 20_000);

test("a chat opened again after its running turn failed ends that turn too", async () => {
  const c = await chat("reopened", 2, "idle", (_send, _since, n) => {
    if (n === 1) return c.snapshot("idle", []);
    c.snapshot("error", [
      [3, { t: "user", text: "again" }],
      [4, { t: "error", message: "the machine was lost" }],
    ]);
  });
  await c.open("resume");
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  await Bun.sleep(100); // the prompt's own answer is on its way
  await c.open("load");
  expect(await within(ended)).toBe("failed: the machine was lost");
}, 20_000);

test("a start without an id belongs only to a prompt already waiting at that start", async () => {
  const c = await chat("unnamed", 2, "working", () => c.snapshot("working", []));
  await c.open("resume");
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  c.event(3, { t: "turn_start" });
  c.event(4, { t: "user", text: "again", id: "p1" });
  c.event(5, { t: "turn_end", stop: "cancelled" });
  c.event(6, { t: "turn_start" });
  c.event(7, { t: "text", text: "second" });
  c.event(8, { t: "turn_end", stop: "end_turn" });
  expect(await within(ended)).toBe("end_turn");
  expect(c.said.join("")).toBe("second");
}, 20_000);

test("a logged prompt whose harness fails before turn_start still reports the failure", async () => {
  const c = await chat("no-start", 2, "idle", () => c.snapshot("idle", []));
  await c.open("resume");
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  c.event(3, { t: "user", text: "again", id: "p1" });
  c.event(4, { t: "error", message: "harness failed" });
  c.event(5, { t: "turn_end", stop: "error" });
  c.event(6, { t: "status", status: "idle" });
  expect(await within(ended)).toBe("failed: harness failed");
}, 20_000);

test("an earlier cancellation seen after resume cannot finish a queued prompt", async () => {
  const c = await chat("cancel-before", 2, "working", () => c.snapshot("working", []));
  await c.open("resume");
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  c.event(3, { t: "user", text: "again", id: "p1" });
  c.event(4, { t: "queue", items: [{ id: "p1", text: "again" }] });
  c.event(5, { t: "turn_end", stop: "cancelled" });
  c.event(6, { t: "status", status: "idle" });
  c.event(7, { t: "turn_start", id: "p1" });
  c.event(8, { t: "text", text: "second" });
  c.event(9, { t: "turn_end", stop: "end_turn" });
  expect(await within(ended)).toBe("end_turn");
  expect(c.said.join("")).toBe("second");
}, 20_000);

for (const id of ["p1", "other"]) {
  test(`an empty queue before cancellation only stops the removed prompt (removed ${id}, sent p1)`, async () => {
    const c = await chat(`removed-${id}`, 2, "working", () => c.snapshot("working", []));
    await c.open("resume");
    const release = Promise.withResolvers<void>();
    c.held.until = release.promise;
    const ended = c.ask();
    await until(() => c.prompts.length === 1);
    c.event(3, { t: "user", text: "again", id: "p1" });
    c.event(4, { t: "user", text: "again", id: "other" });
    c.event(5, { t: "queue", items: [{ id, text: "again" }] });
    c.event(6, { t: "queue", items: [] });
    c.event(7, { t: "turn_end", stop: "cancelled" });
    c.event(8, { t: "status", status: "idle" });
    await c.idle; // The bridge saw the full cancellation before HTTP identified its prompt.
    release.resolve();
    if (id !== "p1") {
      expect(await within(ended, 500)).toBe("still at work");
      c.event(9, { t: "turn_start", id: "p1" });
      c.event(10, { t: "text", text: "mine" });
      c.event(11, { t: "turn_end", stop: "end_turn" });
    }
    expect(await within(ended)).toBe(id === "p1" ? "cancelled" : "end_turn");
    expect(c.reads).toEqual([]);
  }, 20_000);
}

test("a compacted Stop after reconnect cannot cancel a different prompt with the same text", async () => {
  const tail: [number, Ev][] = [
    [6, { t: "queue", items: [] }],
    [7, { t: "turn_end", stop: "cancelled" }],
    [8, { t: "status", status: "idle" }],
  ];
  const c = await chat("different-queue", 2, "working", (_send, _since, n) => {
    if (n === 1) return c.snapshot("working", []);
    c.snapshot("idle", [[3, { t: "user", id: "p1", text: "again" }], [4, { t: "user", id: "other", text: "again" }], ...tail]);
  });
  c.raw.push([5, { t: "queue", items: [{ id: "other", text: "again" }] }], ...tail);
  await c.open("resume");
  const ended = c.ask();
  await until(() => c.prompts.length === 1);
  c.drop();
  await until(() => c.reads.length > 0);
  expect(await within(ended, 500)).toBe("still at work");
  expect(c.reads).toEqual([4]);
  c.event(9, { t: "turn_start", id: "p1" });
  c.event(10, { t: "text", text: "mine" });
  c.event(11, { t: "turn_end", stop: "end_turn" });
  expect(await within(ended)).toBe("end_turn");
  expect(c.said).toEqual(["mine"]);
}, 20_000);
