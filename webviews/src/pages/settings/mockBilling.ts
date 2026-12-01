// Settings > Accounts > Billing as `cmux billing usage --json` answers it (cmux-tui
// cli/billing_usage.rs, whose tests build the same shapes): the gallery's states and the
// mock host's default. The numbers are made up (the page never has a plan's numbers of its own: every
// limit is the server's); plan names are the app's (`BillingStrings.planName`); no price comes from here.
import type { BillingMeter, BillingSummary } from "./ops";

const END = Date.UTC(2027, 0, 1);

function meter(id: BillingMeter["id"], unit: BillingMeter["unit"], used: number, limit: number | null): BillingMeter {
  if (limit === null) return { id, unit, used, limit, left: null, fraction: null, state: "no_limit" };
  const fraction = limit > 0 ? Math.min(used / limit, 1) : 1;
  const state =
    used >= limit && (limit > 0 || used > 0) ? "over" : limit === 0 ? "ok" : fraction >= 0.8 ? "near" : "ok";
  return { id, unit, used, limit, left: Math.max(limit - used, 0), fraction, state };
}

export type MockBillingState = "noPlan" | "planNoCard" | "zeroUsage" | "midUsage" | "overLimit";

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
  // A new period on a paid plan: nothing used yet.
  zeroUsage: {
    plan_id: "next_plus",
    plan_name: "cmux NEXT Plus",
    has_plan: true,
    upgrade_plan: "next_pro",
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 0, 40),
      meter("machines_running", "machines", 0, 2),
      meter("memory", "gib", 0, null),
      meter("saved_machines", "machines", 0, 4),
      meter("spend_past_plan", "usd", 0, 20),
    ],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
  },
  midUsage: {
    plan_id: "next_pro",
    plan_name: "cmux NEXT Pro",
    has_plan: true,
    upgrade_plan: "next_max",
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 42.5, 100),
      meter("machines_running", "machines", 2, 5),
      meter("memory", "gib", 24, null),
      meter("saved_machines", "machines", 3, 10),
      meter("spend_past_plan", "usd", 0, 40),
    ],
    payment: { attached: true, brand: "visa", last4: "4242" },
    test_mode: false,
    missing: [],
  },
  overLimit: {
    plan_id: "next_pro",
    plan_name: "cmux NEXT Pro",
    has_plan: true,
    upgrade_plan: "next_max",
    period_end_ms: END,
    meters: [
      meter("machine_hours", "hours", 100, 100),
      meter("machines_running", "machines", 5, 5),
      meter("memory", "gib", 80, null),
      meter("saved_machines", "machines", 9, 10),
      meter("spend_past_plan", "usd", 38.4, 40),
    ],
    payment: { attached: true, brand: "mastercard", last4: "5100" },
    test_mode: false,
    missing: ["machines"],
  },
};
