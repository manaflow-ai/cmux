import { afterEach, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { type Server, type Socket, createServer } from "node:net";
import { join } from "node:path";
import { type CloudClient, CloudError } from "@cloud-ts/client";
import { AcpmuxSocket } from "../apps/cmux-bridge/src/acpmux.ts";
import { AskPauses, type MoveDeps, type MoveEntry, MoveRegistry, holdMoved, place, settleAsked, toCloud } from "../apps/cmux-bridge/src/moves.ts";

// The agent daemon holds a chat that runs in Cloud, so nothing wakes its copy here (acpmux `hub/in_cloud.rs`). These
// are the bridge's words to it, over a real socket: what it sends for a chat that moved, came home, or was left between.

const ends: (() => void)[] = [];
afterEach(() => ends.splice(0).forEach((end) => end()));

type Call = { method: string; params: Record<string, unknown> };
type Mark = { chatId?: string; threadId?: string; waiting?: boolean } | null;

/** A daemon with the chats of `rows`; `held` is what it holds for Cloud. An `old` one knows no marks. */
function daemon(rows: Record<string, unknown>[], o: { old?: boolean; held?: Record<string, Mark>; cloud?: (path: string) => unknown } = {}) {
  const dir = mkdtempSync("/tmp/cmux-mark-");
  const calls: Call[] = [];
  const held: Record<string, Mark> = { ...o.held };
  const socks = new Set<Socket>();
  const answer = (m: Call): unknown => {
    if (m.method === "initialize") return { _meta: { acpmux: { features: o.old ? ["sessionPause"] : ["sessionPause", "sessionInCloud"] } } };
    if (m.method === "_acpmux/sessions") return { sessions: rows };
    calls.push(m);
    const id = String(m.params.sessionId);
    if (o.old) return { sessionId: id };
    if (m.method === "_acpmux/pause") return { paused: true, ...(m.params.inCloud ? { inCloud: (held[id] = m.params.inCloud as Mark) } : {}) };
    if (m.params.fromCloud === "ask") return { woke: false, inCloud: held[id] ?? null };
    if (m.params.fromCloud === true) held[id] = null;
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
  const deps: MoveDeps = { client, registry, local, hostId: "host", log: (l) => log.push(l) };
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

// Cloud's word on whether it has a chat. Everything but its own clear answer is unclear, and an unclear chat never wakes
// here by itself: with a bad connection both the move's answer and the question after it are lost.

const chat = (more: Record<string, unknown> = {}) => ({ id: "mv_s1", place: "local", policy: "here", threadId: null, ...more });
const says = (c: Record<string, unknown>, reason = "set to run here") => ({ chat: c, action: { action: "none", reason } });
const lost = () => Promise.reject(new Error("the connection dropped"));
const waiting = { chatId: "mv_s1", waiting: true };
const askedFor = (more: Partial<MoveEntry> = {}) => entry("s1", { threadId: undefined, asked: {}, ...more });

/** A chat with a folder and a transcript, moved through the real client; `toCloudSays` and `reads` are Cloud's answers. */
async function moving(toCloudSays: () => unknown, reads: () => unknown, o: { policy?: "cloud"; setPolicy?: () => unknown } = {}) {
  const home = mkdtempSync("/tmp/cmux-move-");
  ends.push(() => rmSync(home, { recursive: true, force: true }));
  const cwd = join(home, "repo");
  mkdirSync(cwd);
  const git = (...a: string[]) => execFileSync("git", ["-C", cwd, "-c", "user.name=t", "-c", "user.email=t@example.com", ...a]);
  git("init", "-q");
  writeFileSync(join(cwd, "a.txt"), "one\n");
  git("add", ".");
  git("commit", "-q", "-m", "one");
  const dir = join(home, ".claude", "projects", cwd.replace(/[^a-zA-Z0-9]/g, "-"));
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "a-s1.jsonl"), "{}\n");
  const d = daemon([row("s1", { cwd })], {
    cloud: (path) => {
      if (path.endsWith("/ready")) return { machineId: "m1", agent: {} };
      if (path === "/v1/move/chats") return says(chat({ localCwd: cwd }));
      if (path.endsWith("/haves")) return { haves: [] };
      if (path.endsWith("/to-cloud")) return toCloudSays();
      if (path.endsWith("/policy")) return (o.setPolicy ?? lost)();
      if (path === "/v1/move/chats/mv_s1") return reads();
      return { missing: [] };
    },
  });
  Object.assign(d.deps.client, { raw: async () => new Response("{}"), thread: async (id: string) => ({ id, status: "idle" }) });
  Object.assign(d.deps, { home, askAgain: [0, 0, 0] });
  const run = toCloud(d.deps, "s1", { policy: o.policy });
  return { ...d, run };
}
const woken = (calls: Call[]) => calls.filter((c) => c.method === "_acpmux/wake" && c.params.fromCloud === true).length;

test("the answer to a move is lost and so is the question after it: the chat waits here and does not wake", async () => {
  const d = await moving(lost, lost);
  await expect(d.run).rejects.toMatchObject({ code: "unclear" });
  expect(woken(d.calls)).toBe(0);
  expect(d.held.s1).toMatchObject(waiting);
  expect(d.registry.find("s1")).toMatchObject({ place: "cloud", asked: { over: true } });
});

test("a move Cloud still works on is unclear, though it reads as here", async () => {
  const d = await moving(lost, () => says(chat(), "a move is running"));
  await expect(d.run).rejects.toMatchObject({ code: "unclear" });
  expect(woken(d.calls)).toBe(0);
});

test("a move whose answer is lost wakes the chat here once Cloud clearly says it is not there", async () => {
  let asks = 0;
  const d = await moving(lost, () => (++asks < 3 ? lost() : says(chat())));
  await expect(d.run).rejects.toThrow("the connection dropped");
  expect(woken(d.calls)).toBe(1);
  expect(d.registry.find("s1")).toMatchObject({ place: "local" });
  expect(d.registry.find("s1")?.asked).toBeUndefined();
});

test("a move whose answer is lost is done when Cloud says the chat is there", async () => {
  const d = await moving(lost, () => says(chat({ place: "cloud", threadId: "th_1" })));
  expect((await d.run).thread.id).toBe("th_1");
  expect(woken(d.calls)).toBe(0);
  expect(d.held.s1).toMatchObject({ threadId: "th_1" });
});

test("a move Cloud turns down before it began wakes the chat here at once", async () => {
  let asks = 0;
  const d = await moving(() => Promise.reject(new CloudError(402, "the plan has no room", false, { code: "cloud.plan.required" })), () => (asks++, lost()));
  await expect(d.run).rejects.toThrow("the plan has no room");
  expect(woken(d.calls)).toBe(1);
  expect(asks).toBe(0);
});

test("a policy that cannot be set after the move does not wake the chat here", async () => {
  const d = await moving(() => ({ chat: chat({ place: "cloud", threadId: "th_1" }), thread: { id: "th_1" } }), lost, { policy: "cloud" });
  expect((await d.run).thread.id).toBe("th_1");
  expect(woken(d.calls)).toBe(0);
  expect(d.held.s1).toMatchObject({ threadId: "th_1" });
});

test("a chat Cloud never answered for is asked about again: held for its thread, home, or as it is", async () => {
  const there = daemon([row("s1")], { held: { s1: waiting }, cloud: () => says(chat({ place: "cloud", threadId: "th_1" })) });
  there.registry.put(askedFor({ shown: "c1", session: "cv2_1" }));
  await settleAsked(there.deps);
  expect(there.held.s1).toMatchObject({ threadId: "th_1" });
  expect(there.registry.find("s1")).toMatchObject({ place: "cloud", threadId: "th_1" });
  expect(there.registry.find("s1")?.asked).toBeUndefined();

  const home = daemon([row("s1")], { held: { s1: waiting }, cloud: () => says(chat()) });
  home.registry.put(askedFor({ asked: { threadId: "th_0" } }));
  await holdMoved(home.deps);
  expect(home.held.s1).toBeNull();
  expect(home.registry.find("s1")).toMatchObject({ place: "local", threadId: "th_0" });

  for (const cloud of [lost, () => Promise.reject(new CloudError(404, "no such chat", false, { code: "not_found" })), () => says(chat(), "a move is running"), () => says(chat({ place: "cloud" }))]) {
    const d = daemon([row("s1")], { held: { s1: waiting }, cloud });
    d.registry.put(askedFor());
    await settleAsked(d.deps);
    expect(woken(d.calls)).toBe(0);
    expect(d.registry.find("s1")?.asked).toBeDefined();
  }
});

test("a chat another live process is moving now is not asked about", async () => {
  let asks = 0;
  const d = daemon([row("s1")], { held: { s1: {} }, cloud: () => (asks++, says(chat())) });
  d.registry.put(askedFor());
  await settleAsked(d.deps);
  await expect(place(d.deps, "s1", "local")).rejects.toMatchObject({ code: "unclear" });
  expect([asks, woken(d.calls)]).toEqual([0, 0]);
});

test("taking back a chat Cloud never answered for says it is unclear, and --force names the risk", async () => {
  for (const listed of [true, false]) {
    const d = daemon([row("s1")], { held: { s1: waiting }, cloud: lost });
    if (listed) d.registry.put(askedFor());
    await expect(place(d.deps, "s1", "local")).rejects.toThrow(/has not said yet.*--force.*run twice/);
    expect(woken(d.calls)).toBe(0);
    expect(await place(d.deps, "s1", "local", { force: true })).toMatchObject({ status: "moved", place: "local" });
    expect(d.held.s1).toBeNull();
    expect(d.registry.find("s1")?.asked).toBeUndefined();
  }
});

test("a chat Cloud never answered for keeps no other moved chat from its messages", () => {
  const d = daemon([row("s1"), row("s2")]);
  d.registry.put(askedFor());
  d.registry.put(entry("s2"));
  expect(d.registry.threadOf("s2")).toBe("th_s2");
  expect(() => d.registry.threadOf("s1")).toThrow("has not said yet whether it has this chat");
});

test("Cloud is asked again after longer and longer pauses, at most a minute, and at once after a sleep", () => {
  const pauses = new AskPauses(10_000);
  const asked: number[] = [];
  for (let now = 0; now <= 300_000; now += 10_000) if (pauses.due("mv_1", now)) asked.push(now / 1000);
  expect(asked).toEqual([0, 10, 30, 70, 130, 190, 250]);
  expect(pauses.due("mv_2", 300_000)).toBe(true);
  expect(pauses.due("mv_1", 8 * 3_600_000)).toBe(true);
  pauses.keep([]);
  expect(pauses.due("mv_1", 8 * 3_600_000 + 1)).toBe(true);
});
