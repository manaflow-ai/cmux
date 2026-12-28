import { expect } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { CLOUD_OPS, cloudCommand, cloudContext, findOp, handleCloudMcp, parseArgs, startNotes } from "../apps/cmux-bridge/src/cli-cloud.ts";
import { type Plane, afterAll, beforeAll, start, test } from "./plane.ts";
import { git, makeRepo, tmp } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// Cloud v2 from the command line and as MCP tools (apps/cmux-bridge/src/cli-cloud.ts): every command against a
// real control plane on the local driver, and what each answers when it is refused.

const MAIN = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const TOKEN = "tok-cloud-cli";
const dir = tmp("cloud-ts-cloud-cli-");
let app: Plane;
/** A second plane that signs people in by account and gates starts by plan. */
let gated: Plane;
let jwks: ReturnType<typeof Bun.serve>;
let stack: ReturnType<typeof Bun.serve>;
let key: CryptoKeyPair;
const keptEcho = process.env.ECHO_TOKEN_MS;

const ISSUER = "https://cmux-api.test/development";
const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");
async function jwt(sub: string) {
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: "api", exp: Math.floor(Date.now() / 1000) + 600, sub, email: `${sub}@example.com`, email_verified: true, name: sub }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "1";
  app = await start({ port: 0, dataDir: join(dir, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: TOKEN });
  key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  // The sign-in service's record of every person: no plan.
  stack = Bun.serve({ port: 0, fetch: (req) => Response.json({ id: new URL(req.url).pathname.split("/").pop(), client_read_only_metadata: {} }) });
  gated = await start({
    port: 0,
    dataDir: join(dir, "gated"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: "operator",
    env: {
      CLOUD_TS_JWT_ISSUER: ISSUER,
      CLOUD_TS_JWT_AUDIENCE: "api",
      CLOUD_TS_JWT_JWKS_URL: `http://127.0.0.1:${jwks.port}/jwks.json`,
      CLOUD_TS_PLAN_ENTITLEMENTS: "on",
      CLOUD_TS_STACK_PROJECT_ID: "proj",
      CLOUD_TS_STACK_SECRET_SERVER_KEY: "server-key",
      CLOUD_TS_STACK_API_URL: `http://127.0.0.1:${stack.port}`,
    },
  });
}, 60_000);

afterAll(async () => {
  await app.stop();
  await gated.stop();
  jwks.stop(true);
  stack.stop(true);
  if (keptEcho === undefined) delete process.env.ECHO_TOKEN_MS;
  else process.env.ECHO_TOKEN_MS = keptEcho;
  removeDir(dir);
});

/** The environment a bridge gets: this plane, a fixed token, nothing of this computer's own settings or GitHub login. */
const env = (more: Record<string, string> = {}): Record<string, string | undefined> => ({
  PATH: process.env.PATH,
  HOME: process.env.HOME,
  XDG_CONFIG_HOME: join(dir, "config"),
  CMUX_CLOUD_V2_URL: app.url,
  CMUX_CLOUD_V2_TOKEN: TOKEN,
  CMUX_CLOUD_V2_AGENT: "echo",
  CMUX_CLOUD_V2_STATE: join(dir, "state"),
  CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
  ...more,
});

type Ran = { code: number; out: string; err: string; json: Record<string, any> };
/** `cloud <words> --json` in this process. */
async function cloud(words: string[], e = env()): Promise<Ran> {
  const out: string[] = [];
  const err: string[] = [];
  const code = await cloudCommand([...words.slice(0, words.includes("--") ? words.indexOf("--") : words.length), "--json", ...(words.includes("--") ? words.slice(words.indexOf("--")) : [])], {
    out: (l) => out.push(l),
    err: (l) => err.push(l),
    env: e,
  });
  let json: Record<string, any> = {};
  try {
    json = JSON.parse(out.join("\n"));
  } catch {}
  return { code, out: out.join("\n"), err: err.join("\n"), json };
}

/** A small project folder of this computer. */
function project(name: string) {
  const p = join(dir, "projects", name);
  mkdirSync(join(p, "src"), { recursive: true });
  writeFileSync(join(p, "hello.txt"), "hello from this computer\n");
  writeFileSync(join(p, "src", "main.ts"), "export const answer = 42;\n");
  git(p, "init", "-q", "-b", "main");
  git(p, "add", "-A");
  git(p, "commit", "-q", "-m", "first");
  return p;
}

test("a command's words name its op, and its flags are the tool's arguments", () => {
  expect(findOp(["machines", "list"])?.op.tool).toBe("cloud_machine_list");
  expect(findOp(["machines"])?.op.tool).toBe("cloud_machine_list");
  expect(findOp(["machines", "wake", "m_1"])).toMatchObject({ op: { tool: "cloud_machine_wake" }, rest: ["m_1"] });
  // cmux's own verbs for the same things.
  expect(findOp(["resume-machine", "m_1"])?.op.tool).toBe("cloud_machine_wake");
  expect(findOp(["list-machines"])?.op.tool).toBe("cloud_machine_list");
  expect(findOp(["nothing"])).toBeUndefined();

  const startOp = findOp(["start-chat"])!.op;
  expect(parseArgs(startOp, ["--prompt", "hi", "--from-folder", "/x", "--size=md", "--wait", "--timeout", "30", "--json", "--no-github-login"])).toEqual({
    args: { prompt: "hi", folder: "/x", size: "md", wait: true, timeout: 30, github_login: false },
    json: true,
    help: false,
  });
  expect(parseArgs(startOp, ["--prompt", "hi", "--inference-mode", "free_zdr"]).args).toEqual({ prompt: "hi", inference_mode: "free_zdr" });
  expect(() => parseArgs(startOp, ["--inference-mode", "credits"])).toThrow(/inference_mode is one of/);
  expect(() => parseArgs(startOp, ["--inference-mode", "free", "--inference-mode", "zdr"])).toThrow(/may be given only once/);
  expect(parseArgs(startOp, ["-p", "hi", "--url", "http://x", "--team", "t1"])).toMatchObject({ args: { prompt: "hi" }, url: "http://x", team: "t1" });
  expect(() => parseArgs(startOp, ["--size", "huge"])).toThrow(/size is one of/);
  expect(() => parseArgs(startOp, ["--nope"])).toThrow(/unknown flag --nope/);
  expect(() => parseArgs(startOp, ["--timeout", "soon"])).toThrow(/whole number/);

  const exec = findOp(["exec"])!.op;
  // Everything after `--` is the command, flags of its own included.
  expect(parseArgs(exec, ["--chat", "th_1", "--", "ls", "-la", "--json"]).args).toEqual({ chat: "th_1", command: ["ls", "-la", "--json"] });
  expect(parseArgs(exec, ["--machine", "m_1", "echo $HOME"]).args).toEqual({ machine: "m_1", command: ["echo $HOME"] });
  expect(() => parseArgs(exec, ["--chat", "th_1"])).toThrow(/needs a command/);
  expect(parseArgs(findOp(["send"])!.op, ["th_1", "and then?", "--wait"]).args).toEqual({ chat: "th_1", prompt: "and then?", wait: true });
  // One table: every tool has a command, and no two share a name.
  expect(new Set(CLOUD_OPS.map((o) => o.tool)).size).toBe(CLOUD_OPS.length);
  expect(new Set(CLOUD_OPS.flatMap((o) => o.cli.map((w) => w.join(" ")))).size).toBe(CLOUD_OPS.flatMap((o) => o.cli).length);
});

test("an explicit Particle route pins the chat and never forwards a BYO model credential", async () => {
  const c = cloudContext(env({ ANTHROPIC_API_KEY: "byo-secret" }));
  const seen: Parameters<typeof c.ops.chatStart>[0][] = [];
  c.ops.chatStart = async (args) => {
    seen.push(args);
    return { thread_id: "th_cli", session_id: "se_cli", machine_id: null, sent: false, exit: 0 };
  };
  const op = CLOUD_OPS.find((o) => o.tool === "cloud_start_chat")!;

  await op.run(c, { agent: "claude", model: "particle-ai/particle-1", inference_mode: "free", github_login: false });
  expect(seen[0]).toMatchObject({ extra: { inferenceMode: "free" } });
  expect(seen[0]?.extra).not.toHaveProperty("credentials");

  // The MCP process can use the same context for an unrelated chat with a personal login.
  expect(c.noModelLogin).toBeUndefined();
  await op.run(c, { agent: "claude", model: "claude-sonnet", github_login: false });
  expect(seen[1]?.extra).toHaveProperty("credentials.env.ANTHROPIC_API_KEY", "byo-secret");

  await expect(op.run(c, { agent: "claude", model: "particle-ai/particle-1", inference_mode: "credits", github_login: false })).rejects.toMatchObject({ code: "usage" });
});

test("a follow-up on a pinned Particle chat does not restore a BYO credential after restart", async () => {
  const c = cloudContext(env({ ANTHROPIC_API_KEY: "byo-secret" }));
  let credentialPut = false;
  c.client.call = async <T = unknown>(_method: string, path: string, _body?: unknown, _extra?: Record<string, string>) => {
    if (path.includes("/credentials")) credentialPut = true;
    return {} as T;
  };
  c.ops.thread = async () => ({ id: "th_pinned", agent: "claude", model: "particle-ai/particle-1", inferenceMode: "free", sessionId: "se", title: "", machineId: null, createdAt: 0, lastSeq: 0, status: "idle", marks: {} });
  c.ops.chatSend = async () => ({ thread_id: "th_pinned", sent: true, exit: 0 });
  const sendOp = CLOUD_OPS.find((o) => o.tool === "cloud_send")!;
  await sendOp.run(c, { chat: "th_pinned", prompt: "continue" });
  expect(credentialPut).toBe(false);
});

test("a fresh CLI or MCP chat picks the same free route as the composer without borrowing a personal login", async () => {
  const model = "particle-ai/particle-1";
  const second = "moonshotai/kimi-k3.1-pro";
  const c = cloudContext(env({ ANTHROPIC_API_KEY: "byo-secret", CMUX_CLOUD_V2_AGENT: "claude" }));
  const seen: Parameters<typeof c.ops.chatStart>[0][] = [];
  const op = findOp(["start-chat"])!.op;
  let active = true;
  let mode = "free";
  let plan = "free";
  const start = (extra: Record<string, unknown> = {}) => op.run(c, { github_login: false, prompt: "hello", ...extra });
  c.client.call = async <T = unknown>(_method: string, path: string) => {
    if (path !== "/v1/model-route/inference") return {} as T;
    return {
      state: "included", included: { plan }, retention: { active },
      offer: [model, second].map((id) => ({
        agent: "claude", model: id, inference_mode: mode, credits_required: plan === "free" && mode === "zdr",
        ...(id === model ? { preselect: "no_login" } : {}),
      })),
    } as T;
  };
  c.ops.chatStart = async (args) => {
    seen.push(args);
    return { thread_id: "th_cli", session_id: "se_cli", machine_id: null, sent: false, exit: 0 };
  };
  await start();
  expect(seen[0]?.extra).toHaveProperty("credentials.env.ANTHROPIC_API_KEY", "byo-secret");
  await start({ model_login: false });
  expect(seen[1]).toMatchObject({ model, extra: { inferenceMode: "free" } });
  await start({ model: second });
  expect(seen[2]).toMatchObject({ model: second, extra: { inferenceMode: "free" } });
  expect(seen[2]?.extra).not.toHaveProperty("credentials");
  await start({ agent: `claude/${model}` });
  expect(seen[3]).toMatchObject({ agent: "claude", model, extra: { inferenceMode: "free" } });
  await expect(start({ model, prompt: "<restored_transcript old />" })).rejects.toMatchObject({ code: "inference.new_chat" });
  await expect(start({ model, inference_mode: "free", prompt: "<forked_conversation>private</forked_conversation>" }))
    .rejects.toMatchObject({ code: "inference.new_chat" });
  active = false;
  await expect(start({ model })).rejects.toMatchObject({ code: "inference.consent_needed" });
  mode = "zdr";
  await expect(start({ model })).rejects.toMatchObject({ code: "inference.credits_required" });
  expect(seen).toHaveLength(4);
  mode = "free_zdr";
  await start({ model });
  expect(seen[4]).toMatchObject({ model, extra: { inferenceMode: "free_zdr" } });
  expect(seen[4]?.extra).not.toHaveProperty("credentials");
  plan = "next_pro";
  mode = "zdr";
  await start({ model });
  expect(seen[5]).toMatchObject({ model, extra: { inferenceMode: "zdr" } });
  expect(seen[5]?.extra).not.toHaveProperty("credentials");
  await start({ model_login: false });
  expect(seen[6]?.extra).not.toHaveProperty("inferenceMode");
  c.client.call = async <T = unknown>() => ({ state: "unavailable", reason: "upstream" }) as T;
  await expect(start({ model })).rejects.toMatchObject({ code: "inference.unavailable" });
  await expect(start({ model: second })).rejects.toMatchObject({ code: "inference.unavailable" });
  await start({ model: "custom/claude" });
  expect(seen[7]?.extra).toHaveProperty("credentials.env.ANTHROPIC_API_KEY", "byo-secret");
  c.auth.close();
});

test("doctor: the backend, the account, the team and the plan, and never the token", async () => {
  const r = await cloud(["doctor"], env({ CMUX_BUILD_SPACE: "dev:cli-test" }));
  expect(r.code).toBe(0);
  expect(r.json).toMatchObject({ ok: true, backend_url: app.url, build_space: "dev:cli-test", auth: "token", reachable: true, signed_in: true, admitted: true });
  expect(typeof r.json.user_id).toBe("string");
  expect(typeof r.json.team_id).toBe("string");
  expect(r.out + r.err).not.toContain(TOKEN);
});

test("doctor refused: a token the backend does not take and a backend that is not there", async () => {
  const bad = await cloud(["doctor"], env({ CMUX_CLOUD_V2_TOKEN: "not-the-token" }));
  expect(bad.code).toBe(4);
  expect(bad.json).toMatchObject({ ok: false, reachable: true, signed_in: false, code: "not_signed_in" });
  expect(typeof bad.json.error).toBe("string");
  expect(bad.out).not.toContain("not-the-token");

  const gone = await cloud(["doctor"], env({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:9" }));
  expect(gone.code).toBe(7);
  expect(gone.json).toMatchObject({ ok: false, reachable: false, code: "server.unreachable", backend_url: "http://127.0.0.1:9" });

  // Signed out: the token command prints no token.
  const out = await cloud(["doctor"], env({ CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["false"]) }));
  expect(out.code).toBe(4);
  expect(out.json).toMatchObject({ ok: false, auth: "command", signed_in: false });
  expect(out.json.error).toContain("signed out");
});

test("a chat on a folder of this computer: start and wait, run commands on its machine, follow up, read, stop", async () => {
  const folder = project("alpha");
  const started = await cloud(["start-chat", "--prompt", "hello machine", "--folder", folder, "--wait", "--timeout", "60"]);
  expect(started.code).toBe(0);
  expect(started.json).toMatchObject({ state: "ended", sent: true, timed_out: false, folder: { path: folder, name: "alpha", mode: "copied" } });
  expect(started.json.thread_id).toStartWith("th_");
  expect(started.json.machine_id).toStartWith("m_");
  expect(started.json.reply).toContain("hello machine");
  expect(started.json.stages.total).toBeGreaterThan(0);
  const chat = started.json.thread_id as string;

  // The proof an agent runs: where the chat works, and that the folder's files are there.
  const pwd = await cloud(["exec", "--chat", chat, "--", "pwd"]);
  expect(pwd.code).toBe(0);
  expect(pwd.json.exit_code).toBe(0);
  expect(pwd.json.stdout.trim()).toEndWith("/alpha");
  expect(pwd.json.machine_id).toBe(started.json.machine_id);
  const ls = await cloud(["exec", "--chat", chat, "--", "ls"]);
  expect(ls.json.stdout.split("\n")).toEqual(expect.arrayContaining(["hello.txt", "src"]));
  const cat = await cloud(["exec", "--chat", chat, "--", "cat", "hello.txt"]);
  expect(cat.json.stdout).toBe("hello from this computer\n");
  // One word is a shell line; a command that fails says so in its exit.
  const shell = await cloud(["exec", "--machine", started.json.machine_id, "--", "echo $((40 + 2)); exit 3"]);
  expect(shell.json).toMatchObject({ exit_code: 3, stdout: "42\n" });
  expect(shell.code).toBe(1);

  const sent = await cloud(["send", chat, "and again", "--wait", "--timeout", "60"]);
  expect(sent.code).toBe(0);
  expect(sent.json).toMatchObject({ thread_id: chat, state: "ended", sent: true });
  expect(sent.json.reply).toContain("and again");

  const status = await cloud(["status", chat]);
  expect(status.json).toMatchObject({ thread_id: chat, machine_id: started.json.machine_id, state: "ended" });
  const events = await cloud(["events", "--chat", chat]);
  expect(events.json.events.length).toBeGreaterThan(1);
  expect(JSON.stringify(events.json.events)).toContain("and again");
  const limited = await cloud(["events", chat, "--limit", "1"]);
  expect(limited.json).toMatchObject({ truncated: true });
  expect(limited.json.events).toHaveLength(1);
  expect((await cloud(["stop", chat])).json).toEqual({ thread_id: chat, interrupted: true });
  const chats = await cloud(["chats"]);
  expect(chats.json.chats.map((c: { thread_id: string }) => c.thread_id)).toContain(chat);

  // Deleting a chat removes its record and its log; a chat that runs is refused until it is stopped; the machine stays.
  type Whole = { updateThread(id: string, patch: { status: string }): unknown; createThread(req: Record<string, unknown>): { id: string } };
  const whole = app.control as unknown as Whole;
  const machineCount = async () => (await cloud(["machines", "list"])).json.machines.length as number;
  const machines = await machineCount();
  const t = app.control.getThread(chat)!;
  whole.updateThread(chat, { status: "working" });
  const busy = await cloud(["chats", "delete", chat]);
  expect(busy.code).not.toBe(0);
  expect(app.control.getThread(chat)).toBeDefined();
  whole.updateThread(chat, { status: "idle" });
  expect((await cloud(["chats", "delete", chat])).json).toEqual({ deleted: [chat], failed: [] });
  expect(app.control.getThread(chat)).toBeUndefined();
  expect(app.store.events(chat)).toHaveLength(0);
  expect(await machineCount()).toBe(machines);
  expect((await cloud(["chats"])).json.chats.map((c: { thread_id: string }) => c.thread_id)).not.toContain(chat);
  expect((await cloud(["chats", "delete", chat])).code).not.toBe(0);
  // Every chat that failed, at once; the others stay.
  const bad = whole.createThread({ agent: "echo", machineId: t.machineId ?? undefined });
  for (let i = 0; i < 400 && app.control.getThread(bad.id)?.status === "starting"; i++) await new Promise((r) => setTimeout(r, 25));
  whole.updateThread(bad.id, { status: "error" });
  const swept = await cloud(["chats", "delete", "--errored"]);
  expect(swept.json.deleted).toContain(bad.id);
  expect(app.control.getThread(bad.id)).toBeUndefined();
}, 120_000);

test("a chat on a repository, then its machine: list, pause, wake, start another chat on it, delete", async () => {
  const repo = makeRepo(join(dir, "remotes"), "acme", "widgets");
  const started = await cloud(["start-chat", "--prompt", "look around", "--repo", repo.url, "--wait", "--timeout", "60"]);
  expect(started.code).toBe(0);
  expect(started.json.state).toBe("ended");
  const machine = started.json.machine_id as string;
  const ls = await cloud(["exec", "--chat", started.json.thread_id, "--", "ls"]);
  expect(ls.json.stdout).toContain("README.md");

  const list = await cloud(["machines", "list"]);
  expect(list.json.machines.find((m: { machine_id: string }) => m.machine_id === machine)).toMatchObject({ state: "ready", size: "sm" });
  expect((await cloud(["list-machines"])).json.machines.length).toBe(list.json.machines.length);

  const paused = await cloud(["machines", "pause", machine]);
  expect(paused.code).toBe(0);
  expect(paused.json).toMatchObject({ machine_id: machine, state: "paused" });
  const woke = await cloud(["machines", "wake", "--machine", machine]);
  expect(woke.json).toMatchObject({ machine_id: machine, state: "ready" });

  // Another chat on the same machine makes no new one.
  const second = await cloud(["start-chat", "--prompt", "second", "--machine", machine, "--wait", "--timeout", "60"]);
  expect(second.json).toMatchObject({ machine_id: machine, state: "ended" });

  // `--yes` is taken (a script's habit) and changes nothing: the command asks nothing.
  const deleted = await cloud(["machines", "delete", machine, "--yes"]);
  expect(deleted.json).toEqual({ machine_id: machine, name: expect.any(String), deleted: true });
  const after = await cloud(["machines", "list"]);
  expect(after.json.machines.find((m: { machine_id: string }) => m.machine_id === machine)).toBeUndefined();
  // A machine that is gone is a refusal, not an empty answer.
  const gone = await cloud(["machines", "pause", machine]);
  expect(gone.code).toBe(5);
  expect(gone.json).toEqual({ error: expect.any(String), code: "machine.not_found" });
}, 120_000);

test("refused: one line of {error, code}, a non-zero exit, and the backend's own code when it has one", async () => {
  const noChat = await cloud(["status", "th_doesnotexist"]);
  expect(noChat.code).toBe(5);
  expect(Object.keys(noChat.json).sort()).toEqual(["code", "error"]);
  expect(noChat.json.code).toBe("chat.not_found");
  expect(noChat.out.split("\n")).toHaveLength(1);

  expect(await cloud(["send", "th_doesnotexist", "hi"])).toMatchObject({ code: 5, json: { code: "chat.not_found" } });
  expect(await cloud(["exec", "--chat", "th_doesnotexist", "--", "pwd"])).toMatchObject({ code: 5, json: { code: "chat.not_found" } });
  expect(await cloud(["exec", "--", "pwd"])).toMatchObject({ code: 2, json: { code: "usage" } });
  expect(await cloud(["start-chat", "--folder", join(dir, "no-such-folder"), "--prompt", "x"])).toMatchObject({ code: 5, json: { code: "folder.not_found" } });
  expect(await cloud(["start-chat", "--folder", dir, "--repo", "acme/widgets"])).toMatchObject({ code: 2, json: { code: "usage" } });
  expect(await cloud(["start-chat", "--machine", "m_doesnotexist", "--prompt", "x"])).toMatchObject({ code: 5, json: { code: "machine.not_found" } });
  expect(await cloud(["start-chat", "--size", "enormous"])).toMatchObject({ code: 2, json: { code: "usage" } });
  expect(await cloud(["frobnicate"])).toMatchObject({ code: 2, json: { code: "usage" } });
  expect(await cloud(["machines", "wake"])).toMatchObject({ code: 2, json: { code: "usage" } });

  // An environment this backend does not have: its own code comes through.
  const noEnv = await cloud(["start-chat", "--environment", "env_doesnotexist", "--prompt", "x"]);
  expect(noEnv.code).not.toBe(0);
  expect(noEnv.json.code).toMatch(/not_found/);

  // A token the backend does not take.
  const bad = await cloud(["machines", "list"], env({ CMUX_CLOUD_V2_TOKEN: "not-the-token" }));
  expect(bad.code).toBe(4);
  expect(bad.json.code).toBe("not_signed_in");
  expect(bad.out).not.toContain("not-the-token");

  // No backend there at all.
  expect(await cloud(["machines", "list"], env({ CMUX_CLOUD_V2_URL: "http://127.0.0.1:9" }))).toMatchObject({ code: 7, json: { code: "server.unreachable" } });
}, 60_000);

test("a start the plan refuses makes no chat and no machine, and says the plan's own code", async () => {
  const token = await jwt("user_noplan");
  const e = env({ CMUX_CLOUD_V2_URL: gated.url, CMUX_CLOUD_V2_TOKEN: token });
  const doctor = await cloud(["doctor"], e);
  expect(doctor.code).not.toBe(0);
  expect(doctor.json).toMatchObject({ ok: false, reachable: true, signed_in: true, admitted: false, code: "cloud_plan_required", plan: "none" });
  expect(doctor.out).not.toContain(token);

  const started = await cloud(["start-chat", "--prompt", "hi", "--folder", project("gated"), "--wait"], e);
  expect(started.code).not.toBe(0);
  expect(started.json).toEqual({ error: expect.any(String), code: "cloud_plan_required" });
  expect(gated.control.listThreads()).toHaveLength(0);
  expect((await cloud(["machines", "list"], e)).json.machines).toEqual([]);
}, 60_000);

test("the same operations as MCP tools: listed from the one table, called, and refused in the same codes", async () => {
  const c = cloudContext(env());
  const rpc = (method: string, params?: unknown) => handleCloudMcp(c, { jsonrpc: "2.0", id: 1, method, params }) as Promise<{ result?: any; error?: any }>;
  const init = await rpc("initialize", { protocolVersion: "2025-06-18" });
  expect(init.result).toMatchObject({ protocolVersion: "2025-06-18", serverInfo: { name: "cmux-cloud-v2" } });
  expect(await handleCloudMcp(c, { jsonrpc: "2.0", method: "notifications/initialized" })).toBeNull();

  const tools = (await rpc("tools/list")).result.tools as { name: string; inputSchema: { properties: Record<string, { flags?: unknown }>; required?: string[] } }[];
  expect(tools.map((t) => t.name)).toEqual(CLOUD_OPS.map((o) => o.tool));
  const startTool = tools.find((t) => t.name === "cloud_start_chat")!;
  expect(Object.keys(startTool.inputSchema.properties)).toEqual(expect.arrayContaining(["prompt", "folder", "repo", "environment", "size", "agent", "model", "mode", "machine", "wait"]));
  // The command line's spellings are not part of a tool's schema.
  expect(JSON.stringify(tools)).not.toContain('"flags"');

  const call = async (name: string, args: Record<string, unknown> = {}) => (await rpc("tools/call", { name, arguments: args })).result as { structuredContent: Record<string, any>; isError?: boolean };
  expect((await call("cloud_doctor")).structuredContent).toMatchObject({ ok: true, backend_url: app.url });
  const started = await call("cloud_start_chat", { prompt: "from a tool", folder: project("beta"), wait: true, timeout: 60 });
  expect(started.isError).toBeUndefined();
  expect(started.structuredContent).toMatchObject({ state: "ended", folder: { mode: "copied" } });
  expect(started.structuredContent.exit).toBeUndefined();
  const chat = started.structuredContent.thread_id as string;
  const ls = await call("cloud_exec", { chat, command: ["ls"] });
  expect(ls.structuredContent.stdout).toContain("hello.txt");
  expect((await call("cloud_send", { chat, prompt: "next", wait: true })).structuredContent.reply).toContain("next");
  expect((await call("cloud_machine_list")).structuredContent.machines.length).toBeGreaterThan(0);
  expect((await call("cloud_machine_delete", { machine: started.structuredContent.machine_id })).structuredContent).toMatchObject({ deleted: true });

  // Refusals: the same codes the command line prints.
  expect(await call("cloud_status", { chat: "th_doesnotexist" })).toMatchObject({ isError: true, structuredContent: { error: { code: "chat.not_found" } } });
  expect(await call("cloud_status", {})).toMatchObject({ isError: true, structuredContent: { error: { code: "usage" } } });
  expect(await call("cloud_start_chat", { nope: 1 })).toMatchObject({ isError: true, structuredContent: { error: { code: "usage" } } });
  expect(await call("no_such_tool")).toMatchObject({ isError: true, structuredContent: { error: { code: "tool.unknown" } } });
  const refused = cloudContext(env({ CMUX_CLOUD_V2_URL: gated.url, CMUX_CLOUD_V2_TOKEN: await jwt("user_noplan2") }));
  const no = (await handleCloudMcp(refused, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "cloud_start_chat", arguments: { prompt: "hi" } } })) as { result: any };
  expect(no.result).toMatchObject({ isError: true, structuredContent: { error: { code: "cloud_plan_required" } } });

  // With --all, the wider Cloud catalog is listed after these.
  const all = (await (handleCloudMcp(c, { jsonrpc: "2.0", id: 3, method: "tools/list" }, true) as Promise<{ result: { tools: { name: string }[] } }>)).result.tools.map((t) => t.name);
  expect(all.slice(0, CLOUD_OPS.length)).toEqual(CLOUD_OPS.map((o) => o.tool));
  expect(all).toContain("file_read");
}, 120_000);

test("the bridge program itself takes `cloud` and `mcp`", async () => {
  const run = async (args: string[], stdin?: string) => {
    const p = Bun.spawn(["bun", MAIN, ...args], { stdin: stdin === undefined ? "ignore" : new Blob([stdin]), stdout: "pipe", stderr: "pipe", env: { ...env(), BUN_OPTIONS: "" } as Record<string, string> });
    const [out, err, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
    return { out, err, code };
  };
  const doctor = await run(["cloud", "doctor", "--json"]);
  expect(doctor.code).toBe(0);
  expect(JSON.parse(doctor.out)).toMatchObject({ ok: true, backend_url: app.url });
  expect(doctor.out + doctor.err).not.toContain(TOKEN);

  const refused = await run(["cloud", "status", "th_doesnotexist", "--json"]);
  expect(refused.code).toBe(5);
  expect(JSON.parse(refused.out)).toEqual({ error: expect.any(String), code: "chat.not_found" });
  // Without --json a refusal is words on stderr, and the same exit.
  const words = await run(["cloud", "status", "th_doesnotexist"]);
  expect(words).toMatchObject({ code: 5, out: "" });
  expect(words.err).toContain("chat.not_found");
  expect((await run(["cloud", "help"])).out).toContain("start-chat");
  expect((await run(["cloud", "exec", "--help"])).out).toContain("MCP tool: cloud_exec");

  const mcp = await run(["mcp"], `${JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: {} })}\n${JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "cloud_doctor", arguments: {} } })}\n`);
  expect(mcp.code).toBe(0);
  const answers = mcp.out.trim().split("\n").map((l) => JSON.parse(l) as { id: number; result: any });
  expect(answers.find((a) => a.id === 1)?.result.serverInfo.name).toBe("cmux-cloud-v2");
  expect(answers.find((a) => a.id === 2)?.result.structuredContent).toMatchObject({ ok: true });
}, 60_000);

test("doctor says when the plan's machines are all taken, where the backend names the cap", async () => {
  const { machineRoom } = await import("../apps/cmux-bridge/src/cli-cloud");
  const plan = { cloud: true, enforced: true, upgrade: null };
  expect(machineRoom(plan)).toEqual({});
  expect(machineRoom({ ...plan, machines: null })).toEqual({});
  expect(machineRoom({ ...plan, machines: { max: 20, held: 3 } })).toEqual({ machines: { held: 3, max: 20 }, at_machine_limit: false });
  expect(machineRoom({ ...plan, machines: { max: 20, held: 20 } })).toEqual({ machines: { held: 20, max: 20 }, at_machine_limit: true });
});

test("a start's own steps that failed are its notes: the newest word of each, never an agent's tool call", () => {
  const th = "th_abc";
  const ev = (id: string, status: string, detail?: string, title = "Environment e1") => ({ ev: { t: "tool", id, title, status, ...(detail ? { detail } : {}) } });
  expect(
    startNotes(th, [
      ev(`env-${th}`, "running"),
      ev(`env-${th}`, "failed", "the vault would not grant this machine the environment's secrets, so the chat started without them: API_KEY."),
      ev(`repo-${th}`, "running", undefined, "Clone acme/app"),
      ev(`repo-${th}`, "completed", undefined, "Clone acme/app"),
      // The agent's own tool call that failed is no note of the start.
      ev("toolu_01", "failed", "exit 1", "Bash"),
      { ev: { t: "text" } },
    ]),
  ).toEqual([{ title: "Environment e1", detail: "the vault would not grant this machine the environment's secrets, so the chat started without them: API_KEY." }]);
  // A step that failed and then went through says nothing.
  expect(startNotes(th, [ev(`env-${th}`, "failed", "x"), ev(`env-${th}`, "completed")])).toEqual([]);
});
