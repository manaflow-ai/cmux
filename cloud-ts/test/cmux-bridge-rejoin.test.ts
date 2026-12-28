import { expect } from "bun:test";
import { writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { CloudClient } from "../packages/client/src/index.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { Store } from "../apps/web/src/store.ts";
import { until } from "./repo-fixture.ts";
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

test("a replacement session cannot restore old unmarked history onto a shared route", async () => {
  const { threadId } = await chatWithATurn("legacy-private");
  const before = app.control.listThreads().length;
  const b = bridge({ ACPMUX_SESSION_ID: "legacy-private" });
  await init(b);
  const fresh = await b.peer.request<{ sessionId: string }>("session/new", {
    cwd: "/tmp", mcpServers: [], _meta: { acpmux: { inferenceMode: "free" } },
  });
  await expect(prompt(b, fresh.sessionId, [RESTORED, { type: "text", text: "two" }])).rejects.toThrow("Start a new chat");
  expect(said(threadId)).toEqual(["one"]);
  expect(app.control.listThreads()).toHaveLength(before);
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

function replies(b: B) {
  let text = "";
  b.peer.onNotify = (name, params) => {
    const update = params.update as { sessionUpdate: string; content?: { text?: string } };
    if (name === "session/update" && update.sessionUpdate === "agent_message_chunk") text += update.content?.text ?? "";
  };
  return () => text;
}

async function waitForQueuedPrompt(threadId: string) {
  const deadline = Date.now() + 5000;
  while (!app.control.events(threadId).some(({ ev }) => ev.t === "queue" && ev.items.some((q) => q.text === "two"))) {
    if (Date.now() >= deadline) throw new Error("second prompt did not queue");
    await Bun.sleep(5);
  }
}

function expectTwoTurns(threadId: string) {
  const events = app.control.events(threadId).map((e) => e.ev);
  const ids = events.flatMap((e) => (e.t === "user" ? [e.id] : []));
  expect(ids).toHaveLength(2);
  expect(ids.every(Boolean)).toBe(true);
  expect(ids[0]).not.toBe(ids[1]);
  const turns = events.flatMap((e) => (e.t === "turn_start" ? [e.id] : e.t === "turn_end" ? [e.stop] : []));
  expect(turns).toEqual([ids[0], "end_turn", ids[1], "end_turn"]);
  return ids;
}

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
    const reply = replies(second);
    const answer = await prompt(second, sessionId, [{ type: "text", text: "two" }]);
    expect(answer.stopReason).toBe("end_turn");
    expect(threadOf(answer)).toBe(threadId);
    expect(reply()).toBe("echo: two");
    expect(said(threadId)).toEqual(["one", "two"]);
    expectTwoTurns(threadId);
    expect(app.control.getThread(threadId)!.machineId).toBe(machineId);
    expect(app.control.listThreads()).toHaveLength(threads);
    const meta = answer._meta["cmux.cloud"] as { terminalArgv: string[] };
    expect(meta.terminalArgv.slice(-4)).toEqual(["--thread", threadId, "--machine", machineId]);
    second.stop();
  }, 30_000);

  test(`${method}: two bridges sharing a fork continue the fork, never its parent`, async () => {
    const chatId = `fork-parent-${method}`;
    const parent = await chatWithATurn(chatId);
    const a = bridge();
    const b = bridge();
    await Promise.all([init(a), init(b)]);
    const args = { cwd: "/tmp", mcpServers: [] };
    const { sessionId } = await a.peer.request<{ sessionId: string }>("session/fork", { sessionId: parent.sessionId, ...args });
    // Even an explicit chat binding cannot redirect a fresh fork to the parent.
    await b.peer.request(method, { ...args, sessionId, _meta: { acpmux: { chatId } } });
    const threads = app.control.listThreads().length;
    const fork = threadOf(await prompt(b, sessionId, [{ type: "text", text: "fork one" }]));
    expect(fork).not.toBe(parent.threadId);
    b.stop();
    const reply = replies(a);
    const answer = await prompt(a, sessionId, [{ type: "text", text: "fork two" }]);
    expect(answer.stopReason).toBe("end_turn");
    expect(threadOf(answer)).toBe(fork);
    expect(said(fork)).toEqual(["fork one", "fork two"]);
    expect(reply()).toBe("echo: fork two");
    expectTwoTurns(fork);
    expect(said(parent.threadId)).toEqual(["one"]);
    expect(app.control.getThread(fork)!.machineId).toBe(parent.machineId);
    expect(app.control.listThreads()).toHaveLength(threads + 1);
    a.stop();
  }, 30_000);

  test(`${method}: a prompt queued after joining mid-turn waits for its own answer`, async () => {
    const a = bridge();
    const b = bridge();
    await a.peer.request("initialize", { protocolVersion: 1, clientCapabilities: { elicitation: {} } });
    await init(b);
    const args = { cwd: "/tmp", mcpServers: [] };
    const { sessionId } = await a.peer.request<{ sessionId: string }>("session/new", args);
    await b.peer.request(method, { sessionId, ...args });
    const threads = app.control.listThreads().length;
    // Hold the first turn at an echo question until the machine confirms the second is queued.
    const asked = Promise.withResolvers<void>();
    const release = Promise.withResolvers<void>();
    a.peer.onRequest = async (name) => {
      if (name !== "elicitation/create") throw new Error(name);
      asked.resolve();
      await release.promise;
      return { action: "accept", content: { text: "one" } };
    };
    const first = prompt(a, sessionId, [{ type: "text", text: "Ask question: first" }]);
    await asked.promise;
    const thread = app.control.listThreads().find((t) => t.clientRef === sessionId)!;
    const reply = replies(b);
    const second = prompt(b, sessionId, [{ type: "text", text: "two" }]);
    await waitForQueuedPrompt(thread.id);
    release.resolve();
    const answer = await second;
    expect(answer.stopReason).toBe("end_turn");
    expect(threadOf(answer)).toBe(thread.id);
    expect(said(thread.id)).toEqual(["Ask question: first", "two"]);
    const [, queued] = expectTwoTurns(thread.id);
    const events = app.control.events(thread.id);
    expect(events.some(({ ev }) => ev.t === "queue" && ev.items.some((q) => q.id === queued && q.text === "two"))).toBe(true);
    const own = events.slice(events.findIndex(({ ev }) => ev.t === "turn_start" && ev.id === queued));
    expect(own.map(({ ev }) => (ev.t === "text" ? ev.text : "")).join("")).toBe("echo: two");
    // The bridge streams the conversation, including the other client's answer.
    expect(reply()).toBe("oneecho: two");
    expect(threadOf(await first)).toBe(thread.id);
    expect(app.control.getThread(thread.id)!.machineId).toBe(thread.machineId);
    expect(app.control.listThreads()).toHaveLength(threads + 1);
    a.stop();
    b.stop();
  }, 30_000);

  for (const queued of [false, true]) {
    test(`${method}: another client stops the running turn ${queued ? "after" : "before"} the next prompt queues`, async () => {
      const a = bridge();
      const b = bridge();
      await a.peer.request("initialize", { protocolVersion: 1, clientCapabilities: { elicitation: {} } });
      await init(b);
      const args = { cwd: "/tmp", mcpServers: [] };
      const { sessionId } = await a.peer.request<{ sessionId: string }>("session/new", args);
      // Keep the first turn active across the second bridge's subscription, without a timing race.
      const asked = Promise.withResolvers<void>();
      a.peer.onRequest = (name) => {
        if (name !== "elicitation/create") throw new Error(name);
        asked.resolve();
        return new Promise(() => {});
      };
      const first = prompt(a, sessionId, [{ type: "text", text: "Ask question: first" }]);
      await asked.promise;
      const thread = app.control.listThreads().find((t) => t.clientRef === sessionId)!;
      const { id, machineId } = thread;
      const threads = app.control.listThreads().length;
      await b.peer.request(method, { ...args, sessionId });
      const other = new CloudClient({ baseUrl: app.url, token: "tok-test" });
      const send = (text: string) => prompt(b, sessionId, [{ type: "text", text }]);
      const reply = replies(b);
      if (!queued) {
        await other.cancel(id);
        await first;
      }
      const second = send("two");
      if (queued) {
        await waitForQueuedPrompt(id);
        await other.cancel(id);
      }
      expect((await first).stopReason).toBe("cancelled");
      const result = await Promise.race([second, Bun.sleep(3000).then(() => "still waiting")]);
      expect(result).toMatchObject({ stopReason: queued ? "cancelled" : "end_turn", _meta: { "cmux.cloud": { threadId: id } } });
      expect(reply()).toBe(queued ? "" : "echo: two");
      const third = await send("three");
      expect(third.stopReason).toBe("end_turn");
      expect(threadOf(third)).toBe(id);
      expect(reply()).toBe(queued ? "echo: three" : "echo: twoecho: three");
      expect(said(id)).toEqual(["Ask question: first", "two", "three"]);
      const events = app.control.events(id).map((e) => e.ev);
      const ids = events.flatMap((e) => (e.t === "user" && e.id ? [e.id] : []));
      expect(new Set(ids).size).toBe(3);
      const queues = events.flatMap((e) => (e.t === "queue" ? [e.items.map((item) => item.id)] : []));
      expect(queues).toEqual(queued ? [[ids[1]!], []] : []);
      expect(events.flatMap((e) => (e.t === "turn_start" ? [e.id] : []))).toEqual(queued ? [ids[0], ids[2]] : ids);
      expect(app.control.getThread(id)!.machineId).toBe(machineId);
      expect(app.control.listThreads()).toHaveLength(threads);
      a.stop();
      b.stop();
    }, 30_000);
  }
}

test("a chat started from cmux stays in Threads when the web app's first list arrives late", async () => {
  const client = new CloudClient({ baseUrl: app.url, token: "tok-test" });
  const connected = Promise.withResolvers<void>();
  const listed = Promise.withResolvers<void>();
  const release = Promise.withResolvers<void>();
  const lost = Promise.withResolvers<void>();
  let snapshots = 0;
  const live = client.live(
    (m) => {
      if (m.op === "snapshot") {
        // Lose the answer to the first open. The person goes back to Threads and opens it
        // again. Even a duplicate delivery of that second answer must paint just one turn.
        if (++snapshots === 1) return lost.resolve();
        web.receive(m);
      }
      web.receive(m);
    },
    (state) => {
      if (state === "open") connected.resolve();
    },
  );
  const web: Store = new Store({
    send: (m) => live.send(m),
    createThread: (req) => client.createThread(req),
    lists: async () => {
      const [threads, machines] = await Promise.all([client.threads(), client.machines()]);
      listed.resolve();
      await release.promise;
      return { threads, machines };
    },
  });
  const title = "Review sample workspace";
  const matches = () => Object.values(web.lists.threads).filter((t) => t.title === title);
  try {
    web.start();
    await Promise.all([connected.promise, listed.promise]);
    const b = bridge({ ACPMUX_SESSION_ID: "chat-web-rejoin" });
    await init(b);
    const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    const result = await prompt(b, sessionId, [{ type: "text", text: title }]);
    b.stop();

    // A fresh browser has no saved id or transcript. Pick the row by its visible title.
    await until(() => matches()[0]?.status === "idle");
    expect(matches()).toHaveLength(1);
    const { id, machineId } = matches()[0]!;
    expect(id).toBe(threadOf(result));
    const original = await client.thread(id);
    expect(original.sessionId).toBeTruthy();
    if (!machineId) throw new Error("the chat has no machine");
    await until(() => web.lists.machines[machineId]);
    web.open(id);
    await lost.promise;
    expect(web.view(id).loaded).toBe(false);
    web.close(id);
    web.open(id);
    await until(() => web.view(id).loaded);
    expect(snapshots).toBe(2);
    expect(web.view(id).fromCache).toBe(false);

    release.resolve();
    await until(() => web.lists.loaded);
    expect(matches().map((t) => t.id)).toEqual([id]);
    expect(web.lists.machines[machineId]?.id).toBe(machineId);
    expect(web.prompt(id, "Continue here")).toBe("sent");
    const messages = () => web.view(id).items.flatMap((item) => (item.k === "user" || item.k === "text" ? [item.text] : []));
    await until(() => messages().includes("echo: Continue here") && !web.view(id).working);
    expect(messages()).toEqual([title, "echo: " + title, "Continue here", "echo: Continue here"]);
    expect(said(id)).toEqual([title, "Continue here"]);
    expectTwoTurns(id);
    const continued = await client.thread(id);
    expect(continued).toMatchObject({ machineId, sessionId: original.sessionId });
    expect(continued.cwd).toBe(original.cwd);
    web.close(id);
  } finally {
    release.resolve();
    live.close();
  }
}, 30_000);

for (const change of ["project move", "machine deletion"]) {
  test(`a live ${change} survives a late web list recheck`, async () => {
    const client = new CloudClient({ baseUrl: app.url, token: "tok-test" });
    const project = async (name: string) => (await client.call<{ project: { id: string } }>("POST", "/v1/projects", { name })).project.id;
    const a = await project("Alpha");
    const b = await project("Beta");
    const saved = new Map<string, string>();
    const kv = {
      getItem: (key: string) => saved.get(key) ?? null,
      setItem: (key: string, value: string) => saved.set(key, value),
      removeItem: (key: string) => saved.delete(key),
    };
    const connected = Promise.withResolvers<void>();
    const live = client.live((m) => web.receive(m), (state) => {
      if (state === "open") connected.resolve();
    });
    const read = async () => {
      const [threads, machines] = await Promise.all([client.threads(), client.machines()]);
      return { threads, machines };
    };
    const requests = [0, 1].map(() => ({ captured: Promise.withResolvers<Awaited<ReturnType<typeof read>>>(), release: Promise.withResolvers<void>() }));
    let reads = 0;
    const transport = {
      send: live.send.bind(live),
      createThread: client.createThread.bind(client),
      lists: async () => {
        const request = requests[reads++]!;
        const result = await read();
        request.captured.resolve(result);
        await request.release.promise;
        return result;
      },
    };
    const web = new Store(transport, kv);
    try {
      web.start();
      await Promise.all([connected.promise, requests[0]!.captured.promise]);
      const { threadId: id, machineId } = await chatWithATurn("recheck-" + change);
      await until(() => web.lists.threads[id] && web.lists.machines[machineId]);
      web.open(id);
      await until(() => web.view(id).loaded);
      const move = (projectId: string) => client.call("POST", `/v1/threads/${id}/project`, { projectId });
      await move(a);
      await until(() => web.lists.threads[id]?.projectId === a);
      requests[0]!.release.resolve();

      // Both GETs have captured Alpha and a live machine. Change one while they are in flight.
      const stale = await requests[1]!.captured.promise;
      const old = stale.threads.find((t) => t.id === id)!;
      expect(old.projectId).toBe(a);
      expect(stale.machines.some((m) => m.id === machineId)).toBe(true);
      if (change === "project move") {
        await move(b);
        await until(() => web.lists.threads[id]?.projectId === b);
        expect((await client.thread(id)).lastSeq).toBe(old.lastSeq);
      } else {
        await client.machineAction(machineId, "delete");
        await until(() => !web.lists.machines[machineId] && web.lists.threads[id]?.status === "error");
      }
      saved.clear();
      requests[1]!.release.resolve();
      await until(() => saved.has("cloud-ts.lists"));
      expect(reads).toBe(2);
      for (const { lists } of [web, new Store(transport, kv)]) {
        expect(lists.threads[id]?.projectId).toBe(change === "project move" ? b : a);
        expect(!!lists.machines[machineId]).toBe(change === "project move");
      }
      expect(said(id)).toEqual(["one"]);
      web.close(id);
    } finally {
      for (const request of requests) request.release.resolve();
      live.close();
    }
  }, 30_000);
}
