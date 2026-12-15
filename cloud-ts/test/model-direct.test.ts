import { afterAll, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import type { MachineDirectNeeded } from "@cloud-ts/protocol/ext/model-route";
import { MODEL_DIRECT_ENV, MODEL_LOGIN_NEEDED_CODE, MODEL_ROUTE_THREAD_ENV } from "@cloud-ts/protocol/ext/model-route";
import { createModelDirect } from "../apps/machine/src/model-direct.ts";
import { modelRoute } from "../server/control/src/features/model-route.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// A ChatGPT sign-in on a control plane the plan's backend does not answer (CLOUD_TS_CHATGPT_VIA=machine): the
// login goes to the thread's machine, whose agent holds it in memory and makes the calls itself.

const PLAN = "plan-token-SECRET-1";
const PLAN2 = "plan-token-SECRET-2";
const seen: { path: string; headers: Record<string, string> }[] = [];
let refuse = false;
const upstream = Bun.serve({
  port: 0,
  fetch(req) {
    const headers: Record<string, string> = {};
    req.headers.forEach((v, k) => (headers[k] = v));
    seen.push({ path: new URL(req.url).pathname, headers });
    if (refuse) return Response.json({ error: { message: "token revoked" } }, { status: 401 });
    return Response.json({ id: "r1", said: "from the plan" });
  },
});
const UP = `http://127.0.0.1:${upstream.port}`;

test("the relay puts a thread's login on its calls, takes only its own key, and asks when it holds none", async () => {
  const needed: MachineDirectNeeded[] = [];
  let t = 1000;
  const d = createModelDirect({ waitMs: 300, now: () => t });
  d.onNeeded = (n) => needed.push(n);
  try {
    // No marker: the env is the caller's own object, and nothing listens.
    const plain = { A: "1" };
    expect(d.env(plain)).toBe(plain);
    expect(d.env(undefined)).toBeUndefined();
    expect(d.port()).toBeUndefined();
    // A marker with no thread, or another family: the marker goes and no route is given.
    expect(d.env({ [MODEL_DIRECT_ENV]: "openai", KEEP: "1" })).toEqual({ KEEP: "1" });
    expect(d.env({ [MODEL_DIRECT_ENV]: "anthropic", [MODEL_ROUTE_THREAD_ENV]: "th_1" })).toEqual({ [MODEL_ROUTE_THREAD_ENV]: "th_1" });

    const env = d.env({ [MODEL_DIRECT_ENV]: "openai", [MODEL_ROUTE_THREAD_ENV]: "th_1", KEEP: "1" })!;
    expect(env.OPENAI_BASE_URL).toBe(`http://127.0.0.1:${d.port()}/t/th_1`);
    expect(env).toMatchObject({ KEEP: "1", [MODEL_ROUTE_THREAD_ENV]: "th_1" });
    expect(env[MODEL_DIRECT_ENV]).toBeUndefined();
    const call = (o: { key?: string; base?: string } = {}) =>
      fetch(`${o.base ?? env.OPENAI_BASE_URL}/responses?x=1`, { method: "POST", headers: { authorization: `Bearer ${o.key ?? env.OPENAI_API_KEY}`, "chatgpt-account-id": "someone-else", originator: "codex_cli_rs", "x-cloud-ts-thread": "th_1" }, body: "{}" });

    // Another key, or no thread of this relay: refused, and nothing is asked or passed on.
    expect((await call({ key: "wrong" })).status).toBe(401);
    expect((await call({ base: `http://127.0.0.1:${d.port()}/other` })).status).toBe(401);
    expect(needed).toEqual([]);
    expect(seen).toEqual([]);

    // No login held: asked for, and the call waits for it.
    const waiting = call();
    await Bun.sleep(50);
    expect(needed).toEqual([{ threadId: "th_1", reason: "missing" }]);
    d.set({ threadId: "th_1", family: "openai", upstream: `${UP}/codex/`, headers: { authorization: `Bearer ${PLAN}`, "chatgpt-account-id": "acct_1" }, expiresAt: 5000 });
    const r = await waiting;
    expect(r.status).toBe(200);
    expect(await r.json()).toEqual({ id: "r1", said: "from the plan" });
    expect(seen).toHaveLength(1);
    expect(seen[0]).toMatchObject({ path: "/codex/responses", headers: { authorization: `Bearer ${PLAN}`, "chatgpt-account-id": "acct_1", originator: "codex_cli_rs" } });
    expect(seen[0]!.headers["x-cloud-ts-thread"]).toBeUndefined();

    // Another thread's calls never get this one's login.
    const other = d.env({ [MODEL_DIRECT_ENV]: "openai", [MODEL_ROUTE_THREAD_ENV]: "th_2" })!;
    expect((await call({ base: other.OPENAI_BASE_URL })).status).toBe(401);
    expect(seen).toHaveLength(1);

    // Run out: asked again as expired; a fresh one reaches the same running harness.
    t = 6000;
    needed.length = 0;
    const late = call();
    await Bun.sleep(50);
    expect(needed).toEqual([{ threadId: "th_1", reason: "expired" }]);
    d.set({ threadId: "th_1", family: "openai", upstream: `${UP}/codex`, headers: { authorization: `Bearer ${PLAN2}` }, expiresAt: 9000 });
    expect((await late).status).toBe(200);
    expect(seen[1]!.headers.authorization).toBe(`Bearer ${PLAN2}`);
    expect(seen[1]!.headers["chatgpt-account-id"]).toBeUndefined();

    // The provider refuses it: passed on as it is, and said.
    refuse = true;
    needed.length = 0;
    expect((await call()).status).toBe(401);
    expect(needed).toEqual([{ threadId: "th_1", reason: "rejected" }]);
    refuse = false;

    // Forgotten: the next call waits, and answers 401 in the shape Codex shows when none comes.
    d.clear("th_1");
    const none = await call();
    expect(none.status).toBe(401);
    expect(JSON.stringify(await none.json())).toContain("no longer holds it");
    // A login for somewhere that is not https is not kept.
    d.set({ threadId: "th_1", family: "openai", upstream: "http://example.com/x", headers: { authorization: "Bearer x" } });
    expect((await call()).status).toBe(401);
  } finally {
    d.stop();
    seen.length = 0;
  }
});

// ---------- with a control plane and a machine ----------

const dataDir = tempDir("model-direct-");
const LOG = join(dataDir, "fake-acp.log");
const mr = modelRoute();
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

test("a Codex chat on a ChatGPT sign-in calls the plan's backend from its machine; the control plane's route is never used, and a refused sign-in ends the turn with the login code", async () => {
  process.env.CLOUD_TS_CODEX_ACP = `bun ${resolve(import.meta.dir, "fake-acp.ts")}`; // machines inherit it
  process.env.FAKE_ACP_LOG = LOG;
  process.env.FAKE_ACP_STATE = join(dataDir, "fake-acp");
  const env: Record<string, string> = { CLOUD_TS_CHATGPT_VIA: "machine", CLOUD_TS_CHATGPT_UPSTREAM: `${UP}/chatgpt`, CLOUD_TS_OPENAI_UPSTREAM: `${UP}/openai/v1`, CLOUD_TS_MODEL_LOGIN_WAIT_MS: "200" };
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [mr], env });
  env.CLOUD_TS_MODEL_ROUTE_URL = app.url;
  const said = (id: string) =>
    app!.control
      .events(id)
      .map((e) => e.ev)
      .filter((e) => e.t === "text")
      .map((e) => (e as { text: string }).text)
      .join("");
  const ended = (id: string, turns: number) => until(() => app!.control.events(id).filter((e) => e.ev.t === "turn_end").length >= turns);

  const r = await fetch(`${app.url}/v1/threads`, { method: "POST", body: JSON.stringify({ agent: "codex", prompt: "!model", credentials: { env: { CMUX_CHATGPT_ACCESS_TOKEN: PLAN, CMUX_CHATGPT_ACCOUNT_ID: "acct_7" }, expiresAt: Date.now() + 3600_000 } }) });
  if (r.status >= 300) throw new Error(`start: ${r.status} ${await r.text()}`);
  const t = ((await r.json()) as { thread: { id: string } }).thread;
  await ended(t.id, 1);
  expect(said(t.id)).toContain("model 200");
  expect(said(t.id)).toContain("from the plan");
  // The call went to the plan's backend with the sign-in and its account, from the machine's relay.
  expect(seen).toHaveLength(1);
  expect(seen[0]).toMatchObject({ path: "/chatgpt/responses", headers: { authorization: `Bearer ${PLAN}`, "chatgpt-account-id": "acct_7" } });
  // The harness itself had a loopback address and no sign-in: not in its env names' values, not on its command line.
  const spawn = readFileSync(LOG, "utf8").split("\n").filter((l) => l.startsWith("spawn ")).map((l) => JSON.parse(l.slice(6)) as { argv: string[]; thread: string | null; base: string | null }).find((s) => s.thread === t.id)!;
  expect(spawn.base).toMatch(new RegExp(`^http://127\\.0\\.0\\.1:\\d+/t/${t.id}$`));
  expect(spawn.argv.join(" ")).toContain(`base_url="${spawn.base}"`);
  expect(readFileSync(LOG, "utf8")).not.toContain(PLAN);
  expect(existsSync(join(dataDir, "fake-acp"))).toBe(true);

  // A fresh sign-in (the client refreshes it while the chat runs) reaches the running harness with no restart.
  const put = await fetch(`${app.url}/v1/model-route/threads/${t.id}/credentials`, { method: "PUT", body: JSON.stringify({ env: { CMUX_CHATGPT_ACCESS_TOKEN: PLAN2, CMUX_CHATGPT_ACCOUNT_ID: "acct_7" }, expiresAt: Date.now() + 3600_000 }) });
  expect(put.status).toBe(200);
  await fetch(`${app.url}/v1/threads/${t.id}/prompt`, { method: "POST", body: JSON.stringify({ text: "!model" }) }).then(async (x) => {
    if (x.status >= 300) throw new Error(`prompt: ${x.status} ${await x.text()}`);
  });
  await ended(t.id, 2);
  expect(seen).toHaveLength(2);
  expect(seen[1]!.headers.authorization).toBe(`Bearer ${PLAN2}`);
  expect(readFileSync(LOG, "utf8").split("\n").filter((l) => l.startsWith("spawn ") && l.includes(t.id))).toHaveLength(1);

  // The plan refuses it: the turn ends with the code a client shows its sign-in card for.
  refuse = true;
  await fetch(`${app.url}/v1/threads/${t.id}/prompt`, { method: "POST", body: JSON.stringify({ text: "!model" }) });
  const err = await until(() => app!.control.events(t.id).map((e) => e.ev).find((e) => e.t === "error" && (e as { code?: string }).code === MODEL_LOGIN_NEEDED_CODE));
  expect(err).toMatchObject({ details: { family: "openai", reason: "rejected" } });
  refuse = false;
  // Nothing of the sign-in is in the control plane's database.
  const db = readFileSync(join(dataDir, "control.sqlite"));
  expect(db.includes(PLAN)).toBe(false);
  expect(db.includes(PLAN2)).toBe(false);
});
