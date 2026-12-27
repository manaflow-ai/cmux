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
  proc = Bun.spawn(["bun", resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts")], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CMUX_CLOUD_V2_URL: `http://127.0.0.1:${(proxy.address() as { port: number }).port}`,
      CMUX_CLOUD_V2_TOKEN: "tok-test",
      CMUX_CLOUD_V2_AGENT: "echo",
      CMUX_CLOUD_V2_STATE: `${dir}/state`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_NEXT_CONFIG_FILE: `${dir}/no-settings.json`,
    },
  });
  peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  peer.onNotify = (method, params) => {
    const u = (params as { update?: { sessionUpdate: string; content?: { text?: string } } }).update;
    if (method === "session/update" && u?.sessionUpdate === "agent_message_chunk") said += u.content?.text ?? "";
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (let r = await reader.read(); !r.done; r = await reader.read()) peer.feed(dec.decode(r.value, { stream: true }));
  })();
  await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
}, 60_000);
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
