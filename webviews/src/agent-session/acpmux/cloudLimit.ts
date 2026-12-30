// A Cloud limit the person hit, and the ways past it, as one card (Austin, 2026-12-05: "we should prompt user to
// upgrade if they hit a limit ... or prompt them about buying usage credits as well (either inference or machine
// minute credits on top)"). Every limit refusal of Cloud v2 reads the same way: what was hit, how much of it is
// used and when it resets, then Upgrade to the plan that lifts it, Buy credits where credits cover it, the person's
// own model login where a model quota is the limit, and This Mac.
//
// The server says the limit on the refusal's details. The contract (`details.limit`):
//   { kind, plan, unit, used?, limit?, window_hours?, resets_at?, upgrade_to?, credits?: { kind, balance, can_buy },
//     switch_to?: "zdr" }   (cloud-ts/packages/protocol/src/ext/pricing.ts `LimitDetails`)
// A refusal without it is read from its code and the details the control plane sends today
// (cloud-ts/server/control/src/features/model-route/tiers.ts, cloud-ts/packages/protocol/src/ext/plan.ts).
//
// Nothing is assumed in the person's favour: credits are offered only when the server says they can be bought
// (`credits.can_buy`), and an upgrade only to a plan above the one named.
import { CLOUD_PLANS, isCloudPlanId, type CloudPlanId } from "./cloudPlans";
import { translate, type StringKey, type Translate } from "./i18n";
import { intl } from "../../ui/intl";
import { releaseFlagOn } from "../../experiments/releaseFlags";

export type CloudLimitKind =
  | "machines"
  | "saved_machines"
  | "machine_minutes"
  | "spend_cap"
  | "inference_zdr"
  | "inference_retained";
export type CloudLimitUnit = "usd" | "minutes" | "machines";
/// Whose limit it is: the person's own quota, the team's, or the shared wallet of bought credits.
export type CloudLimitScope = "person" | "team" | "team_wallet";
/// One balance of top-up credits covers machine time and model usage alike; `kind` is only what an older backend
/// still names.
export type CloudLimitCredits = { kind?: "inference" | "machine_minutes"; balance?: number; canBuy: boolean };
export type CloudLimit = {
  kind: CloudLimitKind;
  plan?: CloudPlanId;
  used?: number;
  limit?: number;
  unit?: CloudLimitUnit;
  /// Unix milliseconds.
  resetsAt?: number;
  upgradeTo?: CloudPlanId;
  credits?: CloudLimitCredits;
  /// A rolling window of model usage, in hours (5, 168); absent: the month.
  windowHours?: number;
  scope?: CloudLimitScope;
  /// The other data tier is still open. From the shared-data tier: zero data retention. From zero data retention:
  /// shared-data mode, which is free and gives `retainedMultiplier` times the usage (the consent popup asks first).
  switchTo?: "zdr" | "retained";
  retainedMultiplier?: number;
  /// The way past it is the per-seat team plan (`upgrade_to: "next_team"`): moving to it, or, already on it, one
  /// more seat. Billing is where either is done.
  teamPlan?: "move" | "seat";
};
/// What the card offers, in the order it draws them: the first is the filled button.
export type CloudLimitAction =
  | "switch-zdr"
  | "switch-retained"
  | "upgrade"
  | "team-plan"
  | "buy-credits"
  | "manage-billing"
  | "own-login"
  | "retry"
  | "run-here";

/// The refusal codes that are a limit (the start card and the chat's line draw this card for them).
export const CLOUD_LIMIT_CODES: ReadonlySet<string> = new Set([
  "cloud_machine_limit",
  "cloud_saved_limit",
  "cloud_hours_exhausted",
  "cloud_inference_limit",
  "cloud_spend_cap",
  "cloud_member_budget",
]);

/// The per-seat team plan's id (cloud-ts protocol ext/pricing.ts).
export const CLOUD_TEAM_PLAN = "next_team";

const KIND_OF_CODE: Record<string, CloudLimitKind> = {
  cloud_machine_limit: "machines",
  cloud_saved_limit: "saved_machines",
  cloud_hours_exhausted: "machine_minutes",
  cloud_inference_limit: "inference_zdr",
  cloud_spend_cap: "spend_cap",
  cloud_member_budget: "spend_cap",
};
const KINDS: ReadonlySet<string> = new Set<CloudLimitKind>([
  "machines",
  "saved_machines",
  "machine_minutes",
  "spend_cap",
  "inference_zdr",
  "inference_retained",
]);
const UNIT_OF_KIND: Record<CloudLimitKind, CloudLimitUnit> = {
  machines: "machines",
  saved_machines: "machines",
  machine_minutes: "minutes",
  spend_cap: "usd",
  inference_zdr: "usd",
  inference_retained: "usd",
};
/// The NEXT plans, smallest first: an upgrade is only ever to a plan above the one the refusal names.
const LADDER: readonly CloudPlanId[] = ["next_plus", "next_pro", "next_max"];

const EMPTY_RECORD: Record<string, unknown> = {};
const USD_OPTS: Intl.NumberFormatOptions = { style: "currency", currency: "USD" };
const MINUTE_UNIT_OPTS: Intl.NumberFormatOptions = {
  style: "unit",
  unit: "minute",
  unitDisplay: "short",
  maximumFractionDigits: 0,
};
const WHOLE_NUMBER_OPTS: Intl.NumberFormatOptions = { maximumFractionDigits: 0 };
const PERCENT_OPTS: Intl.NumberFormatOptions = { style: "percent", maximumFractionDigits: 0 };
const RESET_DATE_OPTS: Intl.DateTimeFormatOptions = { dateStyle: "medium", timeStyle: "short" };
const MULTIPLE_OPTS: Intl.NumberFormatOptions = { maximumFractionDigits: 1 };

const record = (value: unknown): Record<string, unknown> =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : EMPTY_RECORD;
/// A finite amount that is not negative; anything else is not said.
const amount = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;

/// The plan above `plan` on the NEXT ladder, if any.
export function cloudPlanAbove(plan: CloudPlanId | undefined): CloudPlanId | undefined {
  const at = plan ? LADDER.indexOf(plan) : -1;
  return at >= 0 ? LADDER[at + 1] : undefined;
}

function creditsOf(value: unknown): CloudLimitCredits | undefined {
  if (!value || typeof value !== "object" || Array.isArray(value)) return undefined;
  const c = record(value);
  const kind = c.kind === "inference" || c.kind === "machine_minutes" ? c.kind : undefined;
  // A kind this page does not know is not credits it can offer.
  if (c.kind !== undefined && !kind) return undefined;
  const balance = amount(c.balance);
  // Only the server's own `true` offers a purchase: a missing or odd value means credits cannot be bought here.
  const out: CloudLimitCredits = { canBuy: c.can_buy === true };
  if (kind) out.kind = kind;
  if (balance !== undefined) out.balance = balance;
  return out;
}

/// The limit a refusal names, or none when the code is not a limit. `plan`: the account's plan as the page knows it,
/// used only when the refusal names none.
export function cloudLimit(code: string, details?: unknown, plan?: string | null): CloudLimit | undefined {
  const d = record(details);
  const said = record(d.limit);
  const kindSaid = typeof said.kind === "string" && KINDS.has(said.kind) ? (said.kind as CloudLimitKind) : undefined;
  const fromCode = KIND_OF_CODE[code];
  if (!kindSaid && !fromCode) return undefined;
  // The data-sharing tier's quota is its own kind: credits and an upgrade lift the other one.
  const kind: CloudLimitKind =
    kindSaid ?? (fromCode === "inference_zdr" && d.tier === "retained" ? "inference_retained" : fromCode!);
  const planSaid = isCloudPlanId(said.plan) ? said.plan : isCloudPlanId(plan) ? plan : undefined;
  const upgradeSaid = isCloudPlanId(said.upgrade_to) ? said.upgrade_to : undefined;
  // An upgrade the server names wins; else the next NEXT plan up. A spend cap is the team's own setting: no plan
  // lifts it.
  const upgradeTo = kind === "spend_cap" ? undefined : (upgradeSaid ?? cloudPlanAbove(planSaid));
  const used = amount(said.used) ?? amount(d.spent_usd) ?? amount(d.used_usd);
  const limit = amount(said.limit) ?? amount(d.cap_usd) ?? amount(d.limit_usd) ?? amount(d.included_usd);
  const unit =
    said.unit === "usd" || said.unit === "minutes" || said.unit === "machines" ? said.unit : UNIT_OF_KIND[kind];
  const resetsAt = amount(said.resets_at) ?? amount(d.resets_at);
  // The data-sharing tier is never billed: no credits are sold for it, whatever the details say.
  const credits = kind === "inference_retained" ? undefined : creditsOf(said.credits);
  const windowHours = amount(said.window_hours) ?? amount(d.window_hours);
  const multiple = amount(said.retained_multiplier);
  const out: CloudLimit = { kind, unit };
  if (planSaid) out.plan = planSaid;
  if (used !== undefined) out.used = used;
  // A limit of nothing is not a limit to draw a bar for.
  if (limit !== undefined && limit > 0) out.limit = limit;
  if (resetsAt) out.resetsAt = resetsAt;
  if (upgradeTo && upgradeTo !== planSaid) out.upgradeTo = upgradeTo;
  if (credits) out.credits = credits;
  if (windowHours) out.windowHours = windowHours;
  if (said.scope === "person" || said.scope === "team" || said.scope === "team_wallet") out.scope = said.scope;
  if (kind === "inference_retained" && said.switch_to === "zdr") out.switchTo = "zdr";
  else if (kind === "inference_zdr" && said.switch_to === "retained") {
    out.switchTo = "retained";
    // "5x more" is the server's number or it is not said.
    if (multiple && multiple > 1) out.retainedMultiplier = multiple;
  }
  if (said.upgrade_to === CLOUD_TEAM_PLAN && kind !== "spend_cap") {
    out.teamPlan = said.plan === CLOUD_TEAM_PLAN ? "seat" : "move";
  }
  return out;
}

/// A model quota says which stretch of time is used, in plain words: "for now" (a window of hours), "this week",
/// or "this month" (no window). Never the window's length as jargon, and never the server's own sentence (Austin,
/// 2026-12-06: "why does it say last 5 hours ... just say that you used up your included model usage for the month").
const inferenceHeadline = (limit: CloudLimit): StringKey =>
  !limit.windowHours
    ? "cloudLimit.inferenceMonth"
    : limit.windowHours >= 168
      ? "cloudLimit.inferenceWeek"
      : "cloudLimit.inferenceNow";

/// The ways to pay past `limit`, which are all its dialog offers (CloudLimitActions.tsx), the first one filled: a
/// larger plan, then usage credits. Credits are offered wherever the backend keeps them for this kind of limit; where
/// it sells none here the button opens the billing page (cloudLimitHandlers.ts). A spend cap and the per-seat plan
/// have their one button. The data-tier switch, the person's own account, Retry and This Mac are not here.
/// None while pricing is off by release flag (`pricingRelease`): the limit is said, with nothing to buy.
export function cloudLimitPayActions(limit: CloudLimit): readonly CloudLimitAction[] {
  const actions: CloudLimitAction[] = [];
  if (!releaseFlagOn("pricingRelease")) return actions;
  if (limit.upgradeTo) actions.push("upgrade");
  if (limit.teamPlan) actions.push("team-plan");
  if (limit.credits) actions.push("buy-credits");
  if (limit.kind === "spend_cap") actions.push("manage-billing");
  return actions;
}

const HEADLINE: Record<CloudLimitKind, StringKey> = {
  machines: "cloudLimit.machines",
  saved_machines: "cloudLimit.saved",
  machine_minutes: "cloudLimit.machineMinutes",
  spend_cap: "cloudStart.spendCap",
  inference_zdr: "cloudLimit.inferenceMonth",
  inference_retained: "cloudLimit.inferenceRetained",
};

function shown(unit: CloudLimitUnit, value: number, language?: string): string {
  if (unit === "usd") return intl.NumberFormat(language, USD_OPTS).format(value);
  if (unit === "minutes") return intl.NumberFormat(language, MINUTE_UNIT_OPTS).format(value);
  return intl.NumberFormat(language, WHOLE_NUMBER_OPTS).format(value);
}

/// The card's words: what was hit, then how much is used and when it resets where the server said.
export function cloudLimitWords(
  limit: CloudLimit,
  t: Translate = translate,
  language?: string,
): {
  headline: string;
  used?: string;
  resets?: string;
  window?: string;
  scope?: string;
  credits?: string;
  hint?: string;
} {
  const unit = limit.unit ?? UNIT_OF_KIND[limit.kind];
  const fraction = cloudLimitFraction(limit);
  const model = limit.kind === "inference_zdr" || limit.kind === "inference_retained";
  // A model quota reads as a share of the plan's usage, never as dollars (the plan sells usage, not a balance).
  const used =
    fraction === undefined
      ? undefined
      : model
        ? t("cloudLimit.usedPercent", {
            percent: intl.NumberFormat(language, PERCENT_OPTS).format(fraction),
          })
        : t("cloudLimit.used", {
            used: shown(unit, limit.used!, language),
            limit: shown(unit, limit.limit!, language),
          });
  const resets = limit.resetsAt
    ? t("cloudLimit.resets", {
        when: intl.DateTimeFormat(language, RESET_DATE_OPTS).format(limit.resetsAt),
      })
    : undefined;
  // Which of the plan's windows it is: a rolling one in hours (5, or 168 said as the week); none said is the month.
  const window = !limit.windowHours
    ? undefined
    : limit.windowHours === 168
      ? t("cloudLimit.windowWeek")
      : t("cloudLimit.windowHours", {
          hours: intl.NumberFormat(language, WHOLE_NUMBER_OPTS).format(limit.windowHours),
        });
  // Whose it is, when it is not the person's own: someone else's use counts too.
  const scope =
    limit.scope === "team"
      ? t("cloudLimit.scopeTeam")
      : limit.scope === "team_wallet"
        ? t("cloudLimit.scopeWallet")
        : undefined;
  // The credits left, as the server counts them (the billing page's own number). None left is not said: the
  // button beside it already says to buy some.
  const credits =
    limit.credits?.balance !== undefined && limit.credits.balance > 0
      ? t("cloudLimit.creditsLeft", {
          credits: intl.NumberFormat(language, WHOLE_NUMBER_OPTS).format(limit.credits.balance),
        })
      : undefined;
  const out: {
    headline: string;
    used?: string;
    resets?: string;
    window?: string;
    scope?: string;
    credits?: string;
    hint?: string;
  } = {
    headline: t(limit.kind === "inference_zdr" ? inferenceHeadline(limit) : HEADLINE[limit.kind]),
  };
  if (used) out.used = used;
  if (resets) out.resets = resets;
  if (window) out.window = window;
  if (scope) out.scope = scope;
  if (credits) out.credits = credits;
  // The ways to pay past it, in one sentence; none said when neither is there.
  if (limit.upgradeTo && limit.credits) out.hint = t("cloudLimit.payHint");
  else if (limit.upgradeTo) out.hint = t("cloudLimit.payHintUpgrade");
  else if (limit.credits) out.hint = t("cloudLimit.payHintCredits");
  return out;
}

/// "5x": the multiple as the switch button says it.
export const cloudLimitMultiple = (limit: CloudLimit, language?: string): string | undefined =>
  limit.retainedMultiplier ? intl.NumberFormat(language, MULTIPLE_OPTS).format(limit.retainedMultiplier) : undefined;

/// The fraction of the limit used, for a bar; none without both numbers.
export function cloudLimitFraction(limit: CloudLimit): number | undefined {
  if (limit.used === undefined || limit.limit === undefined) return undefined;
  return Math.max(0, Math.min(1, limit.used / limit.limit));
}

/// The plan's product name an Upgrade button names.
export const cloudLimitUpgradeName = (limit: CloudLimit): string | undefined =>
  limit.upgradeTo ? CLOUD_PLANS[limit.upgradeTo].name : undefined;
