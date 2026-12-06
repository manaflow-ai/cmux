import type { MachineSize } from "../index.ts";

// cmux NEXT pricing in one file: what each plan includes, what model usage costs, what a credit pack buys, and the
// shape of every limit refusal. A PROPOSAL for development (2026-12-05): production plan config, Stripe products and
// prices are not changed by this file. Nothing here is unlimited: every plan has a number for every quota, and a
// missing number means "not offered", never "no limit".
//
// Units. Model usage is counted in USD at the provider's list price (PRICES). Machine time is counted in
// vCPU-minutes, the unit the real plans already use: a minute of a machine counts its vCPUs. One credit is one US
// cent of either kind's price, so a pack is the same thing whichever kind it tops up.
//
// The amounts are DERIVED from a plan's monthly price by two numbers, never typed (2026-12-05: "machine and inference
// limits should just be 1.5x", against Capy's 1,500 machine minutes and $1 of model usage per plan dollar):
//
//   MACHINE_MINUTES_PER_DOLLAR  2,250 vCPU-minutes of machine time a month per plan dollar
//   SHARED_USAGE_PER_DOLLAR     $1.50 of model usage at list, per person a month, in shared-data mode per plan dollar
//   RETAINED_MULTIPLIER         5: zero data retention is the shared-data amount over it, 30% of the plan's price
//
// THE MACHINE TIME IS HALF OF WHAT THE LIVE PLANS GIVE TODAY (90,000 / 225,000 / 900,000 vCPU-minutes): shipping it
// needs a decision on existing subscribers and new plan descriptions. Machines at once, kept machines and sizes are
// the live plans' (8 / 32 / 64 at once).

export const PRICING_VERSION = "2026-12-05.3";

/** vCPU-minutes of machine time a UTC month for each dollar of a plan's monthly price. */
export const MACHINE_MINUTES_PER_DOLLAR = 2_250;
/** USD of model usage at list, per person a month, in shared-data mode for each dollar of a plan's monthly price. */
export const SHARED_USAGE_PER_DOLLAR = 1.5;

/** The plans people buy. Others (free, legacy) include no Cloud machines and no model usage. */
export type PricedPlanId = "next_plus" | "next_pro" | "next_max";
export const PRICED_PLANS: readonly PricedPlanId[] = ["next_plus", "next_pro", "next_max"];

/**
 * A quota of model usage. Every quota is PER PERSON, and both tiers count the same way: USD at list price over a
 * rolling 5 hours, a rolling 7 days and the UTC month. Only bought credits are shared (the wallet of whoever pays).
 */
export type InferenceQuotaUsd = { five_hour_usd: number; week_usd: number; monthly_usd: number };

/**
 * How many times the zero-data-retention quota a person gets in shared-data mode (the retained tier). People are told
 * this number ("5x more included usage"), read from the backend's answer (`retained_multiplier`), never from a page.
 * The platform's INFERENCE_RETAINED_MULTIPLIER; raising it needs the provider's agreement on volume.
 */
export const RETAINED_MULTIPLIER = 5;
/**
 * What one agent prompt costs at list price, for "about N prompts a month": about 11 model calls of ~30k prompt and
 * ~1.5k output tokens on Particle-1. An estimate; the platform's INFERENCE_PROMPT_COST_USD.
 */
export const PROMPT_COST_USD = 0.1;
/** A quota of `monthly` USD: a rolling week of three eighths of it and five rolling hours of an eighth. */
const quotaAt = (monthly: number): InferenceQuotaUsd => ({ five_hour_usd: monthly / 8, week_usd: (monthly * 3) / 8, monthly_usd: monthly });
/** What a plan of `price_usd` a month includes: machine time, and each tier's model usage per person. */
export const machineMinutesFor = (price_usd: number): number => price_usd * MACHINE_MINUTES_PER_DOLLAR;
export const retainedQuotaFor = (price_usd: number): InferenceQuotaUsd => quotaAt(price_usd * SHARED_USAGE_PER_DOLLAR);
export const zdrQuotaFor = (price_usd: number): InferenceQuotaUsd => quotaAt((price_usd * SHARED_USAGE_PER_DOLLAR) / RETAINED_MULTIPLIER);
const inferenceFor = (price_usd: number) => ({ zdr: zdrQuotaFor(price_usd), retained: retainedQuotaFor(price_usd) });

export type PlanPricing = {
  id: PricedPlanId;
  label: string;
  /** USD a month. */
  price_usd: number;
  /** The plan that lifts this plan's limits, or null for the largest. */
  upgrade_to: PricedPlanId | null;
  machines: {
    /** Running at once, and kept (running or paused). */
    max_active: number;
    max_saved: number;
    sizes: MachineSize[];
    /** vCPU-minutes a UTC month. Past them: machine-minute credits, else a start is refused. */
    minutes_included: number;
  };
  inference: {
    /** Zero data retention: cmux pays the provider. Past the month's amount: inference credits, else refused. */
    zdr: InferenceQuotaUsd;
    /** The provider may retain and use the data (opt-in): costs cmux nothing, and is still a quota. Never billed. */
    retained: InferenceQuotaUsd;
    /** Auto top-up: the most a month it may buy, by default and at most. Off until the person turns it on. */
    auto_top_up: { default_cap_usd: number; max_cap_usd: number };
  };
};

/**
 * The proposal. Model usage: one Particle-1 call of a coding agent costs about $0.009 at list with no cache discount
 * (30k input, 1.5k output), and an agent prompt about $0.10 (PROMPT_COST_USD), so Plus's $6 of zero data retention is
 * about 60 prompts and its $30 of shared data about 300. The zero-data-retention amount is the most cmux can pay a
 * provider for one person a month (30% of the price); the shared-data amount costs cmux nothing.
 *
 * | Plan        | Machine time (vCPU-min) | Zero data retention | Shared data |
 * | ----------- | ----------------------- | ------------------- | ----------- |
 * | Plus  $20   | 45,000                  | $6                  | $30         |
 * | Pro   $50   | 112,500                 | $15                 | $75         |
 * | Max   $200  | 450,000                 | $60                 | $300        |
 */
const plan = (id: PricedPlanId, label: string, price_usd: number, upgrade_to: PricedPlanId | null, machines: Omit<PlanPricing["machines"], "minutes_included">, auto_top_up: PlanPricing["inference"]["auto_top_up"]): PlanPricing => ({
  id,
  label,
  price_usd,
  upgrade_to,
  machines: { ...machines, minutes_included: machineMinutesFor(price_usd) },
  inference: { ...inferenceFor(price_usd), auto_top_up },
});
export const PLAN_PRICING: Readonly<Record<PricedPlanId, PlanPricing>> = {
  next_plus: plan("next_plus", "Plus", 20, "next_pro", { max_active: 8, max_saved: 20, sizes: ["sm", "md"] }, { default_cap_usd: 10, max_cap_usd: 100 }),
  next_pro: plan("next_pro", "Pro", 50, "next_max", { max_active: 32, max_saved: 20, sizes: ["sm", "md", "lg"] }, { default_cap_usd: 25, max_cap_usd: 250 }),
  next_max: plan("next_max", "Max", 200, null, { max_active: 64, max_saved: 50, sizes: ["sm", "md", "lg", "xl", "2xl"] }, { default_cap_usd: 100, max_cap_usd: 1_000 }),
};

/**
 * Every other plan id by the same rule on its own price, so no plan is a missing row (a missing row would read as
 * "not available" by accident, or worse as "no limit"): Team is per seat. `null` is an explicit "includes none": a
 * free account and a pass include none until someone decides a taste amount. The platform enforces only the three
 * NEXT plans today (its plan table knows no other id): these rows are the proposal for the rest.
 */
export const OTHER_PLAN_PRICE_USD: Readonly<Record<string, number | null>> = { team: 60, go: 15, plus: 15, pro: 50, founders: 50, max: 200, free: null, intro: null, pass: null };
const others = <T>(of: (price_usd: number) => T): Readonly<Record<string, T | null>> => Object.fromEntries(Object.entries(OTHER_PLAN_PRICE_USD).map(([id, price]) => [id, price === null ? null : of(price)]));
export const OTHER_PLAN_INFERENCE: Readonly<Record<string, { zdr: InferenceQuotaUsd; retained: InferenceQuotaUsd } | null>> = others(inferenceFor);
/** vCPU-minutes a month (Team: per seat), or null: no Cloud machine time. */
export const OTHER_PLAN_MACHINE_MINUTES: Readonly<Record<string, number | null>> = others(machineMinutesFor);

/**
 * Model list prices, USD per million tokens (docs.particle.ai/usage-billing, read 2026-12-05: peak default tier;
 * off-peak 20:30 to 04:00 New York and `service_tier: "flex"` are each half). Quotas count at these whatever cmux paid.
 */
export type ModelPrice = { model: string; name: string; provider: string; input: number; cached_input: number; output: number };
export const PRICES: readonly ModelPrice[] = [
  { model: "particle-ai/particle-1", name: "Particle-1", provider: "Particle", input: 0.25, cached_input: 0.03, output: 1.0 },
];

// ---------- credits ----------

/** What a credit tops up. One ledger, one balance per team and kind. */
export type CreditKind = "inference" | "machine_minutes";
export const CREDIT_KINDS: readonly CreditKind[] = ["inference", "machine_minutes"];

/**
 * What one credit buys. Model usage: one cent at list price, no markup, and a pack carries `inference_pack_bonus`
 * more credits than the cents paid (a $10 pack is 1,050 credits). After a 3.5% card fee cmux keeps $9.65 of that $10
 * and owes $10.50 of usage at list: -$0.85 (-8.5% of the price) where cmux pays list (Particle at peak, Opus), +$4.40
 * (+44%) where it pays half (Particle off-peak or flex). Machine time: see `machine_minutes` below.
 */
export const CREDIT_VALUE = {
  /** USD of list-price model usage one credit buys. */
  inference_list_usd: 0.01,
  /** The one number of the offer: the share more model-usage credits a pack carries than the cents paid. */
  inference_pack_bonus: 0.05,
  /**
   * vCPU-minutes one credit buys: the decided price of machine time past a plan's pool, the compute overage rate of
   * $0.02 a vCPU-hour ($0.08 an hour of the standard 4 vCPU machine; cmux-platform billing/Margin.ts
   * NEXT_OVERAGE_VCPU_HOUR_USD, which Credits.ts MACHINE_MINUTES_PER_CREDIT derives the same 30 from). Capy sells
   * the same vCPU-hour for $0.10, so no bonus is added here.
   */
  machine_minutes: 30,
} as const;

/**
 * The packs sold, each for either kind: `credits` is the cents paid, and what a pack grants is `packCredits` (model
 * usage carries a bonus; `inference_credits` says it where a backend answers packs). Credits bought are used after
 * the plan's own amount, and end 12 months on.
 */
export type CreditPack = { id: string; price_usd: number; credits: number; inference_credits?: number };
export const CREDIT_PACKS: readonly CreditPack[] = [
  { id: "pack_10", price_usd: 10, credits: 1_000 },
  { id: "pack_25", price_usd: 25, credits: 2_500 },
  { id: "pack_100", price_usd: 100, credits: 10_000 },
];
/** The credits a pack of `kind` grants: the cents paid, and for model usage the bonus on top. */
export const packCredits = (kind: CreditKind, pack: CreditPack): number => (kind === "inference" ? Math.round(pack.credits * (1 + CREDIT_VALUE.inference_pack_bonus)) : pack.credits);
export const CREDIT_LIFE_DAYS = 365;

/** One grant: `key` makes it happen once (a Stripe event id, a development grant's own key). */
export type CreditGrant = {
  kind: CreditKind;
  credits: number;
  /** At most 200 characters; the same key again changes nothing and answers the first grant. */
  key: string;
  source: "purchase" | "auto_top_up" | "development" | "adjustment";
  /** The pack bought, where one was. */
  pack?: string;
};
export type CreditBalance = { kind: CreditKind; balance: number; granted: number; spent: number; expires_at: number | null };
/**
 * The ledger (cmux platform, one per team; `src/server/inference/Ledger.ts`). Who may grant: the billing webhook's
 * service credential, and on development only a signed-in person for their own team (`cloud inference credits
 * grant`). A person never grants on production. `spend` takes what is there up to `credits` and says how much.
 */
export type CreditsLedger = {
  grant(team: string, grant: CreditGrant, at: number): Promise<{ granted: boolean; balance: CreditBalance }>;
  spend(team: string, kind: CreditKind, credits: number, key: string, at: number): Promise<{ spent: number; balance: CreditBalance }>;
  balance(team: string, at: number): Promise<CreditBalance[]>;
};

// ---------- limits ----------

/** What ran out. */
export type LimitKind = "inference_zdr" | "inference_retained" | "machine_minutes" | "machines" | "saved_machines" | "size" | "spend_cap";

/**
 * `details.limit` of every limit refusal (`cloud_inference_limit`, `cloud_spend_cap`, `cloud_hours_exhausted`,
 * `cloud_machine_limit`, `cloud_saved_limit`, `cloud_size_locked`): enough for a page to offer "Upgrade to X" and
 * "Buy credits" without a table of its own. `used` and `limit` are in `unit`. An absent `upgrade_to` or `credits`
 * means that way on is not there.
 */
export type LimitDetails = {
  kind: LimitKind;
  /** Whose it is: the person's own quota, the team's (machines, a team ceiling), or the shared wallet of credits. */
  scope: "person" | "team" | "team_wallet";
  plan: string | null;
  unit: "usd" | "minutes" | "machines" | "size";
  used?: number;
  limit?: number;
  /** For a rolling window of model usage: its length. Absent: the month. */
  window_hours?: number;
  /** ms since the epoch; absent when not known (a rolling window frees as its oldest usage ages out). */
  resets_at?: number;
  upgrade_to?: PricedPlanId;
  credits?: { kind: CreditKind; balance: number; can_buy: boolean };
  /**
   * The other data tier is open: from `inference_retained`, zero data retention (its own quota, then credits); from
   * `inference_zdr`, shared-data mode, with how many times more it gives (a page says "5x more, free" from this).
   */
  switch_to?: "zdr" | "retained";
  retained_multiplier?: number;
};
export const LIMIT_CODES = ["cloud_inference_limit", "cloud_spend_cap", "cloud_hours_exhausted", "cloud_machine_limit", "cloud_saved_limit", "cloud_size_locked"] as const;

// ---------- the account area ----------

export type UsageBar = { kind: LimitKind; scope: "person" | "team"; unit: "usd" | "minutes" | "machines"; used: number; limit: number; window_hours?: number; resets_at: number | null };
/**
 * `GET /v1/account/usage`: everything the account's billing area shows, in one answer. `bars`: every quota of the
 * plan with what is used. `credits`: both balances. `retained`: the opt-in tier's switch state. `auto_top_up`: off
 * unless `enabled`. `packs`: what can be bought (empty: buying is not offered on this backend).
 */
export type AccountUsage = {
  version: string;
  plan: { id: string | null; label: string | null; price_usd: number | null; upgrade_to: PricedPlanId | null };
  bars: UsageBar[];
  credits: CreditBalance[];
  retained: { available: boolean; providers: string[]; agreed_at: number | null; team_required: boolean; team_enabled: boolean; can_manage_team: boolean; active: boolean };
  /** "5x more included usage" in shared-data mode: the number, or null when it is not offered. */
  retained_multiplier: number | null;
  /** "About N agent prompts a month" for each tier on this plan; null where the tier has no quota of the person's. */
  estimated_prompts: { zdr: number | null; retained: number | null };
  auto_top_up: { available: boolean; enabled: boolean; cap_usd: number; default_cap_usd: number; max_cap_usd: number; used_usd: number };
  packs: CreditPack[];
  /** Whether a pack can be bought here (`POST /v1/model-route/credits/checkout`); false where no payment is taken. */
  can_buy?: boolean;
  /** Whether a person may grant themselves credits here (development only). */
  can_grant: boolean;
};
