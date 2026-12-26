import { afterAll, beforeAll, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { ChatEvent } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import { AcpmuxSocket, type LocalChat, type LocalChats } from "../apps/cmux-bridge/src/acpmux.ts";
import { AutoCloud, MoveRegistry, comeBack, place, toCloud } from "../apps/cmux-bridge/src/moves.ts";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { findTranscript, restoreTranscript } from "../packages/client/src/move-git.ts";
import { start } from "../server/control/src/main.ts";
import { makeRepo } from "./repo-fixture.ts";

// A person can give a harness its own folder (CLAUDE_CONFIG_DIR, CODEX_HOME). A move takes the chat's transcript from
// there, and nothing else of it, and Bring Back puts it there.

const tmp = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-own-folder-")));
const home = join(tmp, "home");
/** The fake harness keeps its files as Claude Code does, here in a folder that is not under the person's home. */
const ownRoot = join(tmp, "work-account");
const own = join(ownRoot, ".claude");
const SIGN_IN = "made-up-sign-in-5d1c";
let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
/** What this computer told Cloud. */
const sent: { path: string; body: string }[] = [];
const kept = process.env.CLOUD_TS_CLAUDE_ACP;

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  app = await start({ port: 0, dataDir: join(tmp, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, env: { ...process.env, CLOUD_TS_WARM: "" } });
  const recorded = (async (url: string, init?: RequestInit) => {
    if (typeof init?.body === "string") sent.push({ path: new URL(url).pathname, body: init.body });
    return fetch(url, init);
  }) as typeof fetch;
  client = new CloudClient({ baseUrl: app.url, fetch: recorded });
}, 60_000);

afterAll(() => {
  app.stop();
  if (kept === undefined) delete process.env.CLOUD_TS_CLAUDE_ACP;
  else process.env.CLOUD_TS_CLAUDE_ACP = kept;
  rmSync(tmp, { recursive: true, force: true });
});

const files = (dir: string): string[] => (existsSync(dir) ? readdirSync(dir, { recursive: true, withFileTypes: true }).filter((e) => e.isFile()).map((e) => join(e.parentPath, e.name)) : []);
const holding = (dir: string, words: string) => files(dir).filter((f) => readFileSync(f).includes(words));

/** One chat of this computer, whose harness runs with its own folder. */
class OneChat implements LocalChats {
  session: { prompt(t: string): Promise<unknown>; close(): void; agentSessionId?: string } | null = null;
  id = "";
  working = false;
  evs: ChatEvent[] = [];
  constructor(
    private readonly cwd: string,
    private folder: string | undefined = own,
  ) {}
  private async run(load?: { agentSessionId: string }) {
    const { session } = await new AcpHost("claude", join(ownRoot, "chats"), { ...process.env, CLOUD_TS_HOME: ownRoot }).start({ sessionId: newId("s"), cwd: this.cwd, load }, (e) => this.evs.push(e));
    this.session = session as typeof this.session;
    this.id = session.agentSessionId!;
  }
  async say(text: string) {
    if (!this.session) await this.run(this.id ? { agentSessionId: this.id } : undefined);
    const n = this.evs.length;
    await this.session!.prompt(text);
    return this.evs.slice(n).filter((e) => e.t === "text").map((e) => (e as { text: string }).text).join(""); // prettier-ignore
  }
  async get(sessionId: string): Promise<LocalChat> {
    return { sessionId, harness: "claude", agent: "claude", agentSessionId: this.id, cwd: this.cwd, working: this.working };
  }
  async agentHome() {
    return this.folder;
  }
  async stop() {
    this.session?.close();
    this.session = null;
  }
  async resume() {
    if (!this.session) await this.run({ agentSessionId: this.id });
  }
  async open(): Promise<string> {
    throw new Error("not in this test");
  }
  close() {
    this.session?.close();
  }
}

const deps = (local: LocalChats, name: string) => ({ client, registry: new MoveRegistry(join(tmp, name, "moves.json")), local, hostId: `host-${name}`, home });

test("a chat whose agent has its own folder moves to Cloud and back, and only its own transcript travels", async () => {
  makeRepo(join(tmp, "src"), "acme", "own");
  const cwd = join(tmp, "src", "acme", "own");
  const other = new OneChat(cwd);
  await other.say("the other chat says ibis");
  other.close();
  const chat = new OneChat(cwd);
  expect(await chat.say("the word is heron")).toBe("turn 1: the word is heron");
  for (const f of [".credentials.json", "settings.json", join("projects", ".credentials.json")]) writeFileSync(join(own, f), JSON.stringify({ token: SIGN_IN }));

  const d = deps(chat, "round-trip");
  const { entry, thread } = await toCloud(d, "local_1");
  expect(entry).toMatchObject({ place: "cloud", agentHome: own });
  // On the machine the chat is where the agent there looks: the same session goes on.
  await client.prompt(thread.id, "and now in cloud");
  await until(() => app.store.events(thread.id).some((e) => e.ev.t === "text" && (e.ev as { text: string }).text.includes("turn 2: and now in cloud")));
  await until(() => app.control.getThread(thread.id)!.status === "idle");
  // Everything Cloud holds, its machines' disks with it.
  expect(holding(join(tmp, "control"), "the word is heron").length).toBeGreaterThan(0);
  expect(holding(join(tmp, "control"), SIGN_IN)).toEqual([]);
  expect(holding(join(tmp, "control"), "ibis")).toEqual([]);

  // Where the folder is stays here.
  for (const call of ["/v1/move/chats", "/ready", "/to-cloud"]) expect(sent.some((s) => s.path.endsWith(call))).toBe(true);
  expect(sent.filter((s) => s.body.includes(ownRoot) || s.body.includes("agentHome"))).toEqual([]);

  await comeBack(d, entry);
  expect(await chat.say("home again")).toBe("turn 3: home again");
  expect(files(home)).toEqual([]);
  chat.close();
}, 120_000);

test("AutoCloud's copies of a working chat come from its agent's own folder, and do not say where that is", async () => {
  const chat = new OneChat(join(tmp, "src", "acme", "own"));
  await chat.say("the word is wren");
  chat.working = true;
  const d = deps(chat, "auto");
  const copies = () => sent.filter((s) => s.path.endsWith("/to-cloud") && JSON.parse(s.body).activate === false && s.body.includes(chat.id));
  const set = await place(d, "local_1", "auto");
  expect(set).toMatchObject({ status: "set", place: "local", policy: "auto" });
  expect(copies()).toHaveLength(1);
  // As a chat that was set to auto by an older cmux: nothing is written down of its folder.
  d.registry.put({ ...d.registry.find("local_1")!, agentHome: undefined });
  await new AutoCloud(d, { checkpointMs: 0 }).tick("awake");
  await until(() => copies().length === 2);
  for (const c of copies()) expect(JSON.parse(c.body).manifest.transcript).toHaveLength(1);
  expect(holding(join(tmp, "control"), "the word is wren").length).toBeGreaterThan(0);
  expect(sent.filter((s) => s.body.includes(ownRoot) || s.body.includes("agentHome"))).toEqual([]);
  expect(chat.session).not.toBeNull();
  chat.close();
}, 60_000);

test("a chat whose conversation is not found stays here, running, and takes no machine", async () => {
  const cwd = join(tmp, "src", "acme", "own");
  const chat = new OneChat(cwd, join(tmp, "empty-folder"));
  await chat.say("hello");
  const machines = app.control.listMachines(null).length;
  const refused = await toCloud(deps(chat, "missing"), "local_1").then(
    () => undefined,
    (e: Error & { code?: string }) => e,
  );
  expect(refused?.code).toBe("no_transcript");
  expect(refused?.message).toBe("This chat's saved conversation wasn't found on this computer, so it can't move to Cloud. The chat is still here.");
  expect(chat.session).not.toBeNull();
  expect(app.control.listMachines(null)).toHaveLength(machines);
  chat.close();
}, 60_000);

test("Codex's own folder: the chat's rollout goes up alone and comes back into it", async () => {
  const codex = join(tmp, "codex-work");
  const id = "0199a213-81c0-7800-8aa1-bbab2a035a53";
  const rel = `2026/12/26/rollout-2026-12-26T05-00-00-${id}.jsonl`;
  mkdirSync(join(codex, "sessions/2026/12/26"), { recursive: true });
  writeFileSync(join(codex, "sessions", rel), "heron\n");
  writeFileSync(join(codex, "sessions/2026/12/26/rollout-2026-12-26T04-00-00-0199a213-0000-7800-8aa1-bbab2a035a53.jsonl"), "ibis\n");
  for (const f of ["auth.json", "config.toml", "sessions/auth.json"]) writeFileSync(join(codex, f), SIGN_IN);
  expect(findTranscript("codex", home, tmp, id)).toEqual([]);
  expect(findTranscript("codex", home, tmp, id, codex)).toEqual([{ kind: "session", rel, abs: join(codex, "sessions", rel) }]);

  const data = Buffer.from("heron\nfrom cloud\n");
  const sha = new Bun.CryptoHasher("sha256").update(data).digest("hex");
  const io = { get: async () => new Uint8Array(data), put: async () => {}, missing: async () => [] };
  const written = await restoreTranscript(io, "codex", home, tmp, [{ kind: "session", rel, blob: { size: data.length, chunks: [sha] } }] as never, codex);
  expect(written).toEqual([join(codex, "sessions", rel)]);
  expect(readFileSync(join(codex, "sessions", rel), "utf8")).toBe("heron\nfrom cloud\n");
  expect(files(home)).toEqual([]);
});

test("the folder is the one the agent daemon recorded for the chat", async () => {
  const path = join("/tmp", `cv2own-${process.pid}.sock`);
  const answers: Record<string, unknown> = {
    claude: { result: { files: [{ kind: "claude_config", path: "/w/.claude/.claude.json" }, { kind: "claude_settings", path: "/w/.claude/settings.json" }] } },
    codex: { result: { files: [{ kind: "codex_config", path: "/w/codex/config.toml" }] } },
    unknown: { result: { files: [{ kind: "acpmux_events", path: "/w/events" }] } },
    relative: { result: { files: [{ kind: "codex_config", path: "codex/config.toml" }] } },
    old: { error: { code: -32601, message: "no such method" } },
  };
  const server = createServer((sock) => {
    let buf = "";
    sock.on("data", (b) => {
      buf += b.toString();
      for (let i = buf.indexOf("\n"); i >= 0; i = buf.indexOf("\n")) {
        const m = JSON.parse(buf.slice(0, i)) as { id: number; method: string; params: { sessionId: string } };
        buf = buf.slice(i + 1);
        sock.write(`${JSON.stringify({ jsonrpc: "2.0", id: m.id, ...(m.method === "_acpmux/session_files" ? (answers[m.params.sessionId] as object) : { result: {} }) })}\n`);
      }
    });
  });
  await new Promise<void>((r) => server.listen(path, r));
  const daemon = new AcpmuxSocket(path);
  expect(await daemon.agentHome("claude")).toBe("/w/.claude");
  expect(await daemon.agentHome("codex")).toBe("/w/codex");
  for (const none of ["unknown", "relative", "old"]) expect(await daemon.agentHome(none)).toBeUndefined();
  daemon.close();
  server.close();
});

async function until(f: () => boolean, ms = 60_000) {
  for (const end = Date.now() + ms; !f(); await Bun.sleep(10)) if (Date.now() > end) throw new Error("timeout");
}
