import { afterEach, describe, expect, test } from "bun:test";

import {
  NEXT_PLAN_IDS,
  NEXT_PLAN_OFFERS,
  higherNextPlanId,
  nextPlanCheckoutAvailability,
  nextPlanIdForSubscription,
  nextPlanIdFromMetadata,
  nextPlanPriceId,
} from "../services/billing/nextPlans";
import { nextPlanCards } from "../dashboard-app/screens/billing/next-plan-model";
import { nextPlanMirrorMetadata, syncNextPlanMetadata } from "../services/billing/nextPlanBilling";
import { LEGACY_PRICE_LOOKUP_KEYS, NEXT_PLUS_PRICING_USD } from "../services/billing/plans";
import { assertPriceMatchesPlan } from "../services/billing/priceGuard";
import { NextPlanUnavailableError, resolveNextPlanPrice } from "../services/billing/stripe";

function subscription(price: { id: string; lookup_key?: string | null }, plan?: string) {
  const metadata: Record<string, string> = plan ? { plan } : {};
  return { items: { data: [{ price }] }, metadata };
}

afterEach(() => {
  delete process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY;
  delete process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY;
  delete process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY;
});

describe("cmux NEXT subscription plans", () => {
  test("the configured Price id names the plan, even against stale metadata", () => {
    const env = { STRIPE_PRICE_NEXT_PRO_MONTHLY: "price_np", STRIPE_PRICE_NEXT_MAX_MONTHLY: " price_nm " };
    expect(nextPlanIdForSubscription(subscription({ id: "price_np" }, "next_max"), null, env)).toBe("next_pro");
    expect(nextPlanIdForSubscription(subscription({ id: "price_nm", lookup_key: "anything" }), null, env)).toBe("next_max");
    const plus = { ...env, STRIPE_PRICE_NEXT_PLUS_MONTHLY: "price_nplus" };
    expect(nextPlanIdForSubscription(subscription({ id: "price_nplus" }, "next_pro"), null, plus)).toBe("next_plus");
    // Without its variable the same Price is not NEXT Plus: only stale metadata is left to name a plan.
    expect(nextPlanIdForSubscription(subscription({ id: "price_nplus", lookup_key: "other" }), null, env)).toBeNull();
  });

  test("a Price id two NEXT variables share names no plan: a miscopied Plus id never relabels a Pro subscriber", () => {
    const env = { STRIPE_PRICE_NEXT_PLUS_MONTHLY: "price_np", STRIPE_PRICE_NEXT_PRO_MONTHLY: "price_np", STRIPE_PRICE_NEXT_MAX_MONTHLY: "price_nm" };
    // The shared id decides nothing; the lookup key, then the metadata, still name the plan.
    expect(nextPlanIdForSubscription(subscription({ id: "price_np", lookup_key: "cmux-next-pro-monthly" }), null, env)).toBe("next_pro");
    expect(nextPlanIdForSubscription(subscription({ id: "price_np" }, "next_pro"), null, env)).toBe("next_pro");
    expect(nextPlanIdForSubscription(subscription({ id: "price_np" }), null, env)).toBeNull();
    // An id only one variable holds is as authoritative as before.
    expect(nextPlanIdForSubscription(subscription({ id: "price_nm" }, "next_plus"), null, env)).toBe("next_max");
  });

  test("NEXT Plus is the lowest plan: $20 with 30,000 machine minutes, 1,500 per dollar like the others", () => {
    expect(NEXT_PLAN_IDS).toEqual(["next_plus", "next_pro", "next_max"]);
    expect(NEXT_PLAN_OFFERS.map((offer) => offer.id)).toEqual([...NEXT_PLAN_IDS]);
    expect(NEXT_PLAN_OFFERS[0]).toEqual({
      id: "next_plus",
      priceUsdPerMonth: 20,
      includedMachineMinutes: 30_000,
      includedUsageUsd: 51.5,
      maxRunningMachines: 8,
      maxRunningAtOnce: { vcpus: 32, memoryGib: 128 },
      includedStoredGibMonths: 50,
      storedGibMonthUsd: 0.05,
      maxKeptMachines: 32,
      maxSnapshots: 32,
      largestMachine: { vcpus: 4, memoryGib: 16 },
      maxDiskGib: 64,
    });
    for (const offer of NEXT_PLAN_OFFERS) expect(offer.includedMachineMinutes / offer.priceUsdPerMonth).toBe(1_500);
    for (const lookup_key of ["cmux-next-plus-monthly-10", "cmux-next-plus-monthly-20"]) {
      expect(nextPlanIdForSubscription(subscription({ id: "price_legacy", lookup_key }), null, {})).toBe("next_plus");
      expect(LEGACY_PRICE_LOOKUP_KEYS).toContain(lookup_key);
    }
    expect(NEXT_PLUS_PRICING_USD.month.lookupKey).toBe("cmux-next-plus-monthly-20-v2");
    // Checkout checks the configured Price's amount, interval and product metadata.
    expect(() =>
      assertPriceMatchesPlan(
        {
          id: "price_next_plus_current",
          active: true,
          currency: "usd",
          unit_amount: 2000,
          recurring: { interval: "month", interval_count: 1, meter: null, trial_period_days: null, usage_type: "licensed" },
          product: { id: "prod_next_plus", metadata: { app: "cmux", plan: "next_plus" } },
        },
        NEXT_PLUS_PRICING_USD.month,
        "month",
        "STRIPE_PRICE_NEXT_PLUS_MONTHLY",
        "next_plus",
      ),
    ).not.toThrow();
    expect(() =>
      assertPriceMatchesPlan(
        {
          id: "price_next_plus_legacy",
          active: true,
          currency: "usd",
          unit_amount: 1000,
          recurring: { interval: "month", interval_count: 1, meter: null, trial_period_days: null, usage_type: "licensed" },
          product: { id: "prod_next_plus", metadata: { app: "cmux", plan: "next_plus" } },
        },
        NEXT_PLUS_PRICING_USD.month,
        "month",
        "STRIPE_PRICE_NEXT_PLUS_MONTHLY",
        "next_plus",
      ),
    ).toThrow(/unit_amount 1000 \(expected 2000\)/);
    expect(higherNextPlanId("next_plus", null)).toBe("next_plus");
    expect(higherNextPlanId("next_plus", "next_pro")).toBe("next_pro");
    expect(higherNextPlanId("next_max", "next_plus")).toBe("next_max");
    expect(higherNextPlanId("next_pro", "next_max")).toBe("next_max");
    expect(higherNextPlanId(null, null)).toBeNull();
  });

  test("the three NEXT offers match the cloud limits", () => {
    const row = (offer: (typeof NEXT_PLAN_OFFERS)[number]) => [
      offer.id, offer.priceUsdPerMonth, offer.includedMachineMinutes, offer.includedUsageUsd,
      offer.maxRunningMachines, offer.maxKeptMachines, offer.maxSnapshots, offer.largestMachine,
      offer.maxDiskGib, offer.maxRunningAtOnce, offer.includedStoredGibMonths, offer.storedGibMonthUsd,
    ];
    expect(NEXT_PLAN_OFFERS.map(row)).toEqual([
      ["next_plus", 20, 30_000, 51.5, 8, 32, 32, { vcpus: 4, memoryGib: 16 }, 64, { vcpus: 32, memoryGib: 128 }, 50, 0.05],
      ["next_pro", 50, 75_000, 128.75, 32, 100, 100, { vcpus: 8, memoryGib: 32 }, 128, { vcpus: 128, memoryGib: 512 }, 150, 0.05],
      ["next_max", 200, 300_000, 515, 64, 300, 300, { vcpus: 32, memoryGib: 64 }, 256, { vcpus: 256, memoryGib: 1_024 }, 600, 0.05],
    ]);
  });

  test("the price id of NEXT Plus comes only from its variable", () => {
    expect(nextPlanPriceId("next_plus", {})).toBeNull();
    expect(nextPlanPriceId("next_plus", { STRIPE_PRICE_NEXT_PRO_MONTHLY: "price_np" })).toBeNull();
    expect(nextPlanPriceId("next_plus", { STRIPE_PRICE_NEXT_PLUS_MONTHLY: "  " })).toBeNull();
    expect(nextPlanPriceId("next_plus", { STRIPE_PRICE_NEXT_PLUS_MONTHLY: " price_nplus " })).toBe("price_nplus");
  });

  test("the dashboard cards: a lower plan is included, a higher one is an upgrade, an unset Price is Coming soon", () => {
    const all = { next_plus: true, next_pro: true, next_max: true };
    const actions = (planId: "next_plus" | "next_pro" | "next_max" | null, checkoutAvailable = all) =>
      nextPlanCards({ planId, source: planId ? "subscription" : null, checkoutAvailable }).map((card) => card.action);
    expect(actions(null)).toEqual([
      { kind: "checkout", label: "subscribe" },
      { kind: "checkout", label: "subscribe" },
      { kind: "checkout", label: "subscribe" },
    ]);
    expect(actions(null, { ...all, next_plus: false })[0]).toEqual({ kind: "comingSoon" });
    expect(actions("next_plus")).toEqual([
      { kind: "current" },
      { kind: "checkout", label: "upgrade" },
      { kind: "checkout", label: "upgrade" },
    ]);
    expect(actions("next_pro")).toEqual([{ kind: "included" }, { kind: "current" }, { kind: "checkout", label: "upgrade" }]);
    expect(actions("next_max")).toEqual([{ kind: "included" }, { kind: "included" }, { kind: "current" }]);

    // A grandfathered $10 NEXT Plus subscriber sees their actual billed price on the current card,
    // while non-current cards keep the current new-sale offer prices.
    expect(
      nextPlanCards({
        planId: "next_plus",
        source: "subscription",
        checkoutAvailable: all,
        subscriptionPrice: { amountUsd: 10, interval: "month" },
      }).map((card) => [card.offer.id, card.priceUsdPerMonth]),
    ).toEqual([
      ["next_plus", 10],
      ["next_pro", 50],
      ["next_max", 200],
    ]);
    // When subscribed with no readable USD Stripe price (e.g. App Store), omit the current card's
    // price instead of presenting the $20 new-sale offer as what they pay.
    expect(
      nextPlanCards({
        planId: "next_plus",
        source: "subscription",
        checkoutAvailable: all,
        subscriptionPrice: null,
      }).map((card) => [card.offer.id, card.priceUsdPerMonth]),
    ).toEqual([
      ["next_plus", null],
      ["next_pro", 50],
      ["next_max", 200],
    ]);
  });

  test("a cmux-next lookup key, then checkout metadata, are the fallbacks", () => {
    expect(nextPlanIdForSubscription(subscription({ id: "p", lookup_key: "cmux-next-max-monthly-200" }), null, {})).toBe("next_max");
    expect(nextPlanIdForSubscription(subscription({ id: "p", lookup_key: "cmux-next-pro-monthly-50" }), null, {})).toBe("next_pro");
    expect(nextPlanIdForSubscription(subscription({ id: "p" }), { plan: "next_pro" }, {})).toBe("next_pro");
    expect(nextPlanIdForSubscription(subscription({ id: "p", lookup_key: "cmux-next-plus-monthly-20" }), null, {})).toBe("next_plus");
    expect(nextPlanIdForSubscription(subscription({ id: "p" }), { plan: "next_plus" }, {})).toBe("next_plus");
  });

  test("classic subscriptions are never NEXT plans", () => {
    expect(nextPlanIdForSubscription(subscription({ id: "p", lookup_key: "cmux-pro-monthly-50" }, "next_pro"), null, {})).toBeNull();
    expect(nextPlanIdForSubscription(subscription({ id: "p", lookup_key: "cmux-max-monthly-200" }), null, {})).toBeNull();
    expect(nextPlanIdForSubscription(subscription({ id: "p" }, "pro"), null, {})).toBeNull();
    expect(nextPlanIdForSubscription(subscription({ id: "p" }, "max"), null, {})).toBeNull();
  });

  test("checkout availability follows each plan's Price env var", () => {
    expect(nextPlanCheckoutAvailability({})).toEqual({ next_plus: false, next_pro: false, next_max: false });
    expect(nextPlanCheckoutAvailability({ STRIPE_PRICE_NEXT_PRO_MONTHLY: "price_np", STRIPE_PRICE_NEXT_MAX_MONTHLY: "  " }))
      .toEqual({ next_plus: false, next_pro: true, next_max: false });
    expect(nextPlanCheckoutAvailability({ STRIPE_PRICE_NEXT_PLUS_MONTHLY: "price_nplus" }))
      .toEqual({ next_plus: true, next_pro: false, next_max: false });
  });

  test("an unset Price makes the plan unavailable without calling the payment provider", async () => {
    await expect(resolveNextPlanPrice("next_plus")).rejects.toBeInstanceOf(NextPlanUnavailableError);
    await expect(resolveNextPlanPrice("next_plus")).rejects.toThrow("STRIPE_PRICE_NEXT_PLUS_MONTHLY is unset");
    await expect(resolveNextPlanPrice("next_pro")).rejects.toBeInstanceOf(NextPlanUnavailableError);
    await expect(resolveNextPlanPrice("next_max")).rejects.toThrow("STRIPE_PRICE_NEXT_MAX_MONTHLY is unset");
  });
});

describe("cmux NEXT metadata mirror", () => {
  test("names the NEXT plan in cmuxPlan unless a classic plan holds it", () => {
    expect(nextPlanMirrorMetadata({}, "next_pro")).toEqual({ cmuxNextPlan: "next_pro", cmuxPlan: "next_pro" });
    expect(nextPlanMirrorMetadata({ cmuxPlan: "max" }, "next_pro")).toEqual({ cmuxPlan: "max", cmuxNextPlan: "next_pro" });
    expect(nextPlanMirrorMetadata({ cmuxPlan: "next_pro", cmuxNextPlan: "next_pro" }, "next_max"))
      .toEqual({ cmuxPlan: "next_max", cmuxNextPlan: "next_max" });
    expect(nextPlanMirrorMetadata({ cmuxPlan: "next_pro", cmuxNextPlan: "next_pro" }, "next_pro")).toBeNull();
  });

  test("a lapse clears only NEXT values and leaves classic plans and grants alone", () => {
    expect(nextPlanMirrorMetadata({ cmuxPlan: "next_max", cmuxNextPlan: "next_max", cmuxVmPlan: "next_pro" }, null))
      .toEqual({ cmuxVmPlan: "next_pro" });
    expect(nextPlanMirrorMetadata({ cmuxPlan: "pro", cmuxNextPlan: "next_pro" }, null)).toEqual({ cmuxPlan: "pro" });
    expect(nextPlanMirrorMetadata({ cmuxPlan: "pro" }, null)).toBeNull();
    expect(nextPlanMirrorMetadata({ cmuxAccountDeleting: true }, "next_pro")).toBeNull();
  });

  test("the NEXT plan in force: a lower grant never hides a higher purchase", () => {
    expect(nextPlanIdFromMetadata({ cmuxVmPlan: "next_pro", cmuxPlan: "pro", cmuxNextPlan: "next_max" })).toBe("next_max");
    expect(nextPlanIdFromMetadata({ cmuxVmPlan: "next_max", cmuxPlan: "next_pro" })).toBe("next_max");
    expect(nextPlanIdFromMetadata({ cmuxVmPlan: "pro", cmuxPlan: "max" })).toBeNull();
    expect(nextPlanIdFromMetadata({ cmuxNextVmPlan: "next_plus", cmuxNextPlan: "next_pro" })).toBe("next_pro");
    expect(nextPlanIdFromMetadata({ cmuxNextVmPlan: "next_pro", cmuxNextPlan: "next_plus" })).toBe("next_pro");
    expect(nextPlanIdFromMetadata({ cmuxNextPlan: "next_plus", cmuxPlan: "pro" })).toBe("next_plus");
    expect(nextPlanIdFromMetadata(null)).toBeNull();
  });

  test("an App Store NEXT plan and a Stripe NEXT subscription mirror the higher one, and a Stripe lapse keeps the App Store plan", async () => {
    const lease = { refresh: async () => undefined } as unknown as Parameters<typeof syncNextPlanMetadata>[2];
    const userWith = (metadata: Record<string, unknown>) => {
      const user = {
        id: "user-a",
        clientReadOnlyMetadata: metadata as unknown,
        update: async ({ clientReadOnlyMetadata }: { clientReadOnlyMetadata: unknown }) => {
          user.clientReadOnlyMetadata = clientReadOnlyMetadata;
        },
      };
      return user;
    };
    const both = userWith({});
    await syncNextPlanMetadata(both, "next_plus", lease, "next_max");
    expect(both.clientReadOnlyMetadata).toEqual({ cmuxNextPlan: "next_max", cmuxPlan: "next_max" });
    const stripeLapsed = userWith({ cmuxNextPlan: "next_pro", cmuxPlan: "next_pro" });
    expect(await syncNextPlanMetadata(stripeLapsed, null, lease, "next_pro")).toBeNull();
    expect(stripeLapsed.clientReadOnlyMetadata).toEqual({ cmuxNextPlan: "next_pro", cmuxPlan: "next_pro" });
    const appleLapsed = userWith({ cmuxNextPlan: "next_pro", cmuxPlan: "next_pro" });
    await syncNextPlanMetadata(appleLapsed, null, lease, null);
    expect(appleLapsed.clientReadOnlyMetadata).toEqual({});
  });
});
