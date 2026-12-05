// Settings > Accounts > Billing as `cmux billing usage --json` answers it (cmux-tui
// cli/billing_usage.rs, whose tests build the same shapes): the gallery's states and the
// mock host's default. The numbers are fixture values matching the NEXT plan tiers (the page never
// has a plan's numbers of its own: every limit is the server's); plan names are the app's
// (`BillingStrings.planName`); no price comes from here.
import type { BillingByDay, BillingMeter, BillingPeriod, BillingRates, BillingSummary } from "./ops";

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
  | "hiddenMachines";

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
      meter("machine_hours", "hours", 0, 375),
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
};
