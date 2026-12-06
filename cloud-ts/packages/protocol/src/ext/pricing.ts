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
// Machines are NOT cut by this proposal (2026-12-05: "no cut"): machines at once and machine time are the real NEXT
// plans' numbers as the billing map read them (8 / 32 / 64 at once; 90,000 / 225,000 / 900,000 vCPU-minutes a
// month). Only model usage and credits are new.

export const PRICING_VERSION = "2026-12-05.2";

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
const times = (q: InferenceQuotaUsd, by: number): InferenceQuotaUsd => ({ five_hour_usd: q.five_hour_usd * by, week_usd: q.week_usd * by, monthly_usd: q.monthly_usd * by });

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
 * The proposal. Machines: today's limits, except that machine time becomes a number (today `hoursIncluded: null`).
 * Model usage: one Particle-1 call of a coding agent costs about $0.009 at list with no cache discount (30k input,
 * 1.5k output), and an agent prompt about $0.10 (PROMPT_COST_USD), so $8 is about 80 prompts and $80 about 800. The
 * zero-data-retention amount is the most cmux can pay the provider for one person a month (40% of the price); the
 * retained amount costs cmux nothing and is RETAINED_MULTIPLIER times it.
 */
export const PLAN_PRICING: Readonly<Record<PricedPlanId, PlanPricing>> = {
  next_plus: {
    id: "next_plus",
    label: "Plus",
    price_usd: 20,
    upgrade_to: "next_pro",
    machines: { max_active: 8, max_saved: 20, sizes: ["sm", "md"], minutes_included: 90_000 },
    inference: {
      zdr: { five_hour_usd: 1, week_usd: 3, monthly_usd: 8 },
      retained: times({ five_hour_usd: 1, week_usd: 3, monthly_usd: 8 }, RETAINED_MULTIPLIER),
      auto_top_up: { default_cap_usd: 10, max_cap_usd: 100 },
    },
  },
  next_pro: {
    id: "next_pro",
    label: "Pro",
    price_usd: 50,
    upgrade_to: "next_max",
    machines: { max_active: 32, max_saved: 20, sizes: ["sm", "md", "lg"], minutes_included: 225_000 },
    inference: {
      zdr: { five_hour_usd: 2.5, week_usd: 7.5, monthly_usd: 20 },
      retained: times({ five_hour_usd: 2.5, week_usd: 7.5, monthly_usd: 20 }, RETAINED_MULTIPLIER),
      auto_top_up: { default_cap_usd: 25, max_cap_usd: 250 },
    },
  },
  next_max: {
    id: "next_max",
    label: "Max",
    price_usd: 200,
    upgrade_to: null,
    machines: { max_active: 64, max_saved: 50, sizes: ["sm", "md", "lg", "xl", "2xl"], minutes_included: 900_000 },
    inference: {
      zdr: { five_hour_usd: 10, week_usd: 30, monthly_usd: 80 },
      retained: times({ five_hour_usd: 10, week_usd: 30, monthly_usd: 80 }, RETAINED_MULTIPLIER),
      auto_top_up: { default_cap_usd: 100, max_cap_usd: 1_000 },
    },
  },
};

/**
 * Model usage for every other plan id, so no plan is a missing row (a missing row would read as "not available" by
 * accident, or worse as "no limit"). The same per-person windows; `null` is an explicit "includes none". A classic
 * plan takes its NEXT equivalent's quota by price; Team ($60 a seat) sits between Pro and Max by price; a free
 * account and a pass include none until someone decides a taste amount. The platform enforces only the three NEXT
 * plans today (its plan table knows no other id): these rows are the proposal for the rest.
 */
const zdrAt = (monthly: number): InferenceQuotaUsd => ({ five_hour_usd: monthly / 8, week_usd: (monthly * 3) / 8, monthly_usd: monthly });
export const OTHER_PLAN_INFERENCE: Readonly<Record<string, { zdr: InferenceQuotaUsd; retained: InferenceQuotaUsd } | null>> = {
  team: { zdr: zdrAt(24), retained: times(zdrAt(24), RETAINED_MULTIPLIER) },
  go: { zdr: zdrAt(6), retained: times(zdrAt(6), RETAINED_MULTIPLIER) },
  plus: { zdr: zdrAt(6), retained: times(zdrAt(6), RETAINED_MULTIPLIER) },
  pro: { zdr: zdrAt(20), retained: times(zdrAt(20), RETAINED_MULTIPLIER) },
  founders: { zdr: zdrAt(20), retained: times(zdrAt(20), RETAINED_MULTIPLIER) },
  max: { zdr: zdrAt(80), retained: times(zdrAt(80), RETAINED_MULTIPLIER) },
  free: null,
  intro: null,
  pass: null,
};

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
 * What one credit (one US cent paid) buys. Model usage: list price plus 20% (the card fee is about 3.5% of a $10
 * pack; the rest is margin). Machine time: see `machine_minutes` below.
 */
export const CREDIT_VALUE = {
  /** USD of list-price model usage one credit buys. */
  inference_list_usd: 0.01 / 1.2,
  /**
   * vCPU-minutes one credit buys: the decided price of machine time past a plan's pool, the compute overage rate of
   * $0.02 a vCPU-hour ($0.08 an hour of the standard 4 vCPU machine; cmux-platform billing/Margin.ts
   * NEXT_OVERAGE_VCPU_HOUR_USD, which Credits.ts MACHINE_MINUTES_PER_CREDIT derives the same 30 from).
   */
  machine_minutes: 30,
} as const;

/** The packs sold, each for either kind. Credits bought are used after the plan's own amount, and end 12 months on. */
export type CreditPack = { id: string; price_usd: number; credits: number };
export const CREDIT_PACKS: readonly CreditPack[] = [
  { id: "pack_10", price_usd: 10, credits: 1_000 },
  { id: "pack_25", price_usd: 25, credits: 2_500 },
  { id: "pack_100", price_usd: 100, credits: 10_000 },
];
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
