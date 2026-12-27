import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import type { StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import type { AccountUsage } from "@cloud-ts/protocol/ext/pricing";
import type { IncludedModels, InferenceRetention, InferenceStatus } from "@cloud-ts/protocol/ext/model-route";
import { INFERENCE_CONSENT_CODE, INFERENCE_LIMIT_CODE, INFERENCE_SPEND_CAP_CODE, INFERENCE_UNAVAILABLE_CODE, MODEL_ROUTE_ACCOUNT_HEADER, MODEL_ROUTE_THREAD_HEADER } from "@cloud-ts/protocol/ext/model-route";
import { CLOUD_OPS, cloudContext, parseArgs } from "../apps/cmux-bridge/src/cli-cloud.ts";
import { gateRefusal } from "../apps/cmux-bridge/src/refusals.ts";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { resolve } from "node:path";
import { tierRefusal } from "../server/control/src/features/model-route/tiers.ts";
import { jwtExpiry } from "../server/control/src/features/model-route/upstream.ts";
import { includedOffers } from "../server/control/src/features/model-route/offers.ts";
import { FEATURES } from "../server/control/src/features/index.ts";
import { start } from "../server/control/src/main.ts";

// The data tiers of included models on Cloud v2, against a fake cmux model router that keeps what the real one keeps
// (cmux-platform src/server/inference/RetainedTier.ts): zero data retention is the default; Particle-1, which only a
// provider that may retain data serves, runs only after the person agreed, inside a quota of its own; a quota or the
// spend cap ends the turn with a code the chat's card reads. No token is ever on the machine, and nothing is unlimited.

const ISSUER = "https://cmux-api.test/development";
const dir = `/tmp/cloud-ts-tiers-test-${process.pid}`;
const tokenFile = `${dir}/token.json`;
let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let key: CryptoKeyPair;

const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");
async function jwt(sub: string) {
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: "api", exp: Math.floor(Date.now() / 1000) + 600, sub, email: `${sub}@example.com`, email_verified: true }));
  const sig = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`));
  return `${head}.${body}.${b64(sig)}`;
}

const RESET = Date.UTC(2027, 0, 1);
// Separate wallets, with a single grant idempotency key space as on the platform.
const credits = { inference: 0, machine_minutes: 0, grants: new Set<string>() };
const balance = (kind: "inference" | "machine_minutes" = "inference") => ({ balance: credits[kind], granted: 0, spent: 0, expires_at: null });
const state = { consentAt: null as number | null, retainedUsed: 0, cap: 25, refuse: "" as "" | "quota" | "cap" | "zdr" | "down", puts: [] as unknown[], calls: [] as string[], spends: [] as { credits: number; apply?: boolean }[], pool: true, shop: true, twoKinds: false, checkouts: [] as unknown[], zdrKey: "" as "" | "temporary_shared" };
type Included = Exclude<IncludedModels, { state: "unavailable" }>;
let account: { included?: Partial<Included>; retention?: Partial<InferenceRetention>; unavailable?: boolean } = {};
const retention = (): InferenceRetention => ({
  available: true,
  providers: ["Particle"],
  models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
  consented_at: state.consentAt,
  team_required: false,
  team_enabled: false,
  can_manage_team: false,
  active: state.consentAt !== null,
  quota: [
    { kind: "five_hours", used_usd: state.retainedUsed, limit_usd: 12.5, resets_at: null },
    { kind: "week", used_usd: state.retainedUsed, limit_usd: 37.5, resets_at: null },
    { kind: "month", used_usd: state.retainedUsed, limit_usd: 100, resets_at: RESET },
  ],
  zdr_quota: [
    { kind: "five_hours", used_usd: 0.2, limit_usd: 2.5, resets_at: null },
    { kind: "week", used_usd: 0.2, limit_usd: 7.5, resets_at: null },
    { kind: "month", used_usd: 1, limit_usd: 20, resets_at: RESET },
  ],
  retained_multiplier: 5,
  estimated_prompts: { zdr: 200, retained: 1000 },
  overage: { available: true, cap_usd: state.cap, default_cap_usd: 25, max_cap_usd: 250, used_usd: 0, resets_at: RESET },
});
const included: IncludedModels = {
  state: "included",
  plan: "next_pro",
  plan_label: "Pro",
  models: [{ id: "particle-ai/particle-1", name: "Particle-1" }],
  monthly_usd: 13.64,
  daily_usd: 2.73,
  used_usd: 1,
  used_today_usd: 0.5,
  monthly_credits: 1_500,
  daily_credits: 300,
  used_credits: 110,
  used_today_credits: 55,
  resets_at: RESET,
};
const refuse = (status: number, code: string, message: string, details?: Record<string, unknown>) =>
  Response.json({ error: { code, message, type: "insufficient_quota", ...(details ? { details } : {}) } }, { status });
const router = Bun.serve({
  port: 0,
  async fetch(req) {
    const url = new URL(req.url);
    const auth = req.headers.get("authorization");
    if (!auth?.startsWith("Bearer ") || jwtExpiry(auth.slice(7)) === null) return Response.json({ error: { code: "auth.unauthorized", message: "sign in" } }, { status: 401 });
    if (url.pathname === "/v1/inference/included") return Response.json({ ...included, ...account.included, ...(state.zdrKey ? { zdr_key: state.zdrKey } : {}) });
    if (url.pathname === "/v1/inference/retention" && req.method === "GET")
      return account.unavailable ? new Response("unavailable", { status: 503 }) : Response.json({ ...retention(), ...account.retention });
    if (url.pathname === "/v1/inference/retention" && req.method === "PUT") {
      const b = (await req.json()) as { consent?: boolean; overage_cap_usd?: number | null };
      state.puts.push(b);
      if (typeof b.overage_cap_usd === "number" && b.overage_cap_usd > 250) return Response.json({ error: { code: "inference.invalid_request", message: "the cap for Pro is at most $250" } }, { status: 400 });
      if (b.consent !== undefined) state.consentAt = b.consent ? 1_800_000_000_000 : null;
      if (b.overage_cap_usd !== undefined) state.cap = b.overage_cap_usd ?? 25;
      return Response.json(retention());
    }
    if (url.pathname === "/v1/inference/credits")
      return Response.json({
        enabled: true,
        can_grant: true,
        can_buy: state.shop,
        balance: balance(),
        // A router that keeps machine minutes apart says that balance and its own packs of both kinds.
        ...(state.twoKinds
          ? {
              machine_minutes: { ...balance("machine_minutes"), expires_at: 1_900_000_000_000, minutes: credits.machine_minutes * 12, can_buy: state.shop },
              packs: [
                { id: "pack_10", kind: "inference", price_usd: 10, credits: 1050 },
                { id: "pack_minutes_10", kind: "machine_minutes", price_usd: 10, credits: 1050, minutes: 12_600 },
                { id: "pack_bad", kind: "machine_minutes", price_usd: 10, credits: 1050 },
                { id: "pack_unknown", kind: "unknown", price_usd: 10, credits: 1050 },
              ],
            }
          : {}),
      });
    if (url.pathname === "/v1/inference/credits/checkout") {
      const b = (await req.json()) as { pack: string };
      state.checkouts.push(b);
      return state.shop ? Response.json({ id: "cs_test_1", url: "https://checkout.stripe.com/c/pay/cs_test_1" }) : refuse(403, "credits.purchases_unavailable", "purchases are not available here");
    }
    if (url.pathname === "/v1/inference/credits/grant") {
      const b = (await req.json()) as { kind?: "inference" | "machine_minutes"; credits: number; key: string };
      const kind = b.kind ?? "inference";
      const granted = !credits.grants.has(b.key);
      if (granted) credits[kind] += b.credits;
      credits.grants.add(b.key);
      return Response.json({ granted, balance: balance(kind) });
    }
    if (url.pathname === "/v1/inference/credits/spend") {
      const b = (await req.json()) as { credits: number; apply?: boolean };
      state.spends.push(b);
      // A platform with no pool of machine minutes takes nothing when asked to add them itself.
      if (b.apply && !state.pool) return refuse(403, "credits.machine_time_not_metered", "machine time is not metered here; nothing was taken");
      const spent = Math.min(b.credits, credits.machine_minutes);
      credits.machine_minutes -= spent;
      return Response.json({ spent, minutes: spent * 12, balance: balance("machine_minutes"), ...(b.apply ? { applied: true } : {}) });
    }
    if (url.pathname === "/v1/inference/pinned/v1/messages") {
      const body = (await req.json()) as { model: string };
      state.calls.push(body.model);
      if (state.consentAt === null) return refuse(403, "inference.retention.consent_needed", "Particle-1 runs on a provider that may retain and use prompts and outputs. Agree first.");
      if (state.refuse === "quota")
        return refuse(402, "inference.retained.window", "you used the Particle usage included with Pro for these 5 hours", { limit_usd: 4, window_hours: 5, resets_at: RESET });
      if (state.refuse === "zdr") return refuse(402, "inference.included.window", "you used your included model usage for the last 5 hours", { limit_usd: 2.5, window_hours: 5, resets_at: RESET });
      // No provider can take it now (the router's words; cmux's own balance with a provider, or its queue).
      if (state.refuse === "down") return refuse(503, "inference.included.unavailable", "included models are briefly unavailable; use your own login, or try again later");
      if (state.refuse === "cap") return refuse(402, "inference.overage.cap_reached", "you reached your $25 spend cap for this month", { cap_usd: 25, resets_at: RESET });
      return Response.json({ type: "message", model: body.model, content: [{ type: "text", text: "ok" }], usage: { input_tokens: 30, output_tokens: 2 } });
    }
    return new Response("no such fake route", { status: 404 });
  },
});
const env: Record<string, string | undefined> = {
  CLOUD_TS_JWT_ISSUER: ISSUER,
  CLOUD_TS_JWT_AUDIENCE: "api",
  CLOUD_TS_JWT_TEAM_CLAIM: "team",
  CLOUD_TS_SIGNUP: "open",
  CLOUD_TS_INCLUDED_UPSTREAM: `http://127.0.0.1:${router.port}/v1/inference`,
  // Only the retained provider is offered here: a chat with no login of its own runs Claude Code on Particle-1.
  CLOUD_TS_INCLUDED_MODEL: "particle-ai/particle-1",
};

beforeAll(async () => {
  mkdirSync(dir, { recursive: true });
  key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  env.CLOUD_TS_JWT_JWKS_URL = `http://127.0.0.1:${jwks.port}/jwks.json`;
  app = await start({ port: 0, dataDir: `${dir}/control`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "operator-token", env });
  env.CLOUD_TS_MODEL_ROUTE_URL = app.url;
});
afterAll(() => {
  app.stop();
  jwks.stop(true);
  router.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

async function until<T>(f: () => T | undefined | false | null | Promise<T | undefined | false | null>, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}
const as = (token: string) => ({ authorization: `Bearer ${token}` });
const get = async <T>(token: string, path: string, extra: Record<string, string> = {}) => (await (await fetch(`${app.url}${path}`, { headers: { ...as(token), ...extra } })).json()) as T;
const fromMachine = (thread: ThreadInfo) =>
  app.control.exec(thread.machineId!, [
    "/bin/sh",
    "-c",
    `curl -sS -w '\\n%{http_code}' "$ANTHROPIC_BASE_URL/v1/messages" -H "authorization: Bearer $ANTHROPIC_AUTH_TOKEN" -H "${MODEL_ROUTE_THREAD_HEADER}: ${thread.id}" -H "content-type: application/json" -d '{"model":"claude-sonnet-5-5","max_tokens":64,"messages":[{"role":"user","content":"hi"}]}'`,
  ]);
const errorsOf = async (token: string, id: string) =>
  (await get<{ events: StoredEvent[] }>(token, `/v1/threads/${id}/events?since=0`)).events.map((e) => e.ev).filter((e) => e.t === "error") as { t: "error"; message: string; code?: string; details?: Record<string, unknown> }[];

test("the router's refusals in the card's codes", () => {
  const body = (code: string, details?: Record<string, unknown>) => JSON.stringify({ error: { code, message: "words", ...(details ? { details } : {}) } });
  expect(tierRefusal(403, body("inference.retention.consent_needed"))).toEqual({ code: INFERENCE_CONSENT_CODE, message: "words", details: { reason: "consent" } });
  expect(tierRefusal(403, body("inference.retention.team_off"))?.details).toEqual({ reason: "team" });
  const exhausted = { zdr_trial_exhausted: true, zdr_trial_limit: 7, zdr_trial_used: 7 };
  expect(tierRefusal(403, body("inference.retention.consent_needed", exhausted))?.details).toEqual({ reason: "consent", ...exhausted });
  expect(tierRefusal(403, body("inference.retention.team_off", exhausted))?.details).toEqual({ reason: "team", ...exhausted });
  expect(tierRefusal(429, body("inference.free.daily_total"))).toEqual({ code: INFERENCE_UNAVAILABLE_CODE, message: "words", details: { retryable: true } });
  expect(tierRefusal(402, body("inference.retained.window", { window_hours: 168, limit_usd: 18, resets_at: 5 }))).toEqual({
    code: INFERENCE_LIMIT_CODE,
    message: "words",
    details: { tier: "retained", window_hours: 168, resets_at: 5, limit_usd: 18 },
  });
  expect(tierRefusal(402, body("inference.retained.reached", { resets_at: 9 }))?.details).toEqual({ tier: "retained", resets_at: 9 });
  for (const c of ["inference.included.reached", "inference.included.daily_spend", "inference.included.daily_limit"]) expect(tierRefusal(402, body(c))).toMatchObject({ code: INFERENCE_LIMIT_CODE, details: { tier: "zdr" } });
  for (const c of ["inference.overage.cap_reached", "inference.spend_cap.reached", "inference.member_budget.reached"]) expect(tierRefusal(402, body(c, { cap_usd: 25 }))).toEqual({ code: INFERENCE_SPEND_CAP_CODE, message: "words", details: { cap_usd: 25 } });
  // Anything else is the harness's to read: an upstream's own 429, a body that is not the router's, a served call.
  expect(tierRefusal(429, body("inference.rate_limited"))).toBeNull();
  expect(tierRefusal(402, "not json")).toBeNull();
  expect(tierRefusal(200, body("inference.included.reached"))).toBeNull();
  // The bridge passes these codes to the page as they are.
  expect(gateRefusal({ code: INFERENCE_LIMIT_CODE, message: "m", details: { tier: "retained" } })).toEqual({ code: INFERENCE_LIMIT_CODE, message: "m", details: { tier: "retained" } });
});

test("a chat with no login: agreement first, then Particle; a quota or the cap ends the turn in the card's code", async () => {
  const token = await jwt("tiers-1");
  // Before the person's cmux handed a token on, nothing is known of them.
  expect(await get<InferenceStatus>(token, "/v1/model-route/inference")).toEqual({ state: "unavailable", reason: "signed_out" });
  // A client with no live connection hands the account token with the request; it is kept for the model calls.
  const st = await get<InferenceStatus>(token, "/v1/model-route/inference", { [MODEL_ROUTE_ACCOUNT_HEADER]: token });
  expect(st).toMatchObject({
    state: "included",
    tier: "zdr",
    default: { agent: "claude", model: "particle-ai/particle-1", tier: "retained", consent_needed: true },
    // The picker's first entry for a Cloud chat, as people read it: never the agent that runs it.
    offer: [{ id: "included:particle-ai/particle-1", agent: "claude", model: "particle-ai/particle-1", name: "Particle-1", provider: "Particle", tier: "retained", rank: 0, preselect: "no_login" }],
    retention: { available: true, providers: ["Particle"], consented_at: null, active: false },
  });
  // Every quota is a number: nothing is unlimited.
  if (st.state === "unavailable" || !st.retention) throw new Error("no retention");
  expect(st.retention.quota.every((q) => Number.isFinite(q.limit_usd) && q.limit_usd > 0)).toBe(true);
  expect(st.retention.overage.cap_usd).toBeLessThanOrEqual(st.retention.overage.max_cap_usd);
  // Capabilities carry the same answer and the codes.
  const caps = await get<Capabilities>(token, "/v1/capabilities");
  expect(caps.inference).toMatchObject({ state: "included", tier: "zdr", default: { consent_needed: true } });
  expect(caps.refusalCodes).toEqual(expect.arrayContaining([INFERENCE_LIMIT_CODE, INFERENCE_SPEND_CAP_CODE, INFERENCE_CONSENT_CODE]));

  const res = await fetch(`${app.url}/v1/threads`, { method: "POST", headers: { ...as(token), "content-type": "application/json" }, body: JSON.stringify({ agent: "echo", prompt: "hello" }) });
  const { thread } = (await res.json()) as { thread: ThreadInfo };
  const ready = await until(() => {
    const t = app.control.getThread(thread.id);
    return t?.machineId && (t.marks.turn_end !== undefined || t.status === "error") ? t : null;
  });

  // Not agreed: the router refuses, the harness gets its 403, and the thread says why in the card's code.
  const first = await until(async () => {
    const out = await fromMachine(ready);
    return out.stdout.trim().endsWith("403") ? out : null;
  });
  expect(first.stdout).toContain("inference.retention.consent_needed");
  expect(state.calls).toEqual(["particle-ai/particle-1"]);
  expect((await errorsOf(token, thread.id)).map((e) => [e.code, e.details])).toEqual([[INFERENCE_CONSENT_CODE, { reason: "consent" }]]);
  // A second refusal of the same kind within the minute is not said again.
  await fromMachine(ready);
  expect((await errorsOf(token, thread.id)).length).toBe(1);

  // Agreeing: only the known fields reach the router, and the answer is the router's.
  const put = (body: unknown) => fetch(`${app.url}/v1/model-route/retention`, { method: "PUT", headers: { ...as(token), "content-type": "application/json" }, body: JSON.stringify(body) });
  expect((await put({})).status).toBe(400);
  expect((await put({ consent: "yes" })).status).toBe(400);
  const agreed = await put({ consent: true, team: "other", user: "someone-else" });
  expect(agreed.status).toBe(200);
  expect(((await agreed.json()) as InferenceRetention).active).toBe(true);
  expect(state.puts).toEqual([{ consent: true }]);
  expect((await get<InferenceStatus>(token, "/v1/model-route/inference")) as unknown).toMatchObject({ tier: "retained", default: { consent_needed: false } });
  expect((await fromMachine(ready)).stdout.trim().endsWith("200")).toBe(true);

  // The retained quota's 5 hours used: `cloud_inference_limit` with the tier, the window and the reset.
  state.refuse = "quota";
  expect((await fromMachine(ready)).stdout.trim().endsWith("402")).toBe(true);
  expect((await errorsOf(token, thread.id)).at(-1)).toMatchObject({
    code: INFERENCE_LIMIT_CODE,
    details: {
      tier: "retained",
      window_hours: 5,
      limit_usd: 4,
      resets_at: RESET,
      // What a page offers: zero data retention or the next plan. The retained tier is never sold.
      limit: { kind: "inference_retained", scope: "person", plan: "next_pro", unit: "usd", limit: 4, window_hours: 5, resets_at: RESET, upgrade_to: "next_max", switch_to: "zdr" },
    },
  });
  expect((await errorsOf(token, thread.id)).at(-1)!.details!.limit).not.toHaveProperty("credits");
  // The zero-data-retention allowance used: the next plan, and credits that can be bought.
  state.refuse = "zdr";
  expect((await fromMachine(ready)).stdout.trim().endsWith("402")).toBe(true);
  expect((await errorsOf(token, thread.id)).at(-1)).toMatchObject({
    code: INFERENCE_LIMIT_CODE,
    details: { tier: "zdr", limit: { kind: "inference_zdr", scope: "person", plan: "next_pro", window_hours: 5, limit: 2.5, upgrade_to: "next_max", credits: { kind: "inference", balance: 0, can_buy: true } } },
  });
  // Already in shared-data mode here, so it is not offered again; revoked, the same limit says "5x more".
  expect((await errorsOf(token, thread.id)).at(-1)!.details!.limit).not.toHaveProperty("switch_to");
  // The spend cap: `cloud_spend_cap`.
  state.refuse = "cap";
  expect((await fromMachine(ready)).stdout.trim().endsWith("402")).toBe(true);
  expect((await errorsOf(token, thread.id)).at(-1)).toMatchObject({ code: INFERENCE_SPEND_CAP_CODE, details: { cap_usd: 25, resets_at: RESET, limit: { kind: "spend_cap", limit: 25 } } });
  // No provider can take the call now: a code of its own that is none of the person's limits, with no `limit` to act
  // on, said once in fixed words; the same message passes later.
  state.refuse = "down";
  expect((await fromMachine(ready)).stdout.trim().endsWith("503")).toBe(true);
  const down = (await errorsOf(token, thread.id)).at(-1)!;
  expect(down).toMatchObject({ code: INFERENCE_UNAVAILABLE_CODE, message: "Included models are briefly unavailable — use your own login or try again later.", details: { retryable: true } });
  expect(down.details).not.toHaveProperty("limit");
  expect(tierRefusal(503, JSON.stringify({ error: { code: "provider.unavailable" } }))).toBeNull();
  state.refuse = "";
  expect((await fromMachine(ready)).stdout.trim().endsWith("200")).toBe(true);
  // Machine-minute credits where the control plane meters machine time itself: the minutes are its own to add, so
  // the router is not asked to.
  credits.machine_minutes = 25;
  const redeemed = await fetch(`${app.url}/v1/model-route/credits/redeem`, { method: "POST", headers: { ...as(token), "content-type": "application/json" }, body: JSON.stringify({ credits: 10 }) });
  expect(await redeemed.json()).toMatchObject({ spent: 10, minutes: 120 });
  expect(state.spends.at(-1)).not.toHaveProperty("apply");
  credits.machine_minutes = 0;
  // A cap past the plan's maximum is the router's 400, passed on.
  expect((await put({ overage_cap_usd: 1_000 })).status).toBe(400);
  // Another person reads nothing of this one: no token of theirs was handed on.
  expect(await get<InferenceStatus>(await jwt("tiers-2"), "/v1/model-route/inference")).toEqual({ state: "unavailable", reason: "signed_out" });
});

test("a chat started by a command with no model login: the command hands the account token on, and the chat's model call is served as the person", async () => {
  state.consentAt = 1;
  state.refuse = "";
  const token = await jwt("tiers-start");
  // Nothing of this person is held: a model call of theirs would be told to sign in.
  expect(await get<InferenceStatus>(token, "/v1/model-route/inference")).toEqual({ state: "unavailable", reason: "signed_out" });
  // Only an account token is kept, and nothing of it is answered.
  const hand = (t: string) => fetch(`${app.url}/v1/model-route/account`, { method: "PUT", headers: { ...as(token), [MODEL_ROUTE_ACCOUNT_HEADER]: t } });
  expect((await hand("not-a-token")).status).toBe(400);
  expect((await fetch(`${app.url}/v1/model-route/account`, { method: "PUT", headers: as(token) })).status).toBe(400);
  expect(await get<InferenceStatus>(token, "/v1/model-route/inference")).toEqual({ state: "unavailable", reason: "signed_out" });

  writeFileSync(tokenFile, JSON.stringify({ access_token: token, expires_in: 600 }));
  const c = cloudContext({ CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]), CMUX_CLOUD_V2_STATE: `${dir}/cli-start-state` });
  try {
    const started = await CLOUD_OPS.find((o) => o.tool === "cloud_start_chat")!.run(c, { prompt: "hello", agent: "echo", model_login: false, github_login: false, wait: true, timeout: 30 });
    expect(started).toMatchObject({ state: "ended", stop: "end_turn" });
    const thread = app.control.getThread(String(started.thread_id))!;
    const calls = state.calls.length;
    const out = await until(async () => {
      const o = await fromMachine(thread);
      return o.stdout.trim().endsWith("200") ? o : null;
    });
    expect(out.stdout).toContain('"text":"ok"');
    expect(state.calls.length).toBeGreaterThan(calls);
    // Kept as theirs: a later read needs no token handed with it.
    expect((await get<InferenceStatus>(token, "/v1/model-route/inference")).state).toBe("included");
  } finally {
    c.auth.close();
  }
});

test("credit commands reject ambiguous or unknown wallet and pack selectors", () => {
  const buy = CLOUD_OPS.find((op) => op.tool === "cloud_inference_credits_buy")!;
  const grant = CLOUD_OPS.find((op) => op.tool === "cloud_inference_credits_grant")!;
  expect(() => parseArgs(buy, ["--pack", "pack_10", "--kind", "unknown"])).toThrow();
  expect(() => parseArgs(buy, ["--pack", "pack_minutes_10", "--pack", "pack_25"])).toThrow();
  expect(() => parseArgs(buy, ["--pack", "pack_minutes_1"])).toThrow();
  expect(() => parseArgs(grant, ["--credits", "1", "--kind", "machine_minutes", "--kind", "inference"])).toThrow();
  expect(() => parseArgs(grant, ["--credits", "1", "--kind", "unknown"])).toThrow();
});

test("the control plane preserves explicit wallet choices and refuses malformed or conflicting kinds before checkout", async () => {
  const token = await jwt("tiers-credits");
  const send = (path: string, body: object) => fetch(`${app.url}/v1/model-route/credits/${path}`, {
    method: "POST",
    headers: { ...as(token), [MODEL_ROUTE_ACCOUNT_HEADER]: token, "content-type": "application/json" },
    body: JSON.stringify(body),
  });
  const form = { pack: "pack_25", success_url: "https://cmux.com/", cancel_url: "https://cmux.com/" };
  for (const kind of ["inference", "machine_minutes"]) {
    const request = { ...form, kind };
    expect((await send("checkout", request)).status).toBe(200);
    expect(state.checkouts.at(-1)).toEqual(request);
  }
  const before = state.checkouts.length;
  for (const kind of ["unknown", "", null, false]) {
    expect((await send("checkout", { ...form, kind })).status).toBe(400);
    expect((await send("grant", { credits: 100, key: "bad-grant", kind })).status).toBe(400);
  }
  expect((await send("checkout", { ...form, pack: "pack_minutes_25", kind: "inference" })).status).toBe(400);
  expect(state.checkouts).toHaveLength(before);
  expect(credits.grants.has("bad-grant")).toBe(false);
});

test("the commands: status, agreeing only with --yes, taking it back, the cap", async () => {
  state.consentAt = null;
  state.puts.length = 0;
  writeFileSync(tokenFile, JSON.stringify({ access_token: await jwt("tiers-cli"), expires_in: 600 }));
  const c = cloudContext({ CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]), CMUX_CLOUD_V2_STATE: `${dir}/cli-state` });
  const run = (tool: string, a: Record<string, unknown> = {}) => CLOUD_OPS.find((o) => o.tool === tool)!.run(c, a);
  try {
    expect(await run("cloud_inference_status")).toMatchObject({
      ok: true,
      state: "included",
      tier: "zdr",
      plan: "next_pro",
      zdr: { monthly_usd: 13.64, used_usd: 1 },
      retained: { available: true, providers: ["Particle"], agreed: false, active: false },
      overage: { cap_usd: 25, max_cap_usd: 250 },
    });
    // A deployment whose zero data retention route runs on another kind of key for now says so, and only then.
    expect(await run("cloud_inference_status")).not.toHaveProperty("zdr_key");
    state.zdrKey = "temporary_shared";
    expect(await run("cloud_inference_status")).toMatchObject({ ok: true, zdr_key: "temporary_shared" });
    state.zdrKey = "";
    account = { included: { plan: "free", zdr_trial: { limit: 7, used: 1, remaining: 6 } }, retention: { free: true } };
    try {
      expect(await run("cloud_inference_status")).toMatchObject({ plan: "free", zdr_trial: { limit: 7, used: 1, remaining: 6 }, retained: { free: true } });
    } finally {
      account = {};
    }
    // Without --yes: what would be agreed to, and nothing sent.
    const asked = await run("cloud_inference_consent");
    expect(asked).toMatchObject({ ok: false, code: "inference.consent.unconfirmed" });
    expect(String(asked.error)).toContain("cmux and Particle may retain your prompts and outputs and use them to train and improve models");
    expect(state.puts).toEqual([]);
    account.unavailable = true;
    try {
      await expect(run("cloud_inference_consent", { yes: true })).rejects.toMatchObject({ code: "inference.retention.unavailable" });
      expect(state.puts).toEqual([]);
    } finally {
      account = {};
    }
    expect(await run("cloud_inference_consent", { yes: true })).toMatchObject({ ok: true, agreed: true, active: true });
    expect(await run("cloud_inference_status")).toMatchObject({ tier: "retained", retained: { agreed: true } });
    expect(await run("cloud_inference_consent", { revoke: true })).toMatchObject({ ok: true, agreed: false, active: false });
    expect(await run("cloud_inference_cap", { usd: "40" })).toMatchObject({ ok: true, overage: { cap_usd: 40 } });
    expect(state.puts).toEqual([{ consent: true }, { consent: false }, { overage_cap_usd: 40 }]);
    await expect(run("cloud_inference_cap", { usd: "0" })).rejects.toMatchObject({ code: "usage" });
    await expect(run("cloud_inference_cap", { usd: "1000" })).rejects.toBeDefined();
    await expect(run("cloud_inference_team", {})).rejects.toMatchObject({ code: "usage" });

    // Credits: both kinds, a grant once per key, and the account area's one answer.
    expect(await run("cloud_inference_credits")).toMatchObject({ ok: true, enabled: true, balance: { balance: 0 } });
    expect(await run("cloud_inference_credits_grant", { credits: 1000, key: "k1" })).toMatchObject({ granted: true, balance: { balance: 1000 } });
    expect(await run("cloud_inference_credits_grant", { credits: 1000, key: "k1" })).toMatchObject({ granted: false, balance: { balance: 1000 } });
    const usage = (await run("cloud_account_usage")) as unknown as AccountUsage;
    expect(usage.plan).toEqual({ id: "next_pro", label: "Pro", price_usd: 50, upgrade_to: "next_max" });
    // Two meters that read the same way, each the person's own: the retained one is five times the other.
    expect(usage.bars.map((b) => [b.kind, b.scope, b.limit, b.window_hours ?? null])).toEqual([
      ["inference_zdr", "person", 2.5, 5],
      ["inference_zdr", "person", 7.5, 168],
      ["inference_zdr", "person", 20, null],
      ["inference_retained", "person", 12.5, 5],
      ["inference_retained", "person", 37.5, 168],
      ["inference_retained", "person", 100, null],
    ]);
    expect(usage.retained_multiplier).toBe(5);
    expect(usage.estimated_prompts).toEqual({ zdr: 200, retained: 1000 });
    // Nothing is unlimited: every bar has a positive, finite limit.
    expect(usage.bars.every((b) => Number.isFinite(b.limit) && b.limit > 0)).toBe(true);
    expect(usage.credits).toMatchObject({ balance: 1000, expires_at: null });
    expect(usage.packs.map((p) => p.id)).toEqual(["pack_10", "pack_25", "pack_100"]);
    // A router with one balance says no machine minutes of their own; one that keeps them apart says the balance in
    // minutes and its own packs, each with its kind (one that names no minutes is not offered).
    expect(usage.machine_credits).toBeUndefined();
    const grant = CLOUD_OPS.find((op) => op.tool === "cloud_inference_credits_grant")!;
    const machine = parseArgs(grant, ["--credits", "100", "--kind", "machine_minutes", "--key", "k2"]).args;
    expect(await grant.run(c, machine)).toMatchObject({ granted: true, balance: { balance: 100 } });
    expect(await grant.run(c, machine)).toMatchObject({ granted: false, balance: { balance: 100 } });
    state.twoKinds = true;
    const two = (await run("cloud_account_usage")) as unknown as AccountUsage;
    state.twoKinds = false;
    expect(two.credits.balance).toBe(1000);
    expect(two.machine_credits).toEqual({ minutes: 1200, can_buy: true, expires_at: 1_900_000_000_000 });
    expect(await run("cloud_inference_credits_redeem", { credits: 150 })).toMatchObject({ spent: 100, minutes: 1200, balance: { balance: 0 } });
    expect(await run("cloud_inference_credits")).toMatchObject({ balance: { balance: 1000 } });
    expect(two.packs).toEqual([
      { id: "pack_10", price_usd: 10, credits: 1000, grants: 1050, kind: "inference", inference_credits: 1050 },
      { id: "pack_minutes_10", price_usd: 10, credits: 1000, grants: 1050, kind: "machine_minutes", minutes: 12_600 },
    ]);
    expect(usage.can_grant).toBe(true);
    // Auto top-up is not built: never offered, whatever the router's overage says.
    expect(usage.auto_top_up.available).toBe(false);
    expect(usage.auto_top_up.enabled).toBe(false);
    // Buying a pack: the payment page's URL where the router sells them; where it takes no payment, its own words.
    expect(usage.can_buy).toBe(true);
    expect(await run("cloud_inference_credits_buy", { pack: "pack_25" })).toMatchObject({ ok: true, id: "cs_test_1", url: "https://checkout.stripe.com/c/pay/cs_test_1" });
    expect(state.checkouts.at(-1)).toEqual({ pack: "pack_25", success_url: "https://cmux.com/", cancel_url: "https://cmux.com/" });
    const buy = CLOUD_OPS.find((op) => op.tool === "cloud_inference_credits_buy")!;
    for (const amount of [10, 25, 100]) {
      const pack = `pack_minutes_${amount}`;
      await buy.run(c, parseArgs(buy, ["--pack", pack]).args);
      expect(state.checkouts.at(-1)).toMatchObject({ pack });
      await buy.run(c, parseArgs(buy, ["--pack", `pack_${amount}`, "--kind", "machine_minutes"]).args);
      expect(state.checkouts.at(-1)).toMatchObject({ pack, kind: "machine_minutes" });
    }
    const before = state.checkouts.length;
    await expect(buy.run(c, { pack: "pack_minutes_25", kind: "inference" })).rejects.toMatchObject({ code: "usage" });
    expect(state.checkouts).toHaveLength(before);
    state.shop = false;
    try {
      await expect(run("cloud_inference_credits_buy", { pack: "pack_25" })).rejects.toMatchObject({ message: expect.stringContaining("purchases are not available here") });
      expect(((await run("cloud_account_usage")) as unknown as AccountUsage).can_buy).toBe(false);
    } finally {
      state.shop = true;
    }
    expect(usage.retained).toMatchObject({ available: true, providers: ["Particle"], active: false });
  } finally {
    c.auth.close();
  }
});

test("the page's way: the bridge reads the tiers and records the person's agreement through one option", async () => {
  state.consentAt = null;
  state.puts.length = 0;
  writeFileSync(tokenFile, JSON.stringify({ access_token: await jwt("tiers-page"), expires_in: 600 }));
  const proc = Bun.spawn(["bun", resolve(import.meta.dir, "../apps/cmux-bridge/src/main.ts")], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "inherit",
    env: { ...process.env, BUN_OPTIONS: "", CMUX_CLOUD_V2_URL: app.url, CMUX_CLOUD_V2_TOKEN: "", CMUX_CLOUD_V2_AGENT: "echo", CMUX_CLOUD_V2_STATE: `${dir}/page-state`, CMUX_CLOUD_V2_TOKEN_COMMAND: JSON.stringify(["cat", tokenFile]) },
  });
  const peer = new RpcPeer((line) => {
    proc.stdin.write(line);
    proc.stdin.flush();
  });
  void (async () => {
    const dec = new TextDecoder();
    const reader = proc.stdout.getReader();
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      peer.feed(dec.decode(value, { stream: true }));
    }
  })();
  try {
    await peer.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const { sessionId } = await peer.request<{ sessionId: string }>("session/new", { cwd: "/tmp", mcpServers: [] });
    const ask = async (value: string) => ((await peer.request<{ _meta: Record<string, any> }>("session/set_config_option", { sessionId, configId: "cloud_inference", value }))._meta["cmux.cloud"] as { inference?: InferenceStatus }).inference;
    // The bridge's account token reaches the control plane on its own; a read changes nothing.
    const before = await until(async () => {
      const st = await ask("status");
      return st && st.state !== "unavailable" ? st : null;
    });
    expect(before).toMatchObject({ tier: "zdr", default: { consent_needed: true }, retention: { providers: ["Particle"], retained_multiplier: 5, consented_at: null } });
    expect(state.puts).toEqual([]);
    // One agreement is one change, and the answer is the new state.
    expect(await ask("agree")).toMatchObject({ tier: "retained", default: { consent_needed: false } });
    expect(state.puts).toEqual([{ consent: true }]);
    expect(await ask("revoke")).toMatchObject({ tier: "zdr", default: { consent_needed: true } });
    expect(state.puts).toEqual([{ consent: true }, { consent: false }]);
    await expect(ask("yes please")).rejects.toBeDefined();
    expect(state.puts).toHaveLength(2);
    // A team admin's one press: the team's switch and their own agreement are one change, in one request.
    await ask("agree:team");
    expect(state.puts.at(-1)).toEqual({ team_enabled: true, consent: true });
    expect(state.puts).toHaveLength(3);
    await ask("revoke");
    // Buy credits: the payment page of one pack, https only; where nothing is sold the ask is refused in those words.
    const buy = async (value: string) => ((await peer.request<{ _meta: Record<string, any> }>("session/set_config_option", { sessionId, configId: "cloud_inference", value }))._meta["cmux.cloud"] as { checkout?: { url: string } }).checkout;
    state.shop = true;
    // Limit cards name the exact pack so even a bridge that ignores wallet names preserves the choice.
    for (const pack of ["pack_10", "pack_minutes_10"]) {
      expect(await buy(`checkout:${pack}`)).toEqual({ url: "https://checkout.stripe.com/c/pay/cs_test_1" });
      expect(state.checkouts.at(-1)).toMatchObject({ pack });
    }
    expect(await buy("checkout")).toEqual({ url: "https://checkout.stripe.com/c/pay/cs_test_1" });
    expect(state.checkouts.at(-1)).toMatchObject({ pack: "pack_10", kind: "inference" });
    await buy("checkout:inference");
    expect(state.checkouts.at(-1)).toMatchObject({ pack: "pack_10", kind: "inference" });
    await buy("checkout:machine_minutes");
    expect(state.checkouts.at(-1)).toMatchObject({ pack: "pack_minutes_10", kind: "machine_minutes" });
    await buy("checkout:pack_minutes_25");
    expect(state.checkouts.at(-1)).toMatchObject({ pack: "pack_minutes_25", kind: "machine_minutes" });
    expect(await buy("checkout:pack_100")).toEqual({ url: "https://checkout.stripe.com/c/pay/cs_test_1" });
    expect(state.checkouts.at(-1)).toMatchObject({ pack: "pack_100", kind: "inference" });
    const beforeInvalid = state.checkouts.length;
    for (const selector of ["checkout:", "checkout:unknown", "checkout:machine", "checkout:pack_typo", "checkout:machine_minutes:pack_25"])
      await expect(buy(selector)).rejects.toBeDefined();
    expect(state.checkouts).toHaveLength(beforeInvalid);
    state.shop = false;
    await expect(buy("checkout")).rejects.toMatchObject({ message: expect.stringContaining("purchases are not available here") });
    state.shop = true;
  } finally {
    proc.kill();
  }
});

test("machine-minute credits with no meter of its own (the hosted Cloud): the platform adds the minutes to the team's pool", async () => {
  // The hosted Worker runs without the `plans` feature: the platform's pool of machine minutes is the meter.
  const hosted = await start({ port: 0, dataDir: `${dir}/hosted`, pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false, apiToken: "operator-token", env, features: FEATURES.filter((f) => f.name !== "plans") });
  try {
    const token = await jwt("tiers-hosted");
    const redeem = async () => {
      const res = await fetch(`${hosted.url}/v1/model-route/credits/redeem`, { method: "POST", headers: { ...as(token), [MODEL_ROUTE_ACCOUNT_HEADER]: token, "content-type": "application/json" }, body: JSON.stringify({ credits: 10 }) });
      return { status: res.status, body: (await res.json()) as Record<string, unknown> };
    };
    credits.machine_minutes = 25;
    expect(await redeem()).toMatchObject({ status: 200, body: { spent: 10, minutes: 120, applied: true } });
    expect(state.spends.at(-1)).toMatchObject({ credits: 10, apply: true });
    // A platform with no pool takes nothing, and the person is told machine time is not metered here.
    state.pool = false;
    expect(await redeem()).toEqual({ status: 409, body: { error: "machine time is not metered here" } });
    expect(credits.machine_minutes).toBe(15);
  } finally {
    state.pool = true;
    credits.machine_minutes = 0;
    hosted.stop();
  }
});

test("a default model served both ways needs no agreement from a person on zero data retention", async () => {
  // One provider can serve a model on a zero data retention route and on a shared-data one. The retention read then
  // lists the model (shared-data mode serves it), and the router names it the default because zero data retention
  // serves it too: the first chat starts with nothing to agree to.
  const token = await jwt("tiers-both");
  const was = state.consentAt;
  const d = included as { default_model?: string };
  state.consentAt = null;
  d.default_model = "particle-ai/particle-1";
  try {
    const st = await get<InferenceStatus>(token, "/v1/model-route/inference", { [MODEL_ROUTE_ACCOUNT_HEADER]: token });
    expect(st as unknown).toMatchObject({
      state: "included",
      tier: "zdr",
      default: { agent: "claude", model: "particle-ai/particle-1", tier: "zdr", consent_needed: false },
      offer: [{ id: "included:particle-ai/particle-1", tier: "zdr", preselect: "no_login" }],
      retention: { available: true, active: false },
    });
  } finally {
    delete d.default_model;
    state.consentAt = was;
  }
});

test("on the free tier a model shared-data mode serves runs there by default: free once the person agrees", async () => {
  // Everyone signed in with no plan that includes models holds the free tier (cmux issue
  // https://github.com/manaflow-ai/cmux/issues/74496): zero data retention is paid there, so the default model, though
  // a zero data retention route serves it too, is offered in shared-data mode and the person agrees first.
  const token = await jwt("tiers-free");
  const was = state.consentAt;
  const d = included as { default_model?: string; plan?: string | null };
  const plan = d.plan;
  state.consentAt = null;
  d.default_model = "particle-ai/particle-1";
  d.plan = "free";
  try {
    const st = await get<InferenceStatus>(token, "/v1/model-route/inference", { [MODEL_ROUTE_ACCOUNT_HEADER]: token });
    expect(st as unknown).toMatchObject({
      state: "included",
      default: { agent: "claude", model: "particle-ai/particle-1", tier: "retained", consent_needed: true },
      offer: [{ id: "included:particle-ai/particle-1", tier: "retained", preselect: "no_login" }],
    });
  } finally {
    delete d.default_model;
    d.plan = plan;
    state.consentAt = was;
  }
});

test("the offer lists every included model with its own tier, the default first", () => {
  // The router says which models a zero data retention route serves (`zdr`) and who serves each (`via`). A model
  // only shared-data mode serves is offered as that, so the person agrees first; one neither serves is left out.
  const read = {
    ...included,
    default_model: "particle-ai/particle-1",
    models: [
      { id: "deepseek-ai/deepseek-v41-flash-1017", name: "DeepSeek V4.1 Flash", zdr: true, via: "Particle" },
      { id: "particle-ai/particle-1", name: "Particle-1", zdr: true, via: "Particle", efforts: ["none", "low", "medium", "high"], default_effort: "medium" },
      { id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro", zdr: false, via: "Particle" },
      { id: "anthropic/claude-opus-5.5", name: "Claude Opus 5.5", zdr: false },
    ],
  } as Exclude<IncludedModels, { state: "unavailable" }>;
  const retention = { available: true, models: [{ id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" }] } as InferenceRetention;
  expect(includedOffers(read, retention, "particle-ai/particle-1")).toEqual([
    { id: "included:particle-ai/particle-1", agent: "claude", model: "particle-ai/particle-1", name: "Particle-1", provider: "Particle", tier: "zdr", inference_mode: "zdr", rank: 0, preselect: "no_login", efforts: ["none", "low", "medium", "high"], default_effort: "medium" },
    { id: "included:deepseek-ai/deepseek-v41-flash-1017", agent: "claude", model: "deepseek-ai/deepseek-v41-flash-1017", name: "DeepSeek V4.1 Flash", provider: "Particle", tier: "zdr", inference_mode: "zdr", rank: 1 },
    { id: "included:moonshotai/kimi-k3.1-pro", agent: "claude", model: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro", provider: "Particle", tier: "retained", rank: 2 },
  ]);
  const unrelated = { id: "anthropic/claude-opus-5.5", name: "Claude Opus 5.5", via: "Anthropic", zdr: true };
  expect(includedOffers({ ...read, models: [unrelated] }, null, unrelated.id)[0]).not.toHaveProperty("inference_mode");
  // A router that says neither (an earlier one): only the default is offered.
  const earlier = { ...read, models: read.models.map(({ id, name }) => ({ id, name })) };
  expect(includedOffers(earlier, retention, "particle-ai/particle-1").map((o) => [o.model, o.tier])).toEqual([["particle-ai/particle-1", "zdr"]]);
  // No shared-data mode here: nothing is offered that zero data retention does not serve.
  expect(includedOffers(read, null, "particle-ai/particle-1").map((o) => o.model)).toEqual(["particle-ai/particle-1", "deepseek-ai/deepseek-v41-flash-1017"]);
  // The free tier: a model shared-data mode serves is offered as that, even where zero data retention (paid) serves it.
  const both = { available: true, models: [{ id: "particle-ai/particle-1", name: "Particle-1" }, { id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro" }] } as InferenceRetention;
  expect(includedOffers({ ...read, plan: "free" }, both, "particle-ai/particle-1").map((o) => [o.model, o.tier])).toEqual([
    ["particle-ai/particle-1", "retained"],
    ["deepseek-ai/deepseek-v41-flash-1017", "zdr"],
    ["moonshotai/kimi-k3.1-pro", "retained"],
  ]);
});

test("a free shared-data offer never moves a paid account off ZDR until consent is active", async () => {
  const token = await jwt("tiers-paid-dual");
  const status = () => get<InferenceStatus>(token, "/v1/model-route/inference", { [MODEL_ROUTE_ACCOUNT_HEADER]: token });
  const row = { id: "particle-ai/particle-1", name: "Particle-1", via: "Particle", zdr: true };
  account = {
    included: { plan: "next_plus", default_model: row.id, models: [row] },
    retention: { free: true, active: false, consented_at: null },
  };
  try {
    const paid = await status();
    expect(paid).toMatchObject({
      default: { tier: "zdr", consent_needed: false },
      offer: [{ model: row.id, tier: "zdr", inference_mode: "zdr" }],
      retention: { free: true, retained_multiplier: null },
    });
    if (paid.state === "included") expect(paid.offer[0]).not.toHaveProperty("prepaid_zdr");
    const usage = await get<AccountUsage>(token, "/v1/account/usage", { [MODEL_ROUTE_ACCOUNT_HEADER]: token });
    expect(usage.plan).toEqual({ id: "next_plus", label: "Plus", price_usd: 20, upgrade_to: "next_pro" });
    account.retention = { free: true, active: true, consented_at: 123 };
    expect(await status()).toMatchObject({ default: { tier: "retained", consent_needed: false }, offer: [{ tier: "retained", inference_mode: "free" }] });
    account.unavailable = true;
    expect(await status()).toEqual({ state: "unavailable", reason: "upstream" });
  } finally {
    account = {};
  }
});

test("a free account sees only usable offers, with the platform's trial, consent and credit requirements", async () => {
  const token = await jwt("tiers-free-dual");
  const read = async () => {
    const result = await get<InferenceStatus>(token, "/v1/model-route/inference", { [MODEL_ROUTE_ACCOUNT_HEADER]: token });
    if (result.state !== "included") throw new Error(`unexpected inference status: ${result.state}`);
    return result;
  };
  const one = { id: "particle-ai/particle-1", name: "Particle-1", via: "Particle", zdr: true };
  const two = { id: "particle-ai/glm-5.3-flash", name: "GLM 5.3 Flash", via: "Particle", zdr: true };
  const other = { id: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro", via: "Particle", zdr: false };
  const free = { plan: "free", plan_label: "Free", default_model: one.id, monthly_usd: 0, daily_usd: 0, models: [one, two, other] };
  const retained = { free: true, active: false, consented_at: null, models: [one], zdr_quota: [] };
  account = { included: free, retention: retained };
  try {
    // Having credits never bypasses the free consent offer or preselects a credits-only model.
    const before = await read();
    expect(before.default).toMatchObject({ tier: "retained", consent_needed: true });
    expect(before.offer[0]).toMatchObject({ inference_mode: "free", prepaid_zdr: true });
    expect(before.offer[1]).toMatchObject({ inference_mode: "zdr", credits_required: true });
    expect(before.offer[1]).not.toHaveProperty("prepaid_zdr");
    expect(before.offer.map((m) => [m.model, m.tier, m.credits_required, m.preselect])).toEqual([
      [one.id, "retained", undefined, "no_login"],
      [two.id, "zdr", true, undefined],
    ]);
    expect(before).not.toHaveProperty("zdr_trial");
    const trial = { limit: 8, used: 7, remaining: 1 };
    account.included = { ...free, zdr_trial: trial, hardware_verified: false, hardware_attestation_required: true };
    const pending = await read();
    expect(pending.offer.map((m) => m.model)).toEqual([one.id]);
    expect(pending.offer[0]).toMatchObject({ tier: "retained", inference_mode: "free" });
    expect(pending.offer[0]).not.toHaveProperty("prepaid_zdr");
    account.included = { ...free, zdr_trial: trial, hardware_verified: true, hardware_attestation_required: false };
    const trialOffer = await read();
    expect(trialOffer.offer.some((m) => m.prepaid_zdr || m.credits_required)).toBe(false);
    expect(trialOffer).toMatchObject({
      default: { tier: "zdr", consent_needed: false },
      offer: [{ tier: "zdr", inference_mode: "free_zdr" }, { tier: "zdr", inference_mode: "free_zdr" }],
      included: { hardware_verified: true, hardware_attestation_required: false },
      zdr_trial: trial,
    });
    account.retention = { ...retained, active: true, consented_at: 123 };
    expect(await read()).toMatchObject({ default: { tier: "retained", consent_needed: false }, offer: [{ inference_mode: "free" }, { inference_mode: "free_zdr" }] });
    account.included = { ...free, models: [{ ...one, zdr: false }, { ...two, zdr: false }, other] };
    account.retention = { ...retained, models: [one, two, other], zdr_trial: { limit: 8, used: 8, remaining: 0 } };
    const exhausted = await read();
    expect(exhausted.zdr_trial?.remaining).toBe(0);
    expect(exhausted.offer.some((m) => m.prepaid_zdr || m.credits_required)).toBe(false);
    expect(exhausted.default).toMatchObject({ tier: "retained", consent_needed: true });
    expect(exhausted.offer.map((m) => [m.model, m.tier])).toEqual([one, two, other].map((m) => [m.id, "retained"]));
    const usage = await get<AccountUsage>(token, "/v1/account/usage");
    expect(usage.plan).toMatchObject({ id: "free", price_usd: 0 });
    expect(usage.retained.free).toBe(true);
    expect(usage.bars.some((bar) => bar.kind === "inference_zdr")).toBe(false);
    account.included = { ...free, models: [one] };
    account.retention = { ...retained, available: false, models: [] };
    const only = await read();
    expect(only).not.toHaveProperty("default");
    expect(only.offer[0]).toMatchObject({ tier: "zdr", credits_required: true, inference_mode: "zdr" });
    expect(only.offer[0]).not.toHaveProperty("preselect");
    account.included = { ...free, models: [{ ...one, zdr: false }] };
    expect(await get<InferenceStatus>(token, "/v1/model-route/inference")).toMatchObject({ state: "none", offer: [] });
  } finally {
    account = {};
  }
});
