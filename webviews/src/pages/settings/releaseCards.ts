// Settings cards behind a release flag (experiments/releaseFlags.ts): left out of their page while the flag is off.
import type { CategoryCard } from "./categories";
import { releaseFlagOn } from "../../experiments/releaseFlags";

/// cmux Cloud's cards: its compute, models (Cloud's own accounts), Environments and their vault, Cloud automations.
const CLOUD_CARDS: ReadonlySet<CategoryCard> = new Set([
  "cloudCompute",
  "cloudModels",
  "cloudEnvironments",
  "environmentVault",
  "automationsCloud",
]);
/// Settings > Developer's API Tokens (Personal, Team, GitHub Actions and its workflow) and Keys: hidden for now with
/// cmux Cloud's gate (cmux issue https://github.com/manaflow-ai/cmux/issues/83832), the code kept.
const DEVELOPER_CARDS: ReadonlySet<CategoryCard> = new Set(["developerTokens", "keys"]);
/// Pricing's cards: plans, usage and billing.
const PRICING_CARDS: ReadonlySet<CategoryCard> = new Set(["billing"]);

/// Whether `card` draws now, given which release flags are on.
export function releasedCard(card: CategoryCard, flags: { cloudOn: boolean; pricingOn: boolean }): boolean {
  if (!flags.cloudOn && (CLOUD_CARDS.has(card) || DEVELOPER_CARDS.has(card))) return false;
  if (!flags.pricingOn && PRICING_CARDS.has(card)) return false;
  return true;
}

/// ``releasedCard`` with the flags as they are now, for code outside a component (routes, section reads).
export function releasedCardNow(card: CategoryCard): boolean {
  return releasedCard(card, { cloudOn: releaseFlagOn("cloudRelease"), pricingOn: releaseFlagOn("pricingRelease") });
}
