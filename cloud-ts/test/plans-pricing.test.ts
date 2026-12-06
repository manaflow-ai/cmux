import { afterAll, beforeAll, expect, test } from "bun:test";
import { rmSync } from "node:fs";
import type { PlanResponse } from "@cloud-ts/protocol/ext/plan";
import { CREDIT_PACKS, CREDIT_VALUE, MACHINE_MINUTES_PER_DOLLAR, OTHER_PLAN_INFERENCE, OTHER_PLAN_MACHINE_MINUTES, PLAN_PRICING, PRICED_PLANS, PRICES, RETAINED_MULTIPLIER, SHARED_USAGE_PER_DOLLAR, packCredits } from "@cloud-ts/protocol/ext/pricing";
import { SIZES } from "@cloud-ts/protocol";
import { plansFor } from "../server/control/src/features/plans.ts";
import type { FeatureCtx } from "../server/control/src/features/types.ts";
import { start } from "../server/control/src/main.ts";

// The pricing proposal (protocol ext/pricing.ts) as the plans feature enforces it under CLOUD_TS_PLAN_PRICING=proposed:
// machine time is a number, counted in minutes weighted by size; a refusal says what lifts it; minutes bought with
// credits extend the month. And the table itself: nothing in it is unlimited.

const ISSUER = "https://cmux-api.test/development";
const dir = `/tmp/cloud-ts-plans-pricing-${process.pid}`;
let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let token: string;

const b64 = (v: string | ArrayBuffer) => Buffer.from(typeof v === "string" ? v : new Uint8Array(v)).toString("base64url");

beforeAll(async () => {
  const key = await crypto.subtle.generateKey({ name: "ECDSA", namedCurve: "P-256" }, true, ["sign", "verify"]);
  const pub = { ...(await crypto.subtle.exportKey("jwk", key.publicKey)), kid: "k1", alg: "ES256", use: "sig" };
  jwks = Bun.serve({ port: 0, fetch: () => Response.json({ keys: [pub] }) });
  const head = b64(JSON.stringify({ alg: "ES256", typ: "JWT", kid: "k1" }));
  const body = b64(JSON.stringify({ iss: ISSUER, aud: "api", exp: Math.floor(Date.now() / 1000) + 600, sub: "plus-priced", email: "p@example.com", email_verified: true }));
  token = `${head}.${body}.${b64(await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key.privateKey, new TextEncoder().encode(`${head}.${body}`)))}`;
  app = await start({
    port: 0,
    dataDir: `${dir}/control`,
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: "operator",
    env: {
      CLOUD_TS_JWT_ISSUER: ISSUER,
      CLOUD_TS_JWT_AUDIENCE: "api",
      CLOUD_TS_JWT_JWKS_URL: `http://127.0.0.1:${jwks.port}/jwks.json`,
      CLOUD_TS_SIGNUP: "open",
      CLOUD_TS_PLAN_ENTITLEMENTS: "on",
      CLOUD_TS_PLAN_DEFAULT: "next_plus",
      CLOUD_TS_PLAN_PRICING: "proposed",
      CLOUD_TS_PLAN_SWEEP_MS: "3600000",
    },
  });
});
afterAll(() => {
  app.stop();
  jwks.stop(true);
  rmSync(dir, { recursive: true, force: true });
});

const api = async (method: string, path: string, body?: unknown) => {
  const r = await fetch(`${app.url}${path}`, { method, headers: { authorization: `Bearer ${token}`, "content-type": "application/json" }, body: body === undefined ? undefined : JSON.stringify(body) });
  return { status: r.status, j: (await r.json().catch(() => ({}))) as Record<string, any> };
};

test("the table: every plan has a positive, finite number for every quota, and each plan includes more than the one below", () => {
  const numbers = (v: unknown): number[] => (typeof v === "number" ? [v] : v && typeof v === "object" && !Array.isArray(v) ? Object.values(v).flatMap(numbers) : []);
  for (const id of PRICED_PLANS) {
    const p = PLAN_PRICING[id];
    const all = [...numbers(p.machines), ...numbers(p.inference), p.price_usd];
    expect(all.length).toBeGreaterThan(10);
    expect(all.every((n) => Number.isFinite(n) && n > 0 && n < Number.MAX_SAFE_INTEGER)).toBe(true);
    // A window never exceeds the one that contains it, and a cap never exceeds its most.
    const r = p.inference.retained;
    expect(r.five_hour_usd <= r.week_usd && r.week_usd <= r.monthly_usd).toBe(true);
    // Both tiers count the same way, and the retained one is the told multiple of the other in every window.
    const z = p.inference.zdr;
    expect(z.five_hour_usd <= z.week_usd && z.week_usd <= z.monthly_usd).toBe(true);
    expect([r.five_hour_usd, r.week_usd, r.monthly_usd]).toEqual([z.five_hour_usd, z.week_usd, z.monthly_usd].map((n) => n * RETAINED_MULTIPLIER));
    expect(p.inference.auto_top_up.default_cap_usd <= p.inference.auto_top_up.max_cap_usd).toBe(true);
    // What cmux can pay a provider for a plan's zero-data-retention usage is under half its price.
    expect(p.inference.zdr.monthly_usd).toBeLessThan(p.price_usd / 2);
    if (p.upgrade_to) {
      const up = PLAN_PRICING[p.upgrade_to];
      expect(up.price_usd).toBeGreaterThan(p.price_usd);
      expect(up.machines.minutes_included).toBeGreaterThan(p.machines.minutes_included);
      expect(up.inference.zdr.monthly_usd).toBeGreaterThan(p.inference.zdr.monthly_usd);
      expect(up.inference.retained.monthly_usd).toBeGreaterThan(r.monthly_usd);
    }
  }
  expect(PLAN_PRICING.next_max.upgrade_to).toBeNull();
  // A credit is a cent of model usage at list, no markup, and a model-usage pack carries 5% more than the cents paid:
  // $10 is 1,050 credits. A machine-time pack is the cents paid.
  expect(CREDIT_PACKS.every((p) => p.credits === p.price_usd * 100)).toBe(true);
  expect(CREDIT_VALUE.inference_list_usd).toBe(0.01);
  expect(CREDIT_VALUE.inference_pack_bonus).toBe(0.05);
  expect(CREDIT_PACKS.map((p) => packCredits("inference", p))).toEqual([1_050, 2_625, 10_500]);
  expect(CREDIT_PACKS.map((p) => packCredits("machine_minutes", p))).toEqual([1_000, 2_500, 10_000]);
  expect(PRICES.every((p) => p.input > 0 && p.output > 0 && p.cached_input > 0)).toBe(true);
  // The table is derived from each plan's price, never typed: 2,250 vCPU-minutes and $1.50 of shared-data model usage
  // per plan dollar (1.5 times Capy's 1,500 and $1), and zero data retention a fifth of that.
  expect([MACHINE_MINUTES_PER_DOLLAR, SHARED_USAGE_PER_DOLLAR, RETAINED_MULTIPLIER]).toEqual([2_250, 1.5, 5]);
  expect(PRICED_PLANS.map((id) => [PLAN_PRICING[id].machines.max_active, PLAN_PRICING[id].machines.minutes_included, PLAN_PRICING[id].inference.zdr.monthly_usd, PLAN_PRICING[id].inference.retained.monthly_usd])).toEqual([
    [8, 45_000, 6, 30],
    [32, 112_500, 15, 75],
    [64, 450_000, 60, 300],
  ]);
  for (const id of PRICED_PLANS) {
    const p = PLAN_PRICING[id];
    expect(p.machines.minutes_included).toBe(p.price_usd * MACHINE_MINUTES_PER_DOLLAR);
    expect(p.inference.retained.monthly_usd).toBe(p.price_usd * SHARED_USAGE_PER_DOLLAR);
    expect(p.inference.zdr).toEqual({ five_hour_usd: p.inference.zdr.monthly_usd / 8, week_usd: (p.inference.zdr.monthly_usd * 3) / 8, monthly_usd: p.inference.zdr.monthly_usd });
  }
  // The other plans by the same rule on their own price (Team per seat); a free account and a pass include none.
  expect(OTHER_PLAN_MACHINE_MINUTES).toEqual({ team: 135_000, go: 33_750, plus: 33_750, pro: 112_500, founders: 112_500, max: 450_000, free: null, intro: null, pass: null });
  expect(Object.fromEntries(Object.entries(OTHER_PLAN_INFERENCE).map(([id, row]) => [id, row && [row.zdr.monthly_usd, row.retained.monthly_usd]]))).toEqual({ team: [18, 90], go: [4.5, 22.5], plus: [4.5, 22.5], pro: [15, 75], founders: [15, 75], max: [60, 300], free: null, intro: null, pass: null });
  // Every other plan id has a row of its own: a finite quota, or an explicit none.
  for (const id of ["team", "go", "plus", "pro", "founders", "max", "free", "intro", "pass"]) expect(Object.hasOwn(OTHER_PLAN_INFERENCE, id)).toBe(true);
  for (const row of Object.values(OTHER_PLAN_INFERENCE)) if (row) expect(numbers(row).every((n) => Number.isFinite(n) && n > 0)).toBe(true);
  expect(OTHER_PLAN_INFERENCE.team!.zdr.monthly_usd).toBeGreaterThan(PLAN_PRICING.next_pro.inference.zdr.monthly_usd);
  expect(OTHER_PLAN_INFERENCE.team!.zdr.monthly_usd).toBeLessThan(PLAN_PRICING.next_max.inference.zdr.monthly_usd);
});

test("machine time is a number: used up, a start is refused with what lifts it, and bought minutes extend the month", async () => {
  const plans = plansFor({ control: app.control } as FeatureCtx);
  let plan = (await api("GET", "/v1/plan")).j as unknown as PlanResponse;
  expect(plan.limits).toMatchObject({ maxActive: 8, sizes: ["sm", "md"], hoursIncluded: 750 });
  const vcpu = SIZES.md.vcpu;
  const made = await api("POST", "/v1/machines", { size: "md" });
  expect(made.status).toBe(200);
  const id = made.j.machine.id as string;
  // A minute of a machine counts its vCPUs: 10 minutes of an `md` are 10 x its vCPUs of the plan's 45,000.
  const t0 = Date.now() + 1_000;
  plans.meter(t0);
  plans.meter(t0 + 10 * 60_000);
  plan = (await api("GET", "/v1/plan")).j as unknown as PlanResponse;
  expect(Math.round(plan.usage.hoursUsed * 60)).toBeGreaterThanOrEqual(10 * vcpu);
  expect(Math.round(plan.usage.hoursUsed * 60)).toBeLessThan(11.5 * vcpu);
  for (let i = 2; i <= Math.ceil(4_500 / vcpu) + 1; i++) plans.meter(t0 + i * 10 * 60_000);
  expect((await api("POST", `/v1/machines/${id}/delete`)).status).toBe(200);
  const refused = await api("POST", "/v1/plan/admit", { size: "sm" });
  expect(refused.status).toBe(402);
  expect(refused.j.code).toBe("cloud_hours_exhausted");
  expect(refused.j.details.limit).toMatchObject({ kind: "machine_minutes", plan: "next_plus", unit: "minutes", limit: 45_000, upgrade_to: "next_pro", credits: { kind: "machine_minutes", can_buy: true } });
  expect(refused.j.details.limit.used).toBeGreaterThanOrEqual(45_000);
  expect(refused.j.details.limit.resets_at).toBeGreaterThan(Date.now());
  // 100 credits ($1) are 3,000 vCPU-minutes at the compute overage rate, $0.02 a vCPU-hour.
  plans.addMinutes(plan.teamId!, 100 * CREDIT_VALUE.machine_minutes);
  expect((await api("POST", "/v1/plan/admit", { size: "sm" })).status).toBe(200);
  // The other limits say what lifts them too.
  const size = await api("POST", "/v1/plan/admit", { size: "lg" });
  expect(size.j.details.limit).toEqual({ kind: "size", scope: "team", unit: "size", plan: "next_plus", upgrade_to: "next_pro" });
});
