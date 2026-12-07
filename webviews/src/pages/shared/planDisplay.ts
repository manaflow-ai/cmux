/**
 * Canonical cmux subscription plan display for Settings > Accounts, Settings > Billing, and the
 * Cloud page: normalizes classic (`go`, `pro`, `max`, `team`, `founders`) and cmux NEXT
 * (`next_plus`, `next_pro`, `next_max`, `next_team`, plus `cmux_next_*` aliases) plan ids into a
 * consistent tier, short badge (`Free`, `Plus`, `Pro`, `Max`, `Team`), and product name.
 *
 * Accounts with no active subscription (`null`, `""`, `"free"`, `"none"`) resolve to Free.
 */

export type PlanTier = "free" | "plus" | "pro" | "max" | "team";

export type PlanDisplay = {
  readonly id: string;
  readonly tier: PlanTier;
  readonly badge: string;
  readonly name: string;
  readonly isPaid: boolean;
};

const FREE_PLAN: PlanDisplay = {
  id: "free",
  tier: "free",
  badge: "Free",
  name: "Free",
  isPaid: false,
};

export function normalizePlanId(raw: string | null | undefined): string {
  if (!raw) return "free";
  const trimmed = raw.trim().toLowerCase();
  if (!trimmed) return "free";
  if (trimmed.startsWith("cmux_next_")) {
    return trimmed.slice("cmux_".length);
  }
  return trimmed;
}

export function resolvePlanDisplay(raw: string | null | undefined): PlanDisplay {
  const id = normalizePlanId(raw);
  switch (id) {
    case "free":
    case "none":
    case "next_free":
    case "next_intro":
    case "next_taste":
      return FREE_PLAN;
    case "next_plus":
      return { id: "next_plus", tier: "plus", badge: "Plus", name: "cmux NEXT Plus", isPaid: true };
    case "next_pro":
      return { id: "next_pro", tier: "pro", badge: "Pro", name: "cmux NEXT Pro", isPaid: true };
    case "next_max":
      return { id: "next_max", tier: "max", badge: "Max", name: "cmux NEXT Max", isPaid: true };
    case "next_team":
      return { id: "next_team", tier: "team", badge: "Team", name: "cmux NEXT Team", isPaid: true };
    case "go":
    case "plus":
      return { id, tier: "plus", badge: "Plus", name: "cmux Plus", isPaid: true };
    case "pro":
      return { id: "pro", tier: "pro", badge: "Pro", name: "cmux Pro", isPaid: true };
    case "max":
    case "company_max":
      return { id, tier: "max", badge: "Max", name: "cmux Max", isPaid: true };
    case "team":
    case "company":
      return { id, tier: "team", badge: "Team", name: "cmux Team", isPaid: true };
    case "founders":
      return { id: "founders", tier: "pro", badge: "Pro", name: "cmux Founders", isPaid: true };
    default: {
      const title = id.charAt(0).toUpperCase() + id.slice(1);
      return { id, tier: "pro", badge: title, name: title, isPaid: true };
    }
  }
}

export function isPlanTier(value: string | null | undefined): value is PlanTier {
  return value === "free" || value === "plus" || value === "pro" || value === "max" || value === "team";
}
