import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { connect, createServer, type Server, type Socket } from "node:net";
import { resolve } from "node:path";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { compact } from "../server/control/src/db.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A prompt of cmux's ends with its own turn also when the bridge did not see that turn begin: its connection to Cloud
// dropped behind the prompt, or the chat was loaded again meanwhile and its log came as history.

const dir = tempDir("bridge-turn-relink");
const kept = { first: process.env.ECHO_FIRST_TOKEN_MS, word: process.env.ECHO_TOKEN_MS };
let app: Awaited<ReturnType<typeof start>>;
let proxy: Server;
let proc: Bun.Subprocess<"pipe", "pipe", "inherit">;
let peer: RpcPeer;
let said = "";
/** The bridge's live sockets. While `deaf`, nothing Cloud says reaches the bridge over them. */
const sockets = new Set<Socket>();
let deaf = false;

beforeAll(async () => {
  Object.assign(process.env, { ECHO_FIRST_TOKEN_MS: "300", ECHO_TOKEN_MS: "20" });
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
  proxy = createServer((c) => {
    const up = connect(Number(new URL(app.url).port), "127.0.0.1");
    for (const s of [c, up]) s.on("error", () => {});
    c.on("close", () => {
      sockets.delete(c);
      up.destroy();
    });
    up.on("close", () => c.destroy());
    c.once("data", (head: Buffer) => {
      up.write(head);
      const live = /^upgrade: websocket/im.test(head.toString("latin1"));
      if (live) sockets.add(c);
      c.on("data", (d) => void up.write(d));
      up.on("data", (d) => {
        if (!(live && deaf)) c.write(d);
      });
    });
  });
  await new Promise<void>((r) => proxy.listen(0, "127.0.0.1", r));
  ({ proc, peer } = await launch("state", (text) => { said += text; }));
}, 60_000);

async function launch(state: string, onText?: (text: string) => void, onQuestion?: () => void) {
  const users: string[] = [];
  let idle = 0;
  let transcript = "";
  let reply = "";
  const proc = Bun.spawn(["bun", resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts")], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${(proxy.address() as { port: number }).port}`,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: `${dir}/${state}`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_GIT_IDENTITY: "off",
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
    },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  peer.onNotify = (method, params) => {
    const u = params.update as { sessionUpdate: string; content?: { text?: string }; _meta?: { "cmux.cloud"?: { status?: string } } } | undefined;
    if (method !== "session/update") return;
    if (u?.sessionUpdate === "session_info_update" && u._meta?.["cmux.cloud"]?.status === "idle") idle++;
    if (u?.sessionUpdate === "user_message_chunk") {
      users.push(u.content?.text ?? "");
      transcript += `[user:${u.content?.text}]`;
    }
    if (u?.sessionUpdate === "agent_message_chunk") {
      const text = u.content?.text ?? "";
      reply += text;
      transcript += text;
      onText?.(text);
    }
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (let r = await reader.read(); !r.done; r = await reader.read()) peer.feed(dec.decode(r.value, { stream: true }));
  })();
  if (onQuestion) peer.onRequest = (name) => {
    if (name !== "elicitation/create") throw new Error(name);
    onQuestion();
    return new Promise(() => {});
  };
  await peer.request("initialize", { protocolVersion: 1, clientCapabilities: onQuestion ? { elicitation: {} } : {} });
  return { proc, peer, users, idle: () => idle, reply: () => reply, transcript: () => transcript };
}
afterAll(() => {
  proc.kill();
  proxy.close();
  app.stop();
  removeDir(dir);
  for (const [k, v] of [["ECHO_FIRST_TOKEN_MS", kept.first], ["ECHO_TOKEN_MS", kept.word]] as const)
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
});
beforeEach(() => {
  deaf = false;
  said = "";
});

async function until(what: string, f: () => boolean, ms = 30_000) {
  for (const end = Date.now() + ms; !f(); await Bun.sleep(5)) if (Date.now() > end) throw new Error(`not in ${ms} ms: ${what}`);
}
/** An answer that never comes fails the test, and says which. */
const within = <T>(what: string, p: Promise<T>) => Promise.race([p, Bun.sleep(25_000).then(() => Promise.reject(new Error(`${what} never ended`)))]);
type Answer = { stopReason: string; _meta: Record<string, unknown> };
/** A chat with one answered turn, and how to send it the next prompt. */
async function chat() {
  const { sessionId } = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const send = (words: string) =>
    within(`the prompt "${words.slice(0, 20)}"`, peer.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text: `Reply with exactly: ${words}` }] }));
  const first = await send("one");
  const { threadId } = first._meta["cmux.cloud"] as { threadId: string };
  const count = (t: string) => app.store.events(threadId).filter((e) => e.ev.t === t).length;
  return { sessionId, send, count };
}
const cut = () => {
  for (const s of sockets) s.destroy();
  deaf = false;
};
const words = Array.from({ length: 60 }, (_, i) => `w${i}`).join(" "); // over a second at 20 ms a word

test("the connection drops behind the prompt and its turn ends meanwhile", async () => {
  const c = await chat();
  deaf = true;
  const second = c.send("two");
  await until("the second turn's end", () => c.count("turn_end") === 2);
  cut();
  expect((await second).stopReason).toBe("end_turn");
  expect(said).toBe("onetwo");
}, 60_000);

test("the connection drops behind the prompt and is back while its turn runs", async () => {
  const c = await chat();
  deaf = true;
  const second = c.send(words);
  await until("the second turn", () => c.count("turn_start") === 2);
  cut();
  expect((await second).stopReason).toBe("end_turn");
  expect(said).toBe(`one${words}`);
  expect((await c.send("three")).stopReason).toBe("end_turn");
  expect(said).toBe(`one${words}three`);
}, 60_000);

test("the chat is loaded again while its turn runs: its prompt comes only as history", async () => {
  const c = await chat();
  // Nothing of the second turn is seen live before the load asks for the log anew.
  deaf = true;
  const second = c.send(words);
  await until("the second turn", () => c.count("turn_start") === 2);
  const loaded = within("the load", peer.request("session/load", { sessionId: c.sessionId, cwd: "/tmp", mcpServers: [] }));
  await Bun.sleep(100);
  cut();
  await loaded;
  expect((await second).stopReason).toBe("end_turn");
  expect(said.endsWith(words)).toBe(true);
  expect((await c.send("three")).stopReason).toBe("end_turn");
  expect(said.endsWith(`${words}three`)).toBe(true);
}, 60_000);

test("the chat is loaded again after its turn ended unseen: the turn's end comes only as history", async () => {
  const c = await chat();
  deaf = true;
  const second = c.send("two");
  await until("the second turn's end", () => c.count("turn_end") === 2);
  const loaded = within("the load", peer.request("session/load", { sessionId: c.sessionId, cwd: "/tmp", mcpServers: [] }));
  await Bun.sleep(100);
  cut();
  await loaded;
  expect((await second).stopReason).toBe("end_turn");
  expect(said.endsWith("two")).toBe(true);
}, 60_000);

/** Runs `f` with Cloud's side of a prompt replaced: what else happens around it, and when its answer goes out. */
async function withPrompt(way: (real: Prompt, ...a: Parameters<Prompt>) => ReturnType<Prompt>, f: () => Promise<void>) {
  const control = app.control as { prompt: Prompt };
  const real = control.prompt.bind(app.control) as Prompt;
  control.prompt = ((...a: Parameters<Prompt>) => (a[2]?.steer ? real(...a) : way(real, ...a))) as Prompt;
  try {
    await f();
  } finally {
    control.prompt = real;
  }
}
type Prompt = typeof app.control.prompt;

test("another client's prompt is logged first: the prompt ends with its own turn", async () => {
  const c = await chat();
  await withPrompt(
    async (real, ...a) => {
      await real(a[0], "Reply with exactly: other");
      return real(...a);
    },
    async () => {
      expect((await c.send("two")).stopReason).toBe("end_turn");
      expect(said).toBe("oneothertwo");
    },
  );
}, 60_000);

test("both turns end before Cloud's answer to the prompt is there", async () => {
  const c = await chat();
  await withPrompt(
    async (real, ...a) => {
      await real(a[0], "Reply with exactly: other");
      const answer = await real(...a);
      await until("both ends", () => c.count("turn_end") === 3);
      await Bun.sleep(200); // the bridge has heard of them
      return answer;
    },
    async () => {
      expect((await c.send("two")).stopReason).toBe("end_turn");
      expect(said).toBe("oneothertwo");
    },
  );
  expect((await c.send("three")).stopReason).toBe("end_turn");
  expect(said).toBe("oneothertwothree");
}, 60_000);

/** A steer sent while the prompt's turn runs, and Cloud's answer to the prompt held back until `held` says so. */
async function steered(held: (c: Awaited<ReturnType<typeof chat>>) => boolean) {
  const c = await chat();
  await withPrompt(
    async (real, ...a) => {
      const answer = await real(...a);
      await until("what the answer waits for", () => held(c));
      await Bun.sleep(200); // the bridge has heard of it
      return answer;
    },
    async () => {
      const second = c.send(words);
      await until("the second turn", () => c.count("turn_start") === 2);
      const steer = within("the steer", peer.request<Answer>("session/prompt", { sessionId: c.sessionId, prompt: [{ type: "text", text: `Reply with exactly: ${words} left` }], _meta: { acpmux: { steer: true } } }));
      expect((await second).stopReason).toBe("end_turn");
      expect((await steer).stopReason).toBe("end_turn");
      expect(c.count("turn_end")).toBe(3);
      expect(said.endsWith(`${words} left`)).toBe(true);
    },
  );
}

test("a steer takes over before Cloud's answer to the prompt is there: the prompt ends with the steer's turn", () => steered((c) => c.count("turn_start") === 3), 60_000);

test("the steer's turn ends before Cloud's answer to the prompt is there", () => steered((c) => c.count("turn_end") === 3), 60_000);

test("a new chat is loaded again while its first turn runs", async () => {
  const { sessionId } = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const first = peer.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text: `Reply with exactly: ${words}` }] });
  await until("its first words", () => said.length > 0);
  await within("the load", peer.request("session/load", { sessionId, cwd: "/tmp", mcpServers: [] }));
  expect((await within("the first prompt", first)).stopReason).toBe("end_turn");
  expect(said.endsWith(words)).toBe(true);
}, 60_000);

for (const method of ["session/resume", "session/load"]) {
  test(`${method}: Stop clears a queued prompt while its bridge is disconnected`, async () => {
    const other = new CloudClient({ baseUrl: app.url, token: "tok-test" });
    const sessionId = `cv2_${crypto.randomUUID()}`;
    // Keep the first turn active at a question until the second prompt is in the queue.
    const { id } = await other.createThread({ clientRef: sessionId, agent: "echo", prompt: "Ask question: first" });
    await until("the first turn", () => app.store.events(id).some(({ ev }) => ev.t === "question"));
    await peer.request(method, { sessionId, cwd: "/tmp", mcpServers: [] });
    const { lastSeq, machineId } = await other.thread(id);
    const send = (text: string) => peer.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
    deaf = true;
    const pending = send("two");
    try {
      await until("the second prompt in the queue", () => app.store.events(id, lastSeq).some(({ ev }) => ev.t === "queue" && ev.items.length === 1));
      await other.cancel(id);
      await until("idle", () => app.store.events(id, lastSeq).some(({ ev }) => ev.t === "status" && ev.status === "idle"));
    } finally {
      cut();
    }
    const raw = await other.events(id, lastSeq);
    const ids = raw.flatMap(({ ev }) => (ev.t === "user" ? [ev.id] : []));
    expect(ids).toHaveLength(1);
    expect(ids[0]).toBeTruthy();
    const queues = (log: typeof raw) => log.flatMap(({ ev }) => (ev.t === "queue" ? [ev.items.map((item) => item.id)] : []));
    expect(queues(raw)).toEqual([[ids[0]!], []]);
    expect(queues(compact(raw))).toEqual([[]]);
    const answer = await Promise.race([pending, Bun.sleep(4000).then(() => "still waiting")]);
    expect(answer).toMatchObject({ stopReason: "cancelled" });
    expect(await send("three")).toMatchObject({ stopReason: "end_turn", _meta: { "cmux.cloud": { threadId: id, machineId } } });
    expect(said).toBe("echo: three");
    expect(app.store.events(id).flatMap(({ ev }) => (ev.t === "user" ? [ev.text] : []))).toEqual(["Ask question: first", "two", "three"]);
  }, 30_000);
}

// A thread owned by Cloud before either bridge has sent anything. Each bridge
// starts with its own empty session map. Hold both requests until both are in
// flight, then delay the HTTP answers independently of the event stream.
for (const reconnect of [false, true]) {
  test(`two local stores, simultaneous first prompts${reconnect ? " across a compacted reconnect" : " before either acknowledgement"}`, async () => {
    const sessionId = `cv2_${crypto.randomUUID()}`;
    const other = new CloudClient({ baseUrl: app.url, token: "tok-test" });
    const { id } = await other.createThread({ clientRef: sessionId, agent: "echo" });
    await until("ready", () => app.control.getThread(id)?.marks.session_ready !== undefined);
    const { machineId, lastSeq } = await other.thread(id);
    const a = await launch("first-" + sessionId);
    const b = await launch("second-" + sessionId);
    const args = { sessionId, cwd: "/tmp", mcpServers: [] };
    const left = "Reply with exactly: left has several words";
    const right = reconnect ? left : "Reply with exactly: right has several words";
    const send = (p: RpcPeer, text: string) => p.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
    const log = () => app.store.events(id, lastSeq);
    const both = Promise.withResolvers<void>();
    const ids: string[] = [];
    let arrived = 0;
    try {
      await Promise.all([a.peer.request("session/load", args), b.peer.request("session/resume", args)]);
      deaf = reconnect;
      await withPrompt(async (real, ...params) => {
        if (++arrived === 2) both.resolve();
        await both.promise;
        const promptId = await real(...params);
        ids.push(promptId);
        await until("both turns", () => log().filter(({ ev }) => ev.t === "turn_end").length === 2);
        return promptId;
      }, async () => {
        const pending = Promise.all([send(a.peer, left), send(b.peer, right)]);
        if (reconnect) {
          await until("both replies", () => log().filter(({ ev }) => ev.t === "turn_end").length === 2);
          expect(compact(log()).length).toBeLessThan(log().length);
          cut();
        }
        for (const answer of await within("both clients", pending)) {
          expect(answer).toMatchObject({ stopReason: "end_turn", _meta: { "cmux.cloud": { threadId: id, machineId } } });
        }
      });
      const raw = log().map(({ ev }) => ev);
      const users = raw.flatMap((e) => e.t === "user" ? [e] : []);
      expect(users.map((e) => e.text).sort()).toEqual([left, right]);
      expect(new Set(ids).size).toBe(2);
      expect(users.map((e) => e.id)).toEqual(ids);
      expect(raw.flatMap((e) => e.t === "turn_start" ? [e.id] : [])).toEqual(ids);
      const reply = users.map((e) => e.text.slice("Reply with exactly: ".length)).join("");
      // Compare the interleaving too, even if a reply was in the log before the acknowledgement.
      const transcript = (skip?: string) => raw.map((e) => {
        if (e.t === "user" && e.id !== skip) return `[user:${e.text}]`;
        return e.t === "text" ? e.text : "";
      }).join("");
      expect(a.users).toEqual([right]);
      expect(b.users).toEqual([left]);
      expect(a.reply()).toBe(reply);
      expect(b.reply()).toBe(reply);
      for (const client of [a, b]) {
        const before = client.transcript();
        if (!reconnect) expect(before).toBe(transcript(users.find((u) => u.text === (client === a ? left : right))!.id));
        client.users.length = 0;
        await client.peer.request("session/load", args);
        expect(client.users).toEqual(users.map((e) => e.text));
        expect(client.reply()).toBe(reply + reply);
        expect(client.transcript()).toBe(before + transcript());
      }
    } finally {
      both.resolve();
      if (deaf) cut();
      a.proc.kill();
      b.proc.kill();
    }
  }, 60_000);
}

for (const outcome of ["delayed", "lost", "delayed past reload"]) {
  test(`two local stores, Stop before acknowledgement (${outcome})`, async () => {
    const lost = outcome === "lost";
    const reloadFirst = outcome === "delayed past reload";
    const sessionId = `cv2_${crypto.randomUUID()}`;
    const other = new CloudClient({ baseUrl: app.url, token: "tok-test" });
    const { id } = await other.createThread({ clientRef: sessionId, agent: "echo" });
    await until("ready", () => app.control.getThread(id)?.marks.session_ready !== undefined);
    const args = { sessionId, cwd: "/tmp", mcpServers: [] };
    const arrived = Promise.withResolvers<void>();
    const start = Promise.withResolvers<void>();
    const asked = Promise.withResolvers<void>();
    const ack = Promise.withResolvers<void>();
    const a = await launch("sender-" + sessionId, undefined, asked.resolve);
    const b = await launch("peer-" + sessionId, undefined, () => {});
    const mine = "Ask question: local";
    const history = `[user:peer]echo: peer[user:${mine}]`;
    const send = (p: RpcPeer, text: string) => p.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
    const ids: string[] = [];
    try {
      await Promise.all([a.peer.request("session/load", args), b.peer.request("session/resume", args)]);
      await withPrompt(async (real, ...params) => {
        // A sends first, but Cloud handles B's whole turn before starting A's.
        if (params[1] === mine) {
          arrived.resolve();
          await start.promise;
        }
        const promptId = await real(...params);
        ids.push(promptId);
        if (params[1] === mine) {
          await ack.promise;
          if (lost) throw new Error("lost acknowledgement");
        }
        return promptId;
      }, async () => {
        const pending = send(a.peer, mine).then((answer) => answer.stopReason, () => "failed");
        await within("A's request", arrived.promise);
        expect((await send(b.peer, "peer")).stopReason).toBe("end_turn");
        start.resolve();
        await within("A's question", asked.promise);
        const idle = a.idle();
        a.peer.notify("session/cancel", { sessionId });
        await until("idle after Stop", () => a.idle() > idle);
        expect(a.transcript()).toBe("");
        if (reloadFirst) {
          await a.peer.request("session/load", args);
          expect(a.transcript()).toBe(history);
        }
        ack.resolve();
        expect(await within("A's prompt", pending)).toBe(lost ? "failed" : "cancelled");
      });
      expect(a.transcript()).toBe(reloadFirst ? history : lost ? "" : "[user:peer]echo: peer");
      await until("A's prompt on B", () => b.users.length > 0);
      expect(b.transcript()).toBe(`echo: peer[user:${mine}]`);
      const before = a.transcript();
      await a.peer.request("session/load", args);
      expect(a.transcript()).toBe(before + history);
      expect(await send(a.peer, "next")).toMatchObject({ stopReason: "end_turn", _meta: { "cmux.cloud": { threadId: id } } });
      const events = app.store.events(id).map(({ ev }) => ev);
      const users = events.flatMap((e) => e.t === "user" ? [e] : []);
      expect(users.map((e) => e.text)).toEqual(["peer", mine, "next"]);
      expect(new Set(ids).size).toBe(2);
      expect(users.slice(0, 2).map((e) => e.id)).toEqual(ids);
      expect(events.flatMap((e) => e.t === "turn_start" ? [e.id] : [])).toEqual(users.map((e) => e.id));
      expect(events.flatMap((e) => e.t === "turn_end" ? [e.stop] : [])).toEqual(["end_turn", "cancelled", "end_turn"]);
    } finally {
      start.resolve();
      ack.resolve();
      a.proc.kill();
      b.proc.kill();
    }
  }, 60_000);
}

for (const order of ["sender first", "peer first", "reload during reply"]) {
  test(`two local stores, lost acknowledgement while streaming (${order})`, async () => {
    const queued = order === "peer first";
    const reloadEarly = order === "reload during reply";
    const sessionId = `cv2_${crypto.randomUUID()}`;
    const other = new CloudClient({ baseUrl: app.url, token: "tok-test" });
    const { id } = await other.createThread({ clientRef: sessionId, agent: "echo" });
    await until("ready", () => app.control.getThread(id)?.marks.session_ready !== undefined);
    const args = { sessionId, cwd: "/tmp", mcpServers: [] };
    const a = await launch("sender-" + sessionId);
    const b = await launch("peer-" + sessionId);
    const send = (p: RpcPeer, text: string) => p.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
    const long = `Reply with exactly: ${words}`;
    const mine = queued ? "queued" : long;
    const ids: string[] = [];
    try {
      await Promise.all([a.peer.request("session/load", args), b.peer.request("session/resume", args)]);
      await withPrompt(async (real, ...params) => {
        const promptId = await real(...params);
        ids.push(promptId);
        if (params[1] !== mine) return promptId;
        // Wait for the user event and a prefix on the independent socket before failing the POST.
        await until("part of the reply", () => b.users.includes(mine) && b.reply().includes("w10"));
        throw new Error("lost acknowledgement");
      }, async () => {
        const peerTurn = queued ? send(b.peer, long) : undefined;
        if (queued) await until("the peer's first words", () => a.reply().includes("w2"));
        const idle = a.idle();
        await expect(send(a.peer, mine)).rejects.toThrow();
        expect(b.reply()).not.toContain("w59");
        if (reloadEarly) {
          await a.peer.request("session/load", args);
          expect(a.reply()).toStartWith("w0");
          expect(a.reply()).not.toContain("w59");
        }
        if (peerTurn) expect((await peerTurn).stopReason).toBe("end_turn");
        const reply = words + (queued ? "echo: queued" : "");
        await until("both clients at the end", () => a.idle() > idle && b.reply() === reply);
        expect(b.users).toEqual([mine]);
        // Finish any reply already on screen. No fragment of the ambiguous one can escape.
        expect(a.transcript()).toBe(queued || reloadEarly ? `[user:${long}]${words}` : "");
        const before = a.transcript();
        await a.peer.request("session/load", args);
        // The queued prompt is interleaved with the peer's words in the authoritative log.
        const history = app.store.events(id).map(({ ev }) => {
          if (ev.t === "user") return `[user:${ev.text}]`;
          return ev.t === "text" ? ev.text : "";
        }).join("");
        expect(a.transcript()).toBe(before + history);
        expect(a.reply()).toBe((queued || reloadEarly ? words : "") + reply);
      });
      expect(await send(a.peer, "next")).toMatchObject({ stopReason: "end_turn", _meta: { "cmux.cloud": { threadId: id } } });
      expect(a.reply().endsWith("echo: next")).toBe(true);
      const events = app.store.events(id).map(({ ev }) => ev);
      const users = events.flatMap((e) => e.t === "user" ? [e] : []);
      expect(users.map((e) => e.text)).toEqual(queued ? [long, mine, "next"] : [long, "next"]);
      expect(users.slice(0, -1).map((e) => e.id)).toEqual(ids);
      expect(events.flatMap((e) => e.t === "turn_start" ? [e.id] : [])).toEqual(users.map((e) => e.id));
    } finally {
      a.proc.kill();
      b.proc.kill();
    }
  }, 60_000);
}

test("the sender closes before acknowledgement and reloads without sending its other draft", async () => {
  const state = "interrupted";
  const a = await launch(state);
  const b = await launch("observer");
  const args = { cwd: "/tmp", mcpServers: [] };
  const draft = await a.peer.request<{ sessionId: string }>("session/new", args);
  const sessionId = `cv2_${crypto.randomUUID()}`;
  const client = new CloudClient({ baseUrl: app.url, token: "tok-test" });
  const { id } = await client.createThread({ clientRef: sessionId, agent: "echo" });
  const load = (p: RpcPeer) => p.request("session/load", { ...args, sessionId });
  const send = (p: RpcPeer, text: string) => p.request<Answer>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
  const accepted = Promise.withResolvers<string>();
  try {
    await until("ready", () => app.control.getThread(id)?.marks.session_ready !== undefined);
    await Promise.all([load(a.peer), load(b.peer)]);
    await withPrompt(async (real, ...params) => {
      const promptId = await real(...params);
      a.proc.kill();
      await a.proc.exited;
      accepted.resolve(promptId);
      return promptId;
    }, async () => {
      void send(a.peer, "first").catch(() => {});
      await within("committed prompt", accepted.promise);
    });
    await until("first reply", () => b.reply() === "echo: first");
    expect(b.users).toEqual(["first"]);
    const back = await launch(state);
    try {
      await back.peer.request("session/load", { ...args, sessionId: draft.sessionId });
      expect(back.users).toEqual([]);
      expect(back.reply()).toBe("");
      await load(back.peer);
      expect(back.users).toEqual(["first"]);
      expect(back.reply()).toBe("echo: first");
      expect(await send(back.peer, "next")).toMatchObject({ stopReason: "end_turn", _meta: { "cmux.cloud": { threadId: id } } });
      await until("observer's reply", () => b.reply() === "echo: firstecho: next");
      expect(back.reply()).toBe(b.reply());
      expect(b.users).toEqual(["first", "next"]);
      const events = app.store.events(id).map((e) => e.ev);
      const users = events.flatMap((e) => e.t === "user" ? [e] : []);
      expect(users.map((e) => e.text)).toEqual(["first", "next"]);
      expect(users[0]!.id).toBe(await accepted.promise);
      expect(events.flatMap((e) => e.t === "turn_start" ? [e.id] : [])).toEqual(users.map((e) => e.id));
      expect((await client.threads()).filter((t) => t.clientRef === sessionId || t.clientRef === draft.sessionId).map((t) => t.id)).toEqual([id]);
    } finally {
      back.proc.kill();
    }
  } finally {
    a.proc.kill();
    b.proc.kill();
  }
}, 60_000);
