#!/usr/bin/env bun
// End-to-end smoke of cloud-ts: a real control plane (local driver, a random port, a temp data
// folder) driven ONLY the way a person or an agent drives it: the compiled `cloud-ts` binary as
// a subprocess, and the MCP server as a real MCP client (stdio and HTTP). The only other
// processes are fixtures a real deployment has outside itself: a fake GitHub (API + git over
// HTTP), a fake model upstream, and a local harness session to move.
//
//   env -u BUN_OPTIONS bun run e2e                 everything
//   env -u BUN_OPTIONS bun run e2e -- --only chat  steps whose name contains "chat" (setup always runs)
//   env -u BUN_OPTIONS bun run e2e -- --claude     also one chat on the real claude harness (uses this computer's Claude login)
//   env -u BUN_OPTIONS bun run e2e -- --keep       leave the temp folder for a look
//   env -u BUN_OPTIONS bun run e2e -- --driver real   the same product on real VMs (see REAL below; server/e2e/ has the launcher)
//
// To add a step: `step("name", async () => { ... })` below. A step throws to fail; `skip("why")`
// marks it skipped. Steps share what earlier ones made through `S` and say what they need
// with `need(...)`, so one failure reads as its own line, not as a cascade of crashes.

import { createVerify, generateKeyPairSync } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { newId } from "@cloud-ts/protocol";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { AcpHost } from "../apps/machine/src/agents/acp.ts";

const ROOT = resolve(import.meta.dir, "..");
const argv = process.argv.slice(2);
const flag = (n: string) => argv.includes(`--${n}`);
const only = argv.includes("--only") ? argv[argv.indexOf("--only") + 1]! : null;
const TMP = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-smoke-")));
const BIN = join(TMP, "bin", "cloud-ts");
const OPERATOR = `op-${newId("t")}`;
const PLATFORM_KEY = "sk-platform-anthropic-SMOKE-SECRET";
const FAKE_ACP = `bun ${join(ROOT, "test", "fake-acp-session.ts")}`;
const FAKE_RICH_ACP = `bun ${join(ROOT, "test", "fake-acp.ts")}`;
// AcpHost reads its adapter command from this process's env: the local harness session the Move
// step makes must be the fake, never the real Claude Code.
process.env.CLOUD_TS_CLAUDE_ACP = FAKE_ACP;
const PERSON_TOKEN = "ghp_smoke_person_login";
// Real machines (`--driver real`, or CLOUD_TS_SMOKE_DRIVER=real): the control planes run here with
// the provider driver the environment names (CLOUD_TS_DRIVER and its settings pass through), and
// the VMs dial them through public origins: CLOUD_TS_SMOKE_PUBLIC="PORT=https://origin,PORT=https://origin"
// (two local ports: the main plane's, and one for the other planes, one at a time). Steps that
// need a fixture only this computer has (the repo's fake harnesses, the fake GitHub) are skipped;
// the model route and the claude chat use the real upstream with the platform credential in
// CLOUD_TS_ANTHROPIC_AUTH_TOKEN or CLOUD_TS_ANTHROPIC_API_KEY, which stays in the control planes.
// Machines are deleted as the steps finish; CLOUD_TS_SMOKE_SWEEP (a command, given a slug prefix)
// deletes whatever a stopped plane left at the provider.
const REAL = (argv.includes("--driver") ? argv[argv.indexOf("--driver") + 1] : process.env.CLOUD_TS_SMOKE_DRIVER) === "real";
const PUBLIC = (process.env.CLOUD_TS_SMOKE_PUBLIC ?? "")
  .split(",")
  .filter(Boolean)
  .map((p) => ({ port: Number(p.slice(0, p.indexOf("="))), origin: p.slice(p.indexOf("=") + 1).replace(/\/+$/, "") }));
const SLUG_PREFIX = process.env.CLOUD_TS_SMOKE_SLUG_PREFIX ?? `smoke-${newId("r").slice(2, 8)}-`;
const MODEL_CREDENTIAL = process.env.CLOUD_TS_ANTHROPIC_AUTH_TOKEN || process.env.CLOUD_TS_ANTHROPIC_API_KEY || "";
/** Public repositories a real VM can clone (a file:// URL of this computer means nothing there). */
const PUBLIC_REPOS = (process.env.CLOUD_TS_SMOKE_REPOS ?? "https://github.com/octocat/Hello-World.git,https://github.com/octocat/Spoon-Knife.git").split(",");
if (REAL && PUBLIC.length < 2) throw new Error("--driver real needs CLOUD_TS_SMOKE_PUBLIC=PORT=https://origin,PORT=https://origin (see server/e2e/)");
const CLAUDE_MODEL = "claude-haiku-5-5";
const STEP_MS = REAL ? 420_000 : 180_000;
const PW = { alice: "correct horse battery", bob: "staple battery horse" };

// ---------- small helpers ----------

class Skip extends Error {}
const skip = (why: string): never => {
  throw new Skip(why);
};
function assert(cond: unknown, msg: string): asserts cond {
  if (!cond) throw new Error(msg);
}
const eq = (got: unknown, want: unknown, what: string) => assert(JSON.stringify(got) === JSON.stringify(want), `${what}: expected ${JSON.stringify(want)}, got ${JSON.stringify(got)}`);
const has = (text: string, part: string | RegExp, what: string) =>
  assert(typeof part === "string" ? text.includes(part) : part.test(text), `${what}: expected ${part} in ${JSON.stringify(text.slice(0, 400))}`);
function need<T>(v: T | undefined | null, what: string): T {
  if (v === undefined || v === null) throw new Error(`needs ${what} from an earlier step`);
  return v;
}
async function until<T>(f: () => T | undefined | null | false | Promise<T | undefined | null | false>, what: string, ms = 30_000): Promise<T> {
  for (const end = Date.now() + ms; ; await Bun.sleep(50)) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
  }
}
async function freePort(): Promise<number> {
  const s = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("") });
  const port = s.port!;
  await s.stop(true);
  return port;
}
function git(cwd: string, ...args: string[]): string {
  const r = Bun.spawnSync(["git", "-c", "user.name=smoke", "-c", "user.email=smoke@example.invalid", ...args], { cwd, env: { ...process.env, GIT_CONFIG_GLOBAL: "/dev/null", GIT_TERMINAL_PROMPT: "0" } });
  if (r.exitCode !== 0) throw new Error(`git ${args.join(" ")}: ${r.stderr.toString()}`);
  return r.stdout.toString().trim();
}
function makeRepo(dir: string, files: Record<string, string>): string {
  mkdirSync(dir, { recursive: true });
  git(dir, "init", "-q", "-b", "main");
  git(dir, "config", "uploadpack.allowFilter", "true");
  git(dir, "config", "uploadpack.allowAnySHA1InWant", "true");
  for (const [f, c] of Object.entries(files)) writeFileSync(join(dir, f), c);
  git(dir, "add", "-A");
  git(dir, "commit", "-q", "-m", "first");
  return dir;
}

// ---------- processes (all killed at the end) ----------

const procs = new Set<Bun.Subprocess>();
const stops: (() => unknown)[] = [];
function spawn(cmd: string[], o: { env?: Record<string, string | undefined>; cwd?: string; stdin?: "pipe" | "ignore" } = {}) {
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries({ ...process.env, BUN_OPTIONS: "", ...o.env })) if (v !== undefined) env[k] = v;
  const p = Bun.spawn(cmd, { cwd: o.cwd ?? ROOT, env, stdin: o.stdin ?? "ignore", stdout: "pipe", stderr: "pipe" });
  procs.add(p);
  void p.exited.then(() => procs.delete(p));
  return p;
}
/** Collects a stream as text while it is read; `seen(re)` waits for a match. */
function tail(stream: ReadableStream<Uint8Array>) {
  const t = { text: "" };
  void (async () => {
    const dec = new TextDecoder();
    const r = stream.getReader();
    for (;;) {
      const { value, done } = await r.read();
      if (done) break;
      t.text += dec.decode(value, { stream: true });
    }
  })();
  return Object.assign(t, { seen: (re: RegExp, what: string, ms = 30_000) => until(() => re.exec(t.text), what, ms) });
}

type Plane = { url: string; port: number; stop(): Promise<void> };
/** A control plane as its own process: `bun server/control/src/main.ts`. */
async function startPlane(name: string, env: Record<string, string>): Promise<Plane> {
  // Real VMs reach a plane only through a public origin: the main plane has one, the others share the second.
  const slot = REAL ? (name === "main" ? 0 : 1) : -1;
  const port = REAL ? PUBLIC[slot]!.port : await freePort();
  const url = `http://127.0.0.1:${port}`;
  const slugs = `${SLUG_PREFIX}${slot}-`;
  const real: Record<string, string> = REAL
    ? {
        CLOUD_TS_PUBLIC_WS: `${PUBLIC[slot]!.origin.replace(/^http/, "ws")}/v1/machine`,
        CLOUD_TS_VM_SLUG_PREFIX: slugs,
        CLOUD_TS_VM_TTL: process.env.CLOUD_TS_VM_TTL ?? "3600",
        CLOUD_TS_API_TOKEN: OPERATOR, // the plane is on a public address: never open to "anyone on this computer"
      }
    : {};
  const p = spawn(["bun", "server/control/src/main.ts"], {
    env: {
      PORT: String(port),
      NODE_ENV: "production",
      CLOUD_TS_DATA: join(TMP, name),
      CLOUD_TS_WARM: "",
      CLOUD_TS_IDLE_PAUSE_MS: "0",
      CLOUD_TS_PUBLIC_URL: url,
      CLOUD_TS_API_TOKEN: undefined,
      CLOUD_TS_TOKEN: undefined,
      CLOUD_TS_CLAUDE_ACP: undefined,
      ...real,
      ...env,
    },
  });
  const out = tail(p.stdout);
  const errs = tail(p.stderr);
  // Real mode: each plane's output is kept for a look after the run (CLOUD_TS_SMOKE_LOGS names the folder).
  const logs = process.env.CLOUD_TS_SMOKE_LOGS;
  if (logs) void p.exited.then(() => Bun.sleep(200)).then(() => {
    mkdirSync(logs, { recursive: true });
    writeFileSync(join(logs, `plane-${name}-${Date.now()}.log`), `${out.text}\n--- stderr ---\n${errs.text}`);
  });
  await Promise.race([out.seen(/control plane on http/, `${name} to start`), p.exited.then(() => Promise.reject(new Error(`${name} exited: ${errs.text.slice(-400)}`)))]);
  return {
    url,
    port,
    async stop() {
      p.kill("SIGTERM");
      await Promise.race([p.exited, Bun.sleep(5000)]);
      p.kill("SIGKILL");
      if (REAL) await sweep(slugs);
    },
  };
}

/** Real VMs a stopped plane left at the provider (pool spares, paused spares): deleted by the launcher's command. */
async function sweep(slugs: string) {
  const cmd = process.env.CLOUD_TS_SMOKE_SWEEP;
  if (!cmd) return;
  const p = Bun.spawn([...cmd.split(" "), slugs], { cwd: ROOT, env: { ...process.env, BUN_OPTIONS: "" }, stdout: "pipe", stderr: "pipe" });
  const [out, errs, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  console.log(`      sweep ${slugs}: ${code === 0 ? out.trim() : `failed: ${errs.trim().slice(-300)}`}`);
}

/** Real mode, after each step: delete the machines the step made, so only a few VMs exist at once. */
async function reap() {
  if (!S.main || !S.alice) return;
  const keep = new Set([S.dev?.machine_id, S.thread?.machine_id]);
  const all = ((await j(["machine", "ls"]).catch(() => ({ machines: [] }))).machines ?? []) as { machine_id: string }[];
  for (const m of all) if (!keep.has(m.machine_id)) await cli(["machine", "rm", m.machine_id, "--yes"], { ok: false });
}

type Ran = { code: number; stdout: string; stderr: string; json: <T = Record<string, any>>() => T };
type CliOpts = { who?: string; stdin?: string; url?: string; token?: string; env?: Record<string, string>; ok?: boolean; cmd?: string[] };
const cfgDir = (who: string) => join(TMP, "config", who);
/** The compiled CLI, as a subprocess. `who` picks the config folder (one per person and computer). */
async function cli(args: string[], o: CliOpts = {}): Promise<Ran> {
  const p = Bun.spawn([...(o.cmd ?? [BIN]), ...args], {
    cwd: TMP,
    env: {
      ...process.env,
      BUN_OPTIONS: "",
      CLOUD_TS_URL: o.url ?? S.main?.url ?? "http://127.0.0.1:9",
      CLOUD_TS_CONFIG_DIR: cfgDir(o.who ?? "alice"),
      CLOUD_TS_TOKEN: o.token ?? "",
      CLOUD_TS_API_TOKEN: "",
      CLOUD_TS_LOGIN_POLL_MS: "100",
      ...o.env,
    },
    stdin: o.stdin === undefined ? "ignore" : new Response(o.stdin).body!,
    stdout: "pipe",
    stderr: "pipe",
  });
  procs.add(p);
  const [stdout, stderr, code] = await Promise.all([new Response(p.stdout).text(), new Response(p.stderr).text(), p.exited]);
  procs.delete(p);
  if (o.ok !== false && code !== 0) throw new Error(`cloud-ts ${args.join(" ")} exited ${code}: ${stderr.trim() || stdout.trim()}`);
  return {
    code,
    stdout,
    stderr,
    json: () => {
      try {
        return JSON.parse(stdout);
      } catch {
        throw new Error(`cloud-ts ${args.join(" ")} printed no JSON: ${JSON.stringify(stdout.slice(0, 300))} ${stderr.trim()}`);
      }
    },
  };
}
/** `cloud-ts … --json`, parsed. */
const j = async <T = Record<string, any>>(args: string[], o: CliOpts = {}) => (await cli([...args, "--json"], o)).json<T>();

// ---------- fixtures: a fake GitHub (API and git over HTTP) and a fake model upstream ----------

function fakeGithub(bareRoot: string) {
  const keys = generateKeyPairSync("rsa", { modulusLength: 2048 });
  const minted = new Map<string, string[] | null>();
  const seen = { appJwt: 0, person: 0, minted: [] as (string[] | null)[], gitDenied: 0, gitServed: 0, gitTokens: new Set<string>() };
  const appAuth = (h: Headers) => {
    const [head, payload, sig] = (h.get("authorization") ?? "").replace("Bearer ", "").split(".");
    if (!head || !payload || !sig) return false;
    const ok = createVerify("RSA-SHA256").update(`${head}.${payload}`).verify(keys.publicKey, Buffer.from(sig, "base64url"));
    if (ok) seen.appJwt++;
    return ok && (JSON.parse(Buffer.from(payload, "base64url").toString()) as { iss: string }).iss === "4242";
  };
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      const url = new URL(req.url);
      const bearer = (req.headers.get("authorization") ?? "").replace(/^(Bearer|token) /i, "");
      let m: RegExpExecArray | null;
      if (url.pathname.startsWith("/api/")) {
        const path = url.pathname.slice(4);
        if (path === "/app") return appAuth(req.headers) ? Response.json({ slug: "cloud-ts-smoke" }) : Response.json({}, { status: 401 });
        if (path === "/app/installations/101")
          return appAuth(req.headers) ? Response.json({ id: 101, account: { login: "acme", type: "Organization" }, repository_selection: "all", suspended_at: null }) : Response.json({}, { status: 401 });
        if (path === "/app/installations/101/access_tokens" && req.method === "POST") {
          if (!appAuth(req.headers)) return Response.json({}, { status: 401 });
          const repos = ((await req.json().catch(() => ({}))) as { repositories?: string[] }).repositories ?? null;
          if (repos?.some((r) => r !== "app")) return Response.json({ message: "not accessible" }, { status: 422 });
          const token = `ghs_smoke_${minted.size + 1}_${newId("x")}`;
          minted.set(token, repos);
          seen.minted.push(repos);
          return Response.json({ token, expires_at: new Date(Date.now() + 3600_000).toISOString() }, { status: 201 });
        }
        if (path === "/installation/repositories")
          return minted.has(bearer)
            ? Response.json({ total_count: 1, repositories: [{ name: "app", full_name: "acme/app", private: true, default_branch: "main", owner: { login: "acme" }, permissions: { push: true } }] })
            : Response.json({}, { status: 401 });
        // A person's own login (what `gh auth token` gives on their computer).
        if (path === "/user") return bearer === PERSON_TOKEN ? (seen.person++, Response.json({ login: "octocat" })) : Response.json({ message: "Bad credentials" }, { status: 401 });
        if (path === "/repos/acme/app") return bearer === PERSON_TOKEN ? Response.json({ full_name: "acme/app", permissions: { pull: true, push: true } }) : Response.json({}, { status: 401 });
        return Response.json({ message: `fake GitHub has no ${path}` }, { status: 404 });
      }
      // git over (dumb) HTTP: only with a token this fake minted for the repo.
      if ((m = /^\/([\w.-]+)\/([\w.-]+?)\.git\/(.+)$/.exec(url.pathname))) {
        const basic = /^Basic (.+)$/.exec(req.headers.get("authorization") ?? "");
        const pass = basic ? Buffer.from(basic[1]!, "base64").toString().split(":").slice(1).join(":") : "";
        const repos = minted.get(pass);
        if (pass !== PERSON_TOKEN && (!minted.has(pass) || (repos && !repos.includes(m[2]!)))) {
          seen.gitDenied++;
          return new Response("auth required", { status: 401, headers: { "www-authenticate": 'Basic realm="fake github"' } });
        }
        seen.gitTokens.add(pass);
        const file = join(bareRoot, m[1]!, `${m[2]}.git`, m[3]!);
        if (!file.startsWith(bareRoot) || !existsSync(file)) return new Response("not found", { status: 404 });
        seen.gitServed++;
        return new Response(Bun.file(file));
      }
      return new Response("not found", { status: 404 });
    },
  });
  const origin = `http://127.0.0.1:${server.port}`;
  return { origin, api: `${origin}/api`, pem: keys.privateKey.export({ type: "pkcs1", format: "pem" }) as string, seen, stop: () => server.stop(true) };
}

function fakeModel() {
  const seen: { path: string; key: string | null; auth: string | null }[] = [];
  const sse = [
    { type: "message_start", message: { id: "msg_1", model: "claude-smoke-1", usage: { input_tokens: 25, cache_read_input_tokens: 0, cache_creation_input_tokens: 0, output_tokens: 1 } } },
    { type: "content_block_delta", index: 0, delta: { type: "text_delta", text: "hello from the fake model" } },
    { type: "message_delta", delta: { stop_reason: "end_turn" }, usage: { output_tokens: 42 } },
    { type: "message_stop" },
  ]
    .map((e) => `event: ${e.type}\ndata: ${JSON.stringify(e)}\n\n`)
    .join("");
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(req) {
      const url = new URL(req.url);
      if (req.method === "HEAD") return new Response(null, { status: 404 });
      await req.text();
      seen.push({ path: url.pathname, key: req.headers.get("x-api-key"), auth: req.headers.get("authorization") });
      return url.pathname === "/v1/messages" ? new Response(sse, { headers: { "content-type": "text/event-stream" } }) : new Response("no such fake route", { status: 404 });
    },
  });
  return { url: `http://127.0.0.1:${server.port}`, seen, stop: () => server.stop(true) };
}

// ---------- MCP clients ----------

type Rpc = { id?: number; result?: Record<string, any>; error?: { code: number; message: string } };
type ToolAnswer = { structuredContent: Record<string, any>; isError?: boolean; content: { type: string; text: string }[] };
const INIT = { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "cloud-ts-smoke", version: "0" } };

/** An MCP client on a server's stdio (newline-delimited JSON-RPC). */
function mcpStdio(cmd: string[], env: Record<string, string>, cwd = TMP) {
  const p = spawn(cmd, { env, cwd, stdin: "pipe" });
  const waiting = new Map<number, (m: Rpc) => void>();
  let buf = "";
  let id = 0;
  void (async () => {
    const dec = new TextDecoder();
    for await (const chunk of p.stdout as unknown as AsyncIterable<Uint8Array>) {
      buf += dec.decode(chunk, { stream: true });
      for (let nl: number; (nl = buf.indexOf("\n")) >= 0; buf = buf.slice(nl + 1)) {
        const line = buf.slice(0, nl).trim();
        if (!line) continue;
        const m = JSON.parse(line) as Rpc;
        if (m.id !== undefined) waiting.get(m.id)?.(m);
      }
    }
  })();
  const send = (o: object) => {
    (p.stdin as import("bun").FileSink).write(`${JSON.stringify(o)}\n`);
    (p.stdin as import("bun").FileSink).flush();
  };
  const request = (method: string, params?: object) =>
    new Promise<Rpc>((res, rej) => {
      const n = ++id;
      const t = setTimeout(() => rej(new Error(`MCP ${method}: no answer in 60 s`)), 60_000);
      waiting.set(n, (m) => (clearTimeout(t), res(m)));
      send({ jsonrpc: "2.0", id: n, method, params });
    });
  return {
    request,
    notify: (method: string) => send({ jsonrpc: "2.0", method }),
    tool: async (name: string, args: object = {}) => (await request("tools/call", { name, arguments: args })).result as ToolAnswer,
    async close() {
      (p.stdin as import("bun").FileSink).end();
      return Promise.race([p.exited, Bun.sleep(3000).then(() => (p.kill(), -1))]);
    },
  };
}

/** An MCP client on the control plane's Streamable HTTP endpoint. */
function mcpHttp(url: string, token: string) {
  let id = 0;
  const post = (body: object) =>
    fetch(`${url}/mcp`, { method: "POST", headers: { "content-type": "application/json", accept: "application/json, text/event-stream", authorization: `Bearer ${token}` }, body: JSON.stringify(body) });
  const request = async (method: string, params?: object) => (await (await post({ jsonrpc: "2.0", id: ++id, method, params })).json()) as Rpc;
  return { post, request, tool: async (name: string, args: object = {}) => (await request("tools/call", { name, arguments: args })).result as ToolAnswer };
}

// ---------- shared state and the step list ----------

const S: {
  main?: Plane;
  gh?: ReturnType<typeof fakeGithub>;
  model?: ReturnType<typeof fakeModel>;
  alice?: { user_id: string; team_id: string; token: string };
  bob?: { user_id: string };
  team?: { team_id: string };
  dev?: { machine_id: string; name: string };
  snap?: string;
  thread?: { thread_id: string; machine_id: string };
  repoUrl?: string;
  env?: { name: string };
} = {};

type Step = { name: string; fn: () => Promise<void>; always?: boolean; ms?: number };
const steps: Step[] = [];
const step = (name: string, fn: () => Promise<void>, always = false, ms?: number) => void steps.push({ name, fn, always, ms });
const savedToken = (who: string, url: string) => (JSON.parse(readFileSync(join(cfgDir(who), "config.json"), "utf8")) as { servers: Record<string, { token: string }> }).servers[url]!.token;
const LONG = Array.from({ length: 1500 }, (_, i) => `w${i}`).join(" ");

// ----- setup -----

step(
  "setup: compile the CLI to one binary; it runs",
  async () => {
    const b = Bun.spawnSync(["bun", "build", "--compile", "apps/cli/src/main.ts", "--outfile", BIN], { cwd: ROOT, env: { ...process.env, BUN_OPTIONS: "" } });
    assert(b.exitCode === 0, `bun build --compile failed: ${b.stderr.toString().slice(-400)}`);
    has((await cli(["--version"])).stdout, /^cloud-ts \d+\.\d+\.\d+/, "--version");
    has((await cli(["--help"])).stdout, "start-chat", "--help");
  },
  true,
);

step(
  REAL ? "setup: control plane with the real VM driver, reachable from its VMs; model route on" : "setup: control plane on a random port, temp data, local driver; fake GitHub and model upstream",
  async () => {
    if (REAL) {
      S.main = await startPlane("main", {
        CLOUD_TS_POOL: "sm:1",
        CLOUD_TS_LIFECYCLE_SWEEP_MS: "200",
        CLOUD_TS_MACHINE_ENV: JSON.stringify({ ECHO_TOKEN_MS: "10" }), // a long prompt is a turn long enough to interrupt
        CLOUD_TS_MODEL_ROUTE: "on",
      });
      stops.push(() => S.main!.stop());
      // A private address (a private link to the VMs' network) is reachable from the VMs only, not from here.
      if (!/^https?:\/\/10\./.test(PUBLIC[0]!.origin))
        await until(() => fetch(`${PUBLIC[0]!.origin}/v1/health`).then((r) => r.ok, () => false), "the plane's public origin to answer", 60_000);
      return;
    }
    const bare = join(TMP, "github");
    const src = makeRepo(join(TMP, "github-src", "app"), { "README.md": "# acme/app from the fake GitHub\n" });
    mkdirSync(join(bare, "acme"), { recursive: true });
    git(TMP, "clone", "-q", "--bare", src, join(bare, "acme", "app.git"));
    git(join(bare, "acme", "app.git"), "repack", "-adq");
    git(join(bare, "acme", "app.git"), "update-server-info");
    S.gh = fakeGithub(bare);
    S.model = fakeModel();
    stops.push(S.gh.stop, S.model.stop);
    S.main = await startPlane("main", {
      CLOUD_TS_API_TOKEN: OPERATOR,
      CLOUD_TS_POOL: "sm:1",
      CLOUD_TS_LIFECYCLE_SWEEP_MS: "200",
      ECHO_TOKEN_MS: "10", // a long prompt is a turn long enough to interrupt
      CLOUD_TS_CLAUDE_ACP: FAKE_ACP, // the "claude" harness here is the repo's fake ACP agent
      CLOUD_TS_PI_ACP: FAKE_RICH_ACP, // and "pi" is the fake with pickers, questions and steering
      FAKE_ACP_FLAGS: "steer",
      FAKE_ACP_STATE: join(TMP, "fake-acp"),
      CLOUD_TS_GITHUB_APP_ID: "4242",
      CLOUD_TS_GITHUB_APP_PRIVATE_KEY: S.gh.pem.replace(/\n/g, "\\n"),
      CLOUD_TS_GITHUB_API_URL: S.gh.api,
      CLOUD_TS_GITHUB_WEB_URL: S.gh.origin,
      CLOUD_TS_REPO_URL_TEMPLATE: `${S.gh.origin}/{owner}/{name}.git`,
      CLOUD_TS_ANTHROPIC_API_KEY: PLATFORM_KEY,
      CLOUD_TS_ANTHROPIC_UPSTREAM: S.model.url,
    });
    stops.push(() => S.main!.stop());
    const health = await fetch(`${S.main.url}/v1/health`);
    assert(health.ok, `health answered ${health.status}`);
  },
  true,
);

// ----- accounts -----

step(
  "sign up; whoami says who; no credential exits 4",
  async () => {
    const out = await cli(["whoami", "--json"], { who: "nobody", ok: false });
    assert(out.code === 4 || out.json().signed_in === false, `whoami without a login: exit ${out.code} ${out.stdout}`);
    eq((await cli(["machine", "ls"], { who: "nobody", ok: false })).code, 4, "machine ls without a login exits");
    const a = await j(["signup", "--email", "alice@example.com", "--name", "Alice", "--password-stdin"], { stdin: `${PW.alice}\n` });
    eq([a.signed_in, a.email, a.method, a.role], [true, "alice@example.com", "signup", "admin"], "signup");
    const who = await j(["whoami"]);
    eq([who.user_id, who.email, who.via, who.token], [a.user_id, "alice@example.com", "token", "saved"], "whoami");
    S.alice = { user_id: a.user_id, team_id: who.team_id, token: savedToken("alice", S.main!.url) };
    eq((await cli(["login", "--email", "alice@example.com", "--password-stdin"], { who: "wrong", stdin: "not the password\n", ok: false })).code, 4, "wrong password exits");
  },
  true,
);

step("device-code login: one terminal shows a code, another approves it", async () => {
  const p = spawn([BIN, "login", "--device", "--no-browser", "--json"], {
    cwd: TMP,
    env: { CLOUD_TS_URL: S.main!.url, CLOUD_TS_CONFIG_DIR: cfgDir("alice-laptop"), CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "", CLOUD_TS_LOGIN_POLL_MS: "100" },
  });
  const out = tail(p.stdout);
  const shown = await tail(p.stderr).seen(/the code ([A-Z]{4}-[A-Z]{4})/, "the device code");
  const ok = await j(["login", "--approve", shown[1]!, "--email", "alice@example.com", "--password-stdin"], { stdin: `${PW.alice}\n` });
  eq(ok.approved, true, "approve");
  eq(await p.exited, 0, "the waiting login exits");
  const got = JSON.parse(out.text) as { method: string; user_id: string };
  eq([got.method, got.user_id], ["device", S.alice!.user_id], "device login");
  eq((await j(["whoami"], { who: "alice-laptop" })).user_id, S.alice!.user_id, "whoami on the second computer");
});

step("API token: create, use, revoke", async () => {
  eq((await cli(["token", "create", "ci", "--json"], { ok: false })).code, 4, "a token cannot mint a token");
  const tok = await j(["token", "create", "ci", "--email", "alice@example.com", "--password-stdin"], { stdin: `${PW.alice}\n` });
  has(tok.token, /^cmux_pat_/, "the token");
  eq((await j(["whoami"], { who: "ci", token: tok.token })).user_id, S.alice!.user_id, "whoami with the token");
  assert(((await j(["token", "ls"])).tokens as { name: string }[]).some((t) => t.name === "ci"), "token ls lists it");
  eq((await j(["token", "revoke", "ci"])).revoked, true, "revoke");
  eq((await cli(["whoami", "--json"], { who: "ci", token: tok.token, ok: false })).code, 4, "the revoked token exits");
});

step("team: a second user is denied, then added, then sees the team's machine", async () => {
  const team = await j(["team", "create", "Crew", "--email", "alice@example.com", "--password-stdin"], { stdin: `${PW.alice}\n` });
  eq([team.name, team.role], ["Crew", "admin"], "team create");
  S.team = { team_id: team.team_id };
  // Alice's second computer works in the team.
  eq((await j(["login", "--email", "alice@example.com", "--password-stdin", "--team", "Crew"], { who: "alice-crew", stdin: `${PW.alice}\n` })).team_id, team.team_id, "login --team");
  const m = await j(["machine", "new", "--name", "shared"], { who: "alice-crew" });
  const bob = await j(["signup", "--email", "bob@example.com", "--password-stdin"], { who: "bob", stdin: `${PW.bob}\n` });
  S.bob = { user_id: bob.user_id };
  eq((await cli(["machine", "status", m.machine_id, "--json"], { who: "bob", ok: false })).code, 5, "bob sees no such machine");
  eq((await cli(["team", "members", team.team_id, "--json"], { who: "bob", ok: false })).code, 5, "bob sees no such team");
  eq((await cli(["login", "--email", "bob@example.com", "--password-stdin", "--team", team.team_id], { who: "bob-crew", stdin: `${PW.bob}\n`, ok: false })).code, 5, "bob cannot sign in to the team");
  eq((await j(["team", "add", "--user", bob.user_id], { who: "alice-crew" })).added, true, "team add");
  eq(((await j(["team", "members"], { who: "alice-crew" })).members as { email: string }[]).map((x) => x.email), ["alice@example.com", "bob@example.com"], "members");
  eq((await j(["login", "--email", "bob@example.com", "--password-stdin", "--team", "Crew"], { who: "bob-crew", stdin: `${PW.bob}\n` })).role, "member", "bob's role");
  eq((await j(["machine", "status", "shared"], { who: "bob-crew" })).machine_id, m.machine_id, "bob sees the team's machine");
  eq((await cli(["team", "add", "--invite", "eve@example.com"], { who: "bob-crew", ok: false })).code, 4, "a member cannot invite");
  await cli(["machine", "rm", "shared", "--yes"], { who: "alice-crew" });
});

// ----- machines -----

step("machine new, ls, status, exec", async () => {
  const m = await j(["machine", "new", "--name", "dev"]);
  has(m.machine_id, /^m_/, "machine id");
  S.dev = { machine_id: m.machine_id, name: "dev" };
  assert(((await j(["machine", "ls"])).machines as { name: string }[]).some((x) => x.name === "dev"), "machine ls lists dev");
  // A machine is ready once its agent has dialled in: at once for a local process, a moment later for a VM.
  await until(async () => (await j(["machine", "status", "dev"])).state === "ready", "the machine to be ready", 60_000);
  const r = await cli(["machine", "exec", "dev", "--", "echo $((6*7)); echo oops >&2; exit 3"], { ok: false });
  eq([r.code, r.stdout, r.stderr], [3, "42\n", "oops\n"], "exec passes output and exit code");
  eq((await cli(["machine", "status", "no-such", "--json"], { ok: false })).code, 5, "an unknown machine exits");
});

step("machine shell: a PTY over binary frames, piped input, its exit code", async () => {
  const m = need(S.dev, "the dev machine");
  const r = await cli(["machine", "shell", m.name], { stdin: "echo marker-$((40+2))\nexit 7\n", ok: false });
  has(r.stdout, "marker-42", "the shell's output");
  eq(r.code, 7, "the shell's exit code");
  const terms = (await j(["machine", "term", "ls", "--machine", m.name])).terminals as { exited: boolean }[];
  assert(Array.isArray(terms), "term ls answers a list");
});

step("machine files: put, ls, cat, mv, get, rm", async () => {
  const m = need(S.dev, "the dev machine");
  const at = ["--machine", m.name];
  eq((await j(["machine", "files", "put", "notes/a.txt", ...at], { stdin: "hello file\n" })).size, 11, "put");
  const big = join(TMP, "big.bin");
  writeFileSync(big, Buffer.alloc(3 * 1024 * 1024, 7));
  eq((await j(["machine", "files", "put", big, "notes/big.bin", ...at])).size, 3 * 1024 * 1024, "put a 3 MiB file");
  eq(((await j(["machine", "files", "ls", "notes", ...at])).entries as { name: string }[]).map((e) => e.name).sort(), ["a.txt", "big.bin"], "ls");
  eq((await cli(["machine", "files", "cat", "notes/a.txt", ...at])).stdout, "hello file\n", "cat");
  await j(["machine", "files", "mv", "notes/a.txt", "notes/b.txt", ...at]);
  const back = join(TMP, "big.back");
  eq((await j(["machine", "files", "get", "notes/big.bin", back, ...at])).size, 3 * 1024 * 1024, "get");
  assert(Buffer.compare(readFileSync(back), readFileSync(big)) === 0, "the downloaded file differs from the uploaded one");
  eq((await cli(["machine", "exec", m.name, "--", "cat notes/b.txt"])).stdout, "hello file\n", "the file is really on the machine");
  await j(["machine", "files", "rm", "notes", "--recursive", ...at]);
  eq((await cli(["machine", "files", "stat", "notes/b.txt", "--json", ...at], { ok: false })).code, 5, "a deleted file exits");
});

step("machine ssh: through the CLI's own proxy, and through apps/tunnel", async () => {
  const m = need(S.dev, "the dev machine");
  if (!REAL && !Bun.which("sshd") && !existsSync("/usr/sbin/sshd")) skip("no sshd on this computer");
  const s = await j(["machine", "ssh", m.name, "--print"]);
  eq(s.command, `ssh -F ${s.config} ${s.host}`, "the printed command");
  assert(!readFileSync(s.config, "utf8").includes(S.alice!.token), "the ssh config holds the API token");
  const ssh = Bun.spawnSync(["ssh", "-F", s.config, "-o", "BatchMode=yes", s.host, "echo ssh-$((40+2)); pwd"], { env: { ...process.env, CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "" } });
  has(ssh.stdout.toString(), "ssh-42", `ssh through the CLI proxy (exit ${ssh.exitCode}: ${ssh.stderr.toString().trim()})`);
  // scp over the same config.
  const local = join(TMP, "scp.txt");
  writeFileSync(local, "copied by scp\n");
  const scp = Bun.spawnSync(["scp", "-F", s.config, "-o", "BatchMode=yes", local, "m:scp.txt"], { env: { ...process.env, CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "" } });
  eq(scp.exitCode, 0, `scp (${scp.stderr.toString().trim()})`);
  eq((await cli(["machine", "files", "cat", "scp.txt", "--machine", m.name])).stdout, "copied by scp\n", "the scp'd file");
  // The standalone tunnel app.
  const t = spawn(["bun", "apps/tunnel/src/main.ts", "ssh", m.machine_id, "-o", "BatchMode=yes", "echo tunnel-$((40+2))"], {
    env: { CLOUD_TS_URL: S.main!.url, CLOUD_TS_API_TOKEN: S.alice!.token, CLOUD_TS_SSH_DIR: join(TMP, "tunnel-ssh") },
  });
  const [out, errs, code] = await Promise.all([new Response(t.stdout).text(), new Response(t.stderr).text(), t.exited]);
  has(out, "tunnel-42", `ssh through apps/tunnel (exit ${code}: ${errs.trim()})`);
});

step("machine pause, resume, rename, keep, resize", async () => {
  const m = need(S.dev, "the dev machine");
  await cli(["machine", "exec", m.name, "--", "echo v1 > note.txt"]);
  eq((await j(["machine", "pause", m.name])).state, "paused", "pause");
  eq((await j(["machine", "resume", m.name])).state, "ready", "resume");
  eq((await cli(["machine", "exec", m.name, "--", "cat note.txt"])).stdout, "v1\n", "the disk after resume");
  eq((await j(["machine", "rename", m.name, "dev2"])).name, "dev2", "rename");
  m.name = "dev2";
  const kept = await j(["machine", "keep", "dev2", "--for", "1h"]);
  assert(kept.keep === true && kept.keep_until > Date.now() + 3_000_000, `keep --for 1h: ${JSON.stringify(kept)}`);
  eq((await j(["machine", "keep", "dev2", "--off"])).keep, false, "keep --off");
  const bigger = REAL ? "md" : "lg"; // a real resize grows a real VM: one step up is enough
  const r = await j(["machine", "resize", "dev2", "--size", bigger]);
  eq([r.size, r.resized_from], [bigger, "sm"], "resize");
});

step("machine snapshot, fork, restore, rm", async () => {
  const m = need(S.dev, "the dev machine");
  const snap = await j(["machine", "snapshot", m.name, "--name", "before"]);
  has(snap.snapshot_id, REAL ? /\S/ : /^snap_/, "snapshot id");
  await cli(["machine", "exec", m.name, "--", "echo v2 > note.txt"]);
  const fork = await j(["machine", "fork", m.name, "--name", "dev-fork"]);
  eq(fork.forked_from, m.machine_id, "fork");
  eq((await cli(["machine", "exec", "dev-fork", "--", "cat note.txt"])).stdout, "v2\n", "the fork has the disk as it is now");
  const restored = await j(["machine", "restore", m.name, "before"]);
  eq([restored.name, restored.replaced, restored.restored_from], [m.name, m.machine_id, snap.snapshot_id], "restore");
  assert(restored.machine_id !== m.machine_id, "a restore answers a new machine id");
  m.machine_id = restored.machine_id;
  eq((await cli(["machine", "exec", m.name, "--", "cat note.txt"])).stdout, "v1\n", "the restored disk");
  eq((await j(["machine", "rm", "dev-fork", "--yes"])).name, "dev-fork", "rm");
  eq((await cli(["machine", "status", "dev-fork", "--json"], { ok: false })).code, 5, "the deleted machine exits");
  eq((await j(["machine", "snapshot", "rm", "before", "--yes"])).deleted, true, "snapshot rm");
});

step("caps: a team at its machine limit is refused, and the limit lifts", async () => {
  const a = need(S.alice, "alice");
  const before = await j(["limits"]);
  eq((await cli(["limits", "set", "--team", a.team_id, "--max-machines", "0", "--json"], { ok: false })).code, 4, "a team admin cannot set its own caps");
  const set = await j(["limits", "set", "--team", a.team_id, "--max-machines", String(before.machines)], { who: "operator", token: OPERATOR });
  eq(set.max_machines, before.machines, "limits set by the operator");
  try {
    const refused = await cli(["machine", "new", "--name", "over", "--json"], { ok: false });
    assert(refused.code !== 0, "a machine over the cap was created");
    has(refused.stderr, /limit/, "the refusal says why");
    // A chat's machine is made after the request answers, so the refusal is the chat's failed start.
    const chat = await cli(["start-chat", "--agent", "echo", "--no-pool", "-p", "x", "-w", "--json"], { ok: false });
    assert(chat.code === 1 && chat.json().state === "failed", `a chat that needs a new machine over the cap: exit ${chat.code} ${chat.stdout}`);
    has(String(chat.json().error), /limit/, "the chat's failure says why");
  } finally {
    eq((await j(["limits", "set", "--team", a.team_id, "--max-machines", "none"], { who: "operator", token: OPERATOR })).max_machines, null, "the cap lifts");
  }
  const m = await j(["machine", "new", "--name", "under"]);
  await cli(["machine", "rm", m.machine_id, "--yes"]);
});

// ----- chats -----

step("start-chat --wait --timings with the echo agent; send, read, state, ls", async () => {
  const r = await cli(["start-chat", "--agent", "echo", "--prompt", "Reply with exactly: ok", "--wait", "--timings", "--json"]);
  const c = r.json();
  eq([c.reply, c.state], ["ok", "ended"], "the first reply");
  for (const k of ["request", "machine_ready", "session_ready", "prompt_sent", "first_text", "turn_end", "total"]) assert(typeof c.stages[k] === "number", `--timings has no ${k}`);
  assert(["pool", "cold", "warm"].includes(c.path), `path ${c.path}`);
  has(r.stderr, "session_ready", "--timings on stderr");
  S.thread = { thread_id: c.thread_id, machine_id: c.machine_id };
  eq((await cli(["chat", "send", "-w", "hello there"])).stdout, "echo: hello there\n", "send -w prints the reply");
  const state = await j(["chat", "state"]);
  eq([state.thread_id, state.state, state.reply], [c.thread_id, "ended", "echo: hello there"], "state");
  const read = (await cli(["chat", "read", c.thread_id])).stdout;
  has(read, "> Reply with exactly: ok\nok\n", "read");
  has(read, "> hello there\necho: hello there\n", "read");
  assert(((await j(["chat", "ls"])).chats as { thread_id: string }[]).some((x) => x.thread_id === c.thread_id), "chat ls lists it");
});

step("chat interrupt ends a running turn", async () => {
  const started = await j(["start-chat", "--agent", "echo", "--prompt", LONG]);
  await until(async () => (await j(["chat", "state", started.thread_id])).state === "running", "the turn to run");
  eq((await cli(["chat", "state", started.thread_id, "--wait", "300ms", "--json"], { ok: false })).code, 3, "a wait that runs out exits");
  eq((await j(["chat", "interrupt", started.thread_id])).interrupted, true, "interrupt");
  const end = (await cli(["chat", "state", started.thread_id, "--wait", "20s", "--json"], { ok: false })).json();
  assert(end.state !== "running", `still running after interrupt: ${JSON.stringify(end).slice(0, 200)}`);
  assert(!String(end.reply ?? "").includes("w1499"), "the turn ran to its end although interrupted");
});

step("chat permission: the card shows, the answer reaches the agent", async () => {
  const t = need(S.thread, "the echo chat");
  const asked = await cli(["chat", "send", t.thread_id, "-w", "Ask permission: Deploy to production", "--json"], { ok: false });
  eq(asked.code, 2, "a turn waiting on a permission exits");
  const card = asked.json();
  eq([card.state, card.permission?.title], ["permission_waiting", "Deploy to production"], "the card");
  const opts = (card.permission.options as { id: string }[]).map((o) => o.id);
  assert(opts.includes("allow") && opts.includes("deny"), `options ${opts}`);
  await j(["chat", "permission", t.thread_id, card.permission.request_id, "allow"]);
  const done = await j(["chat", "state", t.thread_id, "--wait", "20s"]);
  eq([done.state, done.reply], ["ended", "allowed"], "after allow");
});

step("harnesses: ls with pickers, chat config mid-chat, a question, queue, unqueue, steer", async () => {
  if (REAL) skip("needs the repo's fake harness, which is on this computer and not on a VM");
  const hs = (await j(["harness", "ls", "--probe", "pi"])).harnesses as { id: string; available: boolean; options?: { models?: string[]; modes?: string[] } }[];
  const pi = hs.find((h) => h.id === "pi");
  assert(pi?.available && pi.options?.models?.includes("beta") && pi.options.modes?.includes("plan"), `harness ls: pi is ${JSON.stringify(pi)}`);
  assert(hs.some((h) => h.id === "claude") && hs.some((h) => h.id === "codex"), `harness ls: ${hs.map((h) => h.id)}`);
  has((await cli(["harness", "ls"])).stdout, /pi\s+yes/, "harness ls as text");

  const c = await j(["start-chat", "--agent", "pi", "--model", "beta", "-p", "!config", "-w"]);
  has(String(c.reply), "model=beta", "the chat starts on the model asked for");
  const cfg = await j(["chat", "config", c.thread_id, "--model", "haiku", "--effort", "high", "--mode", "plan"]);
  eq([cfg.model, cfg.effort, cfg.mode], ["haiku", "high", "plan"], "chat config");
  has((await cli(["chat", "send", c.thread_id, "-w", "!config"])).stdout, "model=haiku effort=high mode=plan", "the harness runs with the new settings");
  eq((await cli(["chat", "config", c.thread_id], { ok: false })).code, 2, "chat config with nothing to change exits");

  const asked = await cli(["chat", "send", c.thread_id, "-w", "!ask", "--json"], { ok: false });
  const q = asked.json();
  assert(asked.code === 2, `a turn waiting on a question exits 2, not ${asked.code}: ${asked.stdout.slice(0, 600)}`);
  eq([q.state, q.question?.message], ["question_waiting", "Which database?"], "the question");
  assert((q.question.fields as { key: string }[]).some((f) => f.key === "question_0"), `the question's fields: ${JSON.stringify(q.question.fields)}`);
  await j(["chat", "answer", c.thread_id, q.question.request_id, "--content", '{"question_0":"SQLite"}']);
  const answered = await j(["chat", "state", c.thread_id, "--wait", "20s"]);
  eq(answered.state, "ended", "after the answer");
  has(String(answered.reply), 'ask:accept:{"question_0":"SQLite"}', "the answer reached the agent");

  await j(["chat", "send", c.thread_id, "!slow 240"]); // about 6 s unless steered or stopped
  await until(async () => (await j(["chat", "state", c.thread_id])).state === "running", "the slow turn to run");
  const sent = await j(["chat", "send", c.thread_id, "queued one"]);
  has(String(sent.prompt_id), /^p_/, "send answers the prompt id");
  const waiting = await until(async () => {
    const s = await j(["chat", "state", c.thread_id]);
    return s.queued?.length ? s : null;
  }, "the prompt to show as queued");
  eq([waiting.state, waiting.queued], ["running", [{ prompt_id: sent.prompt_id, text: "queued one" }]], "the queue");
  await j(["chat", "unqueue", c.thread_id, sent.prompt_id]);
  await until(async () => !(await j(["chat", "state", c.thread_id])).queued, "the queue to empty");
  await j(["chat", "send", c.thread_id, "--steer", "go left"]);
  const steered = await until(async () => {
    const s = await j(["chat", "state", c.thread_id]);
    return String(s.partial_reply ?? s.reply ?? "").includes("steered:go left") ? s : null;
  }, "the steered prompt to reach the running turn");
  assert(!String(steered.partial_reply ?? steered.reply).includes("queued one"), "the dropped prompt ran");
  await j(["chat", "interrupt", c.thread_id]);
  const end = (await cli(["chat", "state", c.thread_id, "--wait", "20s", "--json"], { ok: false })).json();
  eq([end.state, end.stop], ["ended", "cancelled"], "the slow turn after interrupt");
});

step(REAL ? "start-chat in a repo (a public git URL), then chat cd to another" : "start-chat in a repo (local file:// git), then chat cd to another", async () => {
  if (REAL) {
    // A VM cannot read this computer's folders: two small public repositories instead.
    const [one, two] = PUBLIC_REPOS as [string, string];
    const name = (u: string) => u.replace(/\.git$/, "").split("/").pop()!;
    const checkout = "git rev-parse --is-inside-work-tree && git remote get-url origin && git rev-list --count HEAD";
    S.repoUrl = one;
    const c = await j(["start-chat", "--agent", "echo", "--repo", one, "-p", "Reply with exactly: in repo", "-w"]);
    eq([c.reply, c.state], ["in repo", "ended"], "the reply");
    has(String(c.cwd), new RegExp(`${name(one)}$`), "the chat's folder");
    const first = (await cli(["machine", "exec", c.machine_id, "--cwd", c.cwd, "--", checkout])).stdout;
    assert(first.startsWith("true\n") && first.includes(name(one)) && Number(first.trim().split("\n").pop()) > 0, `the clone on the machine: ${JSON.stringify(first)}`);
    assert(((await j(["repo", "ls", c.machine_id])).repos as { cwd: string }[]).some((r) => r.cwd === c.cwd), "repo ls lists the checkout");
    const cd = await j(["chat", "cd", c.thread_id, two, "--prompt", "Reply with exactly: moved"]);
    has(String(cd.cwd), new RegExp(`${name(two)}$`), "chat cd");
    eq((await j(["chat", "state", c.thread_id, "--wait", "60s"])).reply, "moved", "the reply after cd");
    const second = (await cli(["machine", "exec", c.machine_id, "--cwd", cd.cwd, "--", checkout])).stdout;
    assert(second.startsWith("true\n") && second.includes(name(two)), `the second clone: ${JSON.stringify(second)}`);
    return;
  }
  const one = makeRepo(join(TMP, "repos", "one"), { "one.txt": "first repo\n" });
  const two = makeRepo(join(TMP, "repos", "two"), { "two.txt": "second repo\n" });
  S.repoUrl = `file://${one}`;
  const c = await j(["start-chat", "--agent", "echo", "--repo", S.repoUrl, "-p", "Reply with exactly: in repo", "-w"]);
  eq([c.reply, c.state], ["in repo", "ended"], "the reply");
  has(String(c.cwd), /repos\/.*one$/, "the chat's folder");
  eq((await cli(["machine", "exec", c.machine_id, "--cwd", c.cwd, "--", "cat one.txt && git rev-parse --abbrev-ref HEAD"])).stdout, "first repo\nmain\n", "the clone on the machine");
  assert(((await j(["repo", "ls", c.machine_id])).repos as { cwd: string }[]).some((r) => r.cwd === c.cwd), "repo ls lists the checkout");
  const cd = await j(["chat", "cd", c.thread_id, `file://${two}`, "--prompt", "Reply with exactly: moved"]);
  has(String(cd.cwd), /two$/, "chat cd");
  const after = await j(["chat", "state", c.thread_id, "--wait", "20s"]);
  eq(after.reply, "moved", "the reply after cd");
  eq((await cli(["machine", "exec", c.machine_id, "--cwd", cd.cwd, "--", "cat two.txt"])).stdout, "second repo\n", "the second clone");
});

step("environment: create, build, start-chat from its snapshot; setup did not run again", async () => {
  const url = need(S.repoUrl, "the repo");
  const made = await cli(["env", "new", "web", "--repo", url, "--setup", "echo ran >> setup-runs; echo deps > deps.txt", "--wait", "--timeout", REAL ? "400s" : "120s", "--json"], { ok: false });
  assert(made.code === 0, `env new --wait exited ${made.code}: ${made.stderr.trim()} ${made.stdout.slice(0, 300)}`);
  const env = await j(["env", "show", "web"]);
  assert(env.status === "ready" && env.snapshot?.build_id, `env show: ${JSON.stringify(env)}`);
  has((await cli(["env", "log", "web"])).stdout, /./, "the build log");
  S.env = { name: "web" };
  for (const n of [1, 2]) {
    const c = await j(["start-chat", "--agent", "echo", "--environment", "web", "-p", `Reply with exactly: env ${n}`, "-w"]);
    eq(c.reply, `env ${n}`, "the reply");
    const seen = (await cli(["machine", "exec", c.machine_id, "--cwd", c.cwd, "--", "cat deps.txt; wc -l < setup-runs"])).stdout.replace(/ /g, "");
    eq(seen, "deps\n1\n", `chat ${n}: the snapshot holds the setup's work, and setup ran exactly once`);
    eq((await j(["machine", "status", c.machine_id])).environment_id, env.environment_id, "the machine's environment");
  }
});

step("GitHub: connect the App, list repos, start a chat in a private repo with a minted token", async () => {
  if (REAL) skip("the fake GitHub is on this computer; a VM cannot reach it");
  const gh = need(S.gh, "the fake GitHub");
  const before = await j(["github", "status"]);
  eq([before.configured, before.connected], [true, false], "status before");
  const c = await j(["github", "connect", "--no-browser"]);
  has(c.url, `${gh.origin}/apps/cloud-ts-smoke/installations/new?state=`, "the connect page");
  // The person installs the App on GitHub's page; GitHub sends the browser back here.
  const state = new URL(c.url).searchParams.get("state")!;
  const back = await fetch(`${S.main!.url}/v1/github/callback?installation_id=101&setup_action=install&state=${state}`, { headers: { accept: "application/json" } });
  eq([(await back.json()).result, back.status], ["connected", 200], "the callback");
  const st = await j(["github", "status"]);
  eq([st.connected, st.installations[0]?.account], [true, "acme"], "status after");
  eq(((await j(["github", "repos"])).repos as { repo: string }[]).map((r) => r.repo), ["acme/app"], "repos");
  const chat = await j(["start-chat", "--agent", "echo", "--repo", "acme/app", "-p", "Reply with exactly: from github", "-w"]);
  eq(chat.reply, "from github", "the reply");
  eq((await cli(["machine", "exec", chat.machine_id, "--cwd", chat.cwd, "--", "cat README.md"])).stdout, "# acme/app from the fake GitHub\n", "the private repo's file on the machine");
  assert(gh.seen.gitDenied > 0, "git was never asked for a credential");
  assert(gh.seen.gitServed > 0 && gh.seen.gitTokens.size > 0, "git was not served with a minted token");
  assert(gh.seen.minted.some((r) => r?.length === 1 && r[0] === "app"), `no token was minted for this one repo: ${JSON.stringify(gh.seen.minted)}`);
  const th = await j(["github", "thread", chat.thread_id]);
  assert(typeof th === "object", "github thread answers");
});

if (REAL)
  step("model route: a real VM reaches the real model with only a route token; usage is recorded", async () => {
    if (!MODEL_CREDENTIAL) skip("no platform model credential in CLOUD_TS_ANTHROPIC_AUTH_TOKEN or CLOUD_TS_ANTHROPIC_API_KEY");
    const m = need(S.dev, "the dev machine");
    const route = `${PUBLIC[0]!.origin}/v1/model/anthropic`;
    const env = (await cli(["machine", "exec", m.name, "--", "env; ls ~/.claude/.credentials.json 2>/dev/null; true"])).stdout;
    assert(!env.includes(MODEL_CREDENTIAL), "the platform credential is in the machine's environment");
    assert(!env.includes(".credentials.json"), "the machine holds a harness login file");
    // The harness env names the route itself, or the machine's loopback relay to it (an image's machines).
    assert(env.includes(`ANTHROPIC_BASE_URL=${route}`) || /ANTHROPIC_BASE_URL=http:\/\/127\.0\.0\.1:\d+\/anthropic/.test(env), "the machine's model route is not in its env");
    assert(!/ANTHROPIC_API_KEY=|CLAUDE_CODE_OAUTH_TOKEN=|sk-ant-/.test(env), "a model credential name is in the machine's env");
    // A question whose answer is not in it, in the shape the harness sends (a login token only answers that shape).
    const body = { model: CLAUDE_MODEL, max_tokens: 16, system: "You are Claude Code, Anthropic's official CLI for Claude.", messages: [{ role: "user", content: "What is 6 times 7? Answer with the number only." }] };
    await j(["machine", "files", "put", "route-body.json", "--machine", m.name], { stdin: JSON.stringify(body) });
    const call = 'curl -sS "$ANTHROPIC_BASE_URL/v1/messages" -H "authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H "anthropic-version: 2023-06-01" -H "content-type: application/json" -d @route-body.json';
    // A test tunnel in front of the control plane can answer with its own error page: ask again then.
    let out = "";
    let answer = "";
    for (let i = 0; i < 4 && !answer; i++) {
      if (i) await Bun.sleep(3000);
      out = (await cli(["machine", "exec", m.name, "--", call])).stdout;
      try {
        answer = (JSON.parse(out) as { content?: { text?: string }[] }).content?.map((c) => c.text ?? "").join("") ?? "";
      } catch {
        if (!REAL) break;
      }
    }
    has(answer, "42", `the model's answer on the machine (${out.slice(0, 300)})`);
    const u = await until(async () => {
      const x = await j(["usage", "--by", "machine", "--rows"]);
      return (x.rows as { machine_id: string; model: string; credential: string }[] | undefined)?.find((r) => r.machine_id === m.machine_id && String(r.model).startsWith("claude-haiku")) && x;
    }, "a usage row for this machine");
    assert(u.output_tokens > 0 && u.input_tokens > 0, `usage totals ${JSON.stringify({ in: u.input_tokens, out: u.output_tokens })}`);
    const stolen = `curl -s -o /dev/null -w '%{http_code}' "${route}/v1/messages" -H 'authorization: Bearer not-a-token' -d '{}'`;
    eq((await cli(["machine", "exec", m.name, "--", stolen])).stdout, "401", "a made-up route token");
  });
else step("model route: a machine reaches the model with no key in its env; usage is recorded", async () => {
  const model = need(S.model, "the fake model upstream");
  const m = need(S.dev, "the dev machine");
  const env = (await cli(["machine", "exec", m.name, "--", "env"])).stdout;
  assert(!env.includes(PLATFORM_KEY), "the platform key is in the machine's environment");
  has(env, `ANTHROPIC_BASE_URL=${S.main!.url}/v1/model/anthropic`, "the machine's model route");
  const call =
    'curl -sS -N "$ANTHROPIC_BASE_URL/v1/messages" -H "authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H "content-type: application/json" -d \'{"model":"claude-smoke-1","stream":true,"messages":[]}\'';
  has((await cli(["machine", "exec", m.name, "--", call])).stdout, "hello from the fake model", "the streamed answer on the machine");
  const up = model.seen.at(-1)!;
  assert(up.key === PLATFORM_KEY || up.auth === `Bearer ${PLATFORM_KEY}`, `the upstream did not get the platform key: ${JSON.stringify({ ...up, key: up.key ? "set" : null })}`);
  const u = await until(async () => {
    const x = await j(["usage", "--by", "machine", "--rows"]);
    return x.requests > 0 && x;
  }, "a usage row");
  assert(u.output_tokens >= 42 && u.input_tokens >= 25, `usage totals ${JSON.stringify({ in: u.input_tokens, out: u.output_tokens })}`);
  assert((u.rows as { machine_id: string; model: string }[]).some((r) => r.machine_id === m.machine_id && r.model === "claude-smoke-1"), "no usage row for this machine and model");
  const stolen = `curl -s -o /dev/null -w '%{http_code}' "${S.main!.url}/v1/model/anthropic/v1/messages" -H 'authorization: Bearer not-a-token' -d '{}'`;
  eq((await cli(["machine", "exec", m.name, "--", stolen])).stdout, "401", "a made-up route token");
});

// ----- this computer and Cloud -----

step("Move to Cloud and Bring Back: a local git folder and harness session", async () => {
  if (REAL) skip("needs the repo's fake harness, which is on this computer and not on a VM");
  const repo = makeRepo(join(TMP, "local", "proj"), { "a.txt": "a1\n" });
  writeFileSync(join(repo, "a.txt"), "a2 unstaged\n");
  writeFileSync(join(repo, "new.txt"), "untracked\n");
  // The fixture: a harness session on "this computer" (the repo's fake ACP agent keeps a transcript as Claude Code does).
  const home = join(TMP, "local", "home");
  eq(process.env.CLOUD_TS_CLAUDE_ACP, FAKE_ACP, "the local harness is the fake");
  const local = new AcpHost("claude", join(home, "chats"), { ...process.env, CLOUD_TS_HOME: home, CLOUD_TS_CLAUDE_ACP: FAKE_ACP });
  let said = "";
  const { session } = await local.start({ sessionId: newId("s"), cwd: repo }, (e) => void (e.t === "text" && (said += e.text)));
  await session.prompt("hello from here");
  eq(said, "turn 1: hello from here", "the local turn");
  const sid = need(session.agentSessionId, "the local session id");
  session.close();
  local.shutdown?.();

  const up = await j(["move", "to-cloud", "--agent", "claude", "--session", sid, "--cwd", repo, "--home", home, "--host-id", "smoke-mac"]);
  eq(up.place, "cloud", "the chat's place");
  has(up.thread_id, /^th_/, "the Cloud thread");
  eq((await cli(["machine", "exec", up.machine_id, "--cwd", up.cwd, "--", "cat a.txt new.txt"])).stdout, "a2 unstaged\nuntracked\n", "the folder on the machine");
  // The same harness session goes on in Cloud: its turn counter continues.
  eq((await cli(["chat", "send", up.thread_id, "-w", "and now in cloud"])).stdout, "turn 2: and now in cloud\n", "the session continues in Cloud");
  await cli(["machine", "exec", up.machine_id, "--cwd", up.cwd, "--", "echo made-in-cloud > cloud.txt"]);
  assert(((await j(["move", "ls"])).chats as { chat_id: string; place: string }[]).some((c) => c.chat_id === up.chat_id && c.place === "cloud"), "move ls");

  const back = await j(["move", "back", up.thread_id, "--cwd", repo, "--home", home]);
  eq(back.place, "local", "the chat's place after Bring Back");
  eq(readFileSync(join(repo, "cloud.txt"), "utf8"), "made-in-cloud\n", "the Cloud's file in the local folder");
  eq(readFileSync(join(repo, "a.txt"), "utf8"), "a2 unstaged\n", "the local change");
  assert((back.transcript as string[]).length > 0 && (back.transcript as string[]).every((f) => existsSync(f)), "the transcript came back");
  // The local harness resumes the session with the Cloud turn in it.
  const again = new AcpHost("claude", join(home, "chats"), { ...process.env, CLOUD_TS_HOME: home, CLOUD_TS_CLAUDE_ACP: FAKE_ACP });
  let said2 = "";
  const r = await again.start({ sessionId: newId("s"), cwd: repo, load: { agentSessionId: sid } }, (e) => void (e.t === "text" && (said2 += e.text)));
  said2 = "";
  await r.session.prompt("home again");
  has(said2, "turn 3: home again", "the session continues at home");
  r.session.close();
  again.shutdown?.();
});

step("host call: an agent in a Cloud chat reaches an allowed operation on this computer", async () => {
  if (REAL) skip("needs the repo's fake harness, which is on this computer and not on a VM");
  const chat = await j(["start-chat", "--agent", "claude", "-p", "hello", "-w"]);
  eq(chat.reply, "turn 1: hello", "the fake harness");
  const offline = (await cli(["chat", "send", chat.thread_id, "-w", 'hostcall notification.create {"title":"nobody home"}'])).stdout;
  has(offline, "host.offline", "with no host connected");
  const host = spawn([BIN, "host", "serve", "--id", "smoke-mac", "--name", "Smoke Mac", "--json"], {
    cwd: TMP,
    env: { CLOUD_TS_URL: S.main!.url, CLOUD_TS_CONFIG_DIR: cfgDir("alice"), CLOUD_TS_TOKEN: "", CLOUD_TS_API_TOKEN: "" },
  });
  const out = tail(host.stdout);
  await out.seen(/"event":"serving"/, "the host to register");
  eq(((await j(["host", "ls"])).hosts as { host_id: string }[]).map((h) => h.host_id), ["smoke-mac"], "host ls");
  const reply = (await cli(["chat", "send", chat.thread_id, "-w", 'hostcall notification.create {"title":"build done","body":"all green"}'])).stdout;
  eq(JSON.parse(reply), { shown: true }, "the operation's answer, in the agent's reply");
  const line = await out.seen(/\{"event":"notification".*\}/, "the notification on this computer");
  eq(JSON.parse(line[0]), { event: "notification", thread_id: chat.thread_id, title: "build done", body: "all green" }, "the notification");
  // A command-bearing field is refused on every operation.
  has((await cli(["chat", "send", chat.thread_id, "-w", 'hostcall notification.create {"title":"x","command":"rm -rf /"}'])).stdout, /^error: host\./, "a call that carries a command");
  const calls = (await j(["host", "calls", "--thread", chat.thread_id])).calls as { operation: string; status: string }[];
  assert(calls.some((c) => c.operation === "notification.create" && c.status === "ok"), `host calls: ${JSON.stringify(calls)}`);
  host.kill("SIGTERM");
  await host.exited;
});

// ----- MCP -----

const WANT_TOOLS = ["harness_list", "chat_config", "chat_answer", "chat_unqueue", "chat_permission", "machine_list", "machine_create", "machine_exec", "chat_start", "chat_send", "chat_state", "chat_read", "chat_interrupt", "environment_list", "github_status", "team_list", "token_list", "file_read", "file_write"];

step("MCP over stdio (`cloud-ts mcp`): initialize, tools/list, drive a chat and a machine", async () => {
  const a = need(S.alice, "alice");
  const mcp = mcpStdio([BIN, "mcp"], { CLOUD_TS_URL: S.main!.url, CLOUD_TS_TOKEN: a.token, CLOUD_TS_CONFIG_DIR: cfgDir("mcp") });
  try {
    const init = await mcp.request("initialize", INIT);
    eq(init.result?.serverInfo?.name, "cloud-ts", "initialize");
    mcp.notify("notifications/initialized");
    const names = ((await mcp.request("tools/list")).result!.tools as { name: string }[]).map((t) => t.name);
    for (const t of WANT_TOOLS) assert(names.includes(t), `tools/list has no ${t}`);
    const started = (await mcp.tool("chat_start", { agent: "echo", prompt: "Reply with exactly: from mcp", wait: true })).structuredContent;
    eq([started.state, started.reply], ["ended", "from mcp"], "chat_start");
    eq((await mcp.tool("chat_send", { thread: started.thread_id, text: "next", wait: true })).structuredContent.reply, "echo: next", "chat_send");
    eq((await mcp.tool("machine_exec", { machine: started.machine_id, command: ["echo $((6*7))"] })).structuredContent.stdout, "42\n", "machine_exec");
    await mcp.tool("file_write", { machine: started.machine_id, path: "mcp/note.txt", content: "written over mcp\n" });
    eq((await mcp.tool("file_read", { machine: started.machine_id, path: "mcp/note.txt" })).structuredContent.content, "written over mcp\n", "file_read");
    const bad = await mcp.tool("machine_status", { machine: "no-such-machine" });
    eq([bad.isError, bad.structuredContent.error.code], [true, "machine.not_found"], "a tool error");
    eq((await mcp.tool("account_get")).structuredContent.user_id, a.user_id, "account_get");
    const hs = (await mcp.tool("harness_list")).structuredContent.harnesses as { id: string }[];
    assert(hs.some((h) => h.id === "claude"), `harness_list: ${JSON.stringify(hs).slice(0, 200)}`);
  } finally {
    await mcp.close();
  }
});

step("MCP over HTTP (/mcp): the same tools, a wait longer than 10 s, and no token is refused", async () => {
  const a = need(S.alice, "alice");
  const mcp = mcpHttp(S.main!.url, a.token);
  eq((await mcp.request("initialize", INIT)).result?.serverInfo?.name, "cloud-ts", "initialize");
  eq((await mcp.post({ jsonrpc: "2.0", method: "notifications/initialized" })).status, 202, "the initialized notification");
  const names = ((await mcp.request("tools/list")).result!.tools as { name: string }[]).map((t) => t.name);
  for (const t of WANT_TOOLS) assert(names.includes(t), `tools/list has no ${t}`);
  const started = (await mcp.tool("chat_start", { agent: "echo", prompt: "Reply with exactly: over http", wait: true })).structuredContent;
  eq(started.reply, "over http", "chat_start");
  eq((await mcp.tool("machine_exec", { machine: started.machine_id, command: ["echo $((6*7))"] })).structuredContent.stdout, "42\n", "machine_exec");
  // A turn of about 15 s (1500 words at 10 ms): the call waits for it, with no short cap on the wait.
  const t0 = Date.now();
  const long = (await mcp.tool("chat_send", { thread: started.thread_id, text: LONG, wait: true, timeout_s: 120 })).structuredContent;
  const took = Date.now() - t0;
  assert(long.state === "ended" && String(long.reply).endsWith("w1499"), `the long turn: ${JSON.stringify(long).slice(0, 200)}`);
  assert(took > 10_000, `the turn took ${took} ms: too short to show the wait is not capped`);
  const anon = await fetch(`${S.main!.url}/mcp`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }) });
  eq(anon.status, 401, "tools/list without a token");
});

step("README: the documented stdio command starts an MCP server that lists and calls tools", async () => {
  const a = need(S.alice, "alice");
  const readme = readFileSync(join(ROOT, "README.md"), "utf8");
  const block = /<!-- mcp-stdio-config -->\s*```json\n([\s\S]*?)```/.exec(readme);
  assert(block, "README.md has no <!-- mcp-stdio-config --> JSON block");
  const conf = (JSON.parse(block[1]!) as { mcpServers: Record<string, { command: string; args: string[]; env?: Record<string, string> }> }).mcpServers["cloud-ts"]!;
  // Exactly the documented command; only the checkout path, the address and the token are this run's.
  const args = conf.args.map((x) => x.replace("/path/to/cloud-ts", ROOT));
  const mcp = mcpStdio([conf.command, ...args], { ...conf.env, CLOUD_TS_URL: S.main!.url, CLOUD_TS_TOKEN: a.token, CLOUD_TS_CONFIG_DIR: cfgDir("mcp-readme") });
  try {
    eq((await mcp.request("initialize", INIT)).result?.serverInfo?.name, "cloud-ts", "initialize");
    assert(((await mcp.request("tools/list")).result!.tools as unknown[]).length >= WANT_TOOLS.length, "tools/list");
    assert(Array.isArray((await mcp.tool("machine_list")).structuredContent.machines), "machine_list");
  } finally {
    await mcp.close();
  }
});

// ----- the cmux composer bridge -----

step("cmux bridge over ACP stdio: start with a prompt, stream, follow up, cancel, reload history", async () => {
  const a = need(S.alice, "alice");
  const open = () => {
    const p = spawn(["bun", "apps/cmux-bridge/src/main.ts"], {
      stdin: "pipe",
      env: { CMUX_CLOUD_V2_URL: S.main!.url, CMUX_CLOUD_V2_TOKEN: a.token, CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: join(TMP, "bridge-state") },
    });
    const sink = p.stdin as import("bun").FileSink;
    const peer = new RpcPeer((line) => {
      sink.write(line);
      sink.flush();
    });
    const updates: { sessionUpdate: string; content?: { text?: string } }[] = [];
    peer.onNotify = (method, params) => void (method === "session/update" && updates.push(params.update as (typeof updates)[number]));
    void (async () => {
      const dec = new TextDecoder();
      for await (const c of p.stdout as unknown as AsyncIterable<Uint8Array>) peer.feed(dec.decode(c, { stream: true }));
      peer.closed();
    })();
    const text = (kind = "agent_message_chunk") => updates.filter((u) => u.sessionUpdate === kind).map((u) => u.content?.text ?? "").join(""); // prettier-ignore
    return { peer, updates, text, stop: () => p.kill() };
  };
  const prompt = (b: ReturnType<typeof open>, sessionId: string, text: string) =>
    b.peer.request<{ stopReason: string; _meta: Record<string, { threadId: string }> }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });

  const b = open();
  await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
  const first = await prompt(b, sessionId, "one two three four five six");
  eq(first.stopReason, "end_turn", "the first turn");
  eq(b.text(), "echo: one two three four five six", "the streamed reply");
  assert(b.updates.filter((u) => u.sessionUpdate === "agent_message_chunk").length > 1, "the reply came as one chunk, not a stream");
  const threadId = first._meta["cmux.cloud"]!.threadId;
  b.updates.length = 0;
  eq((await prompt(b, sessionId, "Reply with exactly: second")).stopReason, "end_turn", "the follow-up");
  eq(b.text(), "second", "the follow-up's reply");
  const running = prompt(b, sessionId, LONG);
  await until(() => b.text().includes("w3"), "the long turn to stream");
  b.peer.notify("session/cancel", { sessionId });
  eq((await running).stopReason, "cancelled", "cancel");
  b.stop();
  // A new bridge process, with no state of its own (another computer): the history replays, the thread is the same.
  rmSync(join(TMP, "bridge-state"), { recursive: true, force: true });
  const again = open();
  await again.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
  const loaded = await again.peer.request<{ _meta: Record<string, { threadId: string }> }>("session/load", { sessionId, cwd: "/tmp", mcpServers: [] });
  eq(loaded._meta["cmux.cloud"]!.threadId, threadId, "the reloaded chat's thread");
  has(again.text("user_message_chunk"), "one two three four five six", "the replayed history (the person's words)");
  has(again.text(), "echo: one two three four five six", "the replayed history (the agent's words)");
  again.stop();
});

/** The bridge as cmux starts it (ACP on stdio), with the cmux side of its ACP. */
function openBridge(env: Record<string, string>) {
  const a = need(S.alice, "alice");
  const p = spawn(["bun", "apps/cmux-bridge/src/main.ts"], {
    stdin: "pipe",
    env: { CMUX_CLOUD_V2_URL: S.main!.url, CMUX_CLOUD_V2_TOKEN: a.token, CMUX_CLOUD_V2_AGENT: "claude", CMUX_CLOUD_V2_AUTO: "off", CMUX_CLOUD_V2_HOST: "off", CMUX_CLOUD_V2_GITHUB_LOGIN: "off", ...env },
  });
  const sink = p.stdin as import("bun").FileSink;
  const peer = new RpcPeer((line) => {
    sink.write(line);
    sink.flush();
  });
  const updates: { sessionUpdate: string; content?: { text?: string } }[] = [];
  peer.onNotify = (method, params) => void (method === "session/update" && updates.push(params.update as (typeof updates)[number]));
  void (async () => {
    const dec = new TextDecoder();
    for await (const c of p.stdout as unknown as AsyncIterable<Uint8Array>) peer.feed(dec.decode(c, { stream: true }));
    peer.closed();
  })();
  type Meta = { threadId?: string; move?: { state: string; to: string; code?: string; message?: string; files?: string[] }; moved?: { place: string }; github?: Record<string, unknown> };
  const option = async (sessionId: string, configId: string, value: string) =>
    ((await peer.request<{ _meta: Record<string, Meta> }>("session/set_config_option", { sessionId, configId, value }))._meta["cmux.cloud"] ?? {}) as Meta;
  const moved = (sessionId: string) => until(async () => ((m) => (m.move && !["moving", "returning"].includes(m.move.state) ? m : undefined))(await option(sessionId, "cloud_move", "status")), "the move to end", 120_000);
  const ask = async (sessionId: string, text: string) => {
    const n = updates.length;
    const r = await peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] });
    eq(r.stopReason, "end_turn", `the turn of ${JSON.stringify(text)}`);
    return updates.slice(n).filter((u) => u.sessionUpdate === "agent_message_chunk").map((u) => u.content?.text ?? "").join(""); // prettier-ignore
  };
  const text = (kind: string) => updates.filter((u) => u.sessionUpdate === kind).map((u) => u.content?.text ?? "").join("|"); // prettier-ignore
  return { peer, option, moved, ask, text, stop: () => p.kill() };
}

step("cmux bridge: Move to Cloud and Bring Back a local chat of the agent daemon, both ways, with the conflict refusal", async () => {
  if (REAL) skip("needs the repo's fake harness, which is on this computer and not on a VM");
  // Fixtures: a git folder, a harness session on "this computer", and the cmux agent daemon's socket
  // (the part of cmux the bridge asks to stop and resume a local chat; test/cmux-daemon-moves.test.ts uses a real one).
  const repo = makeRepo(join(TMP, "bridge-move", "proj"), { "a.txt": "a1\n" });
  writeFileSync(join(repo, "a.txt"), "a2 unstaged\n");
  const home = join(TMP, "bridge-move", "home");
  const host = () => new AcpHost("claude", join(home, "chats"), { ...process.env, CLOUD_TS_HOME: home, CLOUD_TS_CLAUDE_ACP: FAKE_ACP });
  let said = "";
  let session: Awaited<ReturnType<AcpHost["start"]>>["session"] | null = (await host().start({ sessionId: newId("s"), cwd: repo }, (e) => void (e.t === "text" && (said += e.text)))).session;
  await session.prompt("the word is heron");
  eq(said, "turn 1: the word is heron", "the local turn");
  const sid = need(session.agentSessionId, "the local session id");
  const sockPath = join(TMP, "bridge-move", "acpmux.sock");
  const calls: string[] = [];
  const daemon = Bun.listen<{ buf: string }>({
    unix: sockPath,
    socket: {
      open: (s) => void (s.data = { buf: "" }),
      async data(s, d) {
        s.data.buf += d.toString();
        for (let i = s.data.buf.indexOf("\n"); i >= 0; i = s.data.buf.indexOf("\n")) {
          const m = JSON.parse(s.data.buf.slice(0, i)) as { id: number; method: string };
          s.data.buf = s.data.buf.slice(i + 1);
          calls.push(m.method);
          let result: unknown = {};
          if (m.method === "_acpmux/sessions") result = { sessions: [{ sessionId: "local-1", harness: "claude", family: "claude", agentSessionId: sid, cwd: repo, lane: { state: "idle" }, queued: 0 }] };
          else if (m.method === "_acpmux/pause") {
            session?.close();
            session = null;
          } else if (m.method === "_acpmux/wake") {
            said = "";
            session = (await host().start({ sessionId: newId("s"), cwd: repo, load: { agentSessionId: sid } }, (e) => void (e.t === "text" && (said += e.text)))).session;
          }
          s.write(`${JSON.stringify({ jsonrpc: "2.0", id: m.id, result })}\n`);
        }
      },
    },
  });
  const b = openBridge({ CMUX_CLOUD_V2_STATE: join(TMP, "bridge-move", "state"), CMUX_CLOUD_V2_HARNESS_HOME: home, ACPMUX_SOCKET: sockPath });
  try {
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    // Move to Cloud, as the composer asks: a chat on the bridge in the folder, told which local chat it continues.
    const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: repo, mcpServers: [] });
    await b.option(sessionId, "cloud_move_from", "local-1");
    const up = await b.moved(sessionId);
    eq([up.move!.state, up.moved?.place], ["done", "cloud"], `Move to Cloud (${up.move!.message ?? ""})`);
    assert(calls.includes("_acpmux/pause") && session === null, "the local harness was not stopped");
    eq([b.text("user_message_chunk"), b.text("agent_message_chunk")], ["the word is heron", "turn 1: the word is heron"], "the Cloud chat shows the conversation so far");
    const chat = ((await (await fetch(`${S.main!.url}/v1/threads/${need(up.threadId, "the thread")}`, { headers: { authorization: `Bearer ${S.alice!.token}` } })).json()) as { thread: { machineId: string; cwd: string } }).thread;
    eq((await cli(["machine", "exec", chat.machineId, "--cwd", chat.cwd, "--", "cat a.txt"])).stdout, "a2 unstaged\n", "the folder on the machine");
    eq(await b.ask(sessionId, "and now in cloud"), "turn 2: and now in cloud", "the same session continues in Cloud");
    eq(await b.ask(sessionId, "write cloud.txt made in cloud"), "wrote cloud.txt", "a change made in Cloud");
    // Bring Back: refused while the folder here changed, then forced.
    writeFileSync(join(repo, "a.txt"), "edited here meanwhile\n");
    await b.option(sessionId, "cloud_move", "here");
    const refused = await b.moved(sessionId);
    eq([refused.move!.state, refused.move!.code, refused.move!.files], ["failed", "conflict", ["a.txt"]], "the conflict refusal");
    assert(!existsSync(join(repo, "cloud.txt")), "a refused Bring Back changed the folder");
    await b.option(sessionId, "cloud_move", "here_force");
    const back = await b.moved(sessionId);
    eq([back.move!.state, back.moved?.place], ["done", "local"], `Bring Back (${back.move!.message ?? ""})`);
    eq([readFileSync(join(repo, "cloud.txt"), "utf8"), readFileSync(join(repo, "a.txt"), "utf8")], ["made in cloud\n", "a2 unstaged\n"], "the Cloud's files in the local folder");
    // The daemon resumed the local chat; its harness has the turns made in Cloud.
    assert(calls.includes("_acpmux/wake") && session !== null, "the local harness was not resumed");
    said = "";
    await (session as unknown as { prompt(t: string): Promise<unknown> }).prompt("home again");
    eq(said, "turn 4: home again", "the session continues at home");
    assert(((await j(["move", "ls"])).chats as { thread_id: string; place: string }[]).some((c) => c.thread_id === up.threadId && c.place === "local"), "move ls");
  } finally {
    b.stop();
    session?.close();
    daemon.stop(true);
  }
});

step("cmux bridge: use my GitHub login rides at the start of a chat and to a running one, by the cmux setting", async () => {
  if (REAL) skip("the fake GitHub is on this computer; a VM cannot reach it");
  const gh = need(S.gh, "the fake GitHub");
  // Fixtures: this computer's `gh` with a login, and cmux's settings file.
  const dir = join(TMP, "bridge-github");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "gh"), `#!/bin/sh\n[ "$1 $2" = "auth token" ] && echo ${PERSON_TOKEN} && exit 0\nexit 1\n`, { mode: 0o755 });
  const settings = join(dir, "cmux-next.json");
  writeFileSync(settings, '{ "cloud.useMyGitHubLogin": false }');
  const b = openBridge({ CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: join(dir, "state"), CMUX_CLOUD_V2_GITHUB_LOGIN: "", CMUX_CLOUD_V2_GH: join(dir, "gh"), CMUX_NEXT_CONFIG_FILE: settings });
  try {
    await b.peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const start = async (repo?: string) => {
      const { sessionId } = await b.peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
      // A repository picked with no folder on this computer: the machine clones it with the carried login.
      if (repo) await b.option(sessionId, "cloud_repo", repo);
      eq(await b.ask(sessionId, "Reply with exactly: started"), "started", "the chat's first turn");
      return sessionId;
    };
    // Setting off: nothing is carried, and the thread says so.
    const off = await start();
    const before = gh.seen.person;
    const st = (await b.option(off, "cloud_github", "status")).github!;
    eq([st.login, st.repo], ["not_carried", null], "with the setting off");
    eq(gh.seen.person, 0, "the person's token reached GitHub with the setting off");
    // Turned on: the next prompt carries the login to the running thread.
    writeFileSync(settings, "{}");
    await b.ask(off, "Reply with exactly: again");
    const later = (await b.option(off, "cloud_github", "status")).github!;
    eq([later.login, later.user], ["carried", "octocat"], "carried to the running thread");
    assert(gh.seen.person > before, "GitHub was never asked who the token is");
    const th = await j(["github", "thread", need((await b.option(off, "cloud_move", "status")).threadId, "the thread")]);
    has(JSON.stringify(th), "octocat", "the CLI sees the carried login");
    // On from the start: the token rides in the thread's start.
    const on = await start("acme/app");
    const first = (await b.option(on, "cloud_github", "status")).github!;
    eq([first.login, first.user, first.repo], ["carried", "octocat", "acme/app"], "carried at the start");
    assert(first.source === "login" || first.source === "app", `no credential serves the repo: ${JSON.stringify(first)}`);
    // The card's Connect button gets the App's install page from v2.
    has(String((await b.option(on, "cloud_github", "connect")).github!.connectUrl), `${gh.origin}/apps/cloud-ts-smoke/installations/new?state=`, "the connect page");
    assert(!readFileSync(join(dir, "state", "sessions.json"), "utf8").includes(PERSON_TOKEN), "the token was written to the bridge's state");
  } finally {
    b.stop();
  }
});

// ----- other control planes -----

step("paused spare: a new chat claims it instead of booting a machine", async () => {
  const plane = await startPlane("spares", { CLOUD_TS_POOL: "", CLOUD_TS_PAUSED_POOL: "sm:1", CLOUD_TS_LIFECYCLE_SWEEP_MS: "100", CLOUD_TS_SPARE_SETTLE_MS: "200" });
  try {
    const o = { url: plane.url, who: "spares", ...(REAL ? { token: OPERATOR } : {}) };
    await until(async () => ((await j(["machine", "spares"], o)).spares as { size: string; paused: number }[]).find((s) => s.size === "sm" && s.paused === 1), "a paused spare", REAL ? 180_000 : 30_000);
    eq(((await j(["machine", "ls"], o)).machines as unknown[]).length, 0, "a spare is nobody's machine yet");
    const c = (await cli(["start-chat", "--agent", "echo", "-p", "Reply with exactly: from a spare", "-w", "--timings", "--json"], o)).json();
    eq(c.reply, "from a spare", "the reply");
    // A claimed spare only has to be resumed (a VM: about a second). A machine made for the chat would take longer.
    assert(c.path !== "cold" || c.stages.machine_ready < (REAL ? 10_000 : 2000), `the chat booted cold: ${JSON.stringify(c.stages)}`);
    if (REAL) console.log(`      paused spare on a real VM: machine ready after ${Math.round(c.stages.machine_ready)} ms, first text after ${Math.round(c.stages.first_text)} ms`);
    const mine = (await j(["machine", "ls"], o)).machines as { machine_id: string; name: string }[];
    eq(mine.map((m) => m.machine_id), [c.machine_id], "the chat's machine is the claimed spare");
    has(mine[0]!.name, /^chat-/, "the claimed spare is renamed for its chat");
    await until(async () => ((await j(["machine", "spares"], o)).spares as { paused: number; warming: number }[])[0]!.paused === 1, "the spare pool to refill", REAL ? 180_000 : 30_000);
  } finally {
    await plane.stop();
  }
});

step("edge build in the local simulator: a chat through the CLI", async () => {
  if (REAL) skip("the edge simulator runs local machines: not a real-VM path");
  const { startEdge } = await import("../server/edge/scripts/stack.ts");
  const edge = await startEdge({ dataDir: join(TMP, "edge"), quiet: true, vars: { CLOUD_TS_POOL: "sm:1", CLOUD_TS_WARM: "echo:0", CLOUD_TS_IDLE_PAUSE_MS: "0" } });
  try {
    const o = { url: edge.url, who: "edge" };
    const status = (await (await fetch(`${edge.url}/v1/edge/status`)).json()) as { features: string[]; instance: string };
    assert(status.features.includes("projects") && status.features.includes("machines-lifecycle"), `edge features: ${status.features}`);
    assert(!status.features.includes("accounts") && !status.features.includes("mcp"), `a Bun-only feature runs on the edge: ${status.features}`);
    const c = await j(["start-chat", "--agent", "echo", "-p", "Reply with exactly: on the edge", "-w"], o);
    eq([c.reply, c.state], ["on the edge", "ended"], "the reply");
    eq((await cli(["chat", "send", c.thread_id, "-w", "again"], o)).stdout, "echo: again\n", "the follow-up");
    eq((await cli(["machine", "exec", c.machine_id, "--", "echo $((6*7))"], o)).stdout, "42\n", "exec");
    eq((await cli(["machine", "ssh", c.machine_id, "--print", "--json"], { ...o, ok: false })).code, 6, "a feature the edge build leaves out says so");
  } finally {
    await edge.stop();
  }
});

if (flag("claude") || REAL)
  step(REAL ? `real claude harness on a real VM (${CLAUDE_MODEL}) through the model route: replies, memory, a tool, no credential on the VM` : "real claude harness (claude-haiku-5-5): a real reply streams", async () => {
    if (REAL && !MODEL_CREDENTIAL) skip("no platform model credential in CLOUD_TS_ANTHROPIC_AUTH_TOKEN or CLOUD_TS_ANTHROPIC_API_KEY");
    // Local: no fake harness, no model route: the machine runs the real Claude Code ACP agent with this computer's login.
    // Real VM: the image's Claude Code ACP agent, which holds no login: every model call goes through the plane's route.
    const plane = await startPlane("claude", REAL ? { CLOUD_TS_POOL: "", CLOUD_TS_WARM: "claude:1", CLOUD_TS_MODEL_ROUTE: "on" } : { CLOUD_TS_POOL: "", CLOUD_TS_MODEL_ROUTE: "off" });
    try {
      const o = { url: plane.url, who: "claude", ...(REAL ? { token: OPERATOR } : {}) };
      // Prompts whose answers are not in them: an echo or a fake cannot pass.
      const r = await cli(["start-chat", "--agent", "claude", "--model", CLAUDE_MODEL, "-p", "What is 17 + 25? Answer with the number only.", "-w", "--timings", "--timeout", "180s", "--json"], { ...o, ok: false });
      const c = r.json();
      assert(r.code === 0 && c.state === "ended", `the turn did not end: exit ${r.code}, ${JSON.stringify(c).slice(0, 400)} ${r.stderr.slice(-300)}`);
      has(String(c.reply), "42", "the real reply");
      const h = ((await j(["harness", "ls"], o)).harnesses as { id: string; version?: string; auth?: string; options?: { model?: string } }[]).find((x) => x.id === "claude");
      console.log(`      real claude: reply ${JSON.stringify(c.reply)}, model ${c.model}, adapter ${h?.version ?? "?"}, first text after ${Math.round(c.stages.first_text)} ms, turn end after ${Math.round(c.stages.turn_end)} ms, path ${c.path}`);
      const next = await cli(["chat", "send", c.thread_id, "-w", "--timeout", "120s", "Multiply that by 2. Answer with the number only."], o);
      has(next.stdout, "84", "the follow-up remembers the first turn");
      console.log(`      real claude: follow-up reply ${JSON.stringify(next.stdout.trim())}`);
      has((await cli(["chat", "read", c.thread_id], o)).stdout, "84", "read");
      if (REAL) {
        const env = (await cli(["machine", "exec", c.machine_id, "--", "env; ls ~/.claude/.credentials.json 2>/dev/null; true"], o)).stdout;
        assert(!env.includes(MODEL_CREDENTIAL) && !env.includes(".credentials.json"), "a model credential is on the machine");
        assert(env.includes(`ANTHROPIC_BASE_URL=${PUBLIC[1]!.origin}/v1/model/anthropic`) || /ANTHROPIC_BASE_URL=http:\/\/127\.0\.0\.1:\d+\/anthropic/.test(env), "the machine's model route is not in its env");
        assert(!/ANTHROPIC_API_KEY=|CLAUDE_CODE_OAUTH_TOKEN=|sk-ant-/.test(env), "a model credential name is in the machine's env");
        const rows = (await j(["usage", "--by", "thread", "--rows"], o)).rows as { thread_id: string; model: string; credential: string }[];
        assert(rows.some((r) => r.thread_id === c.thread_id && String(r.model).startsWith("claude-haiku") && r.credential === "platform"), `no usage row for the chat: ${JSON.stringify(rows).slice(0, 300)}`);
        // A turn that needs a tool on the machine; a permission card, when the harness shows one, is allowed.
        let st = (await cli(["chat", "send", c.thread_id, "-w", "--timeout", "180s", "--json", "Run the shell command `uname -s` and reply with only its output."], { ...o, ok: false })).json();
        for (let i = 0; i < 5 && st.state === "permission_waiting"; i++) {
          const opts = st.permission.options as { id: string }[];
          await j(["chat", "permission", c.thread_id, st.permission.request_id, (opts.find((x) => x.id === "allow") ?? opts.find((x) => x.id.startsWith("allow")) ?? opts[0]!).id], o);
          st = (await cli(["chat", "state", c.thread_id, "--wait", "180s", "--json"], { ...o, ok: false })).json();
        }
        has(String(st.reply), "Linux", `the tool turn (${JSON.stringify(st).slice(0, 300)})`);
        console.log(`      real claude: tool turn reply ${JSON.stringify(st.reply)}`);
      }
    } finally {
      await plane.stop();
    }
  }, false, 420_000);

// ---------- run ----------

type Row = { name: string; result: "PASS" | "FAIL" | "SKIP"; ms: number; note?: string };
const rows: Row[] = [];
const t00 = Date.now();
let cleaned = false;
/** Stops every process this run started and removes its temp folder. */
async function cleanup() {
  if (cleaned) return;
  cleaned = true;
  if (REAL) {
    // Every machine the run still holds, before its plane stops.
    S.dev = S.thread = undefined;
    await reap().catch(() => {});
  }
  for (const stop of stops.reverse()) await Promise.resolve(stop()).catch(() => {});
  for (const p of procs) p.kill("SIGKILL");
  if (flag("keep")) console.log(`kept ${TMP}`);
  else rmSync(TMP, { recursive: true, force: true });
}
for (const sig of ["SIGINT", "SIGTERM"] as const) process.on(sig, () => void cleanup().finally(() => process.exit(130)));
try {
  for (const s of steps) {
    if (only && !s.always && !s.name.toLowerCase().includes(only.toLowerCase())) continue;
    const t0 = Date.now();
    let timer: ReturnType<typeof setTimeout> | undefined;
    try {
      // A step that hangs is a failure, not a hung run.
      const limit = s.ms ?? STEP_MS;
      await Promise.race([
        s.fn(),
        new Promise<never>((_, rej) => {
          timer = setTimeout(() => rej(new Error(`no result in ${limit / 1000} s`)), limit);
        }),
      ]);
      clearTimeout(timer);
      rows.push({ name: s.name, result: "PASS", ms: Date.now() - t0 });
    } catch (e) {
      clearTimeout(timer);
      const skipped = e instanceof Skip;
      rows.push({ name: s.name, result: skipped ? "SKIP" : "FAIL", ms: Date.now() - t0, note: (e as Error).message });
    }
    if (REAL) await reap().catch(() => {});
    const r = rows.at(-1)!;
    console.log(`${r.result}  ${String(r.ms).padStart(6)} ms  ${r.name}${r.note ? `\n      ${r.note.split("\n").join("\n      ")}` : ""}`);
  }
} finally {
  await cleanup();
}

const w = Math.max(...rows.map((r) => r.name.length));
console.log(`\n${"STEP".padEnd(w)}  RESULT  ${"MS".padStart(7)}`);
for (const r of rows) console.log(`${r.name.padEnd(w)}  ${r.result.padEnd(6)}  ${String(r.ms).padStart(7)}`);
const failed = rows.filter((r) => r.result === "FAIL").length;
console.log(`\n${rows.filter((r) => r.result === "PASS").length} passed, ${failed} failed, ${rows.filter((r) => r.result === "SKIP").length} skipped in ${((Date.now() - t00) / 1000).toFixed(1)} s`);
process.exit(failed ? 1 : 0);
