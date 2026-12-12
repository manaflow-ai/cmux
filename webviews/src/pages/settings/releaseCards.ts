// Settings cards behind a release flag (experiments/releaseFlags.ts): left out of their page while the flag is off.
import type { CategoryCard } from "./categories";

/// cmux Cloud's cards: its compute, models (Cloud's own accounts), Environments and their vault, Cloud automations.
const CLOUD_CARDS: ReadonlySet<CategoryCard> = new Set([
  "cloudCompute",
  "cloudModels",
  "cloudEnvironments",
  "environmentVault",
  "automationsCloud",
]);
/// Pricing's cards: plans, usage and billing.
const PRICING_CARDS: ReadonlySet<CategoryCard> = new Set(["billing"]);

/// Whether `card` draws now, given which release flags are on.
export function releasedCard(card: CategoryCard, flags: { cloudOn: boolean; pricingOn: boolean }): boolean {
  if (!flags.cloudOn && CLOUD_CARDS.has(card)) return false;
  if (!flags.pricingOn && PRICING_CARDS.has(card)) return false;
  return true;
}
