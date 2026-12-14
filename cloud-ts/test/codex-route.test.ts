import { afterAll, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { MODEL_LOGIN_NEEDED_CODE, MODEL_ROUTE_THREAD_ENV, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { toOptions } from "../apps/machine/src/agents/options.ts";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { CODEX_ROUTE_PROVIDER, HARNESSES, CI_MODEL_STUB_FILE, codexRouteArgs, harnessCommand } from "../apps/machine/src/agents/registry.ts";
import { modelRoute } from "../server/control/src/features/model-route.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Codex on the person's own login (an OpenAI key, a ChatGPT plan). The login stays on the control plane; the
// session's env brings the model route, and the machine's agent points Codex at it.

const ROUTE = "https://cloud.example/v1/model/openai/v1";
const TOKEN = "cmr_route-token-SECRET";

test("a Codex session whose env brings the model route is started on that route, with no value on its command line", () => {
  const args = codexRouteArgs({ OPENAI_BASE_URL: `${ROUTE}/`, OPENAI_API_KEY: TOKEN, [MODEL_ROUTE_THREAD_ENV]: "th_1" });
  const values = args.filter((_, i) => i % 2 === 1);
  expect(args.filter((_, i) => i % 2 === 0).every((a) => a === "-c")).toBe(true);
  const t = `model_providers.${CODEX_ROUTE_PROVIDER}`;
  // The shape cmux launches Codex with on a login of the person's own (acpmux agent_credentials.rs).
  expect(values).toEqual([
    `model_provider="${CODEX_ROUTE_PROVIDER}"`,
    `${t}.name="${CODEX_ROUTE_PROVIDER}"`,
    `${t}.base_url="${ROUTE}"`,
    `${t}.env_key="OPENAI_API_KEY"`,
    `${t}.wire_api="responses"`,
    `${t}.requires_openai_auth=false`,
    `${t}.supports_websockets=false`,
    `${t}.env_http_headers.${MODEL_ROUTE_THREAD_HEADER}="${MODEL_ROUTE_THREAD_ENV}"`,
  ]);
  expect(args.join(" ")).not.toContain(TOKEN);
  expect(args.join(" ")).not.toContain("th_1");
});

test("a Codex session with no route in its own env keeps the machine's provider, and a base URL that is not one is not used", () => {
  expect(codexRouteArgs({})).toEqual([]);
  expect(codexRouteArgs({ OPENAI_API_KEY: "a key of the person's own, in the chat's environment" })).toEqual([]);
  expect(codexRouteArgs({ OPENAI_BASE_URL: ROUTE })).toEqual([]);
  expect(codexRouteArgs({ OPENAI_BASE_URL: `${ROUTE}" extra="x`, OPENAI_API_KEY: TOKEN })).toEqual([]);
  expect(codexRouteArgs({ OPENAI_BASE_URL: "file:///etc/passwd", OPENAI_API_KEY: TOKEN })).toEqual([]);
  // The warm process has no session env: its command is the adapter alone, also with an override in place.
  expect(harnessCommand(HARNESSES.codex, { CLOUD_TS_CODEX_ACP: "/x/codex-acp" })).toEqual(["/x/codex-acp"]);
  const own = harnessCommand(HARNESSES.codex, { CLOUD_TS_CODEX_ACP: "/x/codex-acp" }, { OPENAI_BASE_URL: ROUTE, OPENAI_API_KEY: TOKEN });
  expect(own.slice(0, 3)).toEqual(["/x/codex-acp", "-c", `model_provider="${CODEX_ROUTE_PROVIDER}"`]);
  // Claude takes a session's env in `session/new`: nothing is added to its command.
  expect(harnessCommand(HARNESSES.claude, { CLOUD_TS_CLAUDE_ACP: "/x/claude-acp" }, { ANTHROPIC_BASE_URL: "https://a", ANTHROPIC_AUTH_TOKEN: TOKEN })).toEqual(["/x/claude-acp"]);
});

test("the composer's modes reach the Codex adapter Cloud machines install (read-only, auto, full-access)", () => {
  // What @zed-industries/codex-acp 0.16 answers session/new with (trimmed).
  const st = { modes: { currentModeId: "auto", availableModes: [{ id: "read-only", name: "Read Only" }, { id: "auto", name: "Auto" }, { id: "full-access", name: "Full Access" }] } };
  const o = toOptions(st, HARNESSES.codex);
  expect(o.modeAliases).toEqual({ default: "auto", acceptEdits: "auto", plan: "read-only", bypassPermissions: "full-access" });
  expect(o.permissionMode).toBe("default");
  st.modes.currentModeId = "full-access";
  expect(toOptions(st, HARNESSES.codex).permissionMode).toBe("bypassPermissions");
});

// ---------- the control plane's side ----------

const mr = modelRoute();
const dataDir = tempDir("codex-route-");
const LOG = join(dataDir, "fake-acp.log");
const seen: { path: string; headers: Record<string, string> }[] = [];
let refuse = false;
const upstream = Bun.serve({
  port: 0,
  fetch(req) {
    const headers: Record<string, string> = {};
    req.headers.forEach((v, k) => (headers[k] = v));
    seen.push({ path: new URL(req.url).pathname, headers });
    if (refuse) return Response.json({ error: { message: "Incorrect API key provided" } }, { status: 401 });
    return Response.json({ id: "r1", model: "gpt-x", usage: { input_tokens: 1, output_tokens: 1 } });
  },
});
const UP = `http://127.0.0.1:${upstream.port}`;
const kept = { acp: process.env.CLOUD_TS_CODEX_ACP, log: process.env.FAKE_ACP_LOG, state: process.env.FAKE_ACP_STATE };
let app: Awaited<ReturnType<typeof start>> | undefined;
afterAll(() => {
  app?.stop();
  upstream.stop(true);
  for (const [k, v] of [["CLOUD_TS_CODEX_ACP", kept.acp], ["FAKE_ACP_LOG", kept.log], ["FAKE_ACP_STATE", kept.state]] as const)
    if (v === undefined) delete process.env[k];
    else process.env[k] = v;
  removeDir(dataDir);
});
const until = async <T>(f: () => T | undefined | false | null, ms = 15_000): Promise<T> => {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
};

test("a Codex thread started on the person's own login runs on the route, named as its thread, and the login stays on the control plane", async () => {
  process.env.CLOUD_TS_CODEX_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`; // machines inherit it
  process.env.FAKE_ACP_LOG = LOG;
  process.env.FAKE_ACP_STATE = join(dataDir, "fake-acp");
  // No platform credential: a machine is not booted with the route (as on the hosted backend).
  const env: Record<string, string> = { CLOUD_TS_OPENAI_UPSTREAM: `${UP}/openai/v1`, CLOUD_TS_CHATGPT_UPSTREAM: `${UP}/chatgpt`, CLOUD_TS_MODEL_LOGIN_WAIT_MS: "0" };
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [mr], env });
  env.CLOUD_TS_MODEL_ROUTE_URL = app.url;
  const KEY = "sk-own-openai-SECRET";
  const r = await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "codex", prompt: "hi", credentials: { env: { OPENAI_API_KEY: KEY } } }) });
  if (r.status >= 300) throw new Error(`start: ${r.status} ${await r.text()}`);
  const t = ((await r.json()) as { thread: { id: string } }).thread;
  const spawned = await until(() => {
    const lines = existsSync(LOG) ? readFileSync(LOG, "utf8").split("\n").filter((l) => l.startsWith("spawn ")) : [];
    return lines.map((l) => JSON.parse(l.slice(6)) as { argv: string[]; env: string[]; thread: string | null; base: string | null }).find((s) => s.thread === t.id);
  });
  const base = `${app.url}/v1/model/openai/v1`;
  expect(spawned.base).toBe(base);
  expect(spawned.env).toEqual(["OPENAI_BASE_URL", "OPENAI_API_KEY", MODEL_ROUTE_THREAD_ENV]);
  expect(spawned.argv).toEqual(codexRouteArgs({ OPENAI_BASE_URL: base, OPENAI_API_KEY: "x" }));
  expect(readFileSync(LOG, "utf8")).not.toContain(KEY);

  // The session's call, as Codex makes it on that provider. The route token is the machine's.
  const machineId = await until(() => app!.control.getThread(t.id)?.machineId);
  const token = mr.mint(machineId);
  const call = () => fetch(`${base}/responses`, { method: "POST", headers: { authorization: `Bearer ${token}`, [MODEL_ROUTE_THREAD_HEADER]: t.id, "content-type": "application/json" }, body: "{}" });
  expect((await call()).status).toBe(200);
  expect(seen.at(-1)).toMatchObject({ path: "/openai/v1/responses", headers: { authorization: `Bearer ${KEY}` } });
  expect(seen.at(-1)!.headers[MODEL_ROUTE_THREAD_HEADER]).toBeUndefined();

  // A key the provider refuses: the turn ends with the code a client shows its sign-in for, naming whose login it was.
  refuse = true;
  expect((await call()).status).toBe(401);
  refuse = false;
  const err = app.control.events(t.id).map((e) => e.ev).find((e) => e.t === "error" && (e as { code?: string }).code === MODEL_LOGIN_NEEDED_CODE) as { message: string; details: unknown } | undefined;
  expect(err).toMatchObject({ details: { family: "openai", reason: "rejected" } });
  expect(err!.message).toContain("OpenAI refused");
  expect(err!.message).not.toContain(KEY);

  // A ChatGPT sign-in sent for the same chat (a refresh, or a change of login): the plan's own backend, with its account.
  const put = await fetch(`${app.url}/v1/model-route/threads/${t.id}/credentials`, { method: "PUT", body: JSON.stringify({ env: { CMUX_CHATGPT_ACCESS_TOKEN: "plan-token-SECRET", CMUX_CHATGPT_ACCOUNT_ID: "acct_9" }, expiresAt: Date.now() + 60_000 }) });
  expect(put.status).toBe(200);
  expect((await call()).status).toBe(200);
  expect(seen.at(-1)).toMatchObject({ path: "/chatgpt/responses", headers: { authorization: "Bearer plan-token-SECRET", "chatgpt-account-id": "acct_9" } });
});

test("the proof's loopback model stub keeps the machine's own Codex provider over the route (run 48545134288)", () => {
  const home = mkdtempSync(join(tmpdir(), "codex-stub-home-"));
  const env = { OPENAI_BASE_URL: ROUTE, OPENAI_API_KEY: TOKEN, HOME: home };
  expect(codexRouteArgs(env)).not.toEqual([]);
  mkdirSync(dirname(join(home, CI_MODEL_STUB_FILE)), { recursive: true });
  writeFileSync(join(home, CI_MODEL_STUB_FILE), "http://127.0.0.1:41095\n");
  expect(codexRouteArgs(env)).toEqual([]);
  // A marker naming anything off the machine is no stub: the route stays.
  writeFileSync(join(home, CI_MODEL_STUB_FILE), "https://example.com:443\n");
  expect(codexRouteArgs(env)).not.toEqual([]);
});
