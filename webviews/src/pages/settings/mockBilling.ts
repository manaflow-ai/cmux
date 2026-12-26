// Settings > Accounts > Billing as `cmux billing usage --json` answers it (cmux-tui
// cli/billing_usage.rs, whose tests build the same shapes): the gallery's states and the
// mock host's default. The numbers are fixture values matching the NEXT plan tiers (the page never
// has a plan's numbers of its own: every limit is the server's); plan names are the app's
// (`BillingStrings.planName`); no price comes from here.
import type { BillingByDay, BillingMeter, BillingPeriod, BillingRates, BillingSummary, AccountUsage } from "./ops";

const END = Date.UTC(2027, 0, 1);
const DAY = 86_400_000;
const TODAY = Date.UTC(2026, 11, 1);

/** How usage counts, in the 4 vCPU / 16 GB standard machine. The prices are round fixture values, not list prices. */
function rates(includedHours: number, overage: number | null): BillingRates {
  return {
    standard_vcpus: 4,
    standard_memory_gib: 16,
    included_hours: includedHours,
    released_hours: includedHours / 2,
    next_release_ms: TODAY + 3 * DAY,
    overage_hour_usd: overage,
    vcpu_hour_usd: 0.5,
    memory_gib_hour_usd: 0.25,
    stored_gib_month_usd: 1,
  };
}

function period(standardHours: number, storedGibMonths: number): BillingPeriod {
  return {
    name: "2026-12",
    vcpu_hours: standardHours * 4,
    standard_hours: standardHours,
    memory_gib_hours: standardHours * 16,
    stored_gib_months: storedGibMonths,
    usd: null,
  };
}

/** 30 UTC days ending today, each day's machine hours from `hours(index)`. */
function byDay(hours: (index: number) => number, complete = true): BillingByDay {
  const since = TODAY - 29 * DAY;
  const days = Array.from({ length: 30 }, (_, index) => {
    const machine_hours = hours(index);
    return { day_ms: since + index * DAY, machine_hours, usd: machine_hours * 2 };
  });
  return { since_ms: since, until_ms: TODAY + 12 * 3_600_000, days, complete };
}

/** A working month: weekdays busy, weekends light, a spike near the end. */
const workMonth = (index: number) => (index % 7 >= 5 ? 1.5 : 8 + ((index * 5) % 9)) + (index === 26 ? 22 : 0);

function meter(id: BillingMeter["id"], unit: BillingMeter["unit"], used: number, limit: number | null): BillingMeter {
  if (limit === null) return { id, unit, used, limit, left: null, fraction: null, state: "no_limit" };
  const fraction = limit > 0 ? Math.min(used / limit, 1) : 1;
  const state =
    used >= limit && (limit > 0 || used > 0) ? "over" : limit === 0 ? "ok" : fraction >= 0.8 ? "near" : "ok";
  return { id, unit, used, limit, left: Math.max(limit - used, 0), fraction, state };
}

export type MockBillingState =
  | "noPlan"
  | "planNoCard"
  | "zeroUsage"
  | "midUsage"
  | "overLimit"
  | "quietMonth"
  | "hiddenMachines"
  | "includedModels"
  | "inferenceCredits"
  | "twoBalances"
  | "teamAdmin"
  | "teamMember";

export const mockBilling: Record<MockBillingState, BillingSummary> = {
  noPlan: {
    plan_id: "free",
    plan_name: "free",
    has_plan: false,
    upgrade_plan: "next_plus",
    period_end_ms: null,
    meters: [],
    payment: { attached: false, brand: null, last4: null },
    test_mode: false,
    missing: [],
  },
  // A plan the server reports with no billing account behind it yet (a team or granted plan).
  planNoCard: {
    plan_id: "team",
    plan_name: "cmux Team",
    has_plan: true,
    upgrade_plan: null,
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 12, 100),
      meter("machines_running", "machines", 1, 5),
      meter("memory", "gib", 8, null),
      meter("saved_machines", "machines", 0, 10),
    ],
    payment: { attached: false, brand: null, last4: null },
    test_mode: false,
    missing: [],
  },
  // A new period on NEXT Plus: nothing used yet.
  zeroUsage: {
    plan_id: "next_plus",
    plan_name: "cmux NEXT Plus",
    has_plan: true,
    upgrade_plan: "next_pro",
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 0, 37.5),
      meter("machines_running", "machines", 0, 8),
      meter("memory", "gib", 0, 128),
      meter("saved_machines", "machines", 0, 32),
    ],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
  },
  // NEXT Pro mid-period: standard 4-vCPU machine hours, active machines, concurrent memory, saved snapshots.
  midUsage: {
    plan_id: "next_pro",
    plan_name: "cmux NEXT Pro",
    has_plan: true,
    upgrade_plan: "next_max",
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 312.5, 937.5),
      meter("machines_running", "machines", 6, 32),
      meter("memory", "gib", 48, 512),
      meter("saved_machines", "machines", 14, 100),
    ],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
    rates: rates(937.5, null),
    period: period(312.5, 42.5),
    by_day: byDay(workMonth),
  },
  // NEXT Max at capacity with monthly overage spend approaching its spend limit and one read missing.
  overLimit: {
    plan_id: "next_max",
    plan_name: "cmux NEXT Max",
    has_plan: true,
    upgrade_plan: null,
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 3750, 3750),
      meter("machines_running", "machines", 64, 64),
      meter("memory", "gib", 256, 1024),
      meter("saved_machines", "machines", 270, 300),
      meter("spend_past_plan", "usd", 82.4, 100),
    ],
    payment: { attached: true, brand: "mastercard", last4: "5100" },
    test_mode: false,
    missing: ["machines"],
    rates: { ...rates(3750, 2), released_hours: 3750, next_release_ms: null },
    period: period(3750 + 41.2, 310),
    by_day: byDay((index) => 90 + ((index * 37) % 60)),
  },
  // NEXT Plus with nothing awake in the last 30 days: the chart says so instead of drawing empty bars.
  quietMonth: {
    plan_id: "next_plus",
    plan_name: "cmux NEXT Plus",
    has_plan: true,
    upgrade_plan: "next_pro",
    period_end_ms: END,
    meters: [meter("machine_hours", "hours", 0, 375), meter("saved_machines", "machines", 2, 32)],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
    rates: rates(375, null),
    period: period(0, 3.2),
    by_day: byDay(() => 0),
  },
  // A member who cannot see every machine of the team: the days carry the "may read low" note.
  hiddenMachines: {
    plan_id: "next_pro",
    plan_name: "cmux NEXT Pro",
    has_plan: true,
    upgrade_plan: "next_max",
    period_end_ms: END,
    meters: [meter("machine_hours", "hours", 120, 937.5), meter("machines_running", "machines", 2, 32)],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
    rates: rates(937.5, null),
    period: period(120, 12),
    by_day: byDay((index) => (index > 18 ? 6 + (index % 4) : 0), false),
  },
  // NEXT Pro with AI models included (the model router's `/v1/inference/included`): this month's
  // use of the plan's models, in plan credits, of its monthly amount (a fixture amount: the router decides it).
  includedModels: {
    plan_id: "next_pro",
    plan_name: "cmux NEXT Pro",
    has_plan: true,
    upgrade_plan: "next_max",
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 312.5, 937.5),
      meter("machines_running", "machines", 6, 32),
      meter("memory", "gib", 48, 512),
      meter("saved_machines", "machines", 14, 100),
      meter("ai_models", "credits", 1200, 1500),
    ],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
  },
  // NEXT Pro on a backend that sells two things apart: credits for model usage and Cloud machine minutes, each
  // with its own balance and its own packs (`machine_credits`, a pack's `kind`).
  twoBalances: {
    plan_id: "next_pro",
    plan_name: "cmux NEXT Pro",
    has_plan: true,
    upgrade_plan: "next_max",
    period_end_ms: END,
    meters: [meter("machine_hours", "hours", 310, 1250), meter("machines_running", "machines", 2, 16)],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: true,
    missing: [],
    account_usage: {
      version: "fixture",
      plan: { id: "next_pro", label: "cmux NEXT Pro", price_usd: 50, upgrade_to: "next_max" },
      bars: [
        { kind: "inference_zdr", scope: "person", unit: "usd", used: 7.4, limit: 20, resets_at: END },
        {
          kind: "inference_zdr",
          scope: "person",
          unit: "usd",
          used: 0.6,
          limit: 2.5,
          window_hours: 5,
          resets_at: null,
        },
      ],
      credits: { balance: 640, can_buy: true, expires_at: Date.UTC(2027, 11, 1) },
      machine_credits: { minutes: 4800, can_buy: true, expires_at: Date.UTC(2027, 11, 6) },
      retained: {
        available: false,
        providers: [],
        agreed_at: null,
        team_required: false,
        team_enabled: false,
        can_manage_team: false,
        active: false,
      },
      retained_multiplier: null,
      estimated_prompts: { zdr: 200, retained: null },
      auto_top_up: { available: false, enabled: false, cap_usd: 0, default_cap_usd: 0, max_cap_usd: 0, used_usd: 0 },
      packs: [
        { id: "pack_10", price_usd: 10, credits: 1000, grants: 1050, kind: "inference" },
        { id: "pack_25", price_usd: 25, credits: 2500, grants: 2625, kind: "inference" },
        { id: "pack_100", price_usd: 100, credits: 10000, grants: 10500, kind: "inference" },
        { id: "pack_minutes_10", price_usd: 10, credits: 1000, grants: 1050, kind: "machine_minutes", minutes: 12600 },
        { id: "pack_minutes_25", price_usd: 25, credits: 2500, grants: 2625, kind: "machine_minutes", minutes: 31500 },
        {
          id: "pack_minutes_100",
          price_usd: 100,
          credits: 10000,
          grants: 10500,
          kind: "machine_minutes",
          minutes: 126000,
        },
      ],
      can_grant: false,
    } satisfies AccountUsage,
  },
  // NEXT Plus with the account's model quotas, credits and packs (`GET /v1/account/usage`): fixture numbers in
  // the answer's shape; the page reads every one of them from the answer.
  inferenceCredits: {
    plan_id: "next_plus",
    plan_name: "cmux NEXT Plus",
    has_plan: true,
    upgrade_plan: "next_pro",
    period_end_ms: END,
    meters: [meter("machine_hours", "hours", 20, 100), meter("machines_running", "machines", 1, 8)],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: true,
    missing: [],
    account_usage: {
      version: "fixture",
      plan: { id: "next_plus", label: "cmux NEXT Plus", price_usd: 10, upgrade_to: "next_pro" },
      bars: [
        { kind: "inference_zdr", scope: "person", unit: "usd", used: 3.2, limit: 8, resets_at: END },
        {
          kind: "inference_zdr",
          scope: "person",
          unit: "usd",
          used: 1.5,
          limit: 1.5,
          window_hours: 5,
          resets_at: null,
        },
        { kind: "inference_retained", scope: "person", unit: "usd", used: 0, limit: 40, resets_at: END },
        { kind: "machine_minutes", scope: "team", unit: "minutes", used: 1200, limit: 6000, resets_at: END },
      ],
      credits: [
        { kind: "inference", balance: 640, granted: 1000, spent: 360, expires_at: Date.UTC(2027, 11, 1) },
        { kind: "machine_minutes", balance: 0, granted: 0, spent: 0, expires_at: null },
      ],
      retained: {
        available: true,
        providers: ["particle"],
        agreed_at: null,
        team_required: false,
        team_enabled: false,
        can_manage_team: false,
        active: false,
      },
      retained_multiplier: 5,
      estimated_prompts: { zdr: 160, retained: 800 },
      auto_top_up: { available: true, enabled: false, cap_usd: 0, default_cap_usd: 10, max_cap_usd: 100, used_usd: 0 },
      packs: [
        { id: "pack_10", price_usd: 10, credits: 1000 },
        { id: "pack_25", price_usd: 25, credits: 2500 },
        { id: "pack_100", price_usd: 100, credits: 10000 },
      ],
      can_grant: false,
    } satisfies AccountUsage,
  },
  teamAdmin: {
    plan_id: "next_team",
    plan_name: "cmux NEXT Team",
    has_plan: true,
    upgrade_plan: "next_pro",
    period_end_ms: END,
    meters: [meter("machine_hours", "hours", 20, 100), meter("machines_running", "machines", 1, 8)],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: true,
    missing: [],
    account_usage: {
      version: "fixture",
      plan: { id: "next_team", label: "cmux NEXT Team", price_usd: 30, upgrade_to: null, per_seat: true },
      seats: { used: 4, total: 5, can_manage: true },
      credit_draw: { used: 120, limit: 500 },
      bars: [
        { kind: "inference_zdr", scope: "person", unit: "usd", used: 3.2, limit: 8, resets_at: END },
        {
          kind: "inference_zdr",
          scope: "person",
          unit: "usd",
          used: 1.5,
          limit: 1.5,
          window_hours: 5,
          resets_at: null,
        },
        { kind: "inference_retained", scope: "person", unit: "usd", used: 0, limit: 40, resets_at: END },
        {
          kind: "inference_zdr",
          scope: "person",
          unit: "usd",
          used: 6,
          limit: 8,
          resets_at: END,
          member: { id: "u_ada", name: "Ada" },
        },
        {
          kind: "inference_zdr",
          scope: "person",
          unit: "usd",
          used: 2,
          limit: 8,
          resets_at: END,
          member: { id: "u_lin", name: "Lin" },
        },
        { kind: "machine_minutes", scope: "team", unit: "minutes", used: 1200, limit: 6000, resets_at: END },
      ],
      credits: { balance: 640, can_buy: true, expires_at: Date.UTC(2027, 11, 1) },
      retained: {
        available: true,
        providers: ["particle"],
        agreed_at: null,
        team_required: true,
        team_enabled: false,
        can_manage_team: true,
        active: false,
      },
      retained_multiplier: 5,
      estimated_prompts: { zdr: 160, retained: 800 },
      auto_top_up: { available: true, enabled: false, cap_usd: 0, default_cap_usd: 10, max_cap_usd: 100, used_usd: 0 },
      packs: [
        { id: "pack_10", price_usd: 10, credits: 1000 },
        { id: "pack_25", price_usd: 25, credits: 2500 },
        { id: "pack_100", price_usd: 100, credits: 10000 },
      ],
      can_grant: false,
    } satisfies AccountUsage,
  },
  teamMember: {
    plan_id: "next_team",
    plan_name: "cmux NEXT Team",
    has_plan: true,
    upgrade_plan: "next_pro",
    period_end_ms: END,
    meters: [meter("machine_hours", "hours", 20, 100), meter("machines_running", "machines", 1, 8)],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: true,
    missing: [],
    account_usage: {
      version: "fixture",
      plan: { id: "next_team", label: "cmux NEXT Team", price_usd: 30, upgrade_to: null, per_seat: true },
      seats: { used: 4, total: 5, can_manage: false },
      credit_draw: { used: 120, limit: 500 },
      bars: [
        { kind: "inference_zdr", scope: "person", unit: "usd", used: 3.2, limit: 8, resets_at: END },
        {
          kind: "inference_zdr",
          scope: "person",
          unit: "usd",
          used: 1.5,
          limit: 1.5,
          window_hours: 5,
          resets_at: null,
        },
        { kind: "inference_retained", scope: "person", unit: "usd", used: 0, limit: 40, resets_at: END },
        { kind: "machine_minutes", scope: "team", unit: "minutes", used: 1200, limit: 6000, resets_at: END },
      ],
      credits: { balance: 640, can_buy: true, expires_at: Date.UTC(2027, 11, 1) },
      retained: {
        available: true,
        providers: ["particle"],
        agreed_at: null,
        team_required: true,
        team_enabled: false,
        can_manage_team: false,
        active: false,
      },
      retained_multiplier: 5,
      estimated_prompts: { zdr: 160, retained: 800 },
      auto_top_up: { available: true, enabled: false, cap_usd: 0, default_cap_usd: 10, max_cap_usd: 100, used_usd: 0 },
      packs: [
        { id: "pack_10", price_usd: 10, credits: 1000 },
        { id: "pack_25", price_usd: 25, credits: 2500 },
        { id: "pack_100", price_usd: 100, credits: 10000 },
      ],
      can_grant: false,
    } satisfies AccountUsage,
  },
};
