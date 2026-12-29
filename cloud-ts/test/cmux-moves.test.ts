import { afterAll, beforeAll, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { ChatEvent, CreateThreadRequest } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type { CreateTokenResponse, SessionResponse } from "@cloud-ts/protocol/ext/auth";
import type { LocalChat, LocalChats } from "../apps/cmux-bridge/src/acpmux.ts";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { CLOUD } from "../apps/cmux-bridge/src/extras.ts";
import { useMyGitHubLogin } from "../apps/cmux-bridge/src/github.ts";
import { hostOperations } from "../apps/cmux-bridge/src/host.ts";
import { AutoCloud, MoveRegistry, comeBack, movePaths, place, toCloud } from "../apps/cmux-bridge/src/moves.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { authorizeHostCall } from "../packages/client/src/host.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { listChats } from "../packages/client/src/move.ts";
import { Ops } from "../packages/client/src/ops.ts";
import { StreamClient, TermSession, type TermSessionOpts } from "../packages/client/src/streams.ts";
import { FEATURES } from "../server/control/src/features/index.ts";
import { githubFeature } from "../server/control/src/features/github.ts";
import { moveFeature } from "../server/control/src/features/move.ts";
import { start } from "../server/control/src/main.ts";
import { ENV as GITHUB_ENV, WEB, fakeGithub } from "./fake-github.ts";
import { makeRepo as makeRemote } from "./repo-fixture.ts";

// The cmux bridge's moves, GitHub and start options: a bridge (in this process, ACP over a pair
// of peers) against a real control plane on the local driver, real git repositories, a fake
// GitHub, and the fake harness that keeps a transcript as Claude Code does. The chats of "this
// computer" are real local harness sessions behind the `LocalChats` port; test/cmux-daemon.test.ts
// runs the same moves through a real cmux agent daemon.

const tmp = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-cmux-moves-")));
const localHome = join(tmp, "home");
const gh = fakeGithub(Date.now);
let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
const kept: Record<string, string | undefined> = {};

beforeAll(async () => {
  makeRemote(join(tmp, "src"), "acme", "app");
  for (const [k, v] of Object.entries({
    CLOUD_TS_CLAUDE_ACP: `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`,
    ECHO_TOKEN_MS: "1",
  })) {
    kept[k] = process.env[k];
    process.env[k] = v;
  }
  // A fake `gh` whose login is the fake GitHub's person.
  writeFileSync(
    join(tmp, "gh"),
    `#!/bin/sh
if [ "$1 $2 $3" = "auth status --json" ]; then
  [ -f "${tmp}/gh-token" ] || exit 1
  echo '{"hosts":{"github.com":[{"active":true,"host":"github.com","login":"octocat"}]}}'
  exit 0
fi
[ "$1 $2" = "auth token" ] && cat "${tmp}/gh-token" 2>/dev/null && exit 0
exit 1
`,
  );
  chmodSync(join(tmp, "gh"), 0o755);
  writeFileSync(join(tmp, "gh-token"), "ghp_person\n");
  app = await start({
    port: 0,
    dataDir: join(tmp, "control"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    features: [...FEATURES.filter((f) => f.name !== "github" && f.name !== "move"), githubFeature({ fetch: gh.fetch }), moveFeature({ leaseMs: 60_000, sweepMs: 0 })],
    env: {
      ...process.env,
      ...GITHUB_ENV,
      CLOUD_TS_REPO_URL_TEMPLATE: `file://${tmp}/src/{owner}/{name}`,
      CLOUD_TS_PAUSED_POOL: "sm:1",
      CLOUD_TS_WARM: "",
      CLOUD_TS_SIGNUP: "open",
    },
  });
  client = new CloudClient({ baseUrl: app.url });
}, 60_000);

afterAll(() => {
  for (const b of bridges) b.close();
  app.stop();
  for (const [k, v] of Object.entries(kept)) {
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  }
  rmSync(tmp, { recursive: true, force: true });
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 120_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(10)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
  }
}

function git(cwd: string, ...args: string[]): string {
  const r = spawnSync("git", ["-c", "user.name=me", "-c", "user.email=me@example.invalid", ...args], { cwd, encoding: "utf8" });
  if (r.status !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr}`);
  return r.stdout.trim();
}

function makeRepo(name: string): string {
  const repo = join(tmp, name);
  mkdirSync(repo, { recursive: true });
  git(repo, "init", "-q", "-b", "main");
  writeFileSync(join(repo, "a.txt"), "a1\n");
  git(repo, "add", "-A");
  git(repo, "commit", "-q", "-m", "first");
  writeFileSync(join(repo, "a.txt"), "a2 unstaged\n");
  writeFileSync(join(repo, "new.txt"), "untracked\n");
  return repo;
}

/** The chats of "this computer": real harness sessions (the fake harness), as the agent daemon would hold them. */
class Local implements LocalChats {
  readonly chats = new Map<string, { cwd: string; agentSessionId: string; session: { prompt(t: string): Promise<unknown>; close(): void } | null; evs: ChatEvent[]; working?: boolean }>();
  /** Opens a chat on the bridge, as the daemon's `session/new` on the cloud-v2 harness does. */
  opener: (cwd: string) => Promise<string> = async () => {
    throw new Error("no bridge");
  };
  opened: string[] = [];
  private host() {
    return new AcpHost("claude", join(localHome, "chats"), { ...process.env, CLOUD_TS_HOME: localHome });
  }
  async start(cwd: string): Promise<string> {
    const evs: ChatEvent[] = [];
    const { session } = await this.host().start({ sessionId: newId("s"), cwd }, (e) => evs.push(e));
    const id = `local_${this.chats.size + 1}`;
    this.chats.set(id, { cwd, agentSessionId: session.agentSessionId!, session, evs });
    return id;
  }
  async say(id: string, text: string): Promise<string> {
    const c = this.chats.get(id)!;
    if (!c.session) throw new Error("the local harness is stopped");
    const n = c.evs.length;
    await c.session.prompt(text);
    return c.evs.slice(n).filter((e) => e.t === "text").map((e) => (e as { text: string }).text).join(""); // prettier-ignore
  }
  async get(sessionId: string): Promise<LocalChat> {
    const c = this.chats.get(sessionId);
    if (!c) throw new Error(`no chat ${sessionId} on this computer`);
    return { sessionId, harness: "claude", agent: "claude", agentSessionId: c.agentSessionId, cwd: c.cwd, working: Boolean(c.working) };
  }
  /** What the daemon was told of where a chat runs, in order. */
  told: unknown[] = [];
  async inCloud(sessionId: string, at: { chatId: string; threadId: string; shownIn?: string }) {
    this.told.push([sessionId, at]);
    return true;
  }
  async stop(sessionId: string, o: { cloud?: unknown } = {}) {
    this.told.push([sessionId, "stop", o.cloud]);
    const c = this.chats.get(sessionId)!;
    c.session?.close();
    c.session = null;
    c.working = false;
  }
  async resume(sessionId: string) {
    this.told.push([sessionId, "resume"]);
    const c = this.chats.get(sessionId)!;
    if (c.session) return;
    const { session } = await this.host().start({ sessionId: newId("s"), cwd: c.cwd, load: { agentSessionId: c.agentSessionId } }, (e) => c.evs.push(e));
    c.session = session;
  }
  async open(cwd: string) {
    const id = await this.opener(cwd);
    this.opened.push(id);
    return id;
  }
  close() {
    for (const c of this.chats.values()) c.session?.close();
  }
}

type Meta = { threadId: string | null; move?: { state: string; to: string; at?: number; code?: string; message?: string; files?: string[]; backupRef?: string }; moved?: { local: string; place: string; policy: string }; github?: Json };
const bridges: { close(): void }[] = [];

/** A bridge in this process and the cmux side of its ACP. */
function bridge(local: Local, name: string, env: Record<string, string> = {}, token?: string) {
  const updates: (Json & { sessionUpdate: string; content?: { text?: string } })[] = [];
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  const perSession = new Map<string, typeof updates>();
  cmux.onNotify = (method, p) => {
    if (method !== "session/update") return;
    const u = p.update as (typeof updates)[number];
    updates.push(u);
    perSession.set(String(p.sessionId), [...(perSession.get(String(p.sessionId)) ?? []), u]);
  };
  const statePath = join(tmp, name, "sessions.json");
  const b = new Bridge(peer, {
    baseUrl: app.url,
    token,
    agent: "claude",
    size: "sm",
    statePath,
    localChats: local,
    env: { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_HARNESS_HOME: localHome, CMUX_CLOUD_V2_HOST_ID: `host-${name}`, CMUX_CLOUD_V2_GH: join(tmp, "gh"), ...env },
  });
  bridges.push(b);
  const open = async (cwd: string) => (await cmux.request<{ sessionId: string }>("session/new", { cwd, mcpServers: [] })).sessionId;
  local.opener = open;
  const option = async (sessionId: string, configId: string, value: string) =>
    ((await cmux.request<{ _meta: Record<string, Meta> }>("session/set_config_option", { sessionId, configId, value }))._meta["cmux.cloud"] ?? {}) as Meta;
  /** The move asked for last, once it ended. */
  const moved = (sessionId: string) => until(async () => ((m) => (m.move && m.move.state !== "moving" && m.move.state !== "returning" ? m : undefined))(await option(sessionId, CLOUD.move, "status")));
  const text = (sessionId: string, kind = "agent_message_chunk") =>
    (perSession.get(sessionId) ?? [])
      .filter((u) => u.sessionUpdate === kind)
      .map((u) => u.content?.text ?? "")
      .join("|");
  const prompt = async (sessionId: string, words: string) => {
    const n = (perSession.get(sessionId) ?? []).length;
    const r = await cmux.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: words }] });
    expect(r.stopReason).toBe("end_turn");
    return (perSession.get(sessionId) ?? [])
      .slice(n)
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => u.content?.text ?? "")
      .join("");
  };
  const deps = { client, registry: new MoveRegistry(movePaths(statePath).registry), local, hostId: `host-${name}`, home: localHome };
  /** Session Info updates sent to this page, oldest first. */
  const info = (sessionId: string) =>
    (perSession.get(sessionId) ?? [])
      .filter((u) => u.sessionUpdate === "session_info_update")
      .map((u) => ((u as { _meta?: Record<string, Meta> })._meta?.["cmux.cloud"] ?? {}) as Meta);
  const told = (sessionId: string) => info(sessionId).filter((m) => m.move);
  return { cmux, open, option, moved, info, told, text, prompt, deps, statePath, disconnect: () => peer.closed() };
}

async function onMachine(threadId: string, ...cmd: string[]): Promise<string> {
  const t = app.control.getThread(threadId)!;
  return (await app.control.exec(t.machineId!, cmd, t.cwd!)).stdout.trim();
}

test("the composer's Move to Cloud uses a spare as the signed-in person, and a second move reuses the machine", async () => {
  const signup = await fetch(`${app.url}/v1/auth/signup`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email: "composer-move@example.test", password: "test composer move" }),
  });
  expect(signup.status).toBe(200);
  const { user, team } = (await signup.json()) as SessionResponse;
  const cookie = signup.headers.get("set-cookie")!.split(";", 1)[0]!;
  const { token } = await client.call<CreateTokenResponse>("POST", "/v1/tokens", { name: "composer move" }, { cookie });
  const spare = await until(() => app.sql.get<{ machine_id: string }>("SELECT machine_id FROM lifecycle_spares WHERE size = 'sm' AND state = 'paused'"));
  const local = new Local();
  const b = bridge(local, "page", {}, token);
  const repo = makeRepo("proj");
  const chat = await local.start(repo);
  expect(await local.say(chat, "the word is heron")).toBe("turn 1: the word is heron");

  // Move to Cloud: the page opens a chat on the cloud-v2 harness in the folder and names the local chat.
  const cloud = await b.open(repo);
  expect((await b.option(cloud, CLOUD.moveFrom, chat)).move).toMatchObject({ state: "moving", to: "cloud" });
  // While it moves, nothing is sent.
  await expect(b.cmux.request("session/prompt", { sessionId: cloud, prompt: [{ type: "text", text: "too early" }] })).rejects.toThrow(/moving/);
  const up = await b.moved(cloud);
  expect(up.move).toMatchObject({ state: "done", to: "cloud" });
  expect(up.moved).toMatchObject({ local: chat, place: "cloud", policy: "cloud" });
  const threadId = up.threadId!;
  expect(app.control.getThread(threadId)).toMatchObject({ machineId: spare.machine_id, createdBy: user.id, teamId: team.id });
  expect(app.control.getMachine(spare.machine_id)).toMatchObject({ state: "ready", teamId: team.id });
  expect(local.chats.get(chat)!.session).toBeNull(); // the local harness stopped
  // The chat shows the conversation so far, and the folder is on the machine with its uncommitted work.
  expect(b.text(cloud, "user_message_chunk")).toBe("the word is heron");
  expect(b.text(cloud)).toBe("turn 1: the word is heron");
  expect(await onMachine(threadId, "cat", "a.txt", "new.txt")).toBe("a2 unstaged\nuntracked");
  // The same harness session goes on: its turn counter continues.
  expect(await b.prompt(cloud, "and now in cloud")).toBe("turn 2: and now in cloud");
  expect(await b.prompt(cloud, "write cloud.txt made in cloud")).toBe("wrote cloud.txt");

  // Bring Back is refused while the folder here changed since the chat left, and changes nothing.
  writeFileSync(join(repo, "a.txt"), "edited here meanwhile\n");
  expect((await b.option(cloud, CLOUD.move, "here")).move).toMatchObject({ state: "returning" });
  const refused = await b.moved(cloud);
  expect(refused.move).toMatchObject({ state: "failed", code: "conflict", files: ["a.txt"] });
  expect(refused.moved!.place).toBe("cloud");
  expect(existsSync(join(repo, "cloud.txt"))).toBe(false);
  expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("edited here meanwhile\n");
  expect(await b.prompt(cloud, "still in cloud")).toBe("turn 4: still in cloud");

  // With force the Cloud's state replaces it, the old state is kept under a ref, and the local harness has the Cloud turns.
  await b.option(cloud, CLOUD.move, "here_force");
  const back = await b.moved(cloud);
  expect(back.move).toMatchObject({ state: "done", to: "local" });
  expect(back.move!.backupRef).toMatch(/^refs\/cmux\/move\/before\//);
  expect(back.moved).toMatchObject({ place: "local", policy: "here" });
  expect(readFileSync(join(repo, "cloud.txt"), "utf8")).toBe("made in cloud\n");
  expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("a2 unstaged\n");
  expect(git(repo, "show", `${back.move!.backupRef}:a.txt`)).toBe("edited here meanwhile");
  expect(await local.say(chat, "home again")).toBe("turn 5: home again");
  // The Cloud chat no longer takes prompts: the chat runs here.
  await expect(b.cmux.request("session/prompt", { sessionId: cloud, prompt: [{ type: "text", text: "hello?" }] })).rejects.toThrow(/runs on this computer now/);

  // A second move reuses the thread and its machine; the chat draws only what the local turn added.
  const machine = app.control.getThread(threadId)!.machineId;
  await b.option(cloud, CLOUD.move, "cloud");
  const again = await b.moved(cloud);
  expect(again.move).toMatchObject({ state: "done", to: "cloud" });
  expect(again.threadId).toBe(threadId);
  expect(app.control.getThread(threadId)!.machineId).toBe(machine);
  expect(b.text(cloud, "user_message_chunk")).toBe("the word is heron|home again");
  expect(await b.prompt(cloud, "third leg")).toBe("turn 6: third leg");
  local.close();
}, 400_000);

function terminal(streams: StreamClient, options: TermSessionOpts) {
  let output = "";
  const session = new TermSession(streams, options, {
    data(bytes, done) {
      output += Buffer.from(bytes).toString();
      done();
    },
    reset() {
      output = "";
    },
  });
  return { session, output: () => output };
}

test("a second client finds the moved chat, its acknowledged turn and the running shell after the first disconnects", async () => {
  const local = new Local();
  const mac = bridge(local, "handoff-bridge");
  const repo = makeRepo("handoff");
  const chat = await local.start(repo);
  const agentSessionId = local.chats.get(chat)!.agentSessionId;
  const macOps = new Ops(client);
  const machinesBefore = new Set((await macOps.machines()).map((m) => m.id));
  const threadsBefore = new Set((await client.threads()).map((t) => t.id));
  const streams = new StreamClient({ baseUrl: app.url });
  let second: StreamClient | undefined;
  try {
    expect(await local.say(chat, "from here")).toBe("turn 1: from here");
    const page = await mac.open(repo);
    await mac.option(page, CLOUD.moveFrom, chat);
    const moved = await mac.moved(page);
    expect(moved.move).toMatchObject({ state: "done", to: "cloud" });
    expect(local.chats.get(chat)!.session).toBeNull();
    const thread = await client.thread(moved.threadId!);
    const machineId = thread.machineId;
    if (!machineId || !thread.cwd) throw new Error("the moved chat has no machine or working folder");

    // The first client starts a shell in the moved folder. Only the chat and files move.
    const termId = newId("t");
    const first = terminal(streams, { machineId, termId, create: { cmd: ["/bin/sh"], cwd: thread.cwd } });
    first.session.write('read kept < new.txt; echo "ready-$$-$kept"\n');
    first.session.write('while [ ! -s signal ]; do sleep 0.05; done; echo "away-$$-$(cat signal)"; touch printed\n');
    const pid = await until(() => /ready-(\d+)-untracked/.exec(first.output())?.[1], 15_000);
    const ack = await macOps.chatSend({ thread: thread.id, text: "before disconnect" });
    expect(ack).toMatchObject({ sent: true, thread_id: thread.id });
    if (typeof ack.prompt_id !== "string" || !ack.prompt_id) throw new Error("send returned no prompt id");
    mac.disconnect();
    streams.close();

    // No bridge files, cached thread, terminal id or scrollback on this client.
    const phone = new Ops(new CloudClient({ baseUrl: app.url }));
    const chats = (await listChats(phone.client)).filter((c) => c.localCwd?.endsWith("/handoff"));
    expect(chats).toHaveLength(1);
    expect(chats[0]).toMatchObject({ place: "cloud", agentSessionId, threadId: thread.id });
    const id = chats[0]!.threadId!;
    const found = await phone.client.thread(id);
    expect(found).toMatchObject({ sessionId: thread.sessionId, machineId, cwd: thread.cwd });
    const machine = found.machineId!;
    const terminals = async () => (await phone.terminalList({ machine })).terminals;
    const detached = await until(async () => {
      const terms = await terminals();
      return terms[0]?.viewers === 0 && terms;
    }, 15_000);
    expect(detached).toHaveLength(1);
    expect(detached[0]).toMatchObject({ terminal_id: termId, exited: false });

    // Release the shell from the chat while nobody is watching. The marker follows the output.
    await until(async () => {
      const { status, events } = await phone.chatRead({ thread: id });
      return status === "idle" && events.some((e) => e.t === "text" && e.text === "turn 2: before disconnect");
    }, 15_000);
    const reply = await phone.chatSend({ thread: id, text: "write signal back", wait: true, timeout_s: 15 });
    expect(reply).toMatchObject({ machine_id: machineId, session_id: thread.sessionId, reply: "wrote signal" });
    await until(async () => (await phone.client.exec(machine, ["test", "-f", "printed"], found.cwd!)).code === 0, 15_000);
    second = new StreamClient({ baseUrl: app.url });
    const resumed = terminal(second, { machineId: machine, termId: detached[0]!.terminal_id, create: false });
    await until(() => resumed.output().includes(`away-${pid}-back`), 15_000);
    resumed.session.write('echo "live-$$-$kept"\n');
    await until(() => resumed.output().includes(`live-${pid}-untracked`), 15_000);
    expect(resumed.output()).toContain(`ready-${pid}-untracked`);

    const { events } = await phone.chatRead({ thread: id });
    const prompts = events.filter((e) => e.t === "user");
    expect(prompts.map((e) => e.text)).toEqual(["from here", "before disconnect", "write signal back"]);
    expect(prompts[1]?.id).toBe(ack.prompt_id);
    expect(events.filter((e) => e.t === "text").map((e) => e.text)).toEqual(["turn 1: from here", "turn 2: before disconnect", "wrote signal"]);
    // The local turn replays as text. Only the two turns on the machine emit turn_end.
    expect(events.filter((e) => e.t === "turn_end")).toHaveLength(2);
    expect((await phone.client.threads()).map((t) => t.id).filter((id) => !threadsBefore.has(id))).toEqual([thread.id]);
    expect((await phone.machines()).map((m) => m.id).filter((id) => !machinesBefore.has(id))).toEqual([machineId]);
    expect(await terminals()).toHaveLength(1);
    await resumed.session.kill();
  } finally {
    streams.close();
    second?.close();
    local.close();
  }
}, 120_000);

test("a move's start and end are said to the chat unasked, stamped as that move: the page may ask only on a press", async () => {
  const local = new Local();
  const b = bridge(local, "told-bridge");
  const repo = makeRepo("told");
  const chat = await local.start(repo);
  expect(await local.say(chat, "the word is wren")).toBe("turn 1: the word is wren");
  const cloud = await b.open(repo);
  // One ask, the press's own. No `cloud_move status` follows it.
  const asked = (await b.option(cloud, CLOUD.moveFrom, chat)).move!;
  expect(asked).toMatchObject({ state: "moving", to: "cloud" });
  expect(typeof asked.at).toBe("number");
  const end = await until(async () => b.told(cloud).find((m) => m.move!.at === asked.at && m.move!.state !== "moving"));
  expect(end.move).toMatchObject({ state: "done", to: "cloud", at: asked.at });
  expect(end.moved).toMatchObject({ local: chat, place: "cloud" });
  expect(b.told(cloud)[0]!.move).toMatchObject({ state: "moving", at: asked.at });
  // Bring Back is a later move with a stamp of its own, said the same way.
  const back = (await b.option(cloud, CLOUD.move, "here")).move!;
  expect(back.at).not.toBe(asked.at);
  const home = await until(async () => b.told(cloud).find((m) => m.move!.at === back.at && m.move!.state !== "returning"));
  expect(home.move).toMatchObject({ state: "done", to: "local" });
  expect(home.moved).toMatchObject({ place: "local" });
  local.close();
}, 400_000);

test("two chats in one folder reopen separately after one return conflicts and the other succeeds", async () => {
  // Closing a bridge closes its acpmux socket. The daemon and its local harnesses outlive that connection.
  class Daemon extends Local {
    override close() {}
    shutdown() {
      super.close();
    }
  }
  const local = new Daemon();
  const repo = makeRepo("shared-folder");
  const first = bridge(local, "shared-bridge");
  // Only the press asks the bridge. Read the outcome from this page's session_info_update.
  async function move(page: string, from?: string) {
    const asked = (await first.option(page, from ? CLOUD.moveFrom : CLOUD.move, from ?? "here")).move!;
    expect(asked.state).toBe(from ? "moving" : "returning");
    expect(typeof asked.at).toBe("number");
    return until(() => first.told(page).find(({ move }) => move?.at === asked.at && move?.to === asked.to && (move?.state === "done" || move?.state === "failed")), 15_000);
  }
  async function sendUp(word: string) {
    const chat = await local.start(repo);
    expect(await local.say(chat, word)).toBe(`turn 1: ${word}`);
    const page = await first.open(repo);
    const up = await move(page, chat);
    expect(up.move).toMatchObject({ state: "done", to: "cloud" });
    expect(up.moved).toMatchObject({ local: chat, place: "cloud" });
    const thread = await client.thread(up.threadId!);
    const chatId = first.deps.registry.find(chat)!.chatId;
    expect(thread.machineId).toBeTruthy();
    return { chat, chatId, page, thread, word };
  }
  try {
    const a = await sendUp("heron");
    const b = await sendUp("wren");
    expect(a.thread.id).not.toBe(b.thread.id);
    expect(a.thread.machineId).not.toBe(b.thread.machineId);
    const original = readFileSync(join(repo, "a.txt"), "utf8");
    writeFileSync(join(repo, "a.txt"), "edited here\n");
    const conflict = await move(a.page);
    expect(conflict.move).toMatchObject({ state: "failed", to: "local", code: "conflict", files: ["a.txt"] });
    expect(conflict.moved).toMatchObject({ local: a.chat, place: "cloud" });
    expect(first.told(b.page).some((m) => m.move!.to === "local")).toBe(false);
    expect(readFileSync(join(repo, "a.txt"), "utf8")).toBe("edited here\n");
    writeFileSync(join(repo, "a.txt"), original);
    const home = await move(b.page);
    expect(home.move).toMatchObject({ state: "done", to: "local" });
    expect(home.moved).toMatchObject({ local: b.chat, place: "local" });
    expect(first.told(a.page).some(({ move }) => move?.to === "local" && move.state === "done")).toBe(false);
    first.disconnect();

    const second = bridge(local, "shared-bridge");
    // Open both pages in reverse order from the same saved state. Only the session id distinguishes them.
    await Promise.all([b, a].map(({ page }) => second.cmux.request("session/load", { sessionId: page, cwd: repo, mcpServers: [] })));
    for (const [{ chat, chatId, page, thread, word }, place] of [[a, "cloud"], [b, "local"]] as const) {
      const updates = second.info(page);
      expect(updates.length).toBeGreaterThan(0);
      for (const update of updates) expect(update).toMatchObject({ threadId: thread.id, machineId: thread.machineId, moved: { chatId, local: chat, place } });
      expect(second.text(page, "user_message_chunk")).toBe(word);
      expect(second.text(page)).toBe(`turn 1: ${word}`);
    }
    await expect(second.prompt(b.page, "wrong destination")).rejects.toThrow(/runs on this computer now/);
    expect(await local.say(b.chat, "home")).toBe("turn 2: home");
    expect(await second.prompt(a.page, "away")).toBe("turn 2: away");
    expect(second.text(b.page)).toBe("turn 1: wren");
    const prompts = (id: string) => app.control.events(id).flatMap(({ ev }) => (ev.t === "user" ? [ev.text] : []));
    expect(prompts(a.thread.id)).toEqual(["heron", "away"]);
    expect(prompts(b.thread.id)).toEqual(["wren"]);
  } finally {
    local.shutdown();
  }
}, 120_000);

test("AutoCloud: a chat set to auto moves at sleep through presence, shows as a Cloud chat, and comes home at wake", async () => {
  const local = new Local();
  const b = bridge(local, "auto");
  const repo = makeRepo("auto-proj");
  const chat = await local.start(repo);
  expect(await local.say(chat, "before sleep")).toBe("turn 1: before sleep");
  local.chats.get(chat)!.working = true;
  const auto = new AutoCloud(b.deps);

  const set = await place(b.deps, chat, "auto");
  expect(set).toMatchObject({ status: "set", place: "local", policy: "auto" });
  // Awake, nothing moves.
  expect(await auto.tick("awake")).toEqual([]);
  expect(local.chats.get(chat)!.session).not.toBeNull();

  // Sleep: the chat moves, and the daemon is asked to open the chat that shows it.
  expect(await auto.tick("sleeping")).toEqual([{ action: "move_to_cloud", chatId: set.chatId }]);
  expect(local.chats.get(chat)!.session).toBeNull();
  expect(local.opened).toHaveLength(1);
  const cloud = local.opened[0]!;
  await until(() => b.text(cloud) === "turn 1: before sleep|turn 2: Continue.");
  expect(await b.prompt(cloud, "while away")).toBe("turn 3: while away");
  expect(b.deps.registry.find(chat)).toMatchObject({ place: "cloud", policy: "auto", session: cloud });

  // Wake: the chat comes home once it is idle, and the local harness resumes with the Cloud turn.
  const home = await until(async () => {
    const did = await auto.tick("awake");
    return did.length ? did : undefined;
  });
  expect(home).toEqual([{ action: "bring_back", chatId: set.chatId }]);
  expect(b.deps.registry.find(chat)).toMatchObject({ place: "local", policy: "auto" });
  expect(await local.say(chat, "awake again")).toBe("turn 4: awake again");

  // The next sleep reuses the Cloud chat: no second one opens.
  await auto.tick("sleeping");
  expect(local.opened).toHaveLength(1);
  expect(b.deps.registry.find(chat)!.place).toBe("cloud");
  // By hand: `--on local` brings it home and turns Auto off.
  expect(await place(b.deps, chat, "local")).toMatchObject({ status: "moved", place: "local", policy: "here" });
  expect(await auto.tick("sleeping")).toEqual([]);
  local.close();
}, 400_000);

test("`--on local` while AutoCloud brings the Auto chat home in another process answers already, not a refusal", async () => {
  // Chat move readback run 49103734711: Cloud -> Auto, then Auto -> Local by the CLI failed "the chat does not run in
  // Cloud", because the bridge's AutoCloud loop brought the chat home (the computer is awake) under the CLI's call.
  const local = new Local();
  const b = bridge(local, "race");
  const repo = makeRepo("race-proj");
  const chat = await local.start(repo);
  await local.say(chat, "hello");
  const call = client.call.bind(client);
  // The other process's AutoCloud tick, once, right before the CLI's call `at` reaches Cloud.
  let at: RegExp | null = null;
  (client as { call: unknown }).call = async (method: string, path: string, body?: unknown) => {
    if (at && at.test(`${method} ${path}`)) {
      at = null;
      await comeBack(b.deps, b.deps.registry.find(chat)!, { force: true });
    }
    return call(method, path, body);
  };
  try {
    // .../back/commit: the other process's bring back begins and ends after ours began. A commit for a chat that is
    // home answers ok since cmux#82509 (before, no_transfer: readback run 49257583997), so this call says it moved it.
    for (const [when, status] of [
      [/^PUT .*\/policy$/, "already"],
      [/^POST .*\/back\/begin$/, "already"],
      [/^POST .*\/back\/commit$/, "moved"],
    ] as const) {
      expect(await place(b.deps, chat, "cloud")).toMatchObject({ status: "moved", place: "cloud" });
      expect(await place(b.deps, chat, "auto")).toMatchObject({ status: "set", place: "cloud", policy: "auto" });
      at = when;
      expect(await place(b.deps, chat, "local")).toMatchObject({ status, place: "local", policy: "here" });
      expect(at).toBeNull();
      expect((await client.call<{ chat: { place: string; policy: string } }>("GET", `/v1/move/chats/${b.deps.registry.find(chat)!.chatId}`)).chat).toMatchObject({ place: "local", policy: "here" });
      expect(await local.say(chat, "home")).toMatch(/: home$/);
    }
  } finally {
    (client as { call: unknown }).call = call;
    local.close();
  }
}, 400_000);

test("use my GitHub login rides at the start and later, follows the setting, and the card's calls reach v2", async () => {
  const local = new Local();
  const settings = join(tmp, "cmux-next.json");
  const env = { CMUX_CLOUD_V2_GITHUB_LOGIN: "", CMUX_NEXT_CONFIG_FILE: settings };
  const b = bridge(local, "github", env);
  const status = (threadId: string) => client.call<{ githubLogin: string; githubUser: string | null; source: string | null; needs: string | null }>("GET", `/v1/github/threads/${threadId}`);
  const startIn = async (repoName: string) => {
    const chat = await b.open("/tmp");
    await b.option(chat, CLOUD.repo, `acme/${repoName}`);
    expect(await b.prompt(chat, "env GIT_TOKEN_SOURCE")).toBeDefined();
    return { chat, threadId: app.control.listThreads().find((t) => t.clientRef === chat)!.id };
  };

  // The setting, as cmux reads it: strictly opt-in (false when unset); a broken file carries nothing.
  expect(useMyGitHubLogin(env)).toBe(false);
  writeFileSync(settings, '{ // comment\n "cloud": { "useMyGitHubLogin": true, },\n}');
  expect(useMyGitHubLogin(env)).toBe(true);
  writeFileSync(settings, '{ // comment\n "cloud": { "useMyGitHubLogin": false, },\n}');
  expect(useMyGitHubLogin(env)).toBe(false);
  writeFileSync(settings, "{ nope");
  expect(useMyGitHubLogin(env)).toBe(false);
  expect(useMyGitHubLogin({ ...env, CMUX_CLOUD_V2_GITHUB_LOGIN: "on" })).toBe(true);

  // On: Mac reverse proxy metadata rides in the thread's start (ZERO tokens leave the Mac).
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": true }');
  const on = await startIn("app");
  expect(await status(on.threadId)).toMatchObject({ githubLogin: "carried", githubUser: "octocat", source: "login", proxy: true, needs: null });
  expect(b.text(on.chat)).toBe("GIT_TOKEN_SOURCE=login");
  // The token is nowhere on this computer's side or control plane: not in the chat map, registry, or thread.
  expect(readFileSync(b.statePath, "utf8")).not.toContain("ghp_person");
  expect(JSON.stringify(app.control.getThread(on.threadId))).not.toContain("ghp_person");

  // Off: nothing is carried, the thread says why, and the Connect card's calls go to v2.
  writeFileSync(settings, '{ "cloud": { "useMyGitHubLogin": false } }');
  const off = await startIn("app");
  expect(await status(off.threadId)).toMatchObject({ githubLogin: "not_carried", source: null, needs: "not_connected" });
  expect(((await b.option(off.chat, CLOUD.github, "status")).github as Json).needs).toBe("not_connected");
  await expect(b.option(off.chat, CLOUD.github, "carry")).rejects.toThrow(/cloud.useMyGitHubLogin is off/);
  const card = (await b.option(off.chat, CLOUD.github, "connect")).github as { connectUrl: string; needs: string };
  expect(card.connectUrl).toStartWith(`${WEB}/apps/cmux-cloud-test/installations/new?state=`);
  // The person installs the App in the browser; GitHub returns to the control plane with OAuth code.
  const state = new URL(card.connectUrl).searchParams.get("state");
  expect((await fetch(`${app.url}/v1/github/callback?installation_id=101&setup_action=install&state=${state}&code=good-code`, { headers: { accept: "application/json" } })).status).toBe(200);
  expect((await b.option(off.chat, CLOUD.github, "status")).github).toMatchObject({ needs: null, source: "app", login: "not_carried" });

  // Turned on later: the next prompt enables Mac proxy metadata on the running thread (no raw token sent).
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": true }');
  await b.prompt(off.chat, "env HOME");
  expect(await status(off.threadId)).toMatchObject({ githubLogin: "carried", githubUser: "octocat", source: "app" });
  // Turned off again: the next prompt takes it back.
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": false }');
  await b.prompt(off.chat, "env HOME");
  expect((await status(off.threadId)).githubLogin).not.toBe("carried");
  // No GitHub login on this computer (with setting opted in): the thread is told so.
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": true }');
  rmSync(join(tmp, "gh-token"));
  const none = await startIn("app");
  expect((await status(none.threadId)).githubLogin).toBe("none");
  writeFileSync(join(tmp, "gh-token"), "ghp_person\n");
}, 400_000);

test("the composer's Cloud options ride in the thread's start, and a host call reaches the one allowed operation", async () => {
  const local = new Local();
  const b = bridge(local, "start", { CMUX_CLOUD_V2_HOST: "" });
  const sent: (CreateThreadRequest & { github?: unknown })[] = [];
  const real = globalThis.fetch;
  globalThis.fetch = ((input: RequestInfo | URL, init?: RequestInit) => {
    if (String(input) === `${app.url}/v1/threads` && init?.method === "POST") sent.push(JSON.parse(String(init.body)));
    return real(input, init);
  }) as typeof fetch;
  try {
    // A repository picked with no folder on this computer, variables, and (refused by v2 here) an environment.
    const chat = await b.open("/tmp");
    await b.option(chat, CLOUD.repo, "github:acme/app@main");
    await b.option(chat, CLOUD.env, JSON.stringify({ FLAVOR: "pistachio", N: "2" }));
    await expect(b.option(chat, CLOUD.env, "[1]")).rejects.toThrow(/JSON object/);
    await expect(b.option(chat, CLOUD.env, '{"bad name":"x"}')).rejects.toThrow(/not a variable name/);
    expect(await b.prompt(chat, "env FLAVOR")).toBe("FLAVOR=pistachio");
    expect(sent.at(-1)).toMatchObject({ repo: { owner: "acme", name: "app", ref: "main" }, env: { FLAVOR: "pistachio", N: "2" }, clientRef: chat, github: { login: "not_carried" } });
    const thread = app.control.listThreads().find((t) => t.clientRef === chat)!;
    expect(thread.repo).toMatchObject({ owner: "acme", name: "app" });
    expect(await onMachine(thread.id, "git", "rev-parse", "--abbrev-ref", "HEAD")).toBe("main");
    // Fixed once the chat has started.
    await expect(b.option(chat, CLOUD.env, "{}")).rejects.toThrow(/before the chat starts/);

    // An environment and a snapshot are named to v2 as they were picked.
    const envChat = await b.open("/tmp");
    await b.option(envChat, CLOUD.environment, "no-such-environment");
    void b.cmux.request("session/prompt", { sessionId: envChat, prompt: [{ type: "text", text: "hi" }] }).catch(() => {});
    await until(() => sent.at(-1)?.environmentId !== undefined);
    expect(sent.at(-1)).toMatchObject({ environmentId: "no-such-environment" });
    const snap = await client.call<{ snapshotId: string }>("POST", `/v1/machines/${thread.machineId}/snapshot`, {});
    const snapChat = await b.open("/tmp");
    await b.option(snapChat, CLOUD.snapshot, snap.snapshotId);
    expect(await b.prompt(snapChat, "env HOME")).toStartWith("HOME=");
    const fromSnap = app.control.listThreads().find((t) => t.clientRef === snapChat)!;
    expect(sent.at(-1)!.machineId).toBe(fromSnap.machineId!);
    expect(fromSnap.machineId).not.toBe(thread.machineId);

    // Host calls: this computer registered for the chat's owner once a chat ran; the agent reaches chat.read and nothing else.
    await until(async () => (await client.call<{ hosts: { hostId: string }[] }>("GET", "/v1/host/hosts").catch(() => ({ hosts: [] }))).hosts.some((h) => h.hostId === "host-start"));
    expect(JSON.parse(await b.prompt(chat, "hostcall chat.read {}"))).toEqual({ chat, folder: "tmp", place: "cloud", policy: null });
    expect(await b.prompt(chat, 'hostcall chat.read {"thread":"th_other"}')).toMatch(/host\.(other_object|bad_params)/);
    expect(await b.prompt(chat, 'hostcall chat.read {"command":"id"}')).toMatch(/host\.bad_params/);
    expect(await b.prompt(chat, 'hostcall notification.create {"title":"x"}')).toMatch(/host\.denied/);
    expect(await b.prompt(chat, "hostops")).toContain("chat.read");
  } finally {
    globalThis.fetch = real;
  }
  local.close();
}, 400_000);

test("the host allowlist is default deny: one read-only operation, no fields, own chat only", () => {
  const store = new SessionStore(join(tmp, "policy", "sessions.json"));
  const registry = new MoveRegistry(join(tmp, "policy", "moves.json"));
  const ops = hostOperations(store, registry);
  expect(Object.keys(ops)).toEqual(["chat.read"]);
  expect(authorizeHostCall(ops, "chat.read", {})).toBeNull();
  for (const op of ["workspace.rename", "notification.create", "surface.send_text", "terminal.spawn", "chat.write", "browser.open"]) {
    expect(authorizeHostCall(ops, op, {})?.code).toBe("host.denied");
  }
  expect(authorizeHostCall({}, "chat.read", {})?.code).toBe("host.denied");
  // Command-bearing fields and ids are refused on the allowed operation too.
  for (const field of ["command", "initial_command", "tmux_start_command", "pane_start_command"]) expect(authorizeHostCall(ops, "chat.read", { [field]: "id" })?.code).toBe("host.bad_params");
  expect(authorizeHostCall(ops, "chat.read", { nested: { command: "id" } })?.code).toBe("host.bad_params");
  expect(authorizeHostCall(ops, "chat.read", { thread: "th_someone_elses" })?.code).toBe("host.other_object");
  expect(authorizeHostCall(ops, "chat.read", { workspace_id: "ws_1" })?.code).toBe("host.other_object");
  expect(authorizeHostCall(ops, "chat.read", { path: "/etc/passwd" })?.code).toBe("host.bad_params");
  // The answer names the calling thread's own chat: its id, its folder's last part, never a path.
  store.put("cv2_mine", { threadId: "th_mine", agent: "claude", mode: "default", size: "sm", cwd: "/Users/someone/code/proj", createdAt: 1 });
  store.put("cv2_other", { threadId: "th_other", agent: "claude", mode: "default", size: "sm", cwd: "/Users/someone/secret", createdAt: 2 });
  const call = { callId: "c", threadId: "th_mine", machineId: "m", operation: "chat.read", signal: new AbortController().signal, emit() {} };
  expect(ops["chat.read"]!.handler({}, call)).toEqual({ chat: "cv2_mine", folder: "proj", place: "cloud", policy: null });
  expect(JSON.stringify(ops["chat.read"]!.handler({}, call))).not.toContain("/Users");
  expect(ops["chat.read"]!.handler({}, { ...call, threadId: "th_unknown" })).toEqual({ chat: null, folder: null, place: "cloud", policy: null });
});

test("a move to Cloud carries the person's model login, as a start does: with the thread's start, and again on a later move", async () => {
  const local = new Local();
  const b = bridge(local, "login");
  const repo = makeRepo("login-proj");
  const chat = await local.start(repo);
  await local.say(chat, "the word is heron");
  const sent: Array<{ method: string; path: string; body: any }> = [];
  const call = client.call.bind(client);
  (client as { call: unknown }).call = (method: string, path: string, body?: unknown) => (sent.push({ method, path, body }), call(method, path, body));
  try {
    const asked: Array<[string, string]> = [];
    const login = async (key: string, agent: string) => (asked.push([key, agent]), { env: { CLAUDE_CODE_OAUTH_TOKEN: "own-login-value" } });
    const deps = { ...b.deps, login };
    const up = await toCloud(deps, chat);
    // The login asked for is the local chat's own, and it rides in the move's start.
    expect(asked).toEqual([[chat, "claude"]]);
    const first = sent.find((c) => c.path.endsWith("/to-cloud"))!;
    expect(first.body.credentials).toEqual({ env: { CLAUDE_CODE_OAUTH_TOKEN: "own-login-value" } });
    // Back, then to Cloud again: the thread exists, so it is given the login again before the move.
    await comeBack(deps, up.entry, { force: true });
    sent.length = 0;
    await toCloud(deps, chat);
    const paths = sent.map((c) => `${c.method} ${c.path.replace(/(th|mv)_[0-9a-f]+/g, "$1_")}`);
    expect(paths.indexOf("PUT /v1/model-route/threads/th_/credentials")).toBeGreaterThanOrEqual(0);
    expect(paths.indexOf("PUT /v1/model-route/threads/th_/credentials")).toBeLessThan(paths.indexOf("POST /v1/move/chats/mv_/to-cloud"));
    // A move with no login to send says nothing of one.
    sent.length = 0;
    await comeBack(deps, deps.registry.find(up.entry.chatId)!, { force: true });
    await toCloud(b.deps, chat);
    expect(sent.find((c) => c.path.endsWith("/to-cloud"))!.body.credentials).toBeUndefined();
    expect(sent.some((c) => c.path.endsWith("/credentials"))).toBe(false);
  } finally {
    (client as { call: unknown }).call = call;
  }
});

test("a move from a terminal names the Cloud chat a tab open on this one goes on in, a second time too", async () => {
  const local = new Local();
  const b = bridge(local, "follow");
  const chat = await local.start(makeRepo("follow-proj"));
  await local.say(chat, "the word is egret");
  for (const again of [false, true]) {
    local.told = [];
    const up = await place(b.deps, chat, "cloud");
    const cloudChat = local.opened.at(-1)!;
    expect(local.opened).toHaveLength(1);
    if (!again) expect(up.cloudSession).toBe(cloudChat);
    const at = { chatId: up.chatId, threadId: up.threadId };
    // Held first, and named once there is a chat to go on in.
    expect(local.told.slice(1)).toEqual([[chat, at], [chat, { ...at, shownIn: cloudChat }]]);
    await place(b.deps, chat, "local", { force: true });
    expect(b.deps.registry.find(chat)).toMatchObject({ place: "local", held: false });
  }
});

test("the daemon holds the chat from its stop on, by the thread once there is one, until it is home or the move failed", async () => {
  const local = new Local();
  const b = bridge(local, "held");
  const chat = await local.start(makeRepo("held-proj"));
  await local.say(chat, "the word is heron");
  const list = b.deps.registry.path;
  const up = await toCloud(b.deps, chat);
  const at = { chatId: up.entry.chatId, threadId: up.thread.id };
  // The list named the thread before the daemon was told: a move that ends in between is found there.
  expect(local.told).toEqual([[chat, "stop", { list, move: expect.any(String) }], [chat, at]]);
  expect(b.deps.registry.find(chat)).toMatchObject({ place: "cloud", held: true });
  local.told = [];
  await comeBack(b.deps, b.deps.registry.find(chat)!, { force: true });
  expect(local.told).toEqual([[chat, "resume"]]);
  expect(b.deps.registry.find(chat)).toMatchObject({ place: "local", held: false });
  // A move that fails after the stop lets the chat go on here.
  local.told = [];
  const call = client.call.bind(client);
  (client as { call: unknown }).call = (method: string, path: string, body?: unknown) => (path.endsWith("/to-cloud") ? Promise.reject(new Error("no machine")) : call(method, path, body));
  try {
    await expect(toCloud(b.deps, chat)).rejects.toThrow("no machine");
  } finally {
    (client as { call: unknown }).call = call;
  }
  expect(local.told).toEqual([[chat, "stop", { list, move: expect.any(String) }], [chat, "resume"]]);
  expect(b.deps.registry.find(chat)).toMatchObject({ place: "local", held: false });
});

test("a move whose Cloud machine never answers stops nothing here: the chat goes on, and is known as no moved chat", async () => {
  const local = new Local();
  const b = bridge(local, "no-machine");
  const chat = await local.start(makeRepo("no-machine"));
  expect(await local.say(chat, "before")).toBe("turn 1: before");
  const session = local.chats.get(chat)!.session;
  const asked: string[] = [];
  const silent = new CloudClient({
    baseUrl: app.url,
    fetch: (async (url: string | URL | Request, init?: RequestInit) => {
      const path = new URL(String(url)).pathname;
      asked.push(path.split("/").at(-1)!);
      return path.endsWith("/ready") ? Response.json({ error: "Your Cloud machine did not answer.", code: "ready_failed" }, { status: 502 }) : fetch(url, init);
    }) as typeof fetch,
  });
  await expect(place({ ...b.deps, client: silent }, chat, "cloud")).rejects.toThrow("did not answer");
  expect(asked.at(-1)).toBe("ready"); // nothing went up
  expect(local.chats.get(chat)!.session).toBe(session); // the same harness, never stopped
  expect(await local.say(chat, "after")).toBe("turn 2: after");
  expect(b.deps.registry.find(chat)).toBeUndefined();
});
