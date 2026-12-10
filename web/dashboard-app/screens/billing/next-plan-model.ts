import { NEXT_PLAN_OFFERS, nextPlanRank, type NextPlanId, type NextPlanOffer } from "@/services/billing/nextPlans";
import type { NextCloudBillingJson } from "@/services/billing/dashboardBilling";

/**
 * Pure rules for the cmux NEXT Cloud section of Plan & billing: one card per
 * NEXT plan, the current one marked, each with one action.
 */
export type NextPlanCardAction =
  | { readonly kind: "current" }
  /** Checkout for a first NEXT plan, or an upgrade to a higher one. */
  | { readonly kind: "checkout"; readonly label: "subscribe" | "upgrade" }
  /** Its Price is not configured yet. */
  | { readonly kind: "comingSoon" }
  /** Below the current plan: nothing to buy. */
  | { readonly kind: "included" };

export type NextPlanCard = {
  readonly offer: NextPlanOffer;
  readonly current: boolean;
  /**
   * Monthly price shown on the card: the current new-sale offer for non-current
   * cards, or the subscription's actual billed amount on the current subscribed
   * card (null when subscribed with no readable USD Stripe price).
   */
  readonly priceUsdPerMonth: number | null;
  readonly action: NextPlanCardAction;
};

/**
 * Resolves the monthly price to show on a cmux NEXT card so a grandfathered
 * subscriber (e.g. $20/mo NEXT Plus) sees their actual subscription price
 * instead of the new-sale offer, while non-current cards show the offer price.
 */
export function nextPlanCardPriceUsd(
  offer: NextPlanOffer,
  current: boolean,
  next: NextCloudBillingJson,
): number | null {
  if (!current || next.source !== "subscription" || next.subscriptionPrice === undefined) {
    return offer.priceUsdPerMonth;
  }
  if (next.subscriptionPrice === null) return null;
  return next.subscriptionPrice.interval === "year"
    ? next.subscriptionPrice.amountUsd / 12
    : next.subscriptionPrice.amountUsd;
}

export function nextPlanCards(next: NextCloudBillingJson): readonly NextPlanCard[] {
  return NEXT_PLAN_OFFERS.map((offer) => {
    const current = offer.id === next.planId;
    return {
      offer,
      current,
      priceUsdPerMonth: nextPlanCardPriceUsd(offer, current, next),
      action: nextPlanCardAction(offer.id, next),
    };
  });
}

function nextPlanCardAction(plan: NextPlanId, next: NextCloudBillingJson): NextPlanCardAction {
  if (plan === next.planId) return { kind: "current" };
  if (next.planId !== null && nextPlanRank(plan) < nextPlanRank(next.planId)) return { kind: "included" };
  if (!next.checkoutAvailable[plan]) return { kind: "comingSoon" };
  return { kind: "checkout", label: next.planId === null ? "subscribe" : "upgrade" };
}
