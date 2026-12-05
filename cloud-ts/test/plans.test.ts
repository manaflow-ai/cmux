import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import type { PlanResponse } from "@cloud-ts/protocol/ext/plan";
import { type Json, RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { grantRank, isCompanyEmail, planKey, recordOf, RESTRICTED } from "../server/control/src/features/plans.ts";
import { start } from "../server/control/src/main.ts";

// Plan gates: a Cloud v2 start runs as the person's cmux account, and that account's plan (read
// from the sign-in service's record, a fake one here) decides what it may run. Each refusal has
// the code the cmux app's Cloud start card already draws, from the control plane through the
// bridge to `_meta["cmux.cloud"].refusal`.

const ISSUER = "https://cmux-api.test/development";
const AUDIENCE = "api";
const OPERATOR = "operator-token";
const BRIDGE = resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts");
const dir = `/tmp/cloud-ts-plans-test-${process.pid}`;
const tokenFile = `${dir}/token.json`;

let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let stack: ReturnType<typeof Bun.serve>;
let key: CryptoKeyPair;
/** The fake sign-in service's records, by user id: its `client_read_only_metadata`, or "down" to fail the read. */
const records = new Map<string, Record<string, unknown> | "down">();
let stackReads = 0;

const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");
async function jwt(claims: Record<string, unknown>) {
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: AUDIENCE, exp: Math.floor(Date.now() / 1000) + 600, ...claims }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}
/** A person with `metadata` on their sign-in record (none: no record fields at all). */
async function person(id: string, metadata?: Record<string, unknown>, email = `${id}@example.com`) {
  if (metadata) records.set(id, metadata);
  return jwt({ sub: id, email, email_verified: true, name: id });
}

beforeAll(async () => {
  mkdirSync(dir, { recursive: true });
  key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  stack = Bun.serve({
    port: 0,
    fetch: (req) => {
      stackReads++;
      // Only the server key reads a record.
      if (req.headers.get("x-stack-secret-server-key") !== "server-key" || req.headers.get("x-stack-project-id") !== "proj") return new Response("no", { status: 401 });
      const id = decodeURIComponent(new URL(req.url).pathname.split("/").pop() ?? "");
      const r = records.get(id);
      if (r === "down") return new Response("down", { status: 500 });
      return Response.json({ id, client_read_only_metadata: r ?? {} });
    },
  });
  app = await start({
    port: 0,
    dataDir: `${dir}/control`,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: OPERATOR,
    env: {
      CLOUD_TS_JWT_ISSUER: ISSUER,
      CLOUD_TS_JWT_AUDIENCE: AUDIENCE,
      CLOUD_TS_JWT_JWKS_URL: `http://127.0.0.1:${jwks.port}/jwks.json`,
      CLOUD_TS_PLAN_ENTITLEMENTS: "on",
      CLOUD_TS_STACK_PROJECT_ID: "proj",
      CLOUD_TS_STACK_SECRET_SERVER_KEY: "server-key",
      CLOUD_TS_STACK_API_URL: `http://127.0.0.1:${stack.port}`,
      CLOUD_TS_PLAN_SWEEP_MS: "40",
      CLOUD_TS_PLAN_REFUSED_FRESH_MS: "60",
    },
  });
});
afterAll(() => {
  app.stop();
  jwks.stop(true);
  stack.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

type Body = { error?: string; code?: string; details?: Record<string, unknown> } & Record<string, unknown>;
async function api(method: string, path: string, token?: string, body?: unknown) {
  const r = await fetch(`${app.url}${path}`, {
    method,
    headers: { "content-type": "application/json", ...(token ? { authorization: `Bearer ${token}` } : {}) },
    body: body === undefined ? undefined : JSON.stringify(body),
  });
  return { status: r.status, j: (await r.json().catch(() => ({}))) as Body };
}

test("a record's plan is read as the current Cloud reads it", () => {
  const key = (m: Record<string, unknown>, company = false) => planKey(recordOf(m), company);
  expect(key({})).toBeNull();
  expect(key({ cmuxPlan: "pro" })).toBe("pro");
  expect(key({ cmuxNextPlan: "next_max" })).toBe("next_max");
  // The higher of the classic and the cmux NEXT plan.
  expect(key({ cmuxPlan: "pro", cmuxNextPlan: "next_plus" })).toBe("pro");
  expect(key({ cmuxPlan: "go", cmuxNextPlan: "next_pro" })).toBe("next_pro");
  // An entry plan is no paid plan.
  expect(key({ cmuxNextPlan: "next_intro" })).toBeNull();
  // The operator's grant wins over the paid plan, except that a lower paid grant never hides a paid Max.
  expect(key({ cmuxPlan: "go", cmuxVmPlan: "max" })).toBe("max");
  expect(key({ cmuxPlan: "max", cmuxVmPlan: "pro" })).toBe("max");
  // "free", a blank or an unknown grant is a restriction, also over a paid Max.
  expect(key({ cmuxPlan: "max", cmuxVmPlan: "free" })).toBe(RESTRICTED);
  expect(key({ cmuxPlan: "pro", cmuxVmPlan: "" })).toBe(RESTRICTED);
  expect(key({ cmuxPlan: "enterprise-deluxe" })).toBe(RESTRICTED);
  // A cmux NEXT grant is never hidden by a classic restriction.
  expect(key({ cmuxVmPlan: "free", cmuxNextVmPlan: "next_pro" })).toBe("next_pro");
  // A company account is Team, Max when its own plan is Max, and stays restricted when restricted.
  expect(key({}, true)).toBe("company");
  expect(key({ cmuxPlan: "max" }, true)).toBe("company_max");
  expect(key({ cmuxVmPlan: "free" }, true)).toBe(RESTRICTED);
  // Metadata a client could write is never read: only the fields above, from the read-only record.
  expect(key({ plan: "max", cmux_plan: "max" })).toBeNull();
  expect(grantRank("next_plus")).toBeLessThan(grantRank("next_pro"));
  expect(isCompanyEmail("a@manaflow.ai")).toBe(true);
  expect(isCompanyEmail("a@evil-manaflow.ai")).toBe(false);
  expect(isCompanyEmail("a@manaflow.ai.evil.test")).toBe(false);
});

test("no cmux account: 401 with the code the card offers Sign in for", async () => {
  const r = await api("POST", "/v1/plan/admit", undefined, { size: "sm" });
  expect(r.status).toBe(401);
  expect(r.j.code).toBe("not_signed_in");
});

test("an account with no plan is refused before any machine, and its thread says why", async () => {
  const t = await person("free-1");
  const admit = await api("POST", "/v1/plan/admit", t, { size: "sm" });
  expect(admit.status).toBe(402);
  expect(admit.j.code).toBe("cloud_plan_required");
  expect(admit.j.details?.plans).toEqual(["next_plus", "next_pro", "next_max"]);
  const plan = (await api("GET", "/v1/plan", t)).j as unknown as PlanResponse;
  expect(plan).toMatchObject({ enforced: true, planId: "none", limits: null, upgradePlan: "next_plus" });
  // The machines API is gated too.
  const machine = await api("POST", "/v1/machines", t, { size: "sm" });
  expect(machine.status).toBe(402);
  expect(machine.j.code).toBe("cloud_plan_required");
  // A thread asked for anyway ends in an `error` event with the code, and no machine.
  const made = await api("POST", "/v1/threads", t, { prompt: "hi", agent: "echo" });
  const id = (made.j.thread as { id: string }).id;
  let events: { ev: { t: string; code?: string } }[] = [];
  for (let i = 0; i < 100 && !events.some((e) => e.ev.t === "error"); i++) {
    await Bun.sleep(20);
    events = ((await api("GET", `/v1/threads/${id}/events`, t)).j.events ?? []) as typeof events;
  }
  expect(events.find((e) => e.ev.t === "error")?.ev.code).toBe("cloud_plan_required");
  expect(((await api("GET", "/v1/machines", t)).j.machines as unknown[]).length).toBe(0);
});

test("a plan includes machines up to its size; a larger one names the size and the plan with it", async () => {
  const t = await person("plus-1", { cmuxNextPlan: "next_plus" });
  expect((await api("POST", "/v1/plan/admit", t, { size: "md" })).status).toBe(200);
  const r = await api("POST", "/v1/plan/admit", t, { size: "lg" });
  expect(r.status).toBe(402);
  expect(r.j.code).toBe("cloud_size_locked");
  expect(r.j.details).toMatchObject({ needed: "lg", allowed: "md", upgrade_plan: "next_pro" });
  // Max includes the largest.
  const max = await person("max-1", { cmuxNextPlan: "next_max" });
  expect((await api("POST", "/v1/plan/admit", max, { size: "2xl" })).status).toBe(200);
});

test("machines at once: the plan's count, then a refusal that says to pause or delete one", async () => {
  const t = await person("plus-2", { cmuxNextPlan: "next_plus" });
  const first = await api("POST", "/v1/machines", t, { size: "sm" });
  expect(first.status).toBe(200);
  const id = (first.j.machine as { id: string }).id;
  const second = await api("POST", "/v1/plan/admit", t, { size: "sm" });
  expect(second.status).toBe(409);
  expect(second.j.code).toBe("cloud_machine_limit");
  expect(second.j.details).toMatchObject({ active: 1, max_active: 1, upgrade_plan: "next_pro" });
  expect((await api("POST", "/v1/machines", t, { size: "sm" })).j.code).toBe("cloud_machine_limit");
  // One more chat on the machine that runs needs nothing new.
  expect((await api("POST", "/v1/plan/admit", t, { machineId: id })).status).toBe(200);
  // Its running time is metered into the month's hours.
  let plan = (await api("GET", "/v1/plan", t)).j as unknown as PlanResponse;
  for (let i = 0; i < 100 && plan.usage.hoursUsed <= 0; i++) {
    await Bun.sleep(20);
    plan = (await api("GET", "/v1/plan", t)).j as unknown as PlanResponse;
  }
  expect(plan.usage).toMatchObject({ active: 1, saved: 1 });
  expect(plan.usage.hoursUsed).toBeGreaterThan(0);
  expect(plan.usage.periodEnd).toBeGreaterThan(Date.now());
  // Deleted: the next one is let in.
  expect((await api("POST", `/v1/machines/${id}/delete`, t)).status).toBe(200);
  expect((await api("POST", "/v1/plan/admit", t, { size: "sm" })).status).toBe(200);
});

test("the plan is kept between reads; a failed read keeps the last answer, and with none says unavailable", async () => {
  const t = await person("pro-1", { cmuxPlan: "pro" });
  expect((await api("POST", "/v1/plan/admit", t, { size: "lg" })).status).toBe(200);
  const reads = stackReads;
  records.set("pro-1", "down");
  // Fresh: answered from the copy, no read.
  expect((await api("POST", "/v1/plan/admit", t, { size: "lg" })).status).toBe(200);
  expect(stackReads).toBe(reads);
  // Never read and the service is down: unavailable, retryable, never "no plan".
  records.set("pro-2", "down");
  const down = await api("POST", "/v1/plan/admit", await person("pro-2"), { size: "sm" });
  expect(down.status).toBe(503);
  expect(down.j.code).toBe("cloud_plan_unavailable");
  expect(down.j.details?.retryable).toBe(true);
});

test("a person refused for want of a plan is let in soon after subscribing, not ten minutes later", async () => {
  const t = await person("free-4");
  expect((await api("POST", "/v1/plan/admit", t, { size: "sm" })).j.code).toBe("cloud_plan_required");
  // Web billing writes the plan on the record (nothing here does): the retry reads it again.
  records.set("free-4", { cmuxNextPlan: "next_pro" });
  let r = await api("POST", "/v1/plan/admit", t, { size: "lg" });
  for (let i = 0; i < 50 && r.status !== 200; i++) {
    await Bun.sleep(20);
    r = await api("POST", "/v1/plan/admit", t, { size: "lg" });
  }
  expect(r.status).toBe(200);
  expect((await api("GET", "/v1/plan", t)).j).toMatchObject({ planId: "next_pro" });
});

test("a company account is Team with no machine cap; an operator restriction still stands", async () => {
  const t = await person("staff-1", {}, "staff-1@manaflow.ai");
  expect((await api("GET", "/v1/plan", t)).j).toMatchObject({ planId: "team" });
  expect((await api("POST", "/v1/plan/admit", t, { size: "lg" })).status).toBe(200);
  const restricted = await person("staff-2", { cmuxVmPlan: "free" }, "staff-2@manaflow.ai");
  expect((await api("POST", "/v1/plan/admit", restricted, { size: "sm" })).j.code).toBe("cloud_plan_required");
});

test("only the operator pins a team's plan; the operator itself is never gated", async () => {
  const t = await person("free-2");
  const teamId = ((await api("GET", "/v1/plan", t)).j as unknown as PlanResponse).teamId!;
  // A customer cannot give itself a plan.
  expect((await api("PUT", `/v1/teams/${teamId}/plan`, t, { planId: "max" })).status).toBe(403);
  expect((await api("POST", "/v1/plan/admit", t, { size: "sm" })).j.code).toBe("cloud_plan_required");
  expect((await api("PUT", `/v1/teams/${teamId}/plan`, OPERATOR, { planId: "nope" })).status).toBe(400);
  expect((await api("PUT", `/v1/teams/${teamId}/plan`, OPERATOR, { planId: "max" })).status).toBe(200);
  expect((await api("POST", "/v1/plan/admit", t, { size: "2xl" })).status).toBe(200);
  expect((await api("PUT", `/v1/teams/${teamId}/plan`, OPERATOR, { planId: null })).status).toBe(200);
  expect((await api("POST", "/v1/plan/admit", t, { size: "sm" })).j.code).toBe("cloud_plan_required");
  expect((await api("GET", "/v1/plan", OPERATOR)).j).toMatchObject({ enforced: false });
  expect((await api("POST", "/v1/plan/admit", OPERATOR, { size: "2xl" })).status).toBe(200);
});

// ---------- through the bridge ----------

type Update = { sessionUpdate: string; _meta?: Json } & Json;
function bridge(env: Record<string, string>) {
  const proc = Bun.spawn(["bun", BRIDGE], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: { ...process.env, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: `${dir}/state`, ...env },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  const updates: Update[] = [];
  peer.onNotify = (method, params) => {
    if (method === "session/update") updates.push(params.update as Update);
  };
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  const open = async () => {
    await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    return (await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] })).sessionId;
  };
  const prompt = (sessionId: string, t: string) => peer.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text: t }] });
  const text = () =>
    updates
      .filter((u) => u.sessionUpdate === "agent_message_chunk")
      .map((u) => (u.content as { text?: string } | undefined)?.text ?? "")
      .join("");
  /** The last refusal the bridge said on the chat. */
  const refusal = () =>
    updates
      .filter((u) => u.sessionUpdate === "session_info_update")
      .map((u) => (u._meta?.["cmux.cloud"] as Json | undefined)?.refusal as { code: string; message: string; details?: Json } | null | undefined)
      .filter(Boolean)
      .at(-1);
  return { open, prompt, refusal, text, stop: () => proc.kill() };
}

test("the bridge passes a plan refusal to the page: its code and details on the chat, and no thread", async () => {
  const token = await person("free-3");
  writeFileSync(tokenFile, JSON.stringify({ access_token: token, expires_in: 600 }));
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await b.open();
    // The chat's answer is Cloud's words; nothing fails.
    expect((await b.prompt(sessionId, "hello")).stopReason).toBe("end_turn");
    expect(b.text()).toContain("no plan with Cloud machines");
    expect(b.refusal()).toMatchObject({ code: "cloud_plan_required", details: { plans: ["next_plus", "next_pro", "next_max"] } });
    expect(((await api("GET", "/v1/threads", token)).j.threads as unknown[]).length).toBe(0);
  } finally {
    b.stop();
  }
}, 30_000);

test("the bridge passes a size refusal, and a start the plan includes runs", async () => {
  const token = await person("plus-3", { cmuxNextPlan: "next_plus" });
  writeFileSync(tokenFile, JSON.stringify({ access_token: token, expires_in: 600 }));
  const big = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]), CMUX_CLOUD_V2_SIZE: "xl" });
  try {
    const sessionId = await big.open();
    expect((await big.prompt(sessionId, "hello")).stopReason).toBe("end_turn");
    expect(big.text()).toContain("does not include a 16 vCPU machine");
    expect(big.refusal()).toMatchObject({ code: "cloud_size_locked", details: { needed: "xl", allowed: "md", upgrade_plan: "next_pro" } });
  } finally {
    big.stop();
  }
  const ok = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) });
  try {
    const sessionId = await ok.open();
    expect((await ok.prompt(sessionId, "hello plan")).stopReason).toBe("end_turn");
    expect(ok.refusal()).toBeUndefined();
  } finally {
    ok.stop();
  }
}, 30_000);

test("cmux signed out: the bridge says not_signed_in, the code the card offers Sign in for", async () => {
  const b = bridge({ CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["false"]) });
  try {
    const sessionId = await b.open();
    expect((await b.prompt(sessionId, "anyone there")).stopReason).toBe("end_turn");
    expect(b.text()).toContain("Sign in to cmux to use Cloud v2");
    expect(b.refusal()).toMatchObject({ code: "not_signed_in" });
  } finally {
    b.stop();
  }
}, 30_000);
