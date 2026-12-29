import { afterAll, beforeAll, expect, spyOn, test } from "bun:test";
import { resolve } from "node:path";
import type { MachineInfo, ThreadInfo } from "@cloud-ts/protocol";
import { MAX_LINKED_FILE, localPath, promptParts, readLinked } from "../apps/cmux-bridge/src/bridge.ts";
import { machinePick, machineRows, machinesAsk, stageOf, wakeForStart } from "../apps/cmux-bridge/src/machines.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The person's machines behind cmux's machine list (apps/cmux-bridge/src/machines.ts): the rows, the menu's
// three actions and the start on a picked machine, against a real control plane on the local driver; and a
// prompt's attached files, which cmux links to on this computer and the bridge reads and sends.

const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = tempDir("bridge-machines-test");
let app: Awaited<ReturnType<typeof start>>;

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "5";
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "tok-test" });
});
afterAll(() => {
  app.stop();
  removeDir(dir);
});

type Update = { sessionUpdate: string; content?: { text?: string }; _meta?: Json } & Json;

function bridge(state: string) {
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
      CMUX_CLOUD_V2_STATE: `${dir}/${state}/state`,
      CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
      CMUX_CLOUD_V2_HOST: "off",
      CMUX_CLOUD_V2_AUTO: "off",
      CMUX_CLOUD_V2_FOLDERS: "off",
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
  return { peer, updates, stop: () => proc.kill() };
}

async function until<T>(f: () => T | undefined | false | Promise<T | undefined | false>, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(10);
  }
}

type Row = { id: string; name: string; stage: string; size: { cpu: number; memoryMb: number; diskMb: number }; folders: string[] };
const cloud = (r: { _meta?: Json } | undefined) => (r?._meta?.["cmux.cloud"] ?? {}) as Json;
const rowsOf = (r: { _meta?: Json } | undefined) => ((cloud(r).machines as Json | undefined)?.machines ?? undefined) as Row[] | undefined;

const machine = (over: Partial<MachineInfo>): MachineInfo => ({
  id: "m_1",
  name: "paint",
  size: "md",
  state: "ready",
  driver: "local",
  createdAt: 1,
  lastActiveAt: 1,
  pooled: false,
  ...over,
});
const thread = (over: Partial<ThreadInfo>): ThreadInfo => ({ id: "t", title: "", machineId: "m_1", sessionId: "s", agent: "claude", model: null, createdAt: 1, lastSeq: 0, status: "idle", ...over }) as ThreadInfo;

test("a machine's state reads as a stage of cmux's list; a spare and a deleted machine are no rows", () => {
  expect((["ready", "busy", "pausing", "paused", "resuming", "creating", "booting", "error", "deleted"] as const).map(stageOf)).toEqual([
    "ready",
    "ready",
    "paused",
    "paused",
    "requesting",
    "creating",
    "booting",
    "failed",
    undefined,
  ]);
  const rows = machineRows(
    [machine({}), machine({ id: "m_2", name: "spare", pooled: true }), machine({ id: "m_3", state: "deleted" }), machine({ id: "m_4", name: "big", size: "xl", state: "paused" })],
    [
      thread({ id: "t1", cwd: "/home/ubuntu/chats/a", createdAt: 1 }),
      thread({ id: "t2", cwd: "/home/ubuntu/paint", createdAt: 3 }),
      thread({ id: "t3", cwd: "/home/ubuntu/paint", createdAt: 2 }),
      thread({ id: "t4", cwd: "/home/ubuntu/other", machineId: "m_4", title: "  Fix the login page  " }),
      thread({ id: "t5", cwd: null }),
    ],
  );
  expect(rows).toEqual([
    // The folders its chats ran in, newest first, each once; and the title of the chat it ran last, when it has one.
    { id: "m_1", name: "paint", stage: "ready", size: { cpu: 4, memoryMb: 8192, diskMb: 32768 }, folders: ["/home/ubuntu/paint", "/home/ubuntu/chats/a"] },
    { id: "m_4", name: "big", stage: "paused", size: { cpu: 16, memoryMb: 32768, diskMb: 131072 }, folders: ["/home/ubuntu/other"], last: "Fix the login page" },
  ]);
});

test("the machine pick names a machine and maybe a folder on it; the list's ask names an action and a machine", async () => {
  expect(machinePick("m_1")).toEqual({ machineId: "m_1" });
  expect(machinePick("m_1:/home/ubuntu/my paint")).toEqual({ machineId: "m_1", machineCwd: "/home/ubuntu/my paint" });
  expect(machinePick("")).toBeUndefined();
  expect(() => machinePick("m 1; rm")).toThrow();
  const asked: string[] = [];
  const client = {
    machines: async () => [machine({ state: "paused" })],
    threads: async () => [],
    machineAction: async (id: string, action: string) => void asked.push(`${action} ${id}`),
  };
  expect((await machinesAsk(client, "list")).machines.map((m) => m.stage)).toEqual(["paused"]);
  await machinesAsk(client, "resume:m_1");
  await machinesAsk(client, "pause:m_1");
  await machinesAsk(client, "delete:m_1");
  expect(asked).toEqual(["resume m_1", "pause m_1", "delete m_1"]);
  await expect(machinesAsk(client, "exec:m_1")).rejects.toThrow(/cloud_machines takes/);
  // A start on a paused machine wakes it first; one that is gone is said.
  await wakeForStart(client, "m_1", () => {});
  expect(asked.at(-1)).toBe("resume m_1");
  await expect(wakeForStart(client, "m_9", () => {})).rejects.toThrow(/gone/);
});

test("a file cmux links to on this computer is read and sent; one too big says so, and a link that is no file here stays a mention", async () => {
  const notes = `${dir}/notes.md`;
  const bin = `${dir}/blob.bin`;
  await Bun.write(notes, "# Notes\nhello");
  await Bun.write(bin, new Uint8Array([0, 1, 2, 255]));
  expect(localPath(`file://${notes}`)).toBe(notes);
  expect(localPath("file:///a%20b/c.txt")).toBe("/a b/c.txt");
  expect(localPath("https://example.com/x")).toBeUndefined();
  expect(localPath("file://otherhost/x")).toBeUndefined();
  expect(readLinked(notes)).toEqual({ bytes: 13, text: "# Notes\nhello" });
  expect(readLinked(bin)).toEqual({ bytes: 4, data: "AAEC/w==" });
  expect(readLinked(dir)).toBeUndefined();
  const parts = promptParts([
    { type: "text", text: "read " },
    { type: "resource_link", uri: `file://${notes}`, name: "notes.md", mimeType: "text/markdown" },
    { type: "text", text: " and " },
    { type: "resource_link", uri: `file://${bin}`, name: "blob.bin" },
    { type: "text", text: " and " },
    { type: "resource_link", uri: `file://${dir}/missing.txt`, name: "missing.txt" },
    { type: "text", text: " and " },
    { type: "resource_link", uri: "https://example.com/page", name: "page" },
  ]);
  expect(parts.content).toEqual([
    { type: "file", name: "notes.md", text: "# Notes\nhello", mimeType: "text/markdown" },
    { type: "file", name: "blob.bin", data: "AAEC/w==" },
  ]);
  expect(parts.text).toBe(`read @notes.md and @blob.bin and @file://${dir}/missing.txt and @https://example.com/page`);
  // Past the cap for one file: not read.
  const big = promptParts([{ type: "resource_link", uri: "file:///big", name: "big.zip" }], () => ({ bytes: MAX_LINKED_FILE + 1 }));
  expect(big).toEqual({ text: "@big.zip (a file on the person's computer, too big to attach)", content: [] });
  expect(MAX_LINKED_FILE).toBeGreaterThan(1024 * 1024);
  // Together past the prompt's cap: the later file stays a mention.
  const many = promptParts(
    [
      { type: "resource_link", uri: "file:///a", name: "a" },
      { type: "resource_link", uri: "file:///b", name: "b" },
    ],
    () => ({ bytes: 9 * 1024 * 1024, text: "x" }),
  );
  expect(many.content.map((p) => (p as { name: string }).name)).toEqual(["a"]);
  expect(many.text).toBe("@a@b (a file on the person's computer, too big to attach)");
});

test("the machine list, its pause, resume and delete, a start on a picked machine, and a chat in no folder told the list unasked", async () => {
  const b = bridge("one");
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const first = await b.peer.request<{ sessionId: string; _meta: Json }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const ask = (sessionId: string, value: string) => b.peer.request<{ _meta: Json }>("session/set_config_option", { sessionId, configId: "cloud_machines", value });
  // Before any chat ran: no machine.
  expect(rowsOf(await ask(first.sessionId, "list"))).toEqual([]);
  const done = await b.peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId: first.sessionId, prompt: [{ type: "text", text: "hello" }] });
  expect(done.stopReason).toBe("end_turn");
  const machineId = String(cloud(done).machineId);
  const listed = rowsOf(await ask(first.sessionId, "list"))!;
  expect(listed).toHaveLength(1);
  expect(listed[0]).toMatchObject({ id: machineId, stage: "ready", size: { cpu: 2, memoryMb: 4096 } });
  // A chat that started in the machine's own fresh folder names no folder to start another in.
  expect(listed[0]!.folders).toEqual([]);

  // Pause, as the menu's row asks: the answer already reads the machine on its way down or asleep.
  expect(rowsOf(await ask(first.sessionId, "pause:" + machineId))![0]!.stage).toBe("paused");
  await until(() => app.control.listMachines().find((m) => m.id === machineId)?.state === "paused");

  // A new chat picked onto that machine, in a folder on it: the start wakes the machine and the thread runs there.
  const second = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const folder = `${dir}/on-machine`;
  await Bun.write(`${folder}/README.md`, "x");
  await b.peer.request("session/set_config_option", { sessionId: second.sessionId, configId: "cloud_machine", value: `${machineId}:${folder}` });
  const ran = await b.peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId: second.sessionId, prompt: [{ type: "text", text: "again" }] });
  expect(ran.stopReason).toBe("end_turn");
  expect(cloud(ran).machineId).toBe(machineId);
  expect(app.control.getThread(String(cloud(ran).threadId))?.cwd).toBe(folder);
  expect(app.control.listMachines().filter((m) => !m.pooled && m.state !== "deleted")).toHaveLength(1);
  // That folder is now one the machine's row offers.
  expect(rowsOf(await ask(first.sessionId, "list"))![0]!.folders).toEqual([folder]);
  // Once the chat started the pick is fixed.
  await expect(b.peer.request("session/set_config_option", { sessionId: second.sessionId, configId: "cloud_machine", value: machineId })).rejects.toThrow(/before the chat starts/);

  // A chat in no folder (cmux's agent home) is told the list after its answer, with no ask.
  const home = `${dir}/agent-home`;
  await Bun.write(`${home}/.cmux-agent-home`, "");
  const before = b.updates.length;
  const quiet = await b.peer.request<{ sessionId: string; _meta: Json }>("session/new", { cwd: home, mcpServers: [] });
  expect(rowsOf(quiet)).toBeUndefined();
  const told = await until(() => b.updates.slice(before).map((u) => rowsOf(u as unknown as { _meta?: Json })).find(Boolean));
  expect(told.map((m) => m.id)).toEqual([machineId]);

  // Delete: the machine is no row any more.
  expect(rowsOf(await ask(first.sessionId, "delete:" + machineId))).toEqual([]);
  b.stop();
}, 60_000);

for (const method of ["session/load", "session/resume"]) {
  test(`${method} shows the paused chat and its browser route without waking the machine until the next prompt`, async () => {
    const state = method;
    const init = (peer: RpcPeer) => peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const first = bridge(state);
    const create = spyOn(app.driver, "create");
    const wake = spyOn(app.driver, "resume");
    let current = first;
    let machineId: string | undefined;
    try {
      await init(first.peer);
      const params = { cwd: "/tmp", mcpServers: [] };
      const { sessionId } = await first.peer.request<{ sessionId: string }>("session/new", params);
      const prompt = (peer: RpcPeer, text: string) =>
        peer.request<{ stopReason: string; _meta: Json }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
      const done = await prompt(first.peer, "one");
      expect(done.stopReason).toBe("end_turn");
      const threadId = String(cloud(done).threadId);
      machineId = String(cloud(done).machineId);
      // The proxy's route arrives in a later Session Info update. An assertion at the load reply alone can miss a wake.
      const route = (updates: Update[]) => until(() => updates.find((u) =>
        u.sessionUpdate === "session_info_update" && (cloud(u).browser as Json | undefined)?.machine === machineId));
      await route(first.updates);
      first.stop();
      await until(() => app.control.getThread(threadId)?.status === "idle");
      await app.control.pauseMachine(machineId);
      const { lastActiveAt } = app.control.getMachine(machineId)!;
      const { lastSeq } = app.control.getThread(threadId)!;

      const b = bridge(state);
      current = b;
      await init(b.peer);
      const opened = await b.peer.request<{ _meta: Json }>(method, { sessionId, ...params });
      expect(cloud(opened)).toMatchObject({ machineId, threadId, status: "idle" });
      expect(cloud(await route(b.updates))).toMatchObject({ machineId, threadId });
      expect(wake).not.toHaveBeenCalled();
      // cmux repeats the current mode when it opens the chat.
      await b.peer.request("session/set_mode", { sessionId, modeId: "default" });
      const list = await b.peer.request<{ _meta: Json }>("session/set_config_option", { sessionId, configId: "cloud_machines", value: "list" });
      expect(rowsOf(list)?.find((m) => m.id === machineId)?.stage).toBe("paused");
      const text = (kind: string) => b.updates.filter((u) => u.sessionUpdate === kind).map((u) => u.content?.text).join("");
      expect(text("user_message_chunk")).toBe(method === "session/load" ? "one" : "");
      const history = method === "session/load" ? "echo: one" : "";
      expect(text("agent_message_chunk")).toBe(history);
      expect(app.control.getMachine(machineId)).toMatchObject({ state: "paused", lastActiveAt });
      expect(app.control.getThread(threadId)).toMatchObject({ machineId, lastSeq });
      expect(wake).not.toHaveBeenCalled();

      const reply = await prompt(b.peer, "two");
      expect(reply.stopReason).toBe("end_turn");
      expect(cloud(reply)).toMatchObject({ machineId, threadId });
      expect(text("agent_message_chunk")).toBe(history + "echo: two");
      expect(wake).toHaveBeenCalledTimes(1);
      expect(create).toHaveBeenCalledTimes(1);
    } finally {
      create.mockRestore();
      wake.mockRestore();
      current.stop();
      if (machineId) await app.control.deleteMachine(machineId);
    }
  }, 60_000);
}

test("cloud_prewarm on a backend that makes no standbys answers at once, says nothing wrong and makes no machine", async () => {
  const b = bridge("prewarm");
  try {
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const s = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    const answer = await b.peer.request<{ _meta: Json }>("session/set_config_option", { sessionId: s.sessionId, configId: "cloud_prewarm", value: "sm:claude" });
    expect(cloud(answer).refusal ?? null).toBeNull();
    // A value that names nothing is the bridge's defaults, not an error.
    await b.peer.request("session/set_config_option", { sessionId: s.sessionId, configId: "cloud_prewarm", value: ":" });
    await Bun.sleep(200);
    const listed = await b.peer.request<{ _meta: Json }>("session/set_config_option", { sessionId: s.sessionId, configId: "cloud_machines", value: "list" });
    expect(rowsOf(listed)).toEqual([]);
  } finally {
    b.stop();
  }
});

test("a machine with a time to live says when it is deleted; one without says nothing", () => {
  const machine = (id: string, ttlAt?: number | null) =>
    ({ id, name: id, size: "sm", state: "paused", driver: "local", createdAt: 0, lastActiveAt: 0, pooled: false, ttlAt }) as Parameters<typeof machineRows>[0][number];
  const rows = machineRows([machine("m_1", 1_800_000_000_000), machine("m_2", null), machine("m_3")], []);
  expect(rows.map((row) => row.evictAt)).toEqual([1_800_000_000_000, undefined, undefined]);
});
