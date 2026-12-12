import { afterAll, beforeAll, beforeEach, describe, expect, mock, test } from "bun:test";
import { NextRequest } from "next/server";

import { appleSubscriptions, stripeCustomers, stripeSubscriptions } from "../db/schema";

// Capture real implementations BY VALUE: bun's mock.module can mutate an
// already-loaded namespace in place, so calling through a captured namespace
// object at delegation time can recurse into the mock itself.
const dbClientModule = await import("../db/client");
const realCloudDb = dbClientModule.cloudDb;
const realCloseCloudDbForTests = dbClientModule.closeCloudDbForTests;
const realCreateAwsRdsIamPool = dbClientModule.createAwsRdsIamPool;

const SIGNED_IN_USER_ID = "7f5e4e80-3d96-4f6a-8f2e-3c1e4a4d0d01";
const ANONYMOUS_USER_ID = "5a0f6f7a-7d9f-4bc5-a3be-2d11f7a6c902";
const TEAM_ID = "9b6e2d4c-1a73-4f05-b8d9-6c0e2a5f3b14";
const CHECKOUT_SESSION_ID = "cs_test_checkout";

const teamCustomer = {
  id: TEAM_ID,
  displayName: "Signed Team",
  listUsers: mock(async () => [{ id: "member-1" }, { id: "member-2" }]),
};
const signedInUser = {
  id: SIGNED_IN_USER_ID,
  isAnonymous: false,
  primaryEmail: "signed@example.com",
  update: mock(async () => undefined),
  selectedTeam: null as null | typeof teamCustomer,
  // Admin of any team it selects; legacy team checkout requires team admin.
  hasPermission: mock(async () => true),
};
const anonymousUser = {
  id: ANONYMOUS_USER_ID,
  isAnonymous: true,
  primaryEmail: null,
  update: mock(async () => undefined),
};

let userResponses: unknown[] = [];
let stackAuthUnavailable = false;
const getUser = mock(async () => {
  if (stackAuthUnavailable) throw new Error("Stack Auth unavailable");
  return userResponses.shift() ?? null;
});
let stripeConfigured = false;
const createdStripeSessions: unknown[] = [];
const createdStripeCustomers: unknown[] = [];
const insertedStripeCustomers: Record<string, unknown>[] = [];
let stripeCustomerRows: { id: string }[] = [];
let stripeSubscriptionRows: Array<Record<string, unknown>> = [];
let stripeActiveSubscriptionRows: Array<Record<string, unknown>> = [];
let appleSubscriptionRows: Array<Record<string, unknown>> = [];
let stripeSessionResponse: { readonly id?: string; readonly url?: string } = {
  id: CHECKOUT_SESSION_ID,
  url: "https://checkout.stripe.com/c/session",
};
const createStripeSession = mock(async (params: unknown) => {
  createdStripeSessions.push(params);
  return stripeSessionResponse;
});
const createStripeCustomer = mock(async (params: unknown) => {
  createdStripeCustomers.push(params);
  return { id: "cus_team" };
});
const resolveProPrice = mock(async (interval: unknown) =>
  interval === "month" ? "price_month" : "price_year",
);
const resolveTeamPrice = mock(async (interval: unknown) =>
  interval === "month" ? "price_team_month" : "price_team_year",
);
const resolveMaxPrice = mock(async (interval: unknown) => interval === "year" ? "price_max_year" : "price_max_month");
const resolveGoPrice = mock(async () => "price_go_month");
// Captured by value before the module is mocked below.
const { NextPlanUnavailableError } = await import("../services/billing/stripe");
const resolveNextPlanPrice = mock(async (plan: unknown): Promise<string> => `price_${String(plan)}_month`);
const stripeLimit = mock(async () => []);
let useStubDb = false;

mock.module("../app/lib/stack", () => ({
  getStackServerApp: () => ({ getUser }),
  promoteStackUserFromAnonymousViaApi: mock(async () => undefined),
  isStackConfigured: () => true,
  stackServerApp: { getUser },
}));

// Keep the real Pro resolver on the no-Stripe-subscription path regardless of
// process-global db mocks installed by other route suites.
mock.module("../db/client", () => ({
  createAwsRdsIamPool: realCreateAwsRdsIamPool,
  closeCloudDbForTests: realCloseCloudDbForTests,
  cloudDb: () =>
    useStubDb
      ? ({
          select: () => ({
            from: (table: unknown) => ({
              where: () => Object.assign(Promise.resolve(table === stripeSubscriptions ? stripeActiveSubscriptionRows : table === appleSubscriptions ? appleSubscriptionRows : stripeCustomerRows), {
                limit: table === stripeCustomers
                  ? mock(async () => stripeCustomerRows)
                  : table === stripeSubscriptions
                    ? mock(async () => stripeActiveSubscriptionRows)
                    : stripeLimit,
                orderBy: () => ({
                  limit: table === stripeSubscriptions
                    ? mock(async () => stripeSubscriptionRows)
                    : table === stripeCustomers
                      ? mock(async () => stripeCustomerRows)
                      : stripeLimit,
                }),
              }),
            }),
          }),
          insert: () => ({
            values: (values: Record<string, unknown>) => {
              insertedStripeCustomers.push(values);
              return {
                then: (resolve: (value: unknown) => void) => resolve(undefined),
              };
            },
          }),
        } as unknown as ReturnType<typeof realCloudDb>)
      : realCloudDb(),
}));

const nextPlanSwitchPortalSession = mock(async (_input: unknown): Promise<{ url: string | null }> => ({ url: "https://billing.stripe.com/p/session/next_switch" }));
mock.module("../services/billing/nextPlanSwitch", () => ({ nextPlanSwitchPortalSession }));

mock.module("../services/billing/stripe", () => ({
  NextPlanUnavailableError,
  resolveNextPlanPrice,
  isStripeBillingConfigured: () => stripeConfigured,
  resolveMaxPrice,
  resolveGoPrice,
  resolvePersonalPlanSwitchPortalConfiguration: async () => "bpc_switch",
  resolveProPrice,
  resolveTeamPrice,
  stripe: () => ({
    customers: {
      create: createStripeCustomer,
    },
    checkout: {
      sessions: {
        create: createStripeSession,
      },
    },
  }),
}));

// Checkout tests must never exercise the real PostHog transport. The analytics
// module has its own test-mode guard, but this route seam also lets these tests
// assert the exact event contract without starting a background request.
const actualStripeBillingModule = await import("../services/analytics/stripeBilling");
const realCaptureBillingCheckoutStarted =
  actualStripeBillingModule.captureBillingCheckoutStarted;
type CaptureBillingCheckoutStartedMock =
  typeof actualStripeBillingModule.captureBillingCheckoutStarted & {
    mockClear: () => void;
    mockResolvedValue: (value: unknown) => void;
  };
const captureBillingCheckoutStarted: CaptureBillingCheckoutStartedMock = mock(
  async (...args: unknown[]): Promise<void> => {
    await Reflect.apply(realCaptureBillingCheckoutStarted, undefined, args);
  },
);
mock.module("../services/analytics/stripeBilling", () => ({
  ...actualStripeBillingModule,
  captureBillingCheckoutStarted,
}));

const realVmAuth = await import("../services/vms/auth");
const verifyCheckoutUser = mock(async () => ({ id: SIGNED_IN_USER_ID, isAnonymous: false }));
mock.module("../services/vms/auth", () => ({ ...realVmAuth, verifyRequest: verifyCheckoutUser }));
const { GET, POST } = await import("../app/api/billing/checkout/route");

beforeAll(() => {
  useStubDb = true;
});

afterAll(() => {
  useStubDb = false;
  delete process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY;
  delete process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY;
  delete process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY;
});

describe("billing checkout route", () => {
  test.each(["go", "team"])("refuses a new annual %s checkout without creating Stripe state", async (plan) => {
    stripeConfigured = true;
    const response = await GET(new NextRequest(`https://cmux.test/api/billing/checkout?plan=${plan}&interval=year`));
    expect(response.headers.get("location")).toBe("https://cmux.test/pricing?billing=annual_unavailable");
    expect(createStripeSession).not.toHaveBeenCalled();
    expect(createStripeCustomer).not.toHaveBeenCalled();
  });

  test("CLI checkout rejects cookie-only requests before creating a session", async () => {
    const response = await POST(new NextRequest("https://cmux.test/api/billing/checkout", { method: "POST", body: JSON.stringify({ plan: "max" }) }));
    expect(response.status).toBe(401);
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  for (const plan of ["pro", "max", "team", "go"]) {
    test(`direct ${plan} checkout requires sign-in and preserves the return plan`, async () => {
      stripeConfigured = true;
      userResponses = [null, anonymousUser];
      const response = await GET(new NextRequest(`https://cmux.test/api/billing/checkout?plan=${plan}&cmux_source=pricing_page&cmux_placement=pricing_compare_header&utm_campaign=launch&format=json`));
      const signIn = new URL((await response.json()).url);
      expect(signIn.pathname).toBe("/handler/sign-in");
      const afterAuth = new URL(signIn.searchParams.get("after_auth_return_to")!, signIn);
      const checkout = new URL(afterAuth.searchParams.get("after_auth_return_to")!, signIn);
      expect(checkout.pathname).toBe("/api/billing/checkout");
      expect(checkout.searchParams.get("plan")).toBe(plan);
      expect(checkout.searchParams.get("cmux_placement")).toBe("pricing_compare_header");
      expect(checkout.searchParams.get("utm_campaign")).toBe("launch");
      expect(checkout.searchParams.has("format")).toBe(false);
      expect(createStripeSession).not.toHaveBeenCalled();
      expect(createStripeCustomer).not.toHaveBeenCalled();
      expect(getUser).not.toHaveBeenCalledWith({ or: "anonymous" });
    });
  }

  test("CLI checkout binds the Stripe purchase to the verified app account", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const response = await POST(new NextRequest("https://cmux.test/api/billing/checkout", {
      method: "POST", headers: { authorization: "Bearer app-access", "x-stack-refresh-token": "app-refresh", "content-type": "application/json" },
      body: JSON.stringify({ plan: "max" }),
    }));
    expect(response.status).toBe(200);
    expect(await response.json()).toMatchObject({ url: "https://checkout.stripe.com/c/session", plan: "max", flow: "checkout" });
    expect(getUser).toHaveBeenCalledWith(SIGNED_IN_USER_ID);
    expect(createdStripeSessions[0]).toMatchObject({ client_reference_id: SIGNED_IN_USER_ID, metadata: expect.objectContaining({ cmuxSource: "cli_billing_checkout", cmuxClient: "cli", plan: "max" }) });
  });

  describe("native NEXT checkout", () => {
    function checkout(plan: string, scheme = "cmux-next", origin = "https://cmux.test") {
      return POST(new NextRequest(`${origin}/api/billing/checkout`, {
        method: "POST",
        headers: { authorization: "Bearer app-access", "x-stack-refresh-token": "app-refresh", "content-type": "application/json" },
        body: JSON.stringify({ plan, cmux_scheme: scheme }),
      }));
    }

    test.each([
      ["next_plus", "next_plus"],
      ["next_pro", "next_pro"],
      ["next_max", "next_max"],
      [" NEXT_PRO ", "next_pro"],
    ])("binds %s to the native account and callback", async (requestedPlan, plan) => {
      stripeConfigured = true;
      process.env[`STRIPE_PRICE_${plan.toUpperCase()}_MONTHLY`] = "price_configured";
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];

      const response = await checkout(requestedPlan);
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ url: "https://checkout.stripe.com/c/session", plan, flow: "checkout" });
      expect(getUser).toHaveBeenCalledTimes(1);
      expect(getUser).toHaveBeenCalledWith(SIGNED_IN_USER_ID);
      expect(createdStripeSessions[0]).toMatchObject({
        client_reference_id: SIGNED_IN_USER_ID,
        metadata: { plan, billingInterval: "month", nativeCallbackScheme: "cmux-next" },
        success_url: "https://cmux.test/api/billing/complete?session_id={CHECKOUT_SESSION_ID}&cmux_scheme=cmux-next",
      });
    });

    test("returns an authenticated portal session to an upgrading subscriber", async () => {
      stripeConfigured = true;
      process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
      stripeActiveSubscriptionRows = [{ plan: "next_plus", id: "sub_plus", customerId: "cus_plus" }];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      nextPlanSwitchPortalSession.mockImplementation(async () => ({ url: "https://billing.stripe.com/p/session/next_switch" }));

      const response = await checkout("next_pro");
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ url: "https://billing.stripe.com/p/session/next_switch", plan: "next_pro", flow: "portal" });
      expect(nextPlanSwitchPortalSession).toHaveBeenCalledWith({ customerId: "cus_plus", subscriptionId: "sub_plus", origin: "https://cmux.test" });
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test("returns the billing dashboard when the NEXT plan is already active", async () => {
      stripeConfigured = true;
      process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY = "price_configured_plus";
      stripeActiveSubscriptionRows = [{ plan: "next_pro" }];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];

      const response = await checkout("next_plus");
      expect(await response.json()).toEqual({
        url: "https://cmux.test/dashboard/billing?welcome=active",
        plan: "next_plus",
        flow: "already_active",
      });
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test("reports an unconfigured NEXT plan without creating a checkout session", async () => {
      stripeConfigured = true;

      const response = await checkout("next_max");
      expect(response.status).toBe(403);
      expect(await response.json()).toMatchObject({ error: "plan_unavailable" });
      expect(createStripeSession).not.toHaveBeenCalled();
    });
  });

  beforeEach(() => {
    getUser.mockClear();
    signedInUser.update.mockClear();
    teamCustomer.listUsers.mockClear();
    anonymousUser.update.mockClear();
    signedInUser.update.mockResolvedValue(undefined);
    teamCustomer.listUsers.mockResolvedValue([{ id: "member-1" }, { id: "member-2" }]);
    anonymousUser.update.mockResolvedValue(undefined);
    signedInUser.selectedTeam = null;
    userResponses = [];
    stackAuthUnavailable = false;
    stripeConfigured = false;
    createdStripeSessions.length = 0;
    createdStripeCustomers.length = 0;
    insertedStripeCustomers.length = 0;
    stripeCustomerRows = [];
    stripeSubscriptionRows = [];
    stripeActiveSubscriptionRows = [];
    appleSubscriptionRows = [];
    stripeSessionResponse = {
      id: CHECKOUT_SESSION_ID,
      url: "https://checkout.stripe.com/c/session",
    };
    createStripeSession.mockClear();
    createStripeCustomer.mockClear();
    resolveProPrice.mockClear();
    resolveMaxPrice.mockClear();
    resolveGoPrice.mockClear();
    resolveTeamPrice.mockClear();
    resolveNextPlanPrice.mockClear();
    resolveNextPlanPrice.mockImplementation(async (plan: unknown) => `price_${String(plan)}_month`);
    delete process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY;
  delete process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY;
    delete process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY;
    captureBillingCheckoutStarted.mockClear();
    stripeLimit.mockClear();
    stripeLimit.mockResolvedValue([]);
  });

  test("redirects to billing unavailable when Stripe is not configured", async () => {
    userResponses = [null, anonymousUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=unavailable",
    );
    expect(getUser).not.toHaveBeenCalled();
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("redirects to the direct dev-backend origin when Next reports the bind address", async () => {
    userResponses = [null, anonymousUser];
    const previousTransport = process.env.CMUX_DEV_BACKEND_TRANSPORT;
    const previousOrigin = process.env.CMUX_WWW_ORIGIN;
    const previousHost = process.env.CMUX_DEV_BACKEND_TAILSCALE_HOST;
    process.env.CMUX_DEV_BACKEND_TRANSPORT = "direct";
    process.env.CMUX_DEV_BACKEND_TAILSCALE_HOST = "cmux-dev-backend-1.tail137216.ts.net";
    process.env.CMUX_WWW_ORIGIN = "https://cmux-dev-backend-1.tail137216.ts.net:3916/";
    try {
      const response = await GET(
        new NextRequest("https://0.0.0.0:3916/api/billing/checkout?plan=pro&interval=month"),
      );

      expect(response.status).toBe(307);
      expect(response.headers.get("location")).toBe(
        "https://cmux-dev-backend-1.tail137216.ts.net:3916/pricing?billing=unavailable",
      );
    } finally {
      if (previousTransport === undefined) delete process.env.CMUX_DEV_BACKEND_TRANSPORT;
      else process.env.CMUX_DEV_BACKEND_TRANSPORT = previousTransport;
      if (previousOrigin === undefined) delete process.env.CMUX_WWW_ORIGIN;
      else process.env.CMUX_WWW_ORIGIN = previousOrigin;
      if (previousHost === undefined) delete process.env.CMUX_DEV_BACKEND_TAILSCALE_HOST;
      else process.env.CMUX_DEV_BACKEND_TAILSCALE_HOST = previousHost;
    }
  });

  test("redirects team checkout to billing unavailable when Stripe is not configured", async () => {
    userResponses = [signedInUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=team"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=unavailable",
    );
    expect(getUser).not.toHaveBeenCalled();
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("blocks direct checkout requests from the iOS App Store distribution", async () => {
    stripeConfigured = true;
    userResponses = [null, anonymousUser];

    const response = await GET(
      new NextRequest(
        "https://cmux.test/api/billing/checkout?plan=pro&interval=month&cmux_distribution=appstore&cmux_scheme=cmux",
      ),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/app-pricing?cmux_app=1&cmux_distribution=appstore&billing=unavailable&interval=month",
    );
    expect(getUser).not.toHaveBeenCalled();
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("relays an app-pricing checkout through the server-configured destination", async () => {
    const previous = process.env.CMUX_APP_PRICING_CHECKOUT_URL;
    process.env.CMUX_APP_PRICING_CHECKOUT_URL =
      "https://billing.example/checkout?campaign=annual";
    try {
      const response = await GET(
        new NextRequest(
          "https://cmux.test/api/billing/checkout?plan=team&interval=month&cmux_scheme=cmux-dev-test&cmux_app_checkout=1",
        ),
      );

      expect(response.status).toBe(307);
      expect(response.headers.get("location")).toBe(
        "https://billing.example/checkout?campaign=annual&plan=team&interval=month&cmux_scheme=cmux",
      );
      expect(getUser).not.toHaveBeenCalled();
      expect(createStripeSession).not.toHaveBeenCalled();
    } finally {
      if (previous === undefined) {
        delete process.env.CMUX_APP_PRICING_CHECKOUT_URL;
      } else {
        process.env.CMUX_APP_PRICING_CHECKOUT_URL = previous;
      }
    }
  });

  test("preserves a validated tagged callback through the configured relay", async () => {
    const previousURL = process.env.CMUX_APP_PRICING_CHECKOUT_URL;
    const previousSecret = process.env.CMUX_APP_PRICING_RELAY_SECRET;
    const previousSchemes = process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES;
    process.env.CMUX_APP_PRICING_CHECKOUT_URL =
      "https://billing.example/api/billing/checkout";
    process.env.CMUX_APP_PRICING_RELAY_SECRET =
      "pricing-relay-test-secret-with-at-least-32-bytes";
    process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES = "cmux-dev-test";
    try {
      const relayResponse = await GET(
        new NextRequest(
          "http://localhost:4100/api/billing/checkout?plan=pro&interval=month&cmux_scheme=cmux-dev-test&cmux_app_checkout=1",
        ),
      );
      const relayLocation = relayResponse.headers.get("location");
      expect(relayLocation).toBeString();
      const relayURL = new URL(relayLocation!);
      expect(relayURL.origin).toBe("https://billing.example");
      expect(relayURL.searchParams.get("cmux_scheme")).toBe("cmux-dev-test");
      expect(relayURL.searchParams.get("cmux_relay_expires")).toMatch(/^\d+$/);
      expect(relayURL.searchParams.get("cmux_relay_signature")).toMatch(
        /^[a-f0-9]{64}$/,
      );

      delete process.env.CMUX_APP_PRICING_CHECKOUT_URL;
      stripeConfigured = true;
      userResponses = [signedInUser];
      const originalNow = Date.now;
      let checkoutResponse: Awaited<ReturnType<typeof GET>>;
      try {
        const verifierNow = originalNow() - 1_000;
        Date.now = () => verifierNow;
        checkoutResponse = await GET(new NextRequest(relayURL));
      } finally {
        Date.now = originalNow;
      }

      expect(checkoutResponse.headers.get("location")).toBe(
        "https://checkout.stripe.com/c/session",
      );
      expect(createdStripeSessions).toHaveLength(1);
      expect(createdStripeSessions[0]).toMatchObject({
        metadata: { nativeCallbackScheme: "cmux-dev-test" },
        subscription_data: {
          metadata: { nativeCallbackScheme: "cmux-dev-test" },
        },
        success_url:
          "https://billing.example/api/billing/complete?session_id={CHECKOUT_SESSION_ID}&cmux_scheme=cmux-dev-test",
      });

      createdStripeSessions.length = 0;
      userResponses = [signedInUser];
      const signature = relayURL.searchParams.get("cmux_relay_signature")!;
      relayURL.searchParams.set(
        "cmux_relay_signature",
        `${signature[0] === "0" ? "1" : "0"}${signature.slice(1)}`,
      );
      const invalidRelayResponse = await GET(new NextRequest(relayURL));
      expect(invalidRelayResponse.headers.get("location")).toBe(
        "https://billing.example/pricing?billing=invalid_relay",
      );
      expect(createdStripeSessions).toHaveLength(0);
    } finally {
      if (previousURL === undefined) {
        delete process.env.CMUX_APP_PRICING_CHECKOUT_URL;
      } else {
        process.env.CMUX_APP_PRICING_CHECKOUT_URL = previousURL;
      }
      if (previousSecret === undefined) {
        delete process.env.CMUX_APP_PRICING_RELAY_SECRET;
      } else {
        process.env.CMUX_APP_PRICING_RELAY_SECRET = previousSecret;
      }
      if (previousSchemes === undefined) {
        delete process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES;
      } else {
        process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES = previousSchemes;
      }
    }
  });

  test("does not sign tagged callback relays from a public request origin", async () => {
    const previousURL = process.env.CMUX_APP_PRICING_CHECKOUT_URL;
    const previousSecret = process.env.CMUX_APP_PRICING_RELAY_SECRET;
    const previousSchemes = process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES;
    process.env.CMUX_APP_PRICING_CHECKOUT_URL =
      "https://billing.example/api/billing/checkout";
    process.env.CMUX_APP_PRICING_RELAY_SECRET =
      "pricing-relay-test-secret-with-at-least-32-bytes";
    process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES = "cmux-dev-test";
    try {
      const response = await GET(
        new NextRequest(
          "https://cmux.test/api/billing/checkout?plan=pro&interval=month&cmux_scheme=cmux-dev-test&cmux_app_checkout=1",
        ),
      );
      const location = response.headers.get("location");
      expect(location).toBeString();
      const relayURL = new URL(location!);

      expect(relayURL.searchParams.get("cmux_scheme")).toBe("cmux");
      expect(relayURL.searchParams.has("cmux_relay_expires")).toBe(false);
      expect(relayURL.searchParams.has("cmux_relay_signature")).toBe(false);
    } finally {
      if (previousURL === undefined) {
        delete process.env.CMUX_APP_PRICING_CHECKOUT_URL;
      } else {
        process.env.CMUX_APP_PRICING_CHECKOUT_URL = previousURL;
      }
      if (previousSecret === undefined) {
        delete process.env.CMUX_APP_PRICING_RELAY_SECRET;
      } else {
        process.env.CMUX_APP_PRICING_RELAY_SECRET = previousSecret;
      }
      if (previousSchemes === undefined) {
        delete process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES;
      } else {
        process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES = previousSchemes;
      }
    }
  });

  test("rejects invalid app-pricing relay parameters before forwarding", async () => {
    const previous = process.env.CMUX_APP_PRICING_CHECKOUT_URL;
    process.env.CMUX_APP_PRICING_CHECKOUT_URL =
      "https://billing.example/checkout";
    try {
      const response = await GET(
        new NextRequest(
          "https://cmux.test/api/billing/checkout?plan=enterprise&interval=forever&cmux_scheme=https&cmux_app_checkout=1",
        ),
      );

      expect(response.status).toBe(307);
      expect(response.headers.get("location")).toBe(
        "https://cmux.test/pricing?billing=invalid_plan",
      );
      expect(getUser).not.toHaveBeenCalled();
      expect(createStripeSession).not.toHaveBeenCalled();
    } finally {
      if (previous === undefined) {
        delete process.env.CMUX_APP_PRICING_CHECKOUT_URL;
      } else {
        process.env.CMUX_APP_PRICING_CHECKOUT_URL = previous;
      }
    }
  });

  test("creates a yearly Stripe checkout for a signed-in Pro buyer", async () => {
    stripeConfigured = true;
    userResponses = [signedInUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=pro&interval=year"),
    );

    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveProPrice).toHaveBeenCalledWith("year");
    expect(createdStripeSessions[0]).toMatchObject({
      line_items: [{ price: "price_year", quantity: 1 }],
      metadata: { plan: "pro", billingInterval: "year" },
    });
  });

  test("creates Stripe checkout for a signed-in Pro buyer", async () => {
    stripeConfigured = true;
    userResponses = [signedInUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(getUser).toHaveBeenNthCalledWith(1, { or: "return-null" });
    expect(getUser).not.toHaveBeenCalledWith({ or: "anonymous" });
    expect(resolveProPrice).toHaveBeenCalledWith("month");
    expect(createdStripeSessions).toHaveLength(1);
    expect(createdStripeSessions[0]).toMatchObject({
      mode: "subscription",
      line_items: [{ price: "price_month", quantity: 1 }],
      client_reference_id: SIGNED_IN_USER_ID,
      metadata: {
        stackUserId: SIGNED_IN_USER_ID,
        plan: "pro",
        app: "cmux",
        billingInterval: "month",
      },
      subscription_data: {
        metadata: {
          stackUserId: SIGNED_IN_USER_ID,
          plan: "pro",
          app: "cmux",
          billingInterval: "month",
        },
      },
      allow_promotion_codes: true,
      customer_email: "signed@example.com",
      success_url:
        "https://cmux.test/api/billing/complete?session_id={CHECKOUT_SESSION_ID}&cmux_scheme=cmux",
      cancel_url: "https://cmux.test/pricing?billing=cancelled&interval=month",
    });
    expect(captureBillingCheckoutStarted).toHaveBeenCalledTimes(1);
    expect(captureBillingCheckoutStarted).toHaveBeenCalledWith({
      sessionId: CHECKOUT_SESSION_ID,
      subject: { scope: "user", stackUserId: SIGNED_IN_USER_ID },
      plan: "pro",
      billingInterval: "month",
      attribution: expect.objectContaining({ source: "unknown", client: "web" }),
      signedIn: true,
      existingStripeCustomer: false,
    });
  });

  test("does not capture checkout analytics when Stripe returns no session id", async () => {
    stripeConfigured = true;
    stripeSessionResponse = {
      url: "https://checkout.stripe.com/c/session",
    };
    userResponses = [signedInUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=error",
    );
    expect(captureBillingCheckoutStarted).not.toHaveBeenCalled();
  });

  test("bounds Stack Auth failures before creating a checkout", async () => {
    stripeConfigured = true;
    stackAuthUnavailable = true;

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=error",
    );
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("format=json returns the Stripe URL as JSON instead of a 302", async () => {
    stripeConfigured = true;
    userResponses = [signedInUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?format=json"),
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      url: "https://checkout.stripe.com/c/session",
    });
    expect(createdStripeSessions).toHaveLength(1);
  });

  test("format=json returns the redirect destination as JSON when Stripe is unconfigured", async () => {
    stripeConfigured = false;

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?format=json"),
    );

    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({
      url: "https://cmux.test/pricing?billing=unavailable",
    });
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("uses monthly Stripe price with complete checkout attribution", async () => {
    stripeConfigured = true;
    userResponses = [signedInUser];

    await GET(
      new NextRequest(
        "https://cmux.test/api/billing/checkout?interval=month" +
          "&cmux_source=mac_sidebar_badge&cmux_placement=Hero&cmux_client=mac" +
          "&cmux_channel=nightly&cmux_app_version=0.65.1&cmux_app_build=2026090101" +
          "&utm_source=newsletter",
        { headers: { referer: "https://cmux.test/app-pricing?cmux_app=1" } },
      ),
    );

    expect(resolveProPrice).toHaveBeenCalledWith("month");
    const attributionMetadata = {
      cmuxSource: "mac_sidebar_badge",
      cmuxPlacement: "hero",
      cmuxClient: "mac",
      cmuxChannel: "nightly",
      cmuxAppVersion: "0.65.1",
      cmuxAppBuild: "2026090101",
      cmuxReferrerHost: "cmux.test",
      cmuxReferrerPath: "/app-pricing",
      utmSource: "newsletter",
    };
    expect(createdStripeSessions[0]).toMatchObject({
      customer_email: "signed@example.com",
      line_items: [{ price: "price_month", quantity: 1 }],
      metadata: { billingInterval: "month", ...attributionMetadata },
      subscription_data: { metadata: { billingInterval: "month", ...attributionMetadata } },
      cancel_url: "https://cmux.test/pricing?billing=cancelled&interval=month",
    });
    expect(captureBillingCheckoutStarted).toHaveBeenCalledTimes(1);
    expect(captureBillingCheckoutStarted).toHaveBeenCalledWith({
      sessionId: CHECKOUT_SESSION_ID,
      subject: { scope: "user", stackUserId: SIGNED_IN_USER_ID },
      plan: "pro",
      billingInterval: "month",
      attribution: {
        source: "mac_sidebar_badge",
        placement: "hero",
        client: "mac",
        channel: "nightly",
        appVersion: "0.65.1",
        appBuild: "2026090101",
        referrerHost: "cmux.test",
        referrerPath: "/app-pricing",
        utmSource: "newsletter",
        utmMedium: null,
        utmCampaign: null,
        utmContent: null,
        utmTerm: null,
      },
      signedIn: true,
      existingStripeCustomer: false,
    });
  });

  test("creates a monthly Max checkout", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=max&interval=month"),
    );

    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveMaxPrice).toHaveBeenCalledWith("month");
    expect(resolveProPrice).not.toHaveBeenCalled();
    expect(createdStripeSessions[0]).toMatchObject({
      mode: "subscription",
      line_items: [{ price: "price_max_month", quantity: 1 }],
      metadata: expect.objectContaining({ plan: "max", billingInterval: "month" }),
      subscription_data: { metadata: expect.objectContaining({ plan: "max" }) },
    });
  });

  test("a cmux NEXT plan with its Price unset is not available and creates nothing", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    // Another plan's Price never sells this one: each plan reads only its own variable.
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    const plusUnset = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_plus"));
    expect(plusUnset.headers.get("location")).toBe("https://cmux.test/dashboard/billing?billing=plan_unavailable");
    delete process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY;
    for (const plan of ["next_plus", "next_pro", "next_max"]) {
      const response = await GET(new NextRequest(`https://cmux.test/api/billing/checkout?plan=${plan}`));
      expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing?billing=plan_unavailable");
    }
    process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
    stripeConfigured = false;
    const unconfigured = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_max"));
    expect(unconfigured.headers.get("location")).toBe("https://cmux.test/pricing?billing=unavailable");
    expect(resolveNextPlanPrice).not.toHaveBeenCalled();
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("creates a monthly cmux NEXT Pro checkout at the configured Price", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } }];
    const response = await GET(new NextRequest(
      "https://cmux.test/api/billing/checkout?plan=next_pro&returnTo=%2Fdashboard%2Fbilling",
    ));
    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveNextPlanPrice).toHaveBeenCalledWith("next_pro");
    expect(resolveProPrice).not.toHaveBeenCalled();
    expect(createdStripeSessions[0]).toMatchObject({
      mode: "subscription",
      client_reference_id: SIGNED_IN_USER_ID,
      line_items: [{ price: "price_next_pro_month", quantity: 1 }],
      metadata: expect.objectContaining({ plan: "next_pro", app: "cmux", billingInterval: "month", returnTo: "/dashboard/billing" }),
      subscription_data: { metadata: expect.objectContaining({ plan: "next_pro" }) },
      cancel_url: "https://cmux.test/dashboard/billing",
    });
  });

  test("creates a monthly cmux NEXT Plus checkout at its own configured Price", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY = "price_configured_plus";
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_plus"));
    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveNextPlanPrice).toHaveBeenCalledWith("next_plus");
    expect(createdStripeSessions[0]).toMatchObject({
      mode: "subscription",
      line_items: [{ price: "price_next_plus_month", quantity: 1 }],
      metadata: expect.objectContaining({ plan: "next_plus", app: "cmux", billingInterval: "month" }),
      subscription_data: { metadata: expect.objectContaining({ plan: "next_plus" }) },
    });
  });

  test("a higher cmux NEXT subscriber is not sold NEXT Plus, and a NEXT Plus subscriber upgrades in the portal", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY = "price_configured_plus";
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    stripeActiveSubscriptionRows = [{ plan: "next_pro" }];
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const lower = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_plus"));
    expect(lower.headers.get("location")).toBe("https://cmux.test/dashboard/billing?welcome=active");
    stripeActiveSubscriptionRows = [{ plan: "next_plus" }];
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }, { ...signedInUser, clientReadOnlyMetadata: {} }];
    const same = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_plus"));
    expect(same.headers.get("location")).toBe("https://cmux.test/dashboard/billing?welcome=active");
    const upgrade = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_pro"));
    expect(new URL(upgrade.headers.get("location")!).pathname).toBe("/api/billing/portal");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("a NEXT Plus subscriber upgrades on the same subscription in the portal's plan switch", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY = "price_configured_plus";
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    nextPlanSwitchPortalSession.mockClear();
    nextPlanSwitchPortalSession.mockImplementation(async () => ({ url: "https://billing.stripe.com/p/session/next_switch" }));
    stripeActiveSubscriptionRows = [{ plan: "next_plus", id: "sub_plus", customerId: "cus_plus" }];
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const upgrade = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_pro"));
    expect(upgrade.headers.get("location")).toBe("https://billing.stripe.com/p/session/next_switch");
    expect(nextPlanSwitchPortalSession).toHaveBeenCalledWith({ customerId: "cus_plus", subscriptionId: "sub_plus", origin: "https://cmux.test" });
    expect(createStripeSession).not.toHaveBeenCalled();
    // A switch the portal cannot open falls back to the plain portal, never a second subscription.
    nextPlanSwitchPortalSession.mockImplementation(async () => {
      throw new Error("portal unavailable");
    });
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const fallback = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_pro"));
    expect(new URL(fallback.headers.get("location")!).pathname).toBe("/api/billing/portal");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("a cmux NEXT checkout whose Price cannot be resolved answers not available", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
    resolveNextPlanPrice.mockImplementation(async () => {
      throw new NextPlanUnavailableError("next_max");
    });
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_max"));
    expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing?billing=plan_unavailable");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("a cmux NEXT subscriber is never sold a second NEXT subscription", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
    stripeActiveSubscriptionRows = [{ plan: "next_pro" }];
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }, { ...signedInUser, clientReadOnlyMetadata: {} }];
    const same = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_pro"));
    expect(same.headers.get("location")).toBe("https://cmux.test/dashboard/billing?welcome=active");
    const upgrade = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_max"));
    expect(new URL(upgrade.headers.get("location")!).pathname).toBe("/api/billing/portal");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("cmux NEXT plans are monthly only", async () => {
    stripeConfigured = true;
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_pro&interval=year"));
    expect(response.headers.get("location")).toBe("https://cmux.test/pricing?billing=annual_unavailable");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("creates a yearly Max checkout at the annual price", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=max&interval=year"),
    );

    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveMaxPrice).toHaveBeenCalledWith("year");
    expect(createdStripeSessions[0]).toMatchObject({
      line_items: [{ price: "price_max_year", quantity: 1 }],
      metadata: expect.objectContaining({ plan: "max", billingInterval: "year" }),
      subscription_data: { metadata: expect.objectContaining({ billingInterval: "year" }) },
    });
  });

  test("a dashboard checkout records a validated returnTo and cancels back to it", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max&returnTo=%2Fja%2Fdashboard%2Fcloud%3Fx%3D1"));
    expect(createdStripeSessions[0]).toMatchObject({
      metadata: expect.objectContaining({ plan: "max", returnTo: "/ja/dashboard/cloud" }),
      cancel_url: "https://cmux.test/ja/dashboard/cloud",
    });
  });

  test("an external returnTo is ignored", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max&returnTo=https%3A%2F%2Fevil.example%2Fdashboard"));
    const created = createdStripeSessions[0] as { metadata: Record<string, string>; cancel_url: string };
    expect(created.metadata.returnTo).toBeUndefined();
    expect(created.cancel_url).toBe("https://cmux.test/pricing?billing=cancelled&interval=month");
  });

  test("creates a monthly Go checkout with its capped entry plan", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=go&interval=month"));
    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveGoPrice).toHaveBeenCalledTimes(1);
    expect(createdStripeSessions[0]).toMatchObject({
      line_items: [{ price: "price_go_month", quantity: 1 }],
      metadata: expect.objectContaining({ plan: "go", billingInterval: "month" }),
    });
  });

  test("a Founder can buy Max without changing the lifetime purchase", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_founder" }];
    stripeSubscriptionRows = [{ id: "sub_founder", plan: "pro", status: "active", raw: { metadata: { founders_edition: "true" } } }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max"));
    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(createdStripeSessions[0]).toMatchObject({ customer: "cus_founder", line_items: [{ price: "price_max_month", quantity: 1 }] });
  });

  test("a lifetime Founder asking for Pro already has it", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_founder" }];
    stripeSubscriptionRows = [{ id: "sub_founder", plan: "pro", status: "active", raw: { metadata: { founders_edition: "true" } } }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=pro"));
    expect(response.headers.get("location")).toBe("https://cmux.test/pricing?welcome=active");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  // Founder's Edition already includes Pro. A founder on Max who asks for Pro
  // ends the Max subscription in the dashboard instead of switching it onto a
  // paid Pro price.
  test("sends a Founder on Max who asks for Pro to the dashboard, not the paid Pro switch", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_founder" }];
    stripeSubscriptionRows = [
      {
        id: "sub_max", status: "active", cancelAtPeriodEnd: false, plan: "max",
        raw: { items: { data: [{ price: { lookup_key: "cmux-max-monthly-200", recurring: { interval: "month" } } }] } },
      },
      { id: "sub_founder", plan: "pro", status: "active", raw: { metadata: { founders_edition: "true" } } },
    ];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "max" } }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=pro"));
    expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing?change=pro");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("a manually granted Pro account can buy Max", async () => {
    stripeConfigured = true;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxVmPlan: "pro" } }];
    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max"));
    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
  });

  test("keeps a yearly Pro subscriber on the yearly Max interval through the dashboard switch", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_pro" }];
    stripeSubscriptionRows = [{
      id: "sub_pro",
      status: "active",
      cancelAtPeriodEnd: false,
      plan: "pro",
      raw: { items: { data: [{ price: { lookup_key: "cmux-pro-yearly-480", recurring: { interval: "year" } } }] } },
    }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=max"),
    );

    expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing?change=max");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  // Go is release-gated, so the shared switch portal never lists it; a Go
  // subscriber switches in the dashboard.
  test("sends an active Go subscriber who asks for Max to the dashboard switch", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_go" }];
    stripeSubscriptionRows = [{
      id: "sub_go",
      status: "active",
      cancelAtPeriodEnd: false,
      plan: "go",
      raw: { items: { data: [{ price: { lookup_key: "cmux-go-monthly-10", recurring: { interval: "month" } } }] } },
    }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "go" } }];

    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max"));

    expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing?change=max");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  // The hosted switch only lists current prices, so a grandfathered Pro price
  // switches in the dashboard, which prices any subscription.
  test("sends a grandfathered Pro subscriber who asks for Max to the dashboard switch", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_pro" }];
    stripeSubscriptionRows = [{
      id: "sub_pro",
      status: "active",
      cancelAtPeriodEnd: false,
      plan: "pro",
      raw: { items: { data: [{ price: { lookup_key: "cmux-pro-monthly", recurring: { interval: "month" } } }] } },
    }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } }];

    const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max"));

    expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing?change=max");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("sends an active Max subscriber who asks for Max to the plain portal", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_max" }];
    stripeSubscriptionRows = [{
      id: "sub_max",
      status: "active",
      cancelAtPeriodEnd: false,
      plan: "max",
    }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "max" } }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=max"),
    );

    expect(response.headers.get("location")).toBe("https://cmux.test/api/billing/portal");
  });

  // A plan switch would leave the cancellation in place, so a subscriber
  // whose cancellation is scheduled goes to the plain portal, where Renew lives.
  test("sends a Pro subscriber with a scheduled cancellation who asks for Max to the plain portal", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_pro" }];
    stripeSubscriptionRows = [{
      id: "sub_pro",
      status: "active",
      cancelAtPeriodEnd: true,
      plan: "pro",
    }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=max"),
    );

    expect(response.headers.get("location")).toBe("https://cmux.test/api/billing/portal");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("routes a past_due customer to the billing portal", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_past_due" }];
    stripeSubscriptionRows = [{
      id: "sub_past_due",
      status: "past_due",
      cancelAtPeriodEnd: false,
    }];
    stripeActiveSubscriptionRows = [];
    const pastDueUser = { ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } };
    userResponses = [pastDueUser, pastDueUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.headers.get("location")).toBe(
      "https://cmux.test/api/billing/portal",
    );
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("sends a past_due subscriber asking for Max to payment management, not plan switching", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_past_due" }];
    stripeSubscriptionRows = [{
      id: "sub_past_due",
      status: "past_due",
      cancelAtPeriodEnd: false,
      plan: "pro",
    }];
    stripeActiveSubscriptionRows = stripeSubscriptionRows;
    const pastDueUser = { ...signedInUser, clientReadOnlyMetadata: { cmuxPlan: "pro" } };
    userResponses = [pastDueUser, pastDueUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=max"),
    );

    expect(response.headers.get("location")).toBe("https://cmux.test/api/billing/portal");
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("reuses the Stripe customer for a terminally canceled Pro checkout", async () => {
    stripeConfigured = true;
    stripeCustomerRows = [{ id: "cus_canceled" }];
    stripeSubscriptionRows = [{
      id: "sub_canceled",
      status: "canceled",
      cancelAtPeriodEnd: false,
    }];
    stripeActiveSubscriptionRows = [];
    userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.headers.get("location")).toBe(
      "https://checkout.stripe.com/c/session",
    );
    expect(createStripeSession).toHaveBeenCalledTimes(1);
    expect(createdStripeSessions[0]).toMatchObject({
      customer: "cus_canceled",
      customer_email: undefined,
    });
  });

  test("rejects dev callback schemes on non-local Stripe checkout hosts", async () => {
    process.env.CMUX_DEV_NATIVE_CALLBACK_SCHEMES = "cmux-dev-test";
    stripeConfigured = true;
    userResponses = [signedInUser];

    await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?cmux_scheme=cmux-dev-test"),
    );

    expect(createdStripeSessions[0]).toMatchObject({
      success_url:
        "https://cmux.test/api/billing/complete?session_id={CHECKOUT_SESSION_ID}&cmux_scheme=cmux",
    });
  });

  test("creates Stripe checkout for Team subscriptions when configured", async () => {
    stripeConfigured = true;
    signedInUser.selectedTeam = teamCustomer;
    userResponses = [signedInUser];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=team"),
    );

    expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
    expect(resolveTeamPrice).toHaveBeenCalledWith("month");
    expect(createStripeCustomer).toHaveBeenCalledWith({
      name: "Signed Team",
      metadata: { stackTeamId: TEAM_ID, app: "cmux" },
    });
    expect(insertedStripeCustomers).toContainEqual({
      id: "cus_team",
      stackUserId: SIGNED_IN_USER_ID,
      stackTeamId: TEAM_ID,
      email: null,
    });
    expect(createdStripeSessions[0]).toMatchObject({
      mode: "subscription",
      line_items: [
        {
          price: "price_team_month",
          quantity: 2,
          adjustable_quantity: { enabled: true, minimum: 1 },
        },
      ],
      customer: "cus_team",
      client_reference_id: TEAM_ID,
      metadata: {
        stackTeamId: TEAM_ID,
        plan: "team",
        app: "cmux",
        billingInterval: "month",
      },
      subscription_data: {
        metadata: {
          stackTeamId: TEAM_ID,
          plan: "team",
          app: "cmux",
          billingInterval: "month",
        },
      },
      allow_promotion_codes: true,
      success_url:
        "https://cmux.test/api/billing/complete?session_id={CHECKOUT_SESSION_ID}&cmux_scheme=cmux",
      cancel_url: "https://cmux.test/pricing?billing=cancelled&interval=month",
    });
    expect(captureBillingCheckoutStarted).toHaveBeenCalledTimes(1);
    expect(captureBillingCheckoutStarted).toHaveBeenCalledWith({
      sessionId: CHECKOUT_SESSION_ID,
      subject: { scope: "team", stackTeamId: TEAM_ID, actorUserId: SIGNED_IN_USER_ID },
      plan: "team",
      billingInterval: "month",
      attribution: expect.objectContaining({ source: "unknown", client: "web" }),
      signedIn: true,
      existingStripeCustomer: false,
    });
  });

  test("records monthly Team checkout metadata", async () => {
    stripeConfigured = true;
    signedInUser.selectedTeam = teamCustomer;
    userResponses = [signedInUser];

    await GET(
      new NextRequest(
        "https://cmux.test/api/billing/checkout?plan=team&interval=month",
      ),
    );

    expect(resolveTeamPrice).toHaveBeenCalledWith("month");
    expect(createdStripeSessions[0]).toMatchObject({
      line_items: [{ price: "price_team_month", quantity: 2 }],
      metadata: { billingInterval: "month" },
      subscription_data: { metadata: { billingInterval: "month" } },
      cancel_url: "https://cmux.test/pricing?billing=cancelled&interval=month",
    });
  });

  test("blocks Stripe Pro checkout while account deletion is in progress", async () => {
    stripeConfigured = true;
    userResponses = [{
      ...signedInUser,
      clientReadOnlyMetadata: { cmuxAccountDeleting: true },
    }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=account_deletion_in_progress",
    );
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("blocks Stripe team checkout while account deletion is in progress", async () => {
    stripeConfigured = true;
    userResponses = [{
      ...signedInUser,
      selectedTeam: teamCustomer,
      clientReadOnlyMetadata: { cmuxAccountDeleting: true },
    }];

    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=team"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=account_deletion_in_progress",
    );
    expect(createStripeCustomer).not.toHaveBeenCalled();
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  test("rejects unknown checkout plans", async () => {
    const response = await GET(
      new NextRequest("https://cmux.test/api/billing/checkout?plan=enterprise"),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=invalid_plan",
    );
    expect(getUser).not.toHaveBeenCalled();
  });

  test("rejects unknown checkout intervals", async () => {
    const response = await GET(
      new NextRequest(
        "https://cmux.test/api/billing/checkout?plan=team&interval=yearly",
      ),
    );

    expect(response.status).toBe(307);
    expect(response.headers.get("location")).toBe(
      "https://cmux.test/pricing?billing=invalid_plan",
    );
    expect(getUser).not.toHaveBeenCalled();
    expect(createStripeSession).not.toHaveBeenCalled();
  });

  describe("an App Store subscription that can still charge", () => {
    const DAY = 24 * 60 * 60 * 1000;
    const appleRow = (overrides: Record<string, unknown> = {}) => ({
      originalTransactionId: "2000000000000777",
      planId: "pro",
      status: "billing_retry",
      environment: "Production",
      bundleId: "com.cmux.app",
      // Billing retry past its grace period: grants nothing right now.
      expiresAt: new Date(Date.now() - 10 * DAY),
      gracePeriodExpiresAt: new Date(Date.now() - 4 * DAY),
      autoRenewEnabled: true,
      purchaseDate: new Date(Date.now() - 40 * DAY),
      ...overrides,
    });

    test.each(["pro", "max"])("blocks personal %s checkout and sends the buyer to App Store billing", async (plan) => {
      stripeConfigured = true;
      appleSubscriptionRows = [appleRow()];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const response = await GET(new NextRequest(`https://cmux.test/api/billing/checkout?plan=${plan}`));
      expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing");
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test("blocks an active App Store plan with auto-renew off while its paid period runs", async () => {
      stripeConfigured = true;
      appleSubscriptionRows = [appleRow({ status: "active", expiresAt: new Date(Date.now() + 5 * DAY), gracePeriodExpiresAt: null, autoRenewEnabled: false })];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=max"));
      expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing");
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test("CLI checkout answers the dashboard flow and creates no Stripe session", async () => {
      stripeConfigured = true;
      appleSubscriptionRows = [appleRow()];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const response = await POST(new NextRequest("https://cmux.test/api/billing/checkout", {
        method: "POST", headers: { authorization: "Bearer app-access", "x-stack-refresh-token": "app-refresh", "content-type": "application/json" },
        body: JSON.stringify({ plan: "max" }),
      }));
      expect(await response.json()).toMatchObject({ url: "https://cmux.test/dashboard/billing", flow: "dashboard" });
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test("sends an App Store subscriber with a lapsed Stripe subscription to App Store billing, not the portal", async () => {
      // The portal would let the unpaid Stripe subscription be paid next to the App Store one.
      stripeConfigured = true;
      appleSubscriptionRows = [appleRow()];
      stripeCustomerRows = [{ id: "cus_unpaid" }];
      stripeSubscriptionRows = [{ id: "sub_unpaid", status: "unpaid", cancelAtPeriodEnd: false }];
      const user = { ...signedInUser, clientReadOnlyMetadata: {} };
      userResponses = [user, user];
      const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=pro"));
      expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing");
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test.each<[string, Record<string, unknown>]>([
      ["a Sandbox row (free, never charges)", { environment: "Sandbox" }],
      ["billing retry with auto-renew off (Apple stops retrying)", { autoRenewEnabled: false }],
      ["billing retry past Apple's 60-day retry window (a missed EXPIRED)", { expiresAt: new Date(Date.now() - 61 * DAY) }],
      ["an expired row", { status: "expired" }],
      ["a revoked row", { status: "revoked" }],
    ])("still sells Stripe checkout next to %s", async (_label, overrides) => {
      stripeConfigured = true;
      appleSubscriptionRows = [appleRow(overrides)];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const response = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=pro"));
      expect(response.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
      expect(createStripeSession).toHaveBeenCalledTimes(1);
    });

    // cmux NEXT: an App Store NEXT subscription that may still charge stops a
    // Stripe NEXT checkout the same way a classic one stops classic checkout.
    test.each(["next_plus", "next_pro", "next_max"])("blocks Stripe %s checkout for an App Store NEXT subscriber", async (plan) => {
      stripeConfigured = true;
      process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY = "price_configured_plus";
      process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
      process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
      appleSubscriptionRows = [appleRow({ planId: "next_plus" })];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const response = await GET(new NextRequest(`https://cmux.test/api/billing/checkout?plan=${plan}`));
      expect(response.headers.get("location")).toBe("https://cmux.test/dashboard/billing");
      expect(createStripeSession).not.toHaveBeenCalled();
    });

    test("an App Store NEXT subscription does not block a classic plan, nor a classic one a NEXT plan", async () => {
      // Classic and NEXT are separate plans a person may hold side by side.
      stripeConfigured = true;
      process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
      appleSubscriptionRows = [appleRow({ planId: "next_pro" })];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const classic = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=pro"));
      expect(classic.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
      appleSubscriptionRows = [appleRow({ planId: "pro" })];
      userResponses = [{ ...signedInUser, clientReadOnlyMetadata: {} }];
      const next = await GET(new NextRequest("https://cmux.test/api/billing/checkout?plan=next_pro"));
      expect(next.headers.get("location")).toBe("https://checkout.stripe.com/c/session");
      expect(createStripeSession).toHaveBeenCalledTimes(2);
    });
  });
});
