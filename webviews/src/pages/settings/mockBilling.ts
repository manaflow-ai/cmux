// Settings > Accounts > Billing as `cmux billing usage --json` answers it (cmux-tui
// cli/billing_usage.rs, whose tests build the same shapes): the gallery's states and the
// mock host's default. The numbers are fixture values matching the NEXT plan tiers (the page never
// has a plan's numbers of its own: every limit is the server's); plan names are the app's
// (`BillingStrings.planName`); no price comes from here.
import type { BillingMeter, BillingSummary } from "./ops";

const END = Date.UTC(2027, 0, 1);

function meter(id: BillingMeter["id"], unit: BillingMeter["unit"], used: number, limit: number | null): BillingMeter {
  if (limit === null) return { id, unit, used, limit, left: null, fraction: null, state: "no_limit" };
  const fraction = limit > 0 ? Math.min(used / limit, 1) : 1;
  const state =
    used >= limit && (limit > 0 || used > 0) ? "over" : limit === 0 ? "ok" : fraction >= 0.8 ? "near" : "ok";
  return { id, unit, used, limit, left: Math.max(limit - used, 0), fraction, state };
}

export type MockBillingState = "noPlan" | "planNoCard" | "zeroUsage" | "midUsage" | "overLimit" | "includedModels";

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
};
