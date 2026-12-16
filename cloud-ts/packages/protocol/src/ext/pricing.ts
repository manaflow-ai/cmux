import type { MachineSize } from "../index.ts";

// cmux NEXT pricing in one file: what each plan includes, what model usage costs, what a credit pack buys, and the
// shape of every limit refusal. A PROPOSAL for development (2026-12-05): production plan config, Stripe products and
// prices are not changed by this file. Nothing here is unlimited: every plan has a number for every quota, and a
// missing number means "not offered", never "no limit".
//
// Units. Model usage is counted in USD at the provider's list price (PRICES). Machine time is counted in
// vCPU-minutes, the unit the real plans already use: a minute of a machine counts its vCPUs. One credit is one US
// cent of value in a single balance. A grant or spend belongs to either model usage or machine time.
//
// Scope: the cmux NEXT plans only (Plus, Pro, Max, and the per-seat Team proposal below). Zero-data-retention model
// usage is derived from a plan's monthly price (USD at list per plan dollar, per person a month); shared-data mode is
// free for everyone signed in, paying or not, the same SIGNED_IN_FREE_QUOTA for all (cmux issue
// https://github.com/manaflow-ai/cmux/issues/74496): what a plan buys is zero data retention; machine time is a number
// per plan. A backend is set to one profile (PRICING_PROFILES;
// `matched` unless set),
// and a page reads the numbers a backend answers, never these constants.
//
// PRO AND MAX MACHINE TIME IS A THIRD OF WHAT THE LIVE PLANS GIVE TODAY (9,000 / 225,000 / 900,000 vCPU-minutes):
// shipping it needs a decision on existing subscribers and new plan descriptions. Machines at once, kept machines and
// sizes are the live plans' (8 / 32 / 64 at once).

export const PRICING_VERSION = "2026-12-15.1";

/** The plans people buy. Other plans get the same free shared-data quota. */
export type PricedPlanId = "next_plus" | "next_pro" | "next_max";
export const PRICED_PLANS: readonly PricedPlanId[] = ["next_plus", "next_pro", "next_max"];

/**
 * The offers a backend can be set to (the platform's INFERENCE_PRICING_PROFILE; unset is the default). Machine
 * time is vCPU-minutes a UTC month, a number per plan (and per plan dollar for a seat of NEXT Team). Zero-data-
 * retention model usage is USD at list per person a month for each dollar of the plan's monthly price; shared-data
 * mode has the same allowance for every signed-in person. `zdr_service_tier` is how a zero-data-retention call is asked of Particle (`flex` is slower to
 * start and half the price to cmux; the person's quota counts list either way).
 */
export type PricingProfile = "matched" | "safe3x" | "factor7" | "generous";
export type PricingProfileNumbers = {
  machine_minutes: Readonly<Record<PricedPlanId, number>>;
  team_machine_minutes_per_dollar: number;
  zdr_usage_per_dollar: number;
  retained_multiplier: number;
  zdr_service_tier: "standard" | "flex";
};
export const PRICING_PROFILES: Readonly<Record<PricingProfile, PricingProfileNumbers>> = {
  matched: { machine_minutes: { next_plus: 9_000, next_pro: 75_000, next_max: 300_000 }, team_machine_minutes_per_dollar: 1_500, zdr_usage_per_dollar: 0.4, retained_multiplier: 1.5, zdr_service_tier: "flex" },
  safe3x: { machine_minutes: { next_plus: 7_500, next_pro: 48_000, next_max: 200_000 }, team_machine_minutes_per_dollar: 900, zdr_usage_per_dollar: 0.4, retained_multiplier: 1.5, zdr_service_tier: "flex" },
  factor7: { machine_minutes: { next_plus: 15_000, next_pro: 90_000, next_max: 500_000 }, team_machine_minutes_per_dollar: 1_800, zdr_usage_per_dollar: 0.4, retained_multiplier: 1.5, zdr_service_tier: "flex" },
  generous: { machine_minutes: { next_plus: 22_500, next_pro: 112_500, next_max: 450_000 }, team_machine_minutes_per_dollar: 2_250, zdr_usage_per_dollar: 0.5, retained_multiplier: 1.5, zdr_service_tier: "standard" },
};
export const DEFAULT_PRICING_PROFILE: PricingProfile = "matched";
export const ZDR_USAGE_PER_DOLLAR = PRICING_PROFILES[DEFAULT_PRICING_PROFILE].zdr_usage_per_dollar;

/**
 * A quota of model usage. Every quota is PER PERSON, and both tiers count the same way: USD at list price over a
 * rolling 5 hours, a rolling 7 days and the UTC month. Only bought credits are shared (the wallet of whoever pays).
 */
export type InferenceQuotaUsd = { five_hour_usd: number; week_usd: number; monthly_usd: number };

/**
 * Shared-data mode (the provider may retain and use prompts and outputs, the person agreed): free for everyone signed
 * in, with a plan or without, and the same for all (Austin, 2026-12-08: "the inference is free for non-zdr... no
 * matter what if you pay or not"; "the same free non-ZDR limit for everyone"). The platform's
 * DEFAULT_SIGNED_IN_FREE_LIMITS (cmux-platform SignedInFree.ts), which a backend answers: a page reads that answer.
 */
export const SIGNED_IN_FREE_QUOTA: InferenceQuotaUsd = { five_hour_usd: 1, week_usd: 3, monthly_usd: 10 };
/** No included ZDR on a free plan. A deployment may separately offer a trial. */
const NO_QUOTA: InferenceQuotaUsd = { five_hour_usd: 0, week_usd: 0, monthly_usd: 0 };

/**
 * A legacy profile factor for deployments without free shared-data mode. Current offers read the platform quota.
 */
export const RETAINED_MULTIPLIER = PRICING_PROFILES[DEFAULT_PRICING_PROFILE].retained_multiplier;
/**
 * What one agent prompt costs at list price, for "about N prompts a month": about 11 model calls of ~30k prompt and
 * ~1.5k output tokens on Particle-1. An estimate; the platform's INFERENCE_PROMPT_COST_USD.
 */
export const PROMPT_COST_USD = 0.1;
/** A quota of `monthly` USD: a rolling week of three eighths of it and five rolling hours of an eighth. */
const quotaAt = (monthly: number): InferenceQuotaUsd => ({ five_hour_usd: monthly / 8, week_usd: (monthly * 3) / 8, monthly_usd: monthly });
/** What a plan of `price_usd` a month includes: machine time, and each tier's model usage per person. */
const of = (profile: PricingProfile) => PRICING_PROFILES[profile];
export const retainedQuotaFor = (_price_usd: number, _profile: PricingProfile = DEFAULT_PRICING_PROFILE): InferenceQuotaUsd => SIGNED_IN_FREE_QUOTA;
export const zdrQuotaFor = (price_usd: number, profile: PricingProfile = DEFAULT_PRICING_PROFILE): InferenceQuotaUsd => quotaAt(price_usd * of(profile).zdr_usage_per_dollar);
/** The "Nx more included usage" of a profile. */
export const retainedMultiplierFor = (profile: PricingProfile): number => of(profile).retained_multiplier;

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
    /** The provider may retain and use the data (opt-in): SIGNED_IN_FREE_QUOTA, the same with any plan or none. Never billed. */
    retained: InferenceQuotaUsd;
    /** Auto top-up: the most a month it may buy, by default and at most. Off until the person turns it on. */
    auto_top_up: { default_cap_usd: number; max_cap_usd: number };
  };
};

/**
 * The proposal (the default profile). One Particle-1 call of a coding agent is about $0.009 at list with no cache
 * discount (30k input, 1.5k output), and an agent prompt about $0.10 (PROMPT_COST_USD), so Plus's $4 of zero data
 * retention is about 40 prompts. Shared data is free for everyone signed in, $10 at list a month with any plan or none
 * (SIGNED_IN_FREE_QUOTA). Plus is $10 a month (Austin, 2026-12-06); what a subscriber is charged is the checkout's
 * price, which this file does not set.
 *
 * | Plan        | Machine time (vCPU-min) | Zero data retention | Shared data (free) |
 * | ----------- | ----------------------- | ------------------- | ------------------ |
 * | Signed in   | 0                       | credits only        | $10                |
 * | Plus  $10   | 9,000                   | $4                  | $10                |
 * | Pro   $50   | 75,000                  | $20                 | $10                |
 * | Max   $200  | 300,000                 | $80                 | $10                |
 */
const plan = (profile: PricingProfile, id: PricedPlanId, label: string, price_usd: number, upgrade_to: PricedPlanId | null, machines: Omit<PlanPricing["machines"], "minutes_included">, auto_top_up: PlanPricing["inference"]["auto_top_up"]): PlanPricing => ({
  id,
  label,
  price_usd,
  upgrade_to,
  machines: { ...machines, minutes_included: of(profile).machine_minutes[id] },
  inference: { zdr: zdrQuotaFor(price_usd, profile), retained: SIGNED_IN_FREE_QUOTA, auto_top_up },
});
/** The table of one profile. */
export const planPricingFor = (profile: PricingProfile): Readonly<Record<PricedPlanId, PlanPricing>> => ({
  next_plus: plan(profile, "next_plus", "Plus", 10, "next_pro", { max_active: 8, max_saved: 20, sizes: ["sm", "md"] }, { default_cap_usd: 10, max_cap_usd: 100 }),
  next_pro: plan(profile, "next_pro", "Pro", 50, "next_max", { max_active: 32, max_saved: 20, sizes: ["sm", "md", "lg"] }, { default_cap_usd: 25, max_cap_usd: 250 }),
  next_max: plan(profile, "next_max", "Max", 200, null, { max_active: 64, max_saved: 50, sizes: ["sm", "md", "lg", "xl", "2xl"] }, { default_cap_usd: 100, max_cap_usd: 1_000 }),
});
export const PLAN_PRICING = planPricingFor(DEFAULT_PRICING_PROFILE);

/**
 * cmux NEXT Team, a PROPOSAL with no price decided: one price per seat a month (`NEXT_TEAM_SEAT_USD`, a placeholder
 * until someone names it), at least `NEXT_TEAM_MIN_SEATS` seats. Machine time is one pool for the team, the per-seat
 * amount times its seats. Model usage is each person's own meter, never pooled: a removed member's unused quota does
 * not move to anyone, and a member added mid-period gets the rest of the period's share. Shared-data mode needs the
 * team's admin to turn it on and each person's own agreement. Machines at once and kept are Pro's per seat, up to
 * Max's; sizes are Pro's. Not enforced by any backend yet: the platform's plan table knows no `next_team`.
 */
export const NEXT_TEAM_SEAT_USD = 40;
export const NEXT_TEAM_MIN_SEATS = 2;
export type TeamPricing = { id: "next_team"; label: string; per_seat: true; seat_price_usd: number; seats: number; price_usd: number; machines: PlanPricing["machines"]; inference_per_person: { zdr: InferenceQuotaUsd; retained: InferenceQuotaUsd } };
export const nextTeamPricing = (seats: number, seat_price_usd: number = NEXT_TEAM_SEAT_USD, profile: PricingProfile = DEFAULT_PRICING_PROFILE): TeamPricing => {
  const n = Math.max(NEXT_TEAM_MIN_SEATS, Math.floor(seats));
  const pro = planPricingFor(profile).next_pro.machines;
  const max = planPricingFor(profile).next_max.machines;
  return {
    id: "next_team",
    label: "Team",
    per_seat: true,
    seat_price_usd,
    seats: n,
    price_usd: n * seat_price_usd,
    machines: { max_active: Math.min(max.max_active, pro.max_active * n), max_saved: Math.min(max.max_saved, pro.max_saved * n), sizes: [...pro.sizes], minutes_included: n * seat_price_usd * of(profile).team_machine_minutes_per_dollar },
    inference_per_person: { zdr: zdrQuotaFor(seat_price_usd, profile), retained: SIGNED_IN_FREE_QUOTA },
  };
};
/** The share of a person's monthly quota a member added `elapsed` (0 to 1) of the way through the period gets. */
export const proratedQuota = (q: InferenceQuotaUsd, elapsed: number): InferenceQuotaUsd => {
  const left = Math.min(1, Math.max(0, 1 - elapsed));
  return { five_hour_usd: Math.min(q.five_hour_usd, q.monthly_usd * left), week_usd: Math.min(q.week_usd, q.monthly_usd * left), monthly_usd: q.monthly_usd * left };
};

/**
 * This pricing is the cmux NEXT plans' alone (Plus, Pro, Max). Every other plan id has an explicit row, so none is a
 * missing one (which would read as "not available" by accident, or worse as "no limit"): each has no zero data
 * retention of its own (a finite zero: credits only, and what lifts it is OTHER_PLAN_UPGRADE_TO) and the free
 * shared-data quota everyone signed in has. Their machine limits are not this file's: they stay what each plan has.
 */
const OTHER: { zdr: InferenceQuotaUsd; retained: InferenceQuotaUsd } = { zdr: NO_QUOTA, retained: SIGNED_IN_FREE_QUOTA };
export const OTHER_PLAN_INFERENCE: Readonly<Record<string, { zdr: InferenceQuotaUsd; retained: InferenceQuotaUsd } | null>> = { team: OTHER, go: OTHER, plus: OTHER, pro: OTHER, founders: OTHER, max: OTHER, free: OTHER, intro: OTHER, pass: OTHER };
/** The plan a person on any other plan is offered for included models. */
export const OTHER_PLAN_UPGRADE_TO: PricedPlanId = "next_plus";

/**
 * Model list prices, USD per million tokens (docs.particle.ai/usage-billing, read 2026-12-05: peak default tier;
 * off-peak 20:30 to 04:00 New York and `service_tier: "flex"` are each half). Quotas count at these whatever cmux paid.
 */
export type ModelPrice = { model: string; name: string; provider: string; input: number; cached_input: number | null; output: number };
export const PRICES: readonly ModelPrice[] = [
  { model: "particle-ai/particle-1", name: "Particle-1", provider: "Particle", input: 0.25, cached_input: 0.03, output: 1.0 },
  // No separate cache rate is quoted here for the other models.
  { model: "deepseek-ai/deepseek-v41-flash-1017", name: "DeepSeek V4.1 Flash", provider: "Particle", input: 0.25, cached_input: null, output: 1.0 },
  { model: "moonshotai/kimi-k3.1-pro", name: "Kimi K3.1 Pro", provider: "Particle", input: 1.8, cached_input: null, output: 9.0 },
  { model: "particle-ai/glm-5.3-flash", name: "GLM 5.3 Flash (Particle)", provider: "Particle", input: 0.12, cached_input: null, output: 0.4 },
];

// ---------- credits ----------

/**
 * Each payer has two balances. A pack funds one balance and only that balance can pay for the corresponding usage.
 */
export type CreditKind = "inference" | "machine_minutes";
export const CREDIT_KINDS: readonly CreditKind[] = ["inference", "machine_minutes"];

/**
 * What one credit buys. Model usage: one cent at list price, no markup. Machine time: see `machine_minutes` below.
 * A pack carries `pack_bonus` more credits than the cents paid (a $10 pack is 1,050 credits), whatever they are
 * spent on.
 */
export const CREDIT_VALUE = {
  /** USD of list-price model usage one credit buys. */
  inference_list_usd: 0.01,
  /** The one number of the offer: the share more credits a pack carries than the cents paid. */
  pack_bonus: 0.05,
  /** The same number under its first name. */
  inference_pack_bonus: 0.05,
  /** vCPU-minutes one credit buys: machine time bought with credits is $0.05 a vCPU-hour, so 12. */
  machine_minutes: 12,
} as const;

/**
 * Each type of pack has three prices. `credits` is the cents paid, and what a pack grants is `packCredits`
 * (`grants` says it where a backend answers packs; `inference_credits` is the same number under its first name).
 * Credits bought are used after the plan's own amount, and end 12 months on.
 */
export type CreditPack = {
  id: string;
  price_usd: number;
  credits: number;
  grants?: number;
  inference_credits?: number;
  /** What the pack is of, where the backend sells two kinds: model usage credits, or machine minutes (`minutes`). */
  kind?: CreditKind;
  minutes?: number;
};
export const CREDIT_PACKS: readonly CreditPack[] = [
  { id: "pack_10", price_usd: 10, credits: 1_000 },
  { id: "pack_25", price_usd: 25, credits: 2_500 },
  { id: "pack_100", price_usd: 100, credits: 10_000 },
];
/** The credits a pack grants: the cents paid and the bonus on top. */
export const packCredits = (pack: CreditPack): number => Math.round(pack.credits * (1 + CREDIT_VALUE.pack_bonus));
/** Keep the original model pack ids stable. A machine pack carries its own id even on older clients. */
export const MACHINE_MINUTE_PACKS: readonly CreditPack[] = CREDIT_PACKS.map((pack) => {
  const grants = packCredits(pack);
  return { ...pack, id: pack.id.replace(/^pack_/, "pack_minutes_"), kind: "machine_minutes", grants, minutes: grants * CREDIT_VALUE.machine_minutes };
});
export const CREDIT_LIFE_DAYS = 365;

/** One grant: `key` makes it happen once (a Stripe event id, a development grant's own key). */
export type CreditGrant = {
  /** An older grant with no kind belongs to model usage. */
  kind?: CreditKind;
  credits: number;
  /** At most 200 characters; the same key again changes nothing and answers the first grant. */
  key: string;
  source: "purchase" | "auto_top_up" | "development" | "adjustment";
  /** The pack bought, where one was. */
  pack?: string;
};
export type CreditBalance = { balance: number; granted: number; spent: number; expires_at: number | null };
/**
 * The ledger (cmux platform, one per team; `src/server/inference/Ledger.ts`). Who may grant: the billing webhook's
 * service credential, and on development only a signed-in person for their own team (`cloud inference credits
 * grant`). A person never grants on production. `spend` takes what is there up to `credits` and says how much.
 */
export type CreditsLedger = {
  grant(team: string, grant: CreditGrant, at: number): Promise<{ granted: boolean; balance: CreditBalance }>;
  spend(team: string, kind: CreditKind, credits: number, key: string, at: number): Promise<{ spent: number; balance: CreditBalance }>;
  balance(team: string, at: number, kind?: CreditKind): Promise<CreditBalance>;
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
  upgrade_to?: PricedPlanId | "next_team";
  /** The balance for this limit. Older responses omit the kind, which follows the limit's resource. */
  credits?: { kind?: CreditKind; balance: number; can_buy: boolean };
  /**
   * The other data tier is open: from `inference_retained`, zero data retention (its own quota, then credits); from
   * `inference_zdr`, shared-data mode, with how many times more it gives (a page says "5x more, free" from this).
   */
  switch_to?: "zdr" | "retained";
  retained_multiplier?: number;
};
export const LIMIT_CODES = ["cloud_inference_limit", "cloud_spend_cap", "cloud_hours_exhausted", "cloud_machine_limit", "cloud_saved_limit", "cloud_size_locked"] as const;

// ---------- the account area ----------

/** `member`: whose meter this is, on a per-seat plan's page for an admin (absent: the reader's own, or the team's). */
export type UsageBar = { kind: LimitKind; scope: "person" | "team"; unit: "usd" | "minutes" | "machines"; used: number; limit: number; window_hours?: number; resets_at: number | null; member?: { id: string; name: string } };
/**
 * `GET /v1/account/usage`: everything the account's billing area shows, in one answer. `bars`: every quota of the
 * plan with what is used. `credits`: the model usage balance. `machine_credits`: the machine minutes bought apart,
 * where the backend keeps them (absent: it has one balance). `retained`: the opt-in tier's switch state. `auto_top_up`: off
 * unless `enabled`. `packs`: what can be bought (empty: buying is not offered on this backend).
 */
export type AccountUsage = {
  version: string;
  /** `per_seat`: the plan is priced per seat (NEXT Team; not offered yet, so no backend says it today). */
  plan: { id: string | null; label: string | null; price_usd: number | null; upgrade_to: PricedPlanId | "next_team" | null; per_seat?: boolean };
  /** A per-seat plan's seats; absent on every other plan. */
  seats?: { used: number; total: number; can_manage: boolean };
  /** What this person has drawn of the team's credits against their own cap; absent where there is none. */
  credit_draw?: { used: number; limit: number | null };
  bars: UsageBar[];
  credits: { balance: number; can_buy: boolean; expires_at: number | null };
  /** Machine minutes bought apart from model usage: what is left of them, in vCPU-minutes. */
  machine_credits?: { minutes: number; can_buy: boolean; expires_at: number | null };
  retained: { available: boolean; free?: boolean; providers: string[]; agreed_at: number | null; team_required: boolean; team_enabled: boolean; can_manage_team: boolean; active: boolean };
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
