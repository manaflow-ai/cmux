import { afterAll, beforeAll, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { ChatEvent } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import type { MoveAction, MoveStep } from "../packages/client/src/move.ts";
import { MoveError, bringBack, checkpoint, getChat, handoff, moveToCloud, onMoveMessage, presence, readyForMove, registerChat, setPolicy, watchMoves } from "../packages/client/src/move.ts";
import { claudeProjectDir, looksSecret } from "../packages/client/src/move-git.ts";
import { moveFeature } from "../server/control/src/features/move.ts";
import { start } from "../server/control/src/main.ts";

// Move to Cloud / Bring Back / AutoCloud end to end: real git repositories on "this computer",
// the local driver's machines as Cloud, and a fake ACP harness that keeps a transcript and
// loads sessions the way Claude Code does.

let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
const feature = moveFeature({ leaseMs: 400, sweepMs: 0 });
const tmp = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-move-")));
const localHome = join(tmp, "home");
const dataDir = join(tmp, "data");

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [feature] });
  client = new CloudClient({ baseUrl: app.url });
});
afterAll(() => {
  app.stop();
  rmSync(tmp, { recursive: true, force: true });
});

async function until<T>(f: () => T | undefined | false | null, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

function git(cwd: string, ...args: string[]): string {
  const r = spawnSync("git", ["-c", "user.name=me", "-c", "user.email=me@example.invalid", ...args], { cwd, encoding: "utf8" });
  if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr}`);
  return r.stdout.trim();
}

/** A repository with a commit, on branch `feature`, with every kind of local change. */
function makeRepo(name: string): string {
  const repo = join(tmp, name);
  mkdirSync(repo, { recursive: true });
  git(repo, "init", "-q", "-b", "main");
  writeFileSync(join(repo, ".gitignore"), "ignored.txt\nbuild/\n");
  writeFileSync(join(repo, "a.txt"), "a1\n");
  writeFileSync(join(repo, "b.txt"), "b1\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "first");
  git(repo, "checkout", "-q", "-b", "feature");
  writeFileSync(join(repo, "c.txt"), "c1\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "second");
  writeFileSync(join(repo, "a.txt"), "a2 unstaged\n"); // modified, not staged
  rmSync(join(repo, "b.txt")); // deleted, not staged
  writeFileSync(join(repo, "staged.txt"), "staged\n");
  git(repo, "add", "staged.txt"); // new, staged
  writeFileSync(join(repo, "new.txt"), "untracked\n"); // untracked
  writeFileSync(join(repo, "ignored.txt"), "local only\n"); // ignored
  writeFileSync(join(repo, ".env"), "TOKEN=secret\n"); // untracked, looks like a secret
  return repo;
}

/** A harness session on "this computer": new, or a resume of `load`. */
async function localSession(cwd: string, load?: string) {
  const host = new AcpHost("claude", join(localHome, "chats"), { ...process.env, CLOUD_TS_HOME: localHome });
  const evs: ChatEvent[] = [];
  const { session } = await host.start({ sessionId: newId("s"), cwd, load: load ? { agentSessionId: load } : undefined }, (e) => evs.push(e));
  return {
    id: session.agentSessionId!,
    evs,
    async say(text: string) {
      const n = evs.length;
      await session.prompt(text);
      return evs.slice(n).filter((e) => e.t === "text").map((e) => (e as { text: string }).text).join(""); // prettier-ignore
    },
    stop: () => session.close(),
  };
}

const events = (threadId: string) => app.store.events(threadId).map((e) => e.ev);
const texts = (threadId: string, t: "user" | "text") => events(threadId).filter((e) => e.t === t).map((e) => (e as { text: string }).text); // prettier-ignore

/** One turn in Cloud; resolves with the answer's text. */
async function cloudTurn(threadId: string, text: string): Promise<string> {
  const before = events(threadId).filter((e) => e.t === "turn_end").length;
  await client.prompt(threadId, text);
  await until(() => events(threadId).filter((e) => e.t === "turn_end").length > before && app.control.getThread(threadId)!.status === "idle");
  return texts(threadId, "text").at(-1)!;
}

async function onMachine(threadId: string, ...cmd: string[]): Promise<string> {
  const t = app.control.getThread(threadId)!;
  const r = await app.control.exec(t.machineId!, cmd, t.cwd!);
  return r.stdout.trim();
}

let repo: string;
let sid: string;
let threadId: string;
let firstBundle = 0;

test("Move to Cloud carries the branch, staged, unstaged and untracked work, and the session continues there", async () => {
  repo = makeRepo("proj");
  const local = await localSession(repo);
  sid = local.id;
  expect(await local.say("hello from here")).toBe("turn 1: hello from here");
  local.stop();
  const statusBefore = git(repo, "status", "--porcelain");

  const r = await moveToCloud(client, { cwd: repo, agent: "claude", agentSessionId: sid, title: "proj chat", home: localHome, hostId: "mac-1" });
  threadId = r.thread!.id;
  firstBundle = r.bundleBytes;
  expect(firstBundle).toBeGreaterThan(0);
  expect(r.chat.place).toBe("cloud");
  expect(r.chat.policy).toBe("cloud"); // asked for by hand: it stays in Cloud
  expect(r.skipped).toEqual([".env"]);

  // The machine's folder is in the same git state as the local one.
  expect(await onMachine(threadId, "git", "rev-parse", "HEAD")).toBe(git(repo, "rev-parse", "HEAD"));
  expect(await onMachine(threadId, "git", "symbolic-ref", "--short", "HEAD")).toBe("feature");
  const status = (await onMachine(threadId, "git", "status", "--porcelain")).split("\n").map((l) => l.trim()).sort(); // prettier-ignore
  expect(status).toEqual(["?? new.txt", "A  staged.txt", "D b.txt", "M a.txt"].map((l) => l.trim()).sort());
  expect(await onMachine(threadId, "cat", "a.txt")).toBe("a2 unstaged");
  expect(await onMachine(threadId, "ls", "-A")).not.toMatch(/ignored\.txt|\.env/);

  // The thread shows the local history, and the same harness session goes on with it.
  expect(texts(threadId, "user")).toEqual(["hello from here"]);
  expect(texts(threadId, "text")).toEqual(["turn 1: hello from here"]);
  expect(await cloudTurn(threadId, "now in cloud")).toBe("turn 2: now in cloud");

  // Nothing changed on this computer.
  expect(git(repo, "status", "--porcelain")).toBe(statusBefore);
});

test("Bring Back returns the machine's commits, changes, untracked files and transcript, and the session resumes here", async () => {
  expect(await cloudTurn(threadId, "write cloud.txt made in cloud")).toBe("wrote cloud.txt");
  expect(await cloudTurn(threadId, "commit cloud work")).toBe("committed");
  expect(await cloudTurn(threadId, "write later.txt not committed")).toBe("wrote later.txt");
  const cloudHead = await onMachine(threadId, "git", "rev-parse", "HEAD");
  expect(cloudHead).not.toBe(git(repo, "rev-parse", "HEAD"));

  const r = await bringBack(client, threadId, { home: localHome });
  expect(r.chat.place).toBe("local");
  expect(r.chat.policy).toBe("here");
  expect(r.backupRef).toBeNull(); // the folder was as the chat left it: nothing to keep
  expect(git(repo, "rev-parse", "HEAD")).toBe(cloudHead);
  expect(git(repo, "symbolic-ref", "--short", "HEAD")).toBe("feature");
  expect(git(repo, "log", "-1", "--format=%s")).toBe("cloud work");
  expect(git(repo, "status", "--porcelain")).toBe("?? .env\n?? later.txt");
  expect(readFileSync(join(repo, "cloud.txt"), "utf8")).toBe("made in cloud\n");
  expect(existsSync(join(repo, "b.txt"))).toBe(false); // the deletion was committed in Cloud
  // Files that never travelled are untouched.
  expect(readFileSync(join(repo, "ignored.txt"), "utf8")).toBe("local only\n");
  expect(readFileSync(join(repo, ".env"), "utf8")).toBe("TOKEN=secret\n");

  // The transcript is where the local harness reads it, with the Cloud turns in it.
  const transcript = readFileSync(join(claudeProjectDir(localHome, repo), `${sid}.jsonl`), "utf8");
  expect(transcript).toContain("now in cloud");
  expect(r.agentSessionId).toBe(sid);
  const local = await localSession(repo, sid);
  expect(await local.say("back home")).toBe("turn 6: back home");
  local.stop();

  // The machine's session stopped: only one place runs the chat.
  const t = app.control.getThread(threadId)!;
  await expect(client.call("POST", `/v1/move/chats/${threadId}/back/begin`, { haves: [] })).rejects.toThrow(/does not run in Cloud/);
  expect(t.status).toBe("idle");
});

test("a repeat move sends only what Cloud lacks, keeps the thread and adds the turns made here", async () => {
  writeFileSync(join(repo, "a.txt"), "a3 edited at home\n");
  const r = await moveToCloud(client, threadId, { home: localHome });
  expect(r.thread!.id).toBe(threadId);
  expect(r.bundleBytes).toBeGreaterThan(0);
  expect(r.bundleBytes).toBeLessThan(firstBundle); // one small commit, not the history
  expect(await onMachine(threadId, "cat", "a.txt")).toBe("a3 edited at home");
  expect(await onMachine(threadId, "git", "status", "--porcelain")).toBe(git(repo, "status", "--porcelain").replace("?? .env\n", ""));
  // The log has each turn once: the old ones were not replayed, the local one was added.
  expect(texts(threadId, "user").filter((t) => t === "hello from here")).toHaveLength(1);
  expect(texts(threadId, "user").at(-1)).toBe("back home");
  expect(texts(threadId, "text").at(-1)).toBe("turn 6: back home");
  expect(await cloudTurn(threadId, "again")).toBe("turn 7: again");

  // Nothing changed on either side: the way back and up again carries no bundle at all.
  await bringBack(client, threadId, { home: localHome });
  const again = await moveToCloud(client, threadId, { home: localHome });
  expect(again.bundleBytes).toBe(0);
  expect(await cloudTurn(threadId, "third time")).toBe("turn 8: third time");
});

test("Bring Back refuses to write over work done here meanwhile, unless forced, and keeps the old state", async () => {
  await cloudTurn(threadId, "write a.txt cloud version");
  writeFileSync(join(repo, "a.txt"), "edited here while away\n");
  const err = await bringBack(client, threadId, { home: localHome }).catch((e) => e);
  expect(err).toBeInstanceOf(MoveError);
  expect((err as MoveError).code).toBe("conflict");
  expect((err as MoveError).files).toEqual(["a.txt"]);
  expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("edited here while away\n"); // nothing changed
  expect((await getChat(client, threadId)).chat.place).toBe("cloud"); // and the chat still runs in Cloud
  expect(await cloudTurn(threadId, "still here")).toMatch(/^turn \d+: still here$/);

  const r = await bringBack(client, threadId, { home: localHome, force: true });
  expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("cloud version\n");
  expect(r.backupRef).toMatch(/^refs\/cmux\/move\/before\//);
  expect(git(repo, "show", `${r.backupRef}:a.txt`)).toBe("edited here while away");
});

test("a chat that went on in Cloud after the copy was made is not committed from the stale copy", async () => {
  await moveToCloud(client, threadId, { home: localHome });
  const begin = await client.call<{ transferId: string }>("POST", `/v1/move/chats/${threadId}/back/begin`, { haves: [] });
  await cloudTurn(threadId, "one more thing");
  await expect(client.call("POST", `/v1/move/chats/${threadId}/back/commit`, { transferId: begin.transferId })).rejects.toThrow(/went on in Cloud/);
  expect((await getChat(client, threadId)).chat.place).toBe("cloud");
  await bringBack(client, threadId, { home: localHome }); // a fresh copy works
});

test("Bring Back is idempotent when begin and commit are retried", async () => {
  await moveToCloud(client, threadId, { home: localHome });
  const first = await client.call<{ transferId: string }>("POST", `/v1/move/chats/${threadId}/back/begin`, { haves: [] });
  const second = await client.call<{ transferId: string }>("POST", `/v1/move/chats/${threadId}/back/begin`, { haves: [] });
  expect(second.transferId).toBe(first.transferId);

  expect((await client.call<{ chat: { place: string } }>("POST", `/v1/move/chats/${threadId}/back/commit`, { transferId: first.transferId })).chat.place).toBe("local");
  expect((await client.call<{ chat: { place: string } }>("POST", `/v1/move/chats/${threadId}/back/commit`, { transferId: second.transferId })).chat.place).toBe("local");
  expect((await getChat(client, threadId)).chat.place).toBe("local");
});

for (const inferenceMode of ["free", "free_zdr", "zdr"] as const) {
  test(`a ${inferenceMode} chat cannot be interrupted, exported again or released to a client with an older copy`, async () => {
    const cwd = makeRepo(`pinned-${inferenceMode}`);
    const local = await localSession(cwd);
    await local.say("one");
    local.stop();
    const { chat } = await moveToCloud(client, { cwd, agent: "claude", agentSessionId: local.id, home: localHome });
    const path = `/v1/move/chats/${chat.id}/back`;
    const copy = await client.call<{ transferId: string }>("POST", `${path}/begin`, {});
    await setPolicy(client, chat.id, "here");
    const id = chat.threadId!;
    app.control.updateThread(id, { inferenceMode, status: "working" });
    await expect(client.call("POST", `${path}/begin`, { interrupt: true })).rejects.toThrow("Start a new chat");
    expect(app.control.getThread(id)!.status).toBe("working");
    app.control.updateThread(id, { status: "idle" });
    await expect(client.call("POST", `${path}/begin`, {})).rejects.toThrow("Start a new chat");
    await expect(client.call("POST", `${path}/commit`, { transferId: copy.transferId })).rejects.toThrow("Start a new chat");
    await expect(setPolicy(client, chat.id, "auto")).rejects.toThrow("Start a new chat");
    expect(await getChat(client, id)).toMatchObject({ chat: { place: "cloud", policy: "here", epoch: chat.epoch }, action: { action: "none" } });
    const p = await presence(client, { hostId: cwd, state: "awake", chats: [{ id: chat.id, working: true }] });
    expect(p.actions.filter((a) => a.chatId === chat.id)).toEqual([]);
  }, 30_000);
}

test("a mode selected during export prevents the copy from being stored or returned", async () => {
  const cwd = makeRepo("pinned-during-export");
  const local = await localSession(cwd);
  await local.say("one");
  local.stop();
  const { chat } = await moveToCloud(client, { cwd, agent: "claude", agentSessionId: local.id, home: localHome });
  const control = app.control as unknown as { requestMachine: (id: string, ns: string, type: string, ...rest: unknown[]) => Promise<unknown> };
  const asked = control.requestMachine;
  control.requestMachine = async (id, ns, type, ...rest) => {
    const answer = await asked.call(app.control, id, ns, type, ...rest);
    if (type === "export") app.control.updateThread(chat.threadId!, { inferenceMode: "free_zdr" });
    return answer;
  };
  try {
    await expect(client.call("POST", `/v1/move/chats/${chat.id}/back/begin`, {})).rejects.toThrow("Start a new chat");
    expect(app.control.ctx.sql.all("SELECT id FROM move_transfers WHERE chat_id = ? AND direction = 'down'", chat.id)).toEqual([]);
  } finally {
    control.requestMachine = asked;
  }
}, 30_000);

test("AutoCloud and a returning client cannot restore a checkpoint after the thread gets a route restriction", async () => {
  const cwd = makeRepo("pinned-checkpoint");
  const local = await localSession(cwd);
  await local.say("one");
  local.stop();
  const s = { cwd, agent: "claude" as const, agentSessionId: local.id, home: localHome, hostId: "pinned-host" };
  const { chat } = await moveToCloud(client, s);
  await bringBack(client, chat.id, { home: localHome });
  await setPolicy(client, chat.id, "auto");
  const copy = await checkpoint(client, s);
  await presence(client, { hostId: s.hostId, state: "awake", chats: [{ id: chat.id, working: true }] });
  app.control.updateThread(chat.threadId!, { inferenceMode: "zdr" });
  await feature.sweep(Date.now() + 60_000);
  await expect(readyForMove(client, chat.id)).rejects.toThrow("Start a new chat");
  const row = app.control.ctx.sql.get<{ manifest: string }>("SELECT manifest FROM move_transfers WHERE chat_id = ? AND direction = 'up'", chat.id)!;
  for (const activate of [true, false]) {
    await expect(client.call("POST", `/v1/move/chats/${chat.id}/to-cloud`, { manifest: JSON.parse(row.manifest), activate })).rejects.toThrow("Start a new chat");
  }
  const p = await presence(client, { hostId: s.hostId, state: "sleeping", chats: [{ id: chat.id, working: true }] });
  expect(p.actions.filter((a) => a.chatId === chat.id)).toEqual([]);
  expect((await getChat(client, chat.id)).chat).toMatchObject({ place: "local", epoch: copy.chat.epoch, hasCheckpoint: true });
}, 30_000);

test("a Bring Back that another mover of the chat finished first ends with the chat here, not a refusal", async () => {
  // Chat move readback runs 49103734711 and 49142754637 (2026-12-13): the chat's policy was auto on
  // an awake computer, so AutoCloud's handoff brought it back while the person's move did too. The
  // other begin replaced this copy ("no such copy to finish") or its commit landed first ("the chat
  // does not run in Cloud"), and the person's move failed although the chat came here.
  await moveToCloud(client, threadId, { home: localHome });
  const step: MoveStep = async (name, work) => {
    if (name === "commit") {
      const other = await client.call<{ transferId: string }>("POST", `/v1/move/chats/${threadId}/back/begin`, { haves: [] });
      await client.call("POST", `/v1/move/chats/${threadId}/back/commit`, { transferId: other.transferId });
    }
    return work();
  };
  const r = await bringBack(client, threadId, { home: localHome, step });
  expect(r.chat.place).toBe("local");
  expect((await getChat(client, threadId)).chat.place).toBe("local");
});

test("AutoCloud: policy and presence decide, and handoff moves the chat at sleep and back at wake", async () => {
  const repo2 = makeRepo("auto");
  const local = await localSession(repo2);
  await local.say("auto chat");
  const s = { cwd: repo2, agent: "claude" as const, agentSessionId: local.id, home: localHome, hostId: "mac-1" };
  const reg = await registerChat(client, s, "auto");
  const chatId = reg.chat.id;
  expect(reg.chat).toMatchObject({ policy: "auto", place: "local", threadId: null });
  expect(reg.action.action).toBe("none");

  // Awake: stays here. The policy alone can ask for a move.
  expect((await presence(client, { hostId: "mac-1", state: "awake", chats: [{ id: chatId }] })).actions).toEqual([]);
  expect((await setPolicy(client, chatId, "cloud")).action.action).toBe("move_to_cloud");
  expect((await setPolicy(client, chatId, "here")).action.action).toBe("none");
  await setPolicy(client, chatId, "auto");

  // Going to sleep: the chat moves, and a turn that was running goes on in Cloud.
  let stopped = 0;
  const sleep = await handoff(client, {
    hostId: "mac-1",
    state: "sleeping",
    home: localHome,
    sessions: [{ ...s, chatId, working: true }],
    stopLocal: () => {
      stopped++;
      local.stop();
    },
  });
  expect(sleep.map((a) => [a.action.action, a.error])).toEqual([["move_to_cloud", undefined]]);
  expect(stopped).toBe(1);
  const chat = (await getChat(client, chatId)).chat;
  expect(chat).toMatchObject({ place: "cloud", policy: "auto" });
  await until(() => texts(chat.threadId!, "text").includes("turn 2: Continue."));
  await until(() => app.control.getThread(chat.threadId!)!.status === "idle");
  // While the computer sleeps the chat stays in Cloud.
  expect((await getChat(client, chatId)).action.action).toBe("none");

  // Awake again: the chat comes home, and stays on Auto.
  const wake = await handoff(client, { hostId: "mac-1", state: "awake", home: localHome, sessions: [], stopLocal: () => {} });
  expect(wake.map((a) => [a.action.action, a.error])).toEqual([["bring_back", undefined]]);
  expect((await getChat(client, chatId)).chat).toMatchObject({ place: "local", policy: "auto" });
  const back = await localSession(repo2, local.id);
  expect(await back.say("home again")).toBe("turn 3: home again");
  back.stop();

  // "here" brings a Cloud chat home; a running turn makes the client wait.
  await moveToCloud(client, chatId, { home: localHome });
  await setPolicy(client, chatId, "auto");
  app.control.updateThread(chat.threadId!, { status: "working" });
  await presence(client, { hostId: "mac-1", state: "awake" });
  expect((await getChat(client, chatId)).action.action).toBe("wait_turn_end");
  await expect(client.call("POST", `/v1/move/chats/${chatId}/back/begin`, { haves: [] })).rejects.toThrow(/a turn is running/);
  app.control.updateThread(chat.threadId!, { status: "idle" });
  expect((await setPolicy(client, chatId, "here")).action.action).toBe("bring_back");

  // A client that watches is told when a turn ends in Cloud and the chat should come home.
  const notices: MoveAction[] = [];
  const live = client.live((m) => void onMoveMessage(m, { action: (a) => notices.push(a) }));
  await watchMoves(live);
  await cloudTurn(chat.threadId!, "last cloud turn");
  await until(() => notices.find((a) => a.chatId === chatId && a.action === "bring_back"));
  live.close();
});

test("AutoCloud: when the computer goes away mid-work, Cloud takes the chat over from its last stored copy", async () => {
  const repo3 = makeRepo("lapse");
  const local = await localSession(repo3);
  await local.say("long task");
  const s = { cwd: repo3, agent: "claude" as const, agentSessionId: local.id, home: localHome, hostId: "mac-2" };
  const chatId = (await registerChat(client, s, "auto")).chat.id;
  const cp = await checkpoint(client, s, { prompt: "Continue." });
  expect(cp.thread).toBeNull();
  expect(cp.chat).toMatchObject({ place: "local", hasCheckpoint: true });

  const p = await presence(client, { hostId: "mac-2", state: "awake", chats: [{ id: chatId, working: true }] });
  expect(p.leaseMs).toBe(400);
  await feature.sweep(); // the lease holds: nothing happens
  expect((await getChat(client, chatId)).chat.place).toBe("local");

  await Bun.sleep(450); // the lid closed without a word
  await feature.sweep();
  const chat = (await getChat(client, chatId)).chat;
  expect(chat.place).toBe("cloud");
  expect(chat.epoch).toBe(1);
  await until(() => texts(chat.threadId!, "text").includes("turn 2: Continue."));
  expect(await onMachine(chat.threadId!, "cat", "new.txt")).toBe("untracked");

  // Back online, the computer learns its copy is stale before anything else.
  local.stop();
  const again = await presence(client, { hostId: "mac-2", state: "awake", chats: [{ id: chatId, working: true }] });
  expect(again.actions.filter((a) => a.chatId === chatId).map((a) => a.action)).toEqual(["stop_local"]);
}, 20_000); // a machine boot, a restore and a harness load: over the 5 s default when the whole suite runs

test("a chat is its owner's, and chunks are checked", async () => {
  const other = moveFeature({ sweepMs: 0 });
  expect(other.name).toBe("move");
  const r = await fetch(`${app.url}/v1/move/blobs/${"0".repeat(64)}`, { method: "PUT", body: "not that" });
  expect(r.status).toBe(400);
  expect((await fetch(`${app.url}/v1/move/machine/blobs/${"0".repeat(64)}?machine=m_x&token=nope`)).status).toBe(403);
  await expect(client.call("GET", "/v1/move/chats/mv_missing")).rejects.toThrow(/no such chat/);
  expect(looksSecret(".env")).toBe(true);
  expect(looksSecret("config/id_ed25519")).toBe(true);
  expect(looksSecret(".env.example")).toBe(false);
  expect(looksSecret("src/tokenizer.ts")).toBe(false);
});

test("a machine that cannot say whether it is ready is refused in words for the person", async () => {
  const chat = { cwd: repo, agent: "claude" as const, agentSessionId: newId("s"), title: "ready words" };
  const machineId = app.control.getThread(threadId)!.machineId!;
  const control = app.control as unknown as { requestMachine: unknown };
  const asked = control.requestMachine;
  const said = async (cause: string) => {
    control.requestMachine = () => Promise.reject(new Error(cause));
    return readyForMove(client, chat, { machineId }).then(() => null, (e) => e); // prettier-ignore
  };
  try {
    const silent = await said("move/ready timed out");
    expect(silent.message).toContain("did not answer");
    expect(silent.refusal).toMatchObject({ code: "ready_failed", details: { cause: "move/ready timed out" } });
  } finally {
    control.requestMachine = asked;
  }
});

test("ready uses a machine of the caller's, by the same check as to-cloud", async () => {
  const machineId = app.control.getThread(threadId)!.machineId!;
  const { teamId } = app.control.getMachine(machineId)!;
  const chat = { cwd: repo, agent: "claude" as const, agentSessionId: newId("s"), title: "ready" };
  app.control.updateMachine(machineId, { teamId: "someone-else" });
  try {
    await expect(readyForMove(client, chat, { machineId })).rejects.toThrow(`no machine ${machineId}`);
  } finally {
    app.control.updateMachine(machineId, { teamId });
  }
  expect((await readyForMove(client, chat, { machineId })).machineId).toBe(machineId);
});

test("a move whose answer is lost is finished when Cloud has the chat, and can be asked again when it has not", async () => {
  const repo = makeRepo("lost");
  const local = await localSession(repo);
  await local.say("one");
  local.stop();
  const chat = { cwd: repo, agent: "claude" as const, agentSessionId: local.id, title: "lost", home: localHome };
  /** A client whose to-cloud request, or only its answer, never arrives. */
  const cut = (lose: "request" | "answer") => {
    const c = new CloudClient({ baseUrl: app.url });
    const call = c.call.bind(c);
    c.call = (async (method: string, path: string, ...rest: [unknown?, Record<string, string>?]) => {
      const lost = path.endsWith("/to-cloud");
      if (!lost || lose === "answer") {
        const r = await call(method, path, ...rest);
        if (!lost) return r;
      }
      throw new Error("the connection was cut");
    }) as typeof c.call;
    return c;
  };
  const threads = (await client.threads()).length;

  // Cloud never got it: the chat is still here, and the move says so.
  await expect(moveToCloud(cut("request"), chat)).rejects.toThrow("the connection was cut");
  const { chat: registered } = await registerChat(client, chat);
  expect(registered.place).toBe("local");

  // Asked again, Cloud took it and only the answer was lost: a refusal here would start the chat on this computer too.
  const r = await moveToCloud(cut("answer"), chat);
  expect(r.chat).toMatchObject({ id: registered.id, place: "cloud", threadId: r.thread!.id });
  expect((await client.threads()).length).toBe(threads + 1);
  expect(await cloudTurn(r.thread!.id, "two")).toBe("turn 2: two");
});

test("a machine whose agent is older than the readiness question takes the move all the same", async () => {
  const at = makeRepo("older-agent");
  const local = await localSession(at);
  await local.say("one");
  local.stop();
  const chat = { cwd: at, agent: "claude" as const, agentSessionId: local.id, title: "older agent", home: localHome };
  const control = app.control as unknown as { requestMachine: (id: string, ns: string, type: string, ...rest: unknown[]) => Promise<unknown> };
  const asked = control.requestMachine;
  // What an agent from before the question answers; it knows every other request of a move.
  control.requestMachine = (id, ns, type, ...rest) => (type === "ready" ? Promise.reject(new Error("unknown move request ready")) : asked.call(app.control, id, ns, type, ...rest));
  try {
    const ready = await readyForMove(client, chat);
    const moved = await moveToCloud(client, chat, { machineId: ready.machineId, prompt: "two" });
    expect(moved.chat.place).toBe("cloud");
    expect(app.control.getThread(moved.thread!.id)!.machineId).toBe(ready.machineId);
    await until(() => texts(moved.thread!.id, "text").at(-1) === "turn 2: two" && app.control.getThread(moved.thread!.id)!.status === "idle");
    expect(await cloudTurn(moved.thread!.id, "three")).toBe("turn 3: three");
  } finally {
    control.requestMachine = asked;
  }
}, 60_000);

test("a machine that could not say it is ready, and where the chat's agent does not start: the chat stays here and goes on", async () => {
  const at = makeRepo("older-agent-broken");
  const local = await localSession(at);
  await local.say("one");
  local.stop();
  const chat = { cwd: at, agent: "claude" as const, agentSessionId: local.id, title: "older agent, broken", home: localHome };
  const control = app.control as unknown as { requestMachine: (id: string, ns: string, type: string, ...rest: unknown[]) => Promise<unknown> };
  const asked = control.requestMachine;
  control.requestMachine = (id, ns, type, ...rest) => (type === "ready" ? Promise.reject(new Error("unknown move request ready")) : asked.call(app.control, id, ns, type, ...rest));
  const harness = process.env.CLOUD_TS_CLAUDE_ACP;
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${join(tmp, "no-such-harness.ts")}`; // the machine made for this move gets it
  try {
    const ready = await readyForMove(client, chat);
    // With a message, as from the composer: that start is not waited for on a machine that said it is ready.
    const refused = await moveToCloud(client, chat, { machineId: ready.machineId, prompt: "two" }).then(() => null, (e) => e); // prettier-ignore
    expect(refused?.message).toContain("stays on your computer");
    expect(refused.refusal.details.cause).toBeTruthy();
    expect((await registerChat(client, chat)).chat.place).toBe("local");
  } finally {
    process.env.CLOUD_TS_CLAUDE_ACP = harness;
    control.requestMachine = asked;
  }
  const again = await localSession(at, local.id);
  expect(await again.say("two")).toBe("turn 2: two");
  again.stop();
}, 60_000);
