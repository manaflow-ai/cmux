import { afterAll, beforeAll, expect, test } from "bun:test";
import { rmSync } from "node:fs";
import type { PlanResponse } from "@cloud-ts/protocol/ext/plan";
import { CREDIT_PACKS, CREDIT_VALUE, DEFAULT_PRICING_PROFILE, PRICING_PROFILES, nextTeamPricing, proratedQuota, OTHER_PLAN_INFERENCE, OTHER_PLAN_UPGRADE_TO, PLAN_PRICING, PRICED_PLANS, PRICES, RETAINED_MULTIPLIER, SIGNED_IN_FREE_QUOTA, ZDR_USAGE_PER_DOLLAR, packCredits, planPricingFor, retainedMultiplierFor } from "@cloud-ts/protocol/ext/pricing";
import { SIZES } from "@cloud-ts/protocol";
import { FEATURES } from "../server/control/src/features/index.ts";
import { createPlans, plans } from "../server/control/src/features/plans.ts";
import { start } from "../server/control/src/main.ts";

// The pricing proposal (protocol ext/pricing.ts) as the plans feature enforces it under CLOUD_TS_PLAN_PRICING=proposed:
// machine time is a number, counted in minutes weighted by size; a refusal says what lifts it; minutes bought with
// credits extend the month. And the table itself: nothing in it is unlimited.

const ISSUER = "https://cmux-api.test/development";
const dir = `/tmp/cloud-ts-plans-pricing-${process.pid}`;
let app: Awaited<ReturnType<typeof start>>;
let jwks: ReturnType<typeof Bun.serve>;
let token: string;

// Metering, admission and credits must all see the same UTC month, even when CI runs near month end.
let billingNow = Date.UTC(2026, 11, 10, 19);
const pricing = createPlans({ now: () => billingNow });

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
    features: FEATURES.map((f) => f === plans ? pricing : f),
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
    // Both tiers count the same way. Shared data is free for everyone signed in, the same with every plan: what a
    // plan buys is zero data retention (cmux issue https://github.com/manaflow-ai/cmux/issues/74496).
    const z = p.inference.zdr;
    expect(z.five_hour_usd <= z.week_usd && z.week_usd <= z.monthly_usd).toBe(true);
    expect(r).toEqual(SIGNED_IN_FREE_QUOTA);
    expect(p.inference.auto_top_up.default_cap_usd <= p.inference.auto_top_up.max_cap_usd).toBe(true);
    // Zero data retention is a share of the plan's price, never the whole of it.
    expect(p.inference.zdr.monthly_usd).toBeLessThanOrEqual(p.price_usd / 2);
    if (p.upgrade_to) {
      const up = PLAN_PRICING[p.upgrade_to];
      expect(up.price_usd).toBeGreaterThan(p.price_usd);
      expect(up.machines.minutes_included).toBeGreaterThan(p.machines.minutes_included);
      expect(up.inference.zdr.monthly_usd).toBeGreaterThan(p.inference.zdr.monthly_usd);
      expect(up.inference.retained).toEqual(r);
    }
  }
  expect(PLAN_PRICING.next_max.upgrade_to).toBeNull();
  // A credit is a cent of model usage at list, no markup, and a pack carries 5% more than the cents paid:
  // $10 is 1,050 credits, one balance whatever they are spent on.
  expect(CREDIT_PACKS.every((p) => p.credits === p.price_usd * 100)).toBe(true);
  expect(CREDIT_VALUE.inference_list_usd).toBe(0.01);
  expect(CREDIT_VALUE.inference_pack_bonus).toBe(0.05);
  expect(CREDIT_VALUE.pack_bonus).toBe(0.05);
  expect(CREDIT_PACKS.map((p) => packCredits(p))).toEqual([1_050, 2_625, 10_500]);
  expect(PRICES.every((p) => p.input > 0 && p.output > 0 && p.cached_input > 0)).toBe(true);
  // The default profile. Model usage is derived, never typed: $0.40 on zero data retention per plan
  // dollar; shared-data mode is the same free quota for every plan. Machine time is a number per plan.
  expect(DEFAULT_PRICING_PROFILE).toBe("matched");
  expect([ZDR_USAGE_PER_DOLLAR, RETAINED_MULTIPLIER]).toEqual([0.4, 1.5]);
  const table = (t: typeof PLAN_PRICING) => PRICED_PLANS.map((id) => [t[id].machines.max_active, t[id].machines.minutes_included, t[id].inference.zdr.monthly_usd, t[id].inference.retained.monthly_usd]);
  expect(table(PLAN_PRICING)).toEqual([
    [8, 9_000, 4, 3],
    [32, 75_000, 20, 3],
    [64, 300_000, 80, 3],
  ]);
  expect(planPricingFor("matched")).toEqual(PLAN_PRICING);
  expect(PRICING_PROFILES.matched.zdr_service_tier).toBe("flex");
  // The other offers a backend can be set to.
  expect(table(planPricingFor("safe3x"))).toEqual([
    [8, 7_500, 4, 3],
    [32, 48_000, 20, 3],
    [64, 200_000, 80, 3],
  ]);
  expect(table(planPricingFor("factor7"))).toEqual([
    [8, 15_000, 4, 3],
    [32, 90_000, 20, 3],
    [64, 500_000, 80, 3],
  ]);
  expect(table(planPricingFor("generous"))).toEqual([
    [8, 22_500, 5, 3],
    [32, 112_500, 25, 3],
    [64, 450_000, 100, 3],
  ]);
  expect(retainedMultiplierFor("generous")).toBe(1.5);
  for (const id of PRICED_PLANS) {
    const p = PLAN_PRICING[id];
    expect(p.inference.zdr.monthly_usd).toBe(p.price_usd * ZDR_USAGE_PER_DOLLAR);
    expect(p.inference.retained).toEqual({ five_hour_usd: 0.4, week_usd: 1, monthly_usd: 3 });
    expect(p.inference.zdr).toEqual({ five_hour_usd: p.inference.zdr.monthly_usd / 8, week_usd: (p.inference.zdr.monthly_usd * 3) / 8, monthly_usd: p.inference.zdr.monthly_usd });
  }
  // NEXT Team, per seat (a proposal: $40 a seat is a placeholder). Machine time is one pool, seats times the per-seat
  // amount; model usage is each person's own; at least two seats; machines at once are Pro's per seat up to Max's.
  const team = nextTeamPricing(3);
  expect(team).toMatchObject({ per_seat: true, seats: 3, price_usd: 120, machines: { minutes_included: 3 * 40 * 1_500, max_active: 64, sizes: ["sm", "md", "lg"] }, inference_per_person: { zdr: { monthly_usd: 16 }, retained: SIGNED_IN_FREE_QUOTA } });
  expect(nextTeamPricing(1).seats).toBe(2);
  expect(nextTeamPricing(4).machines.minutes_included - team.machines.minutes_included).toBe(40 * 1_500);
  // Adding a seat never changes anyone else's own quota; a seat at another price scales the per-person amounts.
  expect(nextTeamPricing(4).inference_per_person).toEqual(team.inference_per_person);
  expect(nextTeamPricing(2, 60).inference_per_person.zdr.monthly_usd).toBe(24);
  // A member added halfway through the period gets half the month, and no window above it.
  expect(proratedQuota(team.inference_per_person.zdr, 0.5)).toEqual({ five_hour_usd: 2, week_usd: 6, monthly_usd: 8 });
  expect(proratedQuota(team.inference_per_person.zdr, 0.9).week_usd).toBeCloseTo(1.6, 10);
  // Only the NEXT plans are priced here. Every other plan id has a row of its own (never a missing row, never a number
  // derived from its price): no zero data retention but credits, the free shared-data quota, and NEXT Plus offered.
  expect(PRICED_PLANS).toEqual(["next_plus", "next_pro", "next_max"]);
  const other = { zdr: { five_hour_usd: 0, week_usd: 0, monthly_usd: 0 }, retained: SIGNED_IN_FREE_QUOTA };
  expect(OTHER_PLAN_INFERENCE).toEqual({ team: other, go: other, plus: other, pro: other, founders: other, max: other, free: other, intro: other, pass: other });
  expect(OTHER_PLAN_UPGRADE_TO).toBe("next_plus");
});

test("machine time is a number: used up, a start is refused with what lifts it, and bought minutes extend the month", async () => {
  let plan = (await api("GET", "/v1/plan")).j as unknown as PlanResponse;
  expect(plan.limits).toMatchObject({ maxActive: 8, sizes: ["sm", "md"], hoursIncluded: 150 });
  const vcpu = SIZES.md.vcpu;
  const made = await api("POST", "/v1/machines", { size: "md" });
  expect(made.status).toBe(200);
  const id = made.j.machine.id as string;
  // A minute of a machine counts its vCPUs: 10 minutes of an `md` are 10 x its vCPUs of the plan's 9,000.
  const tick = () => {
    billingNow += 10 * 60_000;
    pricing.meter();
  };
  tick();
  plan = (await api("GET", "/v1/plan")).j as unknown as PlanResponse;
  expect(plan.usage.hoursUsed * 60).toBeCloseTo(10 * vcpu);
  const ticks = Math.ceil(9_000 / (10 * vcpu)) + 1;
  for (let i = 1; i < ticks; i++) tick();
  expect((await api("POST", `/v1/machines/${id}/delete`)).status).toBe(200);
  const refused = await api("POST", "/v1/plan/admit", { size: "sm" });
  expect(refused.status).toBe(402);
  expect(refused.j.code).toBe("cloud_hours_exhausted");
  expect(refused.j.details.limit).toMatchObject({ kind: "machine_minutes", plan: "next_plus", unit: "minutes", limit: 9_000, upgrade_to: "next_pro", credits: { can_buy: true } });
  expect(refused.j.details.limit.used).toBeGreaterThanOrEqual(9_000);
  const january = Date.UTC(2027, 0, 1);
  expect(refused.j.details.limit.resets_at).toBe(january);
  // 100 credits ($1) are 1,200 vCPU-minutes: machine time bought with credits is $0.05 a vCPU-hour.
  pricing.addMinutes(plan.teamId!, 100 * CREDIT_VALUE.machine_minutes);
  expect((await api("POST", "/v1/plan/admit", { size: "sm" })).status).toBe(200);
  // The credited usage remains in December until the exact UTC reset.
  billingNow = january - 1;
  expect((await api("GET", "/v1/plan")).j.usage.hoursUsed * 60).toBeCloseTo(ticks * 10 * vcpu - 1_200);
  billingNow = january;
  expect((await api("GET", "/v1/plan")).j.usage).toMatchObject({ hoursUsed: 0, periodEnd: Date.UTC(2027, 1, 1) });
  // The other limits say what lifts them too.
  const size = await api("POST", "/v1/plan/admit", { size: "lg" });
  expect(size.j.details.limit).toEqual({ kind: "size", scope: "team", unit: "size", plan: "next_plus", upgrade_to: "next_pro" });
});
