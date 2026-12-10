import { describe, expect, test } from "bun:test";

import * as accountToken from "../services/billing/apple/accountToken";
import {
  appleAccountTokenResponse,
  requestedAppleBundleId,
  type AppleAccountTokenDependencies,
} from "../services/billing/apple/accountToken";

describe("account token eligibility", () => {
  function deps(overrides: Partial<AppleAccountTokenDependencies> = {}): AppleAccountTokenDependencies {
    return {
      store: { accountTokenForUser: async () => "3f1b0a8e-7f6c-4d6e-9b1a-0c2d3e4f5a6b" },
      goPlanEnabled: async () => true,
      hasActiveStripeSubscription: async () => false,
      activeStripeNextPlan: async () => null,
      billedThroughTeam: async () => false,
      planStatus: (async () => ({
        planId: "free", isPro: false, billingManagement: "none", billingSource: "none", manageUrl: null,
        metadataPlanId: null, hasManualVmPlanOverride: false, metadataChanged: false,
      })) as AppleAccountTokenDependencies["planStatus"],
      env: {},
      ...overrides,
    };
  }
  const app = (bundleId: string | null, storeKitEnvironment: "Production" | "Sandbox" | null = null) =>
    ({ bundleId, storeKitEnvironment });
  const user = { id: "user-a", clientReadOnlyMetadata: {}, update: async () => undefined };

  test("the cmux-next apps list the NEXT plans, monthly only, whatever the Go flag says", async () => {
    const nextProducts = (bundleId: string) => [
      { productId: `${bundleId}.next_plus.monthly`, planId: "next_plus", billingPeriod: "monthly" },
      { productId: `${bundleId}.next_pro.monthly`, planId: "next_pro", billingPeriod: "monthly" },
      { productId: `${bundleId}.next_max.monthly`, planId: "next_max", billingPeriod: "monthly" },
    ];
    const response = await appleAccountTokenResponse(user, app("com.cmux.app"), deps());
    expect(response).toMatchObject({ eligible: true, reason: null, currentPlan: { planId: "free", source: "none" } });
    expect(response.products).toEqual(nextProducts("com.cmux.app"));
    // NEXT plans are monthly only, as on the web, even when the app asks for yearly.
    const periods = accountToken.requestedBillingPeriods("monthly,yearly");
    const both = await appleAccountTokenResponse(user, { ...app("com.cmux.app"), billingPeriods: periods }, deps());
    expect(both.products).toEqual(nextProducts("com.cmux.app"));
    const noGo = await appleAccountTokenResponse(user, app("com.cmux.app"), deps({ goPlanEnabled: async () => false }));
    expect(noGo.products).toEqual(nextProducts("com.cmux.app"));
  });

  test("the classic beta lists the classic plans, Go only when its flag is on", async () => {
    const response = await appleAccountTokenResponse(user, app("dev.cmux.app.beta"), deps());
    expect(response.products).toEqual([
      { productId: "dev.cmux.app.beta.go.monthly", planId: "go", billingPeriod: "monthly" },
      { productId: "dev.cmux.app.beta.pro.monthly", planId: "pro", billingPeriod: "monthly" },
      { productId: "dev.cmux.app.beta.max.monthly", planId: "max", billingPeriod: "monthly" },
    ]);
    // An app that sends `x-cmux-billing-periods: monthly,yearly` also gets the
    // yearly Pro and Max products; Go stays monthly like the web.
    const periods = accountToken.requestedBillingPeriods("monthly,yearly");
    const both = await appleAccountTokenResponse(user, { ...app("dev.cmux.app.beta"), billingPeriods: periods }, deps());
    expect(both.products).toEqual([
      { productId: "dev.cmux.app.beta.go.monthly", planId: "go", billingPeriod: "monthly" },
      { productId: "dev.cmux.app.beta.pro.monthly", planId: "pro", billingPeriod: "monthly" },
      { productId: "dev.cmux.app.beta.pro.yearly", planId: "pro", billingPeriod: "yearly" },
      { productId: "dev.cmux.app.beta.max.monthly", planId: "max", billingPeriod: "monthly" },
      { productId: "dev.cmux.app.beta.max.yearly", planId: "max", billingPeriod: "yearly" },
    ]);
    expect(accountToken.requestedBillingPeriods(null)).toEqual(["monthly"]);
    const noGo = await appleAccountTokenResponse(user, app("dev.cmux.app.beta"), deps({ goPlanEnabled: async () => false }));
    expect(noGo.products.map((product) => product.productId)).toEqual(["dev.cmux.app.beta.pro.monthly", "dev.cmux.app.beta.max.monthly"]);
  });

  test("a Stripe subscriber or a team-billed user is not eligible", async () => {
    expect(await appleAccountTokenResponse(user, app("com.cmux.app"), deps({ hasActiveStripeSubscription: async () => true })))
      .toMatchObject({ eligible: false, reason: "stripe_subscription_active" });
    expect(await appleAccountTokenResponse(user, app("com.cmux.app"), deps({ billedThroughTeam: async () => true })))
      .toMatchObject({ eligible: false, reason: "team_billing" });
  });

  test("a Stripe cmux NEXT subscriber cannot buy NEXT in the App Store, but can still buy a classic plan", async () => {
    const nextOnStripe = deps({ activeStripeNextPlan: async () => "next_pro" });
    expect(await appleAccountTokenResponse(user, app("com.cmux.app"), nextOnStripe))
      .toMatchObject({ eligible: false, reason: "stripe_subscription_active" });
    // Classic and NEXT are separate plans held side by side: a NEXT web plan does not stop a classic App Store one.
    const classic = await appleAccountTokenResponse(user, app("dev.cmux.app.beta"), nextOnStripe);
    const baseline = await appleAccountTokenResponse(user, app("dev.cmux.app.beta"), deps());
    expect(classic.reason).toBe(baseline.reason);
    expect(classic.eligible).toBe(baseline.eligible);
  });

  test("an Apple subscriber gets the App Store manage URL", async () => {
    const response = await appleAccountTokenResponse(user, app("com.cmux.app"), deps({
      planStatus: (async () => ({
        planId: "pro", isPro: true, billingManagement: "external", billingSource: "apple",
        manageUrl: "https://apps.apple.com/account/subscriptions",
        metadataPlanId: "pro", hasManualVmPlanOverride: false, metadataChanged: false,
      })) as AppleAccountTokenDependencies["planStatus"],
    }));
    expect(response.currentPlan).toEqual({ planId: "pro", source: "apple", manageUrl: "https://apps.apple.com/account/subscriptions" });
  });

  describe("purchases that would grant nothing", () => {
    const production = { VERCEL_ENV: "production" };
    const unavailable = { eligible: false, reason: "purchases_unavailable", products: [] };

    test("production hides products from a TestFlight (Sandbox) build of the beta app", async () => {
      expect(await appleAccountTokenResponse(user, app("dev.cmux.app.beta", "Sandbox"), deps({ env: production })))
        .toMatchObject(unavailable);
    });

    test("without the environment header, production treats the beta app as Sandbox", async () => {
      expect(await appleAccountTokenResponse(user, app("dev.cmux.app.beta"), deps({ env: production })))
        .toMatchObject(unavailable);
    });

    test("APPLE_IAP_SANDBOX_ENTITLEMENTS that includes the beta app sells to it", async () => {
      const response = await appleAccountTokenResponse(user, app("dev.cmux.app.beta", "Sandbox"), deps({
        env: { ...production, APPLE_IAP_SANDBOX_ENTITLEMENTS: "com.cmux.app,dev.cmux.app.beta" },
      }));
      expect(response).toMatchObject({ eligible: true, reason: null });
      expect(response.products).toHaveLength(3);
    });

    test("the App Store app sells in Production, and in the Sandbox only to allowlisted accounts", async () => {
      const env = { ...production, APPLE_IAP_SANDBOX_ACCOUNT_EMAILS: "review@example.com" };
      const reviewer = { ...user, primaryEmail: "Review@example.com", primaryEmailVerified: true };
      for (const environment of ["Production", "Sandbox", null] as const) {
        const response = await appleAccountTokenResponse(reviewer, app("com.cmux.app", environment), deps({ env }));
        expect(response).toMatchObject({ eligible: true, reason: null });
        expect(response.products).toHaveLength(3);
      }
      const tester = { ...user, primaryEmail: "tester@example.com", primaryEmailVerified: true };
      expect(await appleAccountTokenResponse(tester, app("com.cmux.app", "Sandbox"), deps({ env })))
        .toMatchObject(unavailable);
      expect(await appleAccountTokenResponse(tester, app("com.cmux.app", "Production"), deps({ env })))
        .toMatchObject({ eligible: true, reason: null });
      // An unverified address could be anyone's.
      expect(await appleAccountTokenResponse({ ...reviewer, primaryEmailVerified: false }, app("com.cmux.app", "Sandbox"), deps({ env })))
        .toMatchObject(unavailable);
    });

    test("production hides products from cmux INTERNAL (the cmux-next TestFlight build)", async () => {
      for (const environment of ["Sandbox", null] as const) {
        expect(await appleAccountTokenResponse(user, app("dev.cmux.app.internal", environment), deps({ env: production })))
          .toMatchObject(unavailable);
      }
      const named = await appleAccountTokenResponse(user, app("dev.cmux.app.internal", "Sandbox"), deps({
        env: { ...production, APPLE_IAP_SANDBOX_ENTITLEMENTS: "dev.cmux.app.internal" },
      }));
      expect(named).toMatchObject({ eligible: true, reason: null });
      expect(named.products.map((product) => product.productId)).toEqual([
        "dev.cmux.app.internal.next_plus.monthly",
        "dev.cmux.app.internal.next_pro.monthly",
        "dev.cmux.app.internal.next_max.monthly",
      ]);
    });

    test("other deployments sell to every Sandbox build", async () => {
      const response = await appleAccountTokenResponse(user, app("dev.cmux.app.beta", "Sandbox"), deps({ env: {} }));
      expect(response.eligible).toBe(true);
      expect(response.products).toHaveLength(3);
    });

    test("an account reason still wins over purchases_unavailable", async () => {
      expect(await appleAccountTokenResponse(user, app("dev.cmux.app.beta", "Sandbox"), deps({
        env: production, hasActiveStripeSubscription: async () => true,
      }))).toMatchObject({ eligible: false, reason: "stripe_subscription_active" });
    });

    test("the environment header accepts only Sandbox and Production", () => {
      const { requestedStoreKitEnvironment } = accountToken;
      expect(requestedStoreKitEnvironment("Sandbox")).toBe("Sandbox");
      expect(requestedStoreKitEnvironment(" Production ")).toBe("Production");
      expect(requestedStoreKitEnvironment("Xcode")).toBeNull();
      expect(requestedStoreKitEnvironment(null)).toBeNull();
    });
  });

  test("unknown bundle IDs get no products; a missing header means the App Store app", () => {
    expect(requestedAppleBundleId("com.example.other")).toBeNull();
    expect(requestedAppleBundleId(null)).toBe("com.cmux.app");
  });

  test("the default bundle list accepts cmux INTERNAL and keeps the App Store app first", async () => {
    const { appleBundleIds, isAcceptedAppleBundleId } = await import("../services/billing/apple/config");
    expect(appleBundleIds({})).toEqual(["com.cmux.app", "dev.cmux.app.beta", "dev.cmux.app.internal"]);
    expect(isAcceptedAppleBundleId("dev.cmux.app.internal", {})).toBe(true);
    expect(isAcceptedAppleBundleId("dev.cmux.app.classic", {})).toBe(false);
    // A deployment that sets the list replaces the default entirely.
    expect(isAcceptedAppleBundleId("dev.cmux.app.internal", { APPLE_IAP_BUNDLE_IDS: "com.cmux.app,dev.cmux.app.beta" })).toBe(false);
  });
});
