/**
 * Joined-machine placement through the first reply, on staging, with this pull request's CLI and acpmux.
 *
 * The route a team takes when it turns joined placement on: its own box carries the chats instead of a
 * Cloud VM. Every step is the product's own:
 *
 * 1. Sign in as the agent test account (CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD), whose team it owns.
 * 2. Read placement (`cmux machine placement status --json`), then `cmux machine placement on`.
 * 3. Mint a join token (POST /v1/machines/join-tokens) and `acpmux host join` this runner with a private home.
 * 4. `acpmux machine hypervisor serve --source hub --driver pods` carries the slots the hub books; each pod's
 *    init joins with the child token the hub hands it and runs its own `acpmux daemon`.
 * 5. Wait for the capacity heartbeat (acpmux joined_capacity.rs, every 40 s).
 * 6. `cmux cloud start-chat --wait --json --prompt ...` and assert: placement says joined, a `start-<hex>`
 *    slot exists in the pods dir, and an agent reply came back. Seconds to the first reply are printed and
 *    written to the job summary.
 *
 * Cleanup always runs: placement back to what it was, the hypervisor stopped (its slots destroyed), the
 * host's credential and every credential this run's join token made revoked, and any Cloud machine the
 * start made deleted. The access token and join tokens go only to child stdin/env and are scrubbed from
 * everything printed.
 */
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { mkdtempSync, mkdirSync, readdirSync, chmodSync, existsSync, appendFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { Api, expiresAtMs, http, passwordSignIn, resolveBackend, scrub, STACK } from "./cloud-journey.ts";

const env = process.env;
const STAGING_PLATFORM = "https://cmux-platform-staging.debussy.workers.dev";
const tag = "joined start-chat";
const secrets: string[] = [];
const cleanups: Array<[string, () => Promise<void> | void]> = [];
const say = (line: string) => console.log(`${tag}: ${scrub(line, secrets)}`);
const summary = (line: string) => {
  if (env.GITHUB_STEP_SUMMARY) appendFileSync(env.GITHUB_STEP_SUMMARY, `${scrub(line, secrets)}\n`);
};

async function runCleanups() {
  while (cleanups.length) {
    const [what, fn] = cleanups.pop()!;
    try {
      await fn();
      say(`cleanup: ${what}`);
    } catch (e) {
      say(`cleanup FAILED: ${what}: ${(e as Error).message}`);
    }
  }
}
async function fail(why: string): Promise<never> {
  console.error(`${tag}: FAIL: ${scrub(why, secrets)}`);
  summary(`- joined placement: **FAIL**: ${why.slice(0, 400)}`);
  await runCleanups();
  process.exit(1);
}
for (const sig of ["SIGINT", "SIGTERM"] as const) process.on(sig, () => void fail(`got ${sig}`));

const cmux = env.CMUX_PATH || (await fail("CMUX_PATH (this pull request's cmux-tui) is not set"));
const acpmux = env.ACPMUX_PATH || (await fail("ACPMUX_PATH (this pull request's acpmux) is not set"));
const email = env.CMUX_DOGFOOD_STACK_EMAIL;
const password = env.CMUX_DOGFOOD_STACK_PASSWORD;
if (!email || !password) await fail("no CMUX_DOGFOOD_STACK_EMAIL/_PASSWORD (the agent test account)");
secrets.push(password!);
const backend = resolveBackend(env.TARGET || "staging");
const platform = (env.CMUX_PLATFORM_ORIGIN || STAGING_PLATFORM).replace(/\/$/, "");
const signed = await passwordSignIn(STACK[backend.stack], email!, password!);
secrets.push(signed.access, signed.refresh);
const run = env.GITHUB_RUN_ID || String(Date.now());
const name = `cmux-test-joined-${run}`;

// The platform and the CLI take a cmux install token, not the Stack session: run 46257241683's first
// `cmux machine placement status` with the Stack token answered 401 machine_join.unauthorized. Register an
// install, mint its token (600 s), and mint again whenever it has under two minutes left.
const stackApi = new Api(backend.api);
stackApi.bearer = signed.access;
const user = await stackApi.op("user.ensure", {}, `${name}-ensure`);
const pair = (await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"])) as CryptoKeyPair;
const jwk = await crypto.subtle.exportKey("jwk", pair.publicKey);
const inst = await stackApi.op("install.register", { public_jwk: { kty: "EC", crv: "P-256", x: jwk.x, y: jwk.y }, kind: "cli", name: `joined start-chat ${run}`, device_name: "joined start-chat", platform: "linux" }, `${name}-install`);
const userId = inst.user ?? user.id ?? user.user?.id;
cleanups.push(["install revoked", async () => {
  await stackApi.op("install.revoke", { install: inst.id }, `${name}-revoke-install`);
}]);
let access = "";
let accessUntil = 0;
async function mintAccess() {
  const ch = await http("POST", `${backend.api}/v1/auth/challenge`, { user: userId, install: inst.id }, {});
  if (ch.status !== 200) throw new Error(`install token: challenge HTTP ${ch.status}`);
  const sig = new Uint8Array(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, pair.privateKey, new TextEncoder().encode(`${ch.body.message_prefix}${ch.body.nonce}`)));
  const tok = await http("POST", `${backend.api}/v1/auth/token`, { user: userId, install: inst.id, nonce: ch.body.nonce, signature: Buffer.from(sig).toString("base64url") }, {});
  if (tok.status !== 200 || typeof tok.body.access_token !== "string") throw new Error(`install token: token HTTP ${tok.status}`);
  access = tok.body.access_token;
  secrets.push(access);
  accessUntil = expiresAtMs(Number(tok.body.expires_at));
  childEnv.CMUX_CLOUD_ACCESS_TOKEN = access;
}
async function freshAccess() {
  if (accessUntil - Date.now() < 120_000) await mintAccess();
}

// A private home: acpmux refuses a state dir that is not owner-only or has a writable ancestor.
const base = mkdtempSync(join(env.RUNNER_TEMP || tmpdir(), "joined-"));
chmodSync(base, 0o700);
const home = join(base, "home");
const podsDir = join(base, "pods");
mkdirSync(home, { mode: 0o700 });
mkdirSync(podsDir, { mode: 0o700 });
const childEnv: NodeJS.ProcessEnv = {
  ...env,
  CMUX_DOGFOOD_STACK_PASSWORD: "",
  CMUX_CLOUD_ACCESS_TOKEN: "",
  CMUX_CLOUD_API_URL: backend.api,
  CMUX_PLATFORM_ORIGIN: platform,
};

function sh(prog: string, args: string[], opts: { input?: string; timeoutMs?: number; env?: NodeJS.ProcessEnv } = {}) {
  const t0 = Date.now();
  const r = spawnSync(prog, args, { env: opts.env ?? childEnv, input: opts.input, encoding: "utf8", timeout: opts.timeoutMs ?? 120_000 });
  return { status: r.status, out: scrub(r.stdout ?? "", secrets), err: scrub(r.stderr ?? "", secrets), ms: Date.now() - t0 };
}
function lastJson(text: string): any {
  const t = text.trim();
  try {
    return JSON.parse(t);
  } catch {}
  for (let i = t.lastIndexOf("\n{"); i >= -1; i = t.lastIndexOf("\n{", i - 1)) {
    try {
      return JSON.parse(t.slice(i + 1));
    } catch {}
    if (i <= 0) break;
  }
  return undefined;
}
async function call(method: string, path: string, body?: unknown) {
  await freshAccess();
  const r = await fetch(`${platform}${path}`, {
    method,
    headers: { authorization: `Bearer ${access}`, ...(body === undefined ? {} : { "content-type": "application/json" }) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  const text = await r.text();
  let json: any;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: r.status, json, text: scrub(text, secrets).slice(0, 600) };
}

// 1. Preflight: the pods driver needs bwrap and a user systemd manager.
for (const tool of ["bwrap", "systemd-run"]) {
  if (sh("sh", ["-c", `command -v ${tool}`]).status !== 0) await fail(`${tool} is not installed on this runner (the pods driver needs it)`);
}
if (sh("systemctl", ["--user", "is-system-running"]).out.trim() === "" && sh("systemctl", ["--user", "show-environment"]).status !== 0) {
  await fail("no user systemd manager for this runner's user (the pods driver runs each slot as a user slice)");
}

// 2. Placement on, remembering what it was.
await freshAccess();
const before = sh(cmux, ["machine", "placement", "status", "--json"]);
const wasOn = lastJson(before.out)?.enabled === true;
say(`placement before: ${before.status === 0 ? (wasOn ? "on" : "off") : `unread (exit ${before.status}: ${before.err.slice(-300)})`}`);
const on = sh(cmux, ["machine", "placement", "on", "--json"]);
if (on.status !== 0) await fail(`placement on exited ${on.status}: ${(on.err || on.out).slice(-600)}`);
if (!wasOn) {
  cleanups.push(["placement off", () => {
    const off = sh(cmux, ["machine", "placement", "off", "--json"]);
    if (off.status !== 0) throw new Error(`exit ${off.status}: ${(off.err || off.out).slice(-300)}`);
  }]);
}
say("placement on");

// 3. Join this runner as the team's machine.
const mint = await call("POST", "/v1/machines/join-tokens", { label: `ci-joined-${run}`, ttlSeconds: 600 });
if (mint.status !== 200 || typeof mint.json?.token !== "string") await fail(`mint answered ${mint.status}: ${mint.text}`);
const token = mint.json.token as string;
secrets.push(token);
const joinTokenId = String(mint.json.joinTokenId ?? "");
const revokeAllOfThisRun = async () => {
  const list = await call("GET", "/v1/machines/credentials");
  if (list.status !== 200 || !Array.isArray(list.json?.machines)) throw new Error(`list answered ${list.status}: ${list.text}`);
  const ours = (list.json.machines as any[]).filter(
    (m) => m?.revoked === false && (m?.joinTokenId === joinTokenId || String(m?.label ?? "").includes(`ci-joined-${run}`) || String(m?.name ?? "").startsWith(name)),
  );
  for (const m of ours) {
    const r = await call("POST", `/v1/machines/credentials/${encodeURIComponent(String(m.machineId))}/revoke`);
    if (r.status >= 300) throw new Error(`revoke ${m.machineId} answered ${r.status}: ${r.text}`);
    say(`revoked ${m.machineId}`);
  }
};
cleanups.push(["revoke this run's machines", revokeAllOfThisRun]);
const acpEnv = { ...env, HOME: home, CMUX_DOGFOOD_STACK_PASSWORD: "", CMUX_DOGFOOD_STACK_EMAIL: "" };
const joined = sh(acpmux, ["host", "join", "--hub", platform, "--name", name, "--json"], { input: `${token}\n`, env: acpEnv, timeoutMs: 180_000 });
if (joined.status !== 0) await fail(`acpmux host join exited ${joined.status}: ${(joined.err || joined.out).slice(-800)}`);
const hostId = String(lastJson(joined.out)?.machine_id ?? lastJson(joined.out)?.machineId ?? "");
say(`joined as ${hostId || "(no id printed)"} in ${joined.ms} ms`);

// 4. The slot driver: pods, each joining with the hub's child token and running its own daemon.
const podInit = 'printf "%s\\n" "$CMUX_JOIN_TOKEN" | acpmux machine join --hub "$CMUX_JOIN_HUB"; unset CMUX_JOIN_TOKEN; exec acpmux daemon';
const binDir = join(acpmux, "..");
const serveArgs = [
  "machine", "hypervisor", "serve", "--source", "hub", "--driver", "pods", "--pods-dir", podsDir,
  "--pod-init", "/bin/sh", "--pod-init-arg", "-c", "--pod-init-arg", podInit,
  "--pod-bind", binDir,
  ...["PATH", "ANTHROPIC_BASE_URL", "CLAUDE_CODE_OAUTH_TOKEN"].flatMap((n) => ["--pod-env", n]),
];
const serveLog: string[] = [];
const serve: ChildProcess = spawn(acpmux, serveArgs, { env: { ...acpEnv, PATH: `${binDir}:${env.PATH}` }, stdio: ["ignore", "pipe", "pipe"] });
for (const s of [serve.stdout!, serve.stderr!]) s.on("data", (b) => serveLog.push(scrub(String(b), secrets)));
cleanups.push(["hypervisor stopped", async () => {
  if (serve.exitCode === null) {
    serve.kill("SIGTERM");
    await new Promise((r) => setTimeout(r, 5_000));
    if (serve.exitCode === null) serve.kill("SIGKILL");
  }
  console.log(`${tag}: hypervisor log (last 4000 chars):\n${serveLog.join("").slice(-4000)}`);
}]);
cleanups.push(["slots destroyed", () => {
  for (const slot of readdirSync(podsDir).filter((d) => !d.startsWith("."))) {
    // Only this run's pods dir's slots: a slot is the user slice cmux_pod_<slot> (`-` becomes `_`).
    const unit = `cmux_pod_${slot.replace(/-/g, "_")}.slice`;
    const r = sh("systemctl", ["--user", "stop", unit]);
    say(`stop ${unit}: exit ${r.status} ${r.err.slice(-200)}`);
  }
}]);

// 5. Capacity heartbeat: acpmux's daemon or the hypervisor reports every 40 s; give it two rounds.
const hbDeadline = Date.now() + 120_000;
let heartbeat = false;
while (Date.now() < hbDeadline) {
  if (serve.exitCode !== null) await fail(`hypervisor exited ${serve.exitCode}: ${serveLog.join("").slice(-1500)}`);
  const list = await call("GET", "/v1/machines/credentials");
  const me = (list.json?.machines as any[] | undefined)?.find((m) => m?.joinTokenId === joinTokenId);
  if (me?.lastHeartbeatAt || me?.lastHeartbeat || me?.capacity) {
    heartbeat = true;
    say(`capacity heartbeat seen (${JSON.stringify({ lastHeartbeatAt: me.lastHeartbeatAt, capacity: me.capacity })})`);
    break;
  }
  await new Promise((r) => setTimeout(r, 10_000));
}
if (!heartbeat) await fail("no capacity heartbeat from the joined host within 120 s");

// 6. Start a chat and wait for its reply.
let madeVm: string | undefined;
await freshAccess();
const api = new Api(backend.api);
api.bearer = access;
api.expiresAt = accessUntil;
api.remint = async () => {
  await mintAccess();
  return { token: access, expiresAt: accessUntil };
};
cleanups.push(["cloud machine deleted (if any)", async () => {
  if (madeVm) await api.deleteMachine(madeVm, `${name}-delete-${madeVm}`);
}]);
const t0 = Date.now();
const start = sh(cmux, ["cloud", "start-chat", "--name", name, "--no-focus", "--json", "--wait", "--prompt", "Reply with the single word OK."], { timeoutMs: 600_000 });
const seconds = (Date.now() - t0) / 1000;
say(`start-chat exit ${start.status} in ${seconds.toFixed(1)} s`);
const answer = lastJson(start.out);
const result = answer?.result ?? answer;
if (typeof result?.machine_id === "string" && !String(result?.placement ?? "").startsWith("joined")) madeVm = result.machine_id;
if (start.status !== 0) await fail(`start-chat exited ${start.status}: ${(start.err || start.out).slice(-1500)}`);
console.log(JSON.stringify({ placement: result?.placement, machine_id: result?.machine_id, session_id: result?.session_id, reply: String(result?.reply ?? "").slice(0, 200) }, null, 2));
const slots = existsSync(podsDir) ? readdirSync(podsDir).filter((d) => /^start-[0-9a-f]+$/.test(d)) : [];
const placement = String(result?.placement ?? "");
const reply = String(result?.reply ?? result?.turn?.text ?? "");
if (!placement.startsWith("joined")) await fail(`placement is ${JSON.stringify(placement)}, not joined (machine ${result?.machine_id})`);
if (slots.length === 0) await fail(`no start-<hex> slot in the pods dir (saw ${JSON.stringify(readdirSync(podsDir))})`);
if (!reply.trim()) await fail("no agent reply in start-chat's answer");
say(`PASS: placement ${placement}, slot ${slots[0]}, first reply in ${seconds.toFixed(1)} s`);
summary(`- joined placement: **PASS**: placement \`${placement}\`, slot \`${slots[0]}\`, first reply in ${seconds.toFixed(1)} s`);
await runCleanups();
