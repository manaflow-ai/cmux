#!/usr/bin/env bun
// One real Claude round trip through the cmux bridge's moves, on the local driver: tell Claude
// a fact on "this computer", Move to Cloud, ask for the fact there, have it change a file, Bring
// Back, check the file and ask again locally. Not part of `bun run e2e`: it spends model tokens.
//
//   CLAUDE_MOVE_TOKEN_FILE=/path/to/oauth-token env -u BUN_OPTIONS bun e2e/claude-move.ts [--keep]
//
// The token is a Claude login token. The control plane serves it to the machine through its
// model route (the machine never holds it); the local harness gets it in its own environment.
// Both harnesses keep their files in folders of this run (CLAUDE_CONFIG_DIR), never in the
// person's own ~/.claude: the machine's is CLOUD_TS_HARNESS_HOME, as a move needs on the local
// driver. Nothing prints the token.

import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { ChatEvent } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type { LocalChat, LocalChats } from "../apps/cmux-bridge/src/acpmux.ts";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { CLOUD } from "../apps/cmux-bridge/src/extras.ts";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";
import { start } from "../server/control/src/main.ts";

const MODEL = process.env.CLAUDE_MOVE_MODEL ?? "claude-haiku-5-5";
const tokenFile = process.env.CLAUDE_MOVE_TOKEN_FILE;
if (!tokenFile) {
  console.error("set CLAUDE_MOVE_TOKEN_FILE to a file holding a Claude login token");
  process.exit(2);
}
const token = readFileSync(tokenFile, "utf8").trim();
const TMP = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-claude-move-")));
const localHome = join(TMP, "local-home");
const cloudHome = join(TMP, "cloud-home");
const repo = join(TMP, "proj");
const FACT = `kestrel-${Math.floor(Math.random() * 9000 + 1000)}`;

function assert(cond: unknown, msg: string): asserts cond {
  if (!cond) throw new Error(msg);
}
function git(...args: string[]) {
  const r = Bun.spawnSync(["git", "-c", "user.name=me", "-c", "user.email=me@example.invalid", ...args], { cwd: repo });
  if (r.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr.toString()}`);
}
async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, what: string, ms = 240_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(100)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
  }
}

// The machine side: the control plane's own credential, served by the model route; the machine's
// Claude keeps its files under cloudHome.
for (const k of ["ANTHROPIC_BASE_URL", "ANTHROPIC_CUSTOM_HEADERS", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY", "CLOUD_TS_CLAUDE_ACP", "CLAUDE_CODE_OAUTH_TOKEN"]) delete process.env[k];
Object.assign(process.env, {
  CLOUD_TS_MODEL_ROUTE: "on",
  CLOUD_TS_ANTHROPIC_AUTH_TOKEN: token,
  CLOUD_TS_HARNESS_HOME: cloudHome,
  CLAUDE_CONFIG_DIR: join(cloudHome, ".claude"),
});
for (const d of [join(localHome, ".claude"), join(cloudHome, ".claude"), repo]) mkdirSync(d, { recursive: true });
git("init", "-q", "-b", "main");
writeFileSync(join(repo, "notes.txt"), "first line\n");
git("add", "-A");
git("commit", "-q", "-m", "first");

/** The local chat: a real Claude Code session on "this computer", as cmux's agent daemon would hold it. */
class Local implements LocalChats {
  session: { prompt(t: string): Promise<unknown>; close(): void; agentSessionId?: string | null } | null = null;
  agentSessionId = "";
  evs: ChatEvent[] = [];
  private host() {
    const env: Record<string, string | undefined> = { ...process.env, CLOUD_TS_HOME: localHome, CLAUDE_CONFIG_DIR: join(localHome, ".claude"), CLAUDE_CODE_OAUTH_TOKEN: token };
    for (const k of ["CLOUD_TS_ANTHROPIC_AUTH_TOKEN", "CLOUD_TS_HARNESS_HOME", "CLOUD_TS_MODEL_ROUTE"]) delete env[k];
    return new AcpHost("claude", join(localHome, "chats"), env);
  }
  async begin() {
    const { session } = await this.host().start({ sessionId: newId("s"), cwd: repo, model: MODEL }, (e) => this.evs.push(e));
    this.session = session;
  }
  async say(text: string) {
    const n = this.evs.length;
    await this.session!.prompt(text);
    this.agentSessionId ||= this.session!.agentSessionId ?? "";
    const failed = this.evs.slice(n).find((e) => e.t === "error") as { message?: string } | undefined;
    if (failed) throw new Error(`local Claude: ${failed.message}`);
    return this.evs.slice(n).filter((e) => e.t === "text").map((e) => (e as { text: string }).text).join(""); // prettier-ignore
  }
  async get(sessionId: string): Promise<LocalChat> {
    return { sessionId, harness: "claude", agent: "claude", agentSessionId: this.agentSessionId, cwd: repo, model: MODEL, working: false };
  }
  async stop() {
    this.session?.close();
    this.session = null;
  }
  async resume() {
    if (this.session) return;
    const { session } = await this.host().start({ sessionId: newId("s"), cwd: repo, model: MODEL, load: { agentSessionId: this.agentSessionId } }, (e) => this.evs.push(e));
    this.session = session;
  }
  async open(): Promise<string> {
    throw new Error("not used");
  }
  close() {
    this.session?.close();
  }
}

// The model route names the control plane by its port, so the port is picked before the start.
const probe = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("") });
const port = probe.port!;
await probe.stop(true);
process.env.PORT = String(port);
const app = await start({ port,dataDir: join(TMP, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
const local = new Local();
let bridge: Bridge | undefined;
let ok = false;
try {
  // The cmux side of the bridge's ACP; permission cards are allowed, as the person would.
  let cmux!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => cmux.feed(line)));
  cmux = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  const updates: (Json & { sessionUpdate: string; content?: { text?: string } })[] = [];
  cmux.onNotify = (method, p) => void (method === "session/update" && updates.push(p.update as (typeof updates)[number]));
  cmux.onRequest = (method, p) => {
    if (method !== "session/request_permission") throw new Error(`unexpected ${method}`);
    const options = p.options as { optionId: string; kind: string }[];
    return { outcome: { outcome: "selected", optionId: (options.find((o) => o.kind === "allow_once") ?? options[0]!).optionId } };
  };
  bridge = new Bridge(peer, {
    baseUrl: app.url,
    agent: "claude",
    size: "sm",
    statePath: join(TMP, "state", "sessions.json"),
    localChats: local,
    env: { CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_HOST: "off", CMUX_CLOUD_V2_HARNESS_HOME: localHome },
  });
  type Meta = { threadId?: string; move?: { state: string; message?: string; code?: string } };
  const option = async (sessionId: string, configId: string, value: string) =>
    ((await cmux.request<{ _meta: Record<string, Meta> }>("session/set_config_option", { sessionId, configId, value }))._meta["cmux.cloud"] ?? {}) as Meta;
  const moved = async (sessionId: string) => {
    const m = await until(async () => ((x) => (x.move && !["moving", "returning"].includes(x.move.state) ? x : undefined))(await option(sessionId, CLOUD.move, "status")), "the move");
    assert(m.move!.state === "done", `the move failed: ${m.move!.code} ${m.move!.message}`);
    return m;
  };
  const ask = async (sessionId: string, text: string) => {
    const n = updates.length;
    const r = await cmux.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
    assert(r.stopReason === "end_turn", `the Cloud turn ended ${r.stopReason}`);
    return updates.slice(n).filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content?.text ?? "").join(""); // prettier-ignore
  };

  await local.begin();
  const told = await local.say(`Remember this for later: the code word is ${FACT}. Reply with just "ok".`);
  console.log(`local, before the move: ${JSON.stringify(told.trim().slice(0, 80))}`);

  const cloud = (await cmux.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [] })).sessionId;
  await option(cloud, CLOUD.moveFrom, "local-chat");
  const up = await moved(cloud);
  const thread = app.control.getThread(up.threadId!)!;
  console.log(`moved to Cloud: thread ${thread.id}, agent ${thread.agent}, model ${thread.model}`);
  assert(local.session === null, "the local harness still runs");

  const recalled = await ask(cloud, "What is the code word I told you? Reply with the code word only.");
  console.log(`in Cloud, asked for the fact: ${JSON.stringify(recalled.trim().slice(0, 80))}`);
  assert(recalled.includes(FACT), "Claude in Cloud does not have the local turn");
  const edited = await ask(cloud, 'Append one line with exactly the text "added in cloud" to notes.txt in the current folder, and create a file cloud.txt containing exactly the code word. Then reply "done".');
  console.log(`in Cloud, asked for a change: ${JSON.stringify(edited.trim().slice(0, 80))}`);
  const there = (await app.control.exec(thread.machineId!, ["cat", "notes.txt", "cloud.txt"], thread.cwd!)).stdout;
  assert(there.includes("added in cloud") && there.includes(FACT), `the machine's files: ${JSON.stringify(there)}`);
  await ask(cloud, 'Also remember a second word: "osprey". Reply with just "ok".');

  await option(cloud, CLOUD.move, "here");
  await moved(cloud);
  const notes = readFileSync(join(repo, "notes.txt"), "utf8");
  const made = readFileSync(join(repo, "cloud.txt"), "utf8");
  console.log(`brought back: notes.txt ${JSON.stringify(notes)}, cloud.txt ${JSON.stringify(made.trim())}`);
  assert(notes.includes("first line") && notes.includes("added in cloud") && made.includes(FACT), "the Cloud's changes are not in the local folder");
  const home = await local.say("What were the two words I asked you to remember, in order? Reply with the two words only.");
  console.log(`local, after Bring Back: ${JSON.stringify(home.trim().slice(0, 80))}`);
  assert(home.includes(FACT) && /osprey/i.test(home), "the local Claude does not have the turns made in Cloud");
  ok = true;
  console.log("PASS  real Claude round trip: local -> Cloud -> local, one session");
} catch (e) {
  console.error(`FAIL  ${(e as Error).message.replaceAll(token, "<token>")}`);
} finally {
  local.close();
  bridge?.close();
  app.stop();
  if (process.argv.includes("--keep")) console.log(`kept ${TMP}`);
  else rmSync(TMP, { recursive: true, force: true });
}
process.exit(ok ? 0 : 1);
