import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { type Server, type Socket, createServer } from "node:net";
import { join } from "node:path";
import { type CloudClient, CloudError } from "@cloud-ts/client";
import { claudeProjectDir } from "../packages/client/src/move-git.ts";
import { AcpmuxSocket } from "../apps/cmux-bridge/src/acpmux.ts";
import { type MoveDeps, type MoveEntry, MoveRegistry, holdMoved, place, toCloud } from "../apps/cmux-bridge/src/moves.ts";

// The agent daemon holds a chat that runs in Cloud, so nothing wakes its copy here (acpmux `hub/in_cloud.rs`). These
// are the bridge's words to it, over a real socket: what it sends for a chat that moved, came home, or was left between.

const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));

type Call = { method: string; params: Record<string, unknown> };
type Mark = { chatId?: string; threadId?: string; list?: string; move?: string } | null;

/** A daemon with the chats of `rows`; `held` is what it holds for Cloud. An `old` one knows no marks. */
function daemon(rows: Record<string, unknown>[], o: { old?: boolean; held?: Record<string, Mark>; cloud?: (path: string) => unknown; asked?: (method: string) => void } = {}) {
  const dir = mkdtempSync("/tmp/cmux-mark-");
  // A chat moves only with its saved conversation, so each has one in this test's own home.
  for (const r of rows as { cwd: string; agentSessionId: string }[]) {
    mkdirSync(claudeProjectDir(dir, r.cwd), { recursive: true });
    writeFileSync(join(claudeProjectDir(dir, r.cwd), `${r.agentSessionId}.jsonl`), "{}\n");
  }
  const calls: Call[] = [];
  const held: Record<string, Mark> = { ...o.held };
  const socks = new Set<Socket>();
  const answer = (m: Call): unknown => {
    o.asked?.(m.method);
    if (m.method === "initialize") return { _meta: { acpmux: { features: o.old ? ["sessionPause"] : ["sessionPause", "sessionInCloud"] } } };
    if (m.method === "_acpmux/sessions") return { sessions: rows };
    if (m.method === "_acpmux/session_files") return { files: [] };
    calls.push(m);
    const id = String(m.params.sessionId);
    if (o.old) return { sessionId: id };
    if (m.method === "_acpmux/pause") return { paused: true, ...(m.params.inCloud ? { inCloud: (held[id] = m.params.inCloud as Mark) } : {}) };
    if (m.params.fromCloud === "ask") return { woke: false, inCloud: held[id] ?? null };
    if (m.params.fromCloud === true) held[id] = null;
    const given = (m.params.fromCloud as { move?: string } | undefined)?.move;
    if (given && held[id]?.move === given) held[id] = null;
    return { woke: true };
  };
  const listen = (): Server => {
    const server = createServer((sock) => {
      socks.add(sock);
      let buf = "";
      sock.on("data", (d) => {
        buf += d.toString();
        for (let i = buf.indexOf("\n"); i >= 0; i = buf.indexOf("\n")) {
          const m = JSON.parse(buf.slice(0, i)) as Call & { id: number };
          buf = buf.slice(i + 1);
          sock.write(`${JSON.stringify({ jsonrpc: "2.0", id: m.id, result: answer(m) })}\n`);
        }
      });
    });
    server.listen(join(dir, "d.sock"));
    return server;
  };
  const server = listen();
  const local = new AcpmuxSocket(join(dir, "d.sock"));
  const registry = new MoveRegistry(join(dir, "moves", "moves.json"));
  const log: string[] = [];
  const client = { call: async (_: string, path: string) => o.cloud?.(path) } as unknown as CloudClient;
  const deps: MoveDeps = { client, registry, local, home: dir, hostId: "host", log: (l) => log.push(l) };
  ends.push(() => {
    local.close();
    for (const s of socks) s.destroy();
    server.close();
    rmSync(dir, { recursive: true, force: true });
  });
  return { calls, held, local, registry, deps, log };
}

const row = (sessionId: string, more: Record<string, unknown> = {}) => ({ sessionId, harness: "claude", family: "claude", agentSessionId: `a-${sessionId}`, cwd: "/tmp", lane: { state: "idle" }, ...more });
const entry = (local: string, more: Partial<MoveEntry> = {}): MoveEntry => ({ chatId: `mv_${local}`, agent: "claude", agentSessionId: `a-${local}`, cwd: "/tmp", local, threadId: `th_${local}`, policy: "cloud", place: "cloud", updatedAt: 0, ...more });

test("a chat that moved before the daemon could hold it is held at the bridge's next start, once", async () => {
  const d = daemon([row("s1")]);
  d.registry.put(entry("s1"));
  await holdMoved(d.deps);
  expect(d.calls).toMatchObject([{ method: "_acpmux/pause", params: { sessionId: "s1", inCloud: { chatId: "mv_s1", threadId: "th_s1" } } }]);
  expect(d.registry.find("s1")?.held).toBe(true);
  await holdMoved(d.deps);
  expect(d.calls.length).toBe(1);
});

test("only a whole entry that says Cloud is held", async () => {
  const d = daemon([row("s1"), row("s2"), row("s3")]);
  d.registry.put(entry("s1", { threadId: undefined }));
  d.registry.put(entry("s2", { place: "local" }));
  d.registry.put(entry("s3", { local: undefined }));
  d.registry.put(entry("gone"));
  await holdMoved(d.deps);
  expect(d.calls).toEqual([]);
});

test("a chat used here after its move stays usable here", async () => {
  const d = daemon([row("s1", { lastTurn: { endedAt: Date.now() + 60_000 } }), row("s2", { lane: { state: "working" } })]);
  d.registry.put(entry("s1"));
  d.registry.put(entry("s2"));
  await holdMoved(d.deps);
  expect(d.calls).toEqual([]);
  expect(d.log.filter((l) => l.includes("was used here after its move")).length).toBe(2);
});

test("a list that cannot be read holds nothing and says so", async () => {
  const d = daemon([row("s1")]);
  for (const text of ['{"chats": {"mv_s1": {', "null", '{"offers": {}}']) {
    mkdirSync(join(d.registry.path, ".."), { recursive: true });
    writeFileSync(d.registry.path, text);
    d.log.length = 0;
    await holdMoved(d.deps);
    expect(d.calls).toEqual([]);
    expect(d.log.join()).toContain("cannot be read");
  }
});

test("a daemon that knows no marks is asked for none, and its chats are not stopped", async () => {
  const d = daemon([row("s1")], { old: true });
  d.registry.put(entry("s1"));
  await holdMoved(d.deps);
  expect(d.calls).toEqual([]);
  expect(d.registry.find("s1")?.held).toBeUndefined();
});

test("a chat that is home but still held is let go at the next start", async () => {
  const d = daemon([row("s1")], { held: { s1: { chatId: "mv_s1", threadId: "th_s1" } } });
  d.registry.put(entry("s1", { place: "local", held: true }));
  await holdMoved(d.deps);
  expect(d.held.s1).toBeNull();
  expect(d.registry.find("s1")?.held).toBe(false);
});

test("bringing a chat back lets go of one the daemon still holds, though the list has it home", async () => {
  const d = daemon([row("s1")], { held: { s1: { chatId: "mv_s1", threadId: "th_s1" } } });
  d.registry.put(entry("s1", { place: "local", policy: "here", held: true }));
  expect((await place(d.deps, "s1", "local")).status).toBe("already");
  expect(d.held.s1).toBeNull();
});

test("a chat held for a move that never named a thread comes back though no list has it", async () => {
  const d = daemon([row("s1")], { held: { s1: {} } });
  expect(await place(d.deps, "s1", "local")).toMatchObject({ status: "moved", place: "local", local: "s1" });
  expect(d.held.s1).toBeNull();
});

test("a chat whose machine is gone in Cloud says so, and --force goes on from the copy here", async () => {
  const refused = (status: number, code: string) => new CloudError(status, "gone", false, { code });
  const inCloud = { chat: { id: "mv_s1", place: "cloud", policy: "here", localCwd: process.cwd() } };
  for (const cloud of [
    () => Promise.reject(refused(404, "not_found")),
    (path: string) => (path.endsWith("/back/begin") ? Promise.reject(refused(409, "not_in_cloud")) : inCloud),
  ]) {
    const d = daemon([row("s1")], { cloud, held: { s1: { chatId: "mv_s1", threadId: "th_s1" } } });
    d.registry.put(entry("s1", { held: true, cwd: process.cwd() }));
    await expect(place(d.deps, "s1", "local")).rejects.toThrow("with --force");
    expect(d.held.s1).not.toBeNull();
    expect(await place(d.deps, "s1", "local", { force: true })).toMatchObject({ status: "moved", place: "local" });
    expect(d.held.s1).toBeNull();
    expect(d.registry.find("s1")).toMatchObject({ place: "local", held: false });
  }
});

test("a chat that was never in Cloud is not woken by asking for it back", async () => {
  const d = daemon([row("s1")]);
  await expect(place(d.deps, "s1", "local")).rejects.toThrow("this chat has not been in Cloud");
  expect(d.calls.every((c) => c.params.fromCloud === "ask")).toBe(true);
});

test("a chat that neither the list nor Cloud has any more comes back with --force, and without it says why", async () => {
  const cloud = () => Promise.reject(new CloudError(404, "gone", false, { code: "not_found" }));
  const d = daemon([row("s1")], { held: { s1: { chatId: "mv_s1", threadId: "th_s1" } }, cloud });
  await expect(place(d.deps, "s1", "local")).rejects.toThrow("--force");
  expect(d.held.s1).toEqual({ chatId: "mv_s1", threadId: "th_s1" });
  expect(await place(d.deps, "s1", "local", { force: true })).toMatchObject({ status: "moved", place: "local", local: "s1" });
  expect(d.held.s1).toBeNull();
  // A Cloud that does not answer is no "gone".
  const down = daemon([row("s1")], { held: { s1: { chatId: "mv_s1", threadId: "th_s1" } }, cloud: () => Promise.reject(new CloudError(503, "down", true)) });
  await expect(place(down.deps, "s1", "local", { force: true })).rejects.toThrow("down");
  expect(down.held.s1).not.toBeNull();
});

test("a chat brought home while the bridge starts is not held again", async () => {
  // Home before the start's look at the chat ended, and home only once the daemon was already told to hold it.
  for (const at of ["_acpmux/sessions", "_acpmux/pause"]) {
    const home = () => d.registry.put(entry("s1", { place: "local", held: false }));
    const d: ReturnType<typeof daemon> = daemon([row("s1")], { asked: (method) => void (method === at && home()) });
    d.registry.put(entry("s1"));
    await holdMoved(d.deps);
    expect(d.held.s1 ?? null).toBeNull();
    expect(d.registry.find("s1")).toMatchObject({ place: "local", held: false });
  }
});

test("a chat used here after its move is not held because only its policy changed since", async () => {
  const d = daemon([row("s1", { lastTurn: { endedAt: 2_000 } }), row("s2", { lastTurn: { endedAt: 500 } })]);
  for (const id of ["s1", "s2"]) d.registry.put(entry(id, { movedAt: 1_000 }));
  for (const id of ["s1", "s2"]) d.registry.put({ ...d.registry.find(id)!, policy: "auto" });
  expect(d.registry.find("s1")!.updatedAt).toBeGreaterThan(2_000);
  await holdMoved(d.deps);
  expect(d.calls.map((c) => c.params.sessionId)).toEqual(["s2"]);
  expect(d.registry.find("s1")?.held).toBeUndefined();
});

/** Cloud up to the stop of a move: the chat is registered and its machine is ready. */
const readyCloud = (path: string) => (path.endsWith("/ready") ? { machineId: "m_1" } : { chat: { id: "mv_s1", policy: "cloud" } });

test("a stop whose answer is lost after the daemon held the chat lets the chat go again", async () => {
  const d = daemon([row("s1")], { cloud: readyCloud });
  d.local.stop = async (sessionId, o) => {
    await d.local.request("_acpmux/pause", { sessionId, inCloud: o?.cloud });
    expect(d.held.s1?.move).toBeString();
    throw new Error("cmux's agent daemon closed the connection");
  };
  await expect(toCloud(d.deps, "s1")).rejects.toThrow("closed the connection");
  expect(d.held.s1).toBeNull();
  expect(d.registry.find("s1")).toBeUndefined();
});

test("a stop that is refused for another's move, or for the thread the chat has, lets go of neither", async () => {
  for (const mark of [{ list: "/x/moves.json", move: "another" }, { chatId: "mv_s1", threadId: "th_s1" }]) {
    const d = daemon([row("s1")], { cloud: readyCloud, held: { s1: mark } });
    d.local.stop = async () => {
      throw new Error("chat.in_cloud: this chat is moving to Cloud");
    };
    await expect(toCloud(d.deps, "s1")).rejects.toThrow("chat.in_cloud");
    expect(d.held.s1).toEqual(mark);
  }
});

test("a second move of a chat this process is moving is the same move", async () => {
  const d = daemon([row("s1")], { cloud: readyCloud });
  let stops = 0;
  d.local.stop = async () => {
    stops += 1;
    await new Promise((r) => setTimeout(r, 20));
    throw new Error("not stopped");
  };
  const both = await Promise.allSettled([toCloud(d.deps, "s1"), toCloud(d.deps, "s1")]);
  expect(both.map((r) => r.status)).toEqual(["rejected", "rejected"]);
  expect(stops).toBe(1);
  await expect(toCloud(d.deps, "s1")).rejects.toThrow("not stopped");
  expect(stops).toBe(2);
});
