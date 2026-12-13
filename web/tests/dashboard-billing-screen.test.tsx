import { beforeEach, describe, expect, mock, test } from "bun:test";
import { useSuspenseQuery } from "@tanstack/react-query";
import { createTranslator, type AbstractIntlMessages } from "use-intl/core";

import { appleSubscriptions, stripeCustomers, stripeSubscriptions } from "../db/schema";
import baseEnMessages from "../messages/en.json";
import jaMessages from "../messages/ja.json";
import { withAccountMutationLeaseSupport } from
  "./helpers/account-mutation-db-mock";
import {
  createScreenQueryClient,
  renderDashboardScreen,
} from "./helpers/dashboard-spa-render";
import { procedureResponse } from "./helpers/dashboard-procedure";

const enMessages = baseEnMessages;

const dbClientModule = await import("../db/client");
const realCloseCloudDbForTests = dbClientModule.closeCloudDbForTests;
const realCreateAwsRdsIamPool = dbClientModule.createAwsRdsIamPool;

let stackConfigured = true;
let currentUser: typeof proUser | null = null;
/** Server-side teams (with server metadata) the Stack server app returns from getTeam. */
let serverTeams = new Map<string, unknown>();
let subscriptionRows: Array<Record<string, unknown>> = [];
let subscriptionResults: Array<Array<Record<string, unknown>>> = [];
let customerRows: Array<Record<string, unknown>> = [];
let appleRows: Array<Record<string, unknown>> = [];

const proUser = {
  id: "user-pro",
  isAnonymous: false,
  displayName: "Pro User",
  primaryEmail: "pro@example.com",
  primaryEmailVerified: true,
  profileImageUrl: null,
  clientReadOnlyMetadata: {},
  selectedTeam: null as null | { id: string; displayName?: string; clientReadOnlyMetadata?: unknown },
  listTeams: mock(async () => [] as Array<TestTeam>),
  update: mock(async () => undefined),
  hasPermission: mock(async (_team: unknown, _permission: string) => true),
};

type TestTeam = {
  id: string;
  displayName?: string;
  clientReadOnlyMetadata?: unknown;
  listUsers?: () => Promise<unknown[]>;
};

function teamWithMembers(id: string, displayName: string, members: number, metadata: unknown = {}): TestTeam {
  return {
    id,
    displayName,
    clientReadOnlyMetadata: metadata,
    listUsers: async () => Array.from({ length: members }, (_, index) => ({ id: `member-${index}` })),
  };
}

// The screens use the client `useTranslations`. Mock it with the real ICU
// translator over the English catalog so the render is self-contained. Export
// the full client surface the app imports so this mock never shadows an export
// a later file needs (bun's mock.module is process-global without --isolate).
mock.module("next-intl", () => ({
  NextIntlClientProvider: ({ children }: { children: React.ReactNode }) => children,
  useLocale: () => "en",
  useTranslations: (namespace?: string) =>
    createTranslator({
      locale: "en",
      messages: enMessages as unknown as AbstractIntlMessages,
      namespace: namespace as never,
      timeZone: "UTC",
    }),
}));

// bun's mock.module is process-global: carry every real export so a later
// suite file in the same shard (dashboard-layout imports the purchase
// service) still finds promoteStackUserFromAnonymousViaApi and the rest.
const realStack = await import("../app/lib/stack");
mock.module("../app/lib/stack", () => ({
  ...realStack,
  getStackServerApp: () => ({ getUser: async () => currentUser, getTeam: async (teamId: string) => serverTeams.get(teamId) ?? null }),
  isStackConfigured: () => stackConfigured,
  stackServerApp: stackConfigured ? { getUser: async () => currentUser } : null,
}));

mock.module("../db/client", () => ({
  createAwsRdsIamPool: realCreateAwsRdsIamPool,
  closeCloudDbForTests: realCloseCloudDbForTests,
  cloudDb: () => withAccountMutationLeaseSupport({
    select: () => ({
      from: (table: unknown) => ({
        where: () => selectableResult(table),
      }),
    }),
  }),
}));

const { accountRouter } = await import("../orpc/server/dashboard/account");
const { billing: teamBillingProcedure } = await import("../orpc/server/dashboard/team-billing");
const dashboardBillingGET = (request: Request) =>
  procedureResponse(accountRouter.billing, { team: new URL(request.url).searchParams.get("team") }, request);
const teamBillingGET = async (request: Request, context: { params: Promise<{ teamId: string }> }) =>
  procedureResponse(teamBillingProcedure, { teamId: (await context.params).teamId }, request);
const { BillingScreen } = await import("../dashboard-app/screens/billing/billing-screen");
const { TeamBillingPanel } = await import("../dashboard-app/screens/billing/team-billing-panel");
const { dashboardBillingQuery, teamBillingQuery } = await import("../dashboard-app/queries/billing");
const { sessionQuery } = await import("../dashboard-app/lib/session");

function resetFixtures() {
  stackConfigured = true;
  currentUser = proUser;
  serverTeams = new Map();
  subscriptionRows = [];
  subscriptionResults = [];
  customerRows = [];
  appleRows = [];
  proUser.clientReadOnlyMetadata = {};
  proUser.selectedTeam = null;
  proUser.listTeams.mockClear();
  mockImplementation(proUser.listTeams, async () => []);
  proUser.update.mockClear();
  proUser.hasPermission.mockClear();
  mockImplementation(proUser.hasPermission, async () => true);
}

describe("dashboard.account.billing", () => {
  beforeEach(resetFixtures);

  test("returns 401 without a signed-in user", async () => {
    currentUser = null;
    const response = await dashboardBillingGET(new Request("https://cmux.test/api/dashboard/billing"));
    expect(response.status).toBe(401);
  });

  test("returns the personal entry with a private no-store response", async () => {
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false })];
    customerRows = [{ id: "cus_123" }];

    const response = await dashboardBillingGET(new Request("https://cmux.test/api/dashboard/billing"));
    expect(response.status).toBe(200);
    const body = await response.json();
    expect(body.selectedTeamId).toBe("user-pro");
    expect(body.team).toBeNull();
    expect(body.personal.planStatus).toEqual({ isPro: true, planId: "pro", billingManagement: "stripe", billingSource: "stripe", manageUrl: null, appStoreSubscription: false, foundersEdition: false });
    expect(body.personal.subscription).toEqual({
      plan: "pro",
      status: "active",
      currentPeriodEnd: "2026-12-01T00:00:00.000Z",
      cancelAtPeriodEnd: false,
      price: { amountUsd: 50, interval: "month" },
    });
    expect(body.personal.hasPaidManualGrant).toBe(false);
    // Nothing server-only (raw Stripe payloads, price ids) reaches the wire.
    expect(JSON.stringify(body)).not.toContain("price_123");
    expect(JSON.stringify(body)).not.toContain("lookup_key");
  });

  test("returns the selected team's view with ISO dates", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 3, { cmuxPlan: "team", cmuxSeats: 4 });
    mockImplementation(proUser.listTeams, async () => [team]);
    subscriptionRows = [
      stripeSubscriptionRow({ cancelAtPeriodEnd: false, plan: "team", scope: "team", seats: 4, unitAmount: 6000 }),
    ];

    const response = await dashboardBillingGET(
      new Request("https://cmux.test/api/dashboard/billing?team=team-pro"),
    );
    const body = await response.json();
    expect(body.selectedTeamId).toBe("team-pro");
    expect(body.personal).toBeNull();
    expect(body.team.status).toBe("ready");
    expect(body.team.subscription.currentPeriodEnd).toBe("2026-12-01T00:00:00.000Z");
    expect(body.team.memberCount).toBe(3);
    expect(body.teams).toEqual([
      { id: "team-pro", displayName: "Team Pro", personal: false, planId: "team" },
    ]);
  });

  test("marks an operator paid grant without a subscription", async () => {
    proUser.clientReadOnlyMetadata = { cmuxVmPlan: "pro" };
    const body = await (await dashboardBillingGET(new Request("https://cmux.test/api/dashboard/billing"))).json();
    expect(body.personal.hasPaidManualGrant).toBe(true);
  });
});

describe("dashboard.teams.billing", () => {
  beforeEach(resetFixtures);

  test("returns 401 without a signed-in user", async () => {
    currentUser = null;
    const response = await teamBillingGET(
      new Request("https://cmux.test/api/teams/team-pro/billing"),
      { params: Promise.resolve({ teamId: "team-pro" }) },
    );
    expect(response.status).toBe(401);
  });

  test("returns not_found for a team the user does not belong to", async () => {
    const response = await teamBillingGET(
      new Request("https://cmux.test/api/teams/team-foreign/billing"),
      { params: Promise.resolve({ teamId: "team-foreign" }) },
    );
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ status: "not_found", teamId: "team-foreign" });
  });

  test("renders a member's team panel through the shared query", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 6);
    mockImplementation(proUser.listTeams, async () => [team]);
    mockImplementation(proUser.hasPermission, async () => false);
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false, plan: "team", scope: "team", seats: 4 })];

    const response = await teamBillingGET(
      new Request("https://cmux.test/api/teams/team-pro/billing"),
      { params: Promise.resolve({ teamId: "team-pro" }) },
    );
    const queryClient = createScreenQueryClient();
    queryClient.setQueryData(teamBillingQuery("team-pro").queryKey, await response.json());
    const html = await renderDashboardScreen({
      url: "/dashboard/teams/team-pro/billing",
      queryClient,
      render: () => <TeamPanelFromQuery teamId="team-pro" />,
    });

    expect(html).toContain("Renews on");
    expect(html).toContain("6 of 4 used");
    expect(html).toContain("Only team admins can change the plan.");
    expect(html).not.toContain("/api/billing/portal");
  });
});

describe("dashboard.teams.billing enterprise deal", () => {
  beforeEach(resetFixtures);

  function enterpriseTeam() {
    const team = teamWithMembers("team-ent", "Tecorien", 8, {
      cmuxVmPlan: "team",
      cmuxEntitlementOverride: { maxActiveVms: 40, poolVcpus: 320, poolMemoryMb: 640 * 1024, maxMemoryMb: 65536 },
    });
    serverTeams.set("team-ent", {
      ...team,
      serverMetadata: { cmuxEntitlementDealTerms: { planLabel: null, monthlyPriceCents: 80_000 } },
    });
    mockImplementation(proUser.listTeams, async () => [team]);
  }

  async function renderTeamPanel() {
    const response = await teamBillingGET(
      new Request("https://cmux.test/api/teams/team-ent/billing"),
      { params: Promise.resolve({ teamId: "team-ent" }) },
    );
    const body = await response.json();
    const queryClient = createScreenQueryClient();
    queryClient.setQueryData(teamBillingQuery("team-ent").queryKey, body);
    const html = await renderDashboardScreen({
      url: "/dashboard/teams/team-ent/billing",
      queryClient,
      render: () => <TeamPanelFromQuery teamId="team-ent" />,
    });
    return { body, html };
  }

  test("an admin sees the Enterprise plan, its price and its limits instead of the Team picker", async () => {
    enterpriseTeam();
    const { body, html } = await renderTeamPanel();
    expect(body.enterprise).toEqual({
      label: "Enterprise",
      monthlyPriceUsd: 800,
      maxActiveVms: 40,
      poolVcpus: 320,
      poolMemoryMb: 640 * 1024,
      maxMemoryMb: 65536,
      maxVcpus: 32,
    });
    expect(html).toContain("Enterprise");
    expect(html).toContain("$800/month");
    expect(html).toContain("320 vCPU / 640 GB");
    expect(html).toContain("32 vCPU / 64 GB");
    expect(html).not.toContain("Upgrade this team");
  });

  test("a member sees the plan and limits but not the price", async () => {
    enterpriseTeam();
    mockImplementation(proUser.hasPermission, async () => false);
    const { body, html } = await renderTeamPanel();
    expect(body.enterprise.monthlyPriceUsd).toBeNull();
    expect(html).toContain("Enterprise");
    expect(html).not.toContain("$800");
  });

  test("a team without a deal keeps the Team plan view", async () => {
    const team = teamWithMembers("team-ent", "Plain", 2, { cmuxVmPlan: "team" });
    serverTeams.set("team-ent", { ...team, serverMetadata: {} });
    mockImplementation(proUser.listTeams, async () => [team]);
    const { body, html } = await renderTeamPanel();
    expect(body.enterprise).toBeNull();
    expect(html).not.toContain("Enterprise");
  });
});

describe("dashboard billing screen", () => {
  beforeEach(resetFixtures);

  test("a Free account sees the plan picker: Free current, Pro and Max through checkout", async () => {
    const html = await renderBillingPage();

    expect(html).toContain('data-testid="plan-picker"');
    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
    expect(html).toContain("Current plan");
    // Checkout returns to Plan & billing with a welcome.
    expect(html).toContain(
      'href="/api/billing/checkout?plan=pro&amp;cmux_external_browser=1&amp;interval=month&amp;cmux_source=dashboard_billing&amp;returnTo=%2Fdashboard%2Fbilling"',
    );
    expect(html).toContain(
      'href="/api/billing/checkout?plan=max&amp;cmux_external_browser=1&amp;interval=month&amp;cmux_source=dashboard_billing&amp;returnTo=%2Fdashboard%2Fbilling"',
    );
    expect(html).toContain("Upgrade to Pro");
    expect(html).toContain("Upgrade to Max");
    expect(html).toContain("$50");
    expect(html).toContain("$200");
    expect(html).toContain("per month");
    // Personal accounts cannot buy Team here; teams upgrade on their own Billing tab.
    expect(html).not.toContain("plan=team");
    expect(html).not.toContain("/api/billing/subscription");
    expect(html).not.toContain("/api/billing/portal");
  });

  test("keeps billing upsells monthly for old annual links", async () => {
    const html = await renderBillingPage({ interval: "year" });

    expect(html).toContain("$50");
    expect(html).not.toContain("billed yearly");
    expect(html).not.toContain("$24");
    expect(html).toContain("plan=pro&amp;cmux_external_browser=1&amp;interval=month");
    expect(html).not.toContain("plan=team");
  });

  test("renders active Stripe Pro with cancel and portal actions", async () => {
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false })];
    customerRows = [{ id: "cus_123" }];

    const html = await renderBillingPage();

    expect(html).toMatch(/data-plan="pro"[^>]*aria-current="true"/);
    expect(html).toContain("Renews on");
    expect(html).toContain('data-plan="pro"');
    expect(html).toMatch(/data-plan="pro".*?>\$50<\/span> <span[^>]*>per month<\/span>/);
    // Cancel lives on the Free card; Max switches in place, never through the portal.
    expect(html).toContain("Cancel plan");
    expect(html).toContain("Switch to Max");
    expect(html).not.toContain("flow=switch_plan");
    expect(html).toContain('href="/api/billing/portal"');
    expect(html).toContain("Manage payment method");
  });

  test("prices every Stripe Pro subscription from its own price amount", async () => {
    customerRows = [{ id: "cus_123" }];
    const cases: Array<[string | undefined, number, "month" | "year", string]> = [
      ["cmux-pro-yearly-480", 48000, "year", ">$40</span> <span class=\"text-xs text-muted\">per month, billed annually<"],
      ["cmux-pro-yearly-288", 28800, "year", ">$24</span> <span class=\"text-xs text-muted\">per month, billed annually<"],
      ["cmux-pro-yearly", 24000, "year", ">$20</span> <span class=\"text-xs text-muted\">per month, billed annually<"],
      ["cmux-pro-monthly", 3000, "month", ">$30</span> <span class=\"text-xs text-muted\">per month<"],
      // Stack-era Prices carry no lookup key at all.
      [undefined, 3000, "month", ">$30</span> <span class=\"text-xs text-muted\">per month<"],
    ];
    for (const [lookupKey, unitAmount, recurringInterval, expected] of cases) {
      subscriptionRows = [
        stripeSubscriptionRow({
          cancelAtPeriodEnd: false,
          lookupKey,
          unitAmount,
          recurringInterval,
        }),
      ];
      expect(await renderBillingPage()).toContain(expected);
    }
  });

  test("omits the price metric when Stripe sent no amount or a non-USD currency", async () => {
    customerRows = [{ id: "cus_123" }];
    subscriptionRows = [
      stripeSubscriptionRow({ cancelAtPeriodEnd: false, unitAmount: null }),
    ];
    let html = await renderBillingPage();
    expect(html).toMatch(/data-plan="pro"[^>]*aria-current="true"/);
    expect(html).not.toContain("$50/mo");

    // 5000 JPY is not $50.
    subscriptionRows = [
      stripeSubscriptionRow({ cancelAtPeriodEnd: false, unitAmount: 5000, currency: "jpy" }),
    ];
    html = await renderBillingPage();
    expect(html).not.toContain("$50/mo");
  });

  test("renders pending cancellation with resume and end-date copy", async () => {
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: true })];
    customerRows = [{ id: "cus_123" }];

    const html = await renderBillingPage();

    expect(html).toContain("Ends on");
    expect(html).toContain("Resume Pro");
    expect(html).toContain("Resume your plan to change it.");
    expect(html).not.toContain("Switch to Max");
    expect(html).not.toContain("Cancel plan");
  });

  test("an App Store-only subscriber gets the App Store notice and no Stripe portal", async () => {
    appleRows = [appleMaxRow()];

    const html = await renderBillingPage();

    expect(html).toContain("Billed through the App Store");
    expect(html).toContain('href="https://apps.apple.com/account/subscriptions"');
    expect(html).not.toContain('href="/api/billing/portal"');
  });

  test("an App Store subscription in billing retry past grace shows the App Store notice, not checkout", async () => {
    // It grants no plan now, but Apple charges again if a retry succeeds.
    appleRows = [{
      ...appleMaxRow(),
      status: "billing_retry",
      expiresAt: new Date(Date.now() - 10 * 24 * 60 * 60 * 1000),
      gracePeriodExpiresAt: new Date(Date.now() - 4 * 24 * 60 * 60 * 1000),
    }];

    const html = await renderBillingPage();

    expect(html).toContain("Billed through the App Store");
    expect(html).toContain('href="https://apps.apple.com/account/subscriptions"');
    expect(html).not.toContain("/api/billing/checkout");
  });

  test("keeps Stripe management beside the App Store notice when both bill the user", async () => {
    // Apple Max outranks the Stripe Pro plan, but Stripe still charges for Pro.
    appleRows = [appleMaxRow()];
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false, status: "past_due" })];
    customerRows = [{ id: "cus_123" }];

    const html = await renderBillingPage();

    expect(html).toContain("Billed through the App Store");
    expect(html).toContain(
      "Your latest payment failed. Update your payment method to keep your plan active.",
    );
    expect(html).toContain('href="/api/billing/portal"');
  });

  test("a past-due subscriber is asked to fix the payment instead of offered a switch", async () => {
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false, status: "past_due" })];
    customerRows = [{ id: "cus_123" }];

    const html = await renderBillingPage();

    expect(html).not.toContain("Switch to Max");
    // Cancelling does not need the payment fixed first.
    expect(html).toContain("Cancel plan");
    expect(html).toContain("Update your payment method before changing plans.");
    expect(html).toContain('href="/api/billing/portal"');
  });

  test("a granted Pro account is offered Max checkout", async () => {
    proUser.clientReadOnlyMetadata = { cmuxVmPlan: "pro" };

    const html = await renderBillingPage();

    expect(html).toMatch(/data-plan="pro"[^>]*aria-current="true"/);
    expect(html).toMatch(/href="[^"]*\/api\/billing\/checkout\?plan=max[^"]*"[^>]*>Upgrade to Max/);
    expect(html).not.toContain("Granted by cmux. There is nothing to change.");
    expect(html).toContain("Granted by cmux, so there is nothing to cancel.");
  });

  // A Founder's Edition purchase is stored as an active Pro row, but it is
  // not a subscription: the dashboard must not offer to switch or cancel it.
  test("a lifetime Founder is offered Max checkout, not a switch of the purchase", async () => {
    subscriptionRows = [{
      id: "founders_cs_1", status: "active", plan: "pro", scope: "user", cancelAtPeriodEnd: false,
      currentPeriodEnd: null, raw: { metadata: { founders_edition: "true" }, items: { data: [] } },
    }];
    customerRows = [{ id: "cus_founder" }];

    const html = await renderBillingPage();

    expect(html).toMatch(/data-plan="pro"[^>]*aria-current="true"/);
    expect(html).toMatch(/href="[^"]*\/api\/billing\/checkout\?plan=max[^"]*"[^>]*>Upgrade to Max/);
    expect(html).not.toContain("Switch to Max");
    expect(html).not.toContain("Cancel plan");
    expect(html).toContain("Founder&#x27;s Edition includes Pro for life.");
  });

  test("a Founder on Max is offered Pro by ending Max, not a paid Pro switch", async () => {
    subscriptionRows = [
      stripeSubscriptionRow({ cancelAtPeriodEnd: false, plan: "max", lookupKey: "cmux-max-monthly-200", unitAmount: 20000 }),
      {
        id: "founders_cs_1", status: "active", plan: "pro", scope: "user", cancelAtPeriodEnd: false,
        currentPeriodEnd: null, raw: { metadata: { founders_edition: "true" }, items: { data: [] } },
      },
    ];
    customerRows = [{ id: "cus_founder" }];

    const html = await renderBillingPage();

    expect(html).toMatch(/data-plan="max"[^>]*aria-current="true"/);
    expect(html).toMatch(/data-plan="pro"[\s\S]*?<button[^>]*>Switch to Pro<\/button>/);
    expect(html).toContain("Founder&#x27;s Edition includes Pro for life.");
    expect(html).not.toContain("Cancel plan");
  });

  test("renders a past-due banner that links to the Stripe portal", async () => {
    subscriptionRows = [stripeSubscriptionRow({
      cancelAtPeriodEnd: false,
      status: "past_due",
    })];
    customerRows = [{ id: "cus_123" }];

    const html = await renderBillingPage();

    expect(html).toContain(
      "Your latest payment failed. Update your payment method to keep your plan active.",
    );
    expect(html).toContain('href="/api/billing/portal"');
  });

  test("renders the selected team's active Team plan with seats vs members and admin actions", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 3, { cmuxPlan: "team", cmuxSeats: 4 });
    proUser.selectedTeam = team;
    mockImplementation(proUser.listTeams, async () => [team]);
    subscriptionRows = [
      stripeSubscriptionRow({
        cancelAtPeriodEnd: false,
        plan: "team",
        scope: "team",
        seats: 4,
        lookupKey: "cmux-team-monthly-60",
        unitAmount: 6000,
      }),
    ];
    customerRows = [{ id: "cus_team" }];

    const html = await renderBillingPage({ team: "team-pro" });

    expect(html).toMatch(/data-plan="team"[^>]*aria-current="true"/);
    expect(html).toContain("Renews on");
    expect(html).toContain("Seats");
    expect(html).toContain("3 of 4 used");
    expect(html).toContain(">$60</span> <span class=\"text-xs text-muted\">per seat per month<");
    expect(html).toContain("Cancel plan");
    expect(html).toContain('href="/api/billing/portal?scope=team&amp;teamId=team-pro"');
    expect(proUser.hasPermission).toHaveBeenCalledWith(team, "team_admin");
  });

  test("labels annual Stripe Team subscriptions", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 2);
    proUser.selectedTeam = team;
    subscriptionRows = [
      stripeSubscriptionRow({
        cancelAtPeriodEnd: false,
        plan: "team",
        scope: "team",
        seats: 4,
        lookupKey: "cmux-team-yearly-576",
        unitAmount: 57600,
        recurringInterval: "year",
      }),
    ];
    customerRows = [{ id: "cus_team" }];

    expect(await renderBillingPage({ team: "team-pro" })).toContain(">$48</span> <span class=\"text-xs text-muted\">per seat per month, billed annually<");
  });

  test("uses the current Stripe price interval over stale checkout metadata", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 2);
    proUser.selectedTeam = team;
    subscriptionRows = [
      stripeSubscriptionRow({
        cancelAtPeriodEnd: false,
        plan: "team",
        scope: "team",
        seats: 4,
        lookupKey: "cmux-team-monthly",
        unitAmount: 3500,
        billingInterval: "year",
      }),
    ];
    customerRows = [{ id: "cus_team" }];

    expect(await renderBillingPage({ team: "team-pro" })).toContain(">$35</span> <span class=\"text-xs text-muted\">per seat per month<");

    subscriptionRows = [
      stripeSubscriptionRow({
        cancelAtPeriodEnd: false,
        plan: "team",
        scope: "team",
        seats: 4,
        lookupKey: "operator-managed-annual-price",
        unitAmount: 33600,
        recurringInterval: "year",
      }),
    ];
    expect(await renderBillingPage({ team: "team-pro" })).toContain(">$28</span> <span class=\"text-xs text-muted\">per seat per month, billed annually<");
  });

  test("explains a seat count that has not caught up with the members", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 6);
    proUser.selectedTeam = team;
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false, plan: "team", scope: "team", seats: 4 })];

    const html = await renderBillingPage({ team: "team-pro" });

    expect(html).toContain("6 of 4 used");
    // Seats follow the member count, so there is nothing for an admin to add
    // here: the line says the subscription catches up on its own, and no
    // add-seats link is offered.
    expect(html).toContain("Team Pro has 6 members and 4 paid seats. Seats follow the member count, so the subscription updates on its own.");
    expect(html).not.toContain("Add seats");
    expect(html).not.toContain("add seats to cover everyone");
  });

  test("shows team members a read-only Team plan without billing actions", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 6);
    proUser.selectedTeam = team;
    mockImplementation(proUser.hasPermission, async () => false);
    subscriptionRows = [stripeSubscriptionRow({ cancelAtPeriodEnd: false, plan: "team", scope: "team", seats: 4 })];

    const html = await renderBillingPage({ team: "team-pro" });

    expect(html).toContain("Renews on");
    expect(html).toContain("Only team admins can change the plan.");
    expect(html).not.toContain("/api/billing/subscription");
    expect(html).not.toContain("/api/billing/portal");
    expect(html).not.toContain("paid seats");
  });

  test("offers admins an explicit-team upgrade on a free team", async () => {
    const team = teamWithMembers("team-free", "Team Free", 2);
    mockImplementation(proUser.listTeams, async () => [team]);

    const html = await renderBillingPage({ team: "team-free" });

    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
    expect(html).toContain("Upgrade to Team");
    expect(html).toContain("/api/billing/checkout?plan=team&amp;cmux_external_browser=1&amp;teamId=team-free");
    expect(html).not.toContain("Upgrade to Pro");
  });

  test("asks members of a free team to contact an admin", async () => {
    const team = teamWithMembers("team-free", "Team Free", 2);
    mockImplementation(proUser.listTeams, async () => [team]);
    mockImplementation(proUser.hasPermission, async () => false);

    const html = await renderBillingPage({ team: "team-free" });

    expect(html).toContain("Only team admins can change the plan.");
    expect(html).not.toContain("plan=team");
  });

  test("ignores a ?team= the user does not belong to and shows the personal view", async () => {
    const html = await renderBillingPage({ team: "team-foreign" });

    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
    expect(html).toContain("Upgrade to Pro");
    expect(proUser.hasPermission).not.toHaveBeenCalled();
  });

  test("localizes active Pro and Team price templates", () => {
    expect(enMessages.dashboard.billing.pro.monthlyPrice).toBe("${amount}/mo");
    expect(enMessages.dashboard.billing.pro.annualPrice).toBe(
      "${monthly}/mo, billed annually",
    );
    expect(jaMessages.dashboard.billing.pro.annualPrice).toBe("${monthly}/月（年払い）");
    expect(jaMessages.dashboard.billing.team.price).toBe("${amount}/シート/月");
  });

  test("without ?team=, Plan & billing is personal even when Stack selected a team", async () => {
    const team = teamWithMembers("team-pro", "Team Pro", 2);
    proUser.selectedTeam = team;
    mockImplementation(proUser.listTeams, async () => [team]);

    const html = await renderBillingPage();

    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
    expect(html).toContain("Upgrade to Pro");
    expect(html).not.toContain('data-plan="team"');
  });

  test("renders Stack metadata-only Pro as Free", async () => {
    proUser.clientReadOnlyMetadata = { cmuxPlan: "pro" };

    const html = await renderBillingPage();

    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
    expect(html).not.toContain("/api/billing/subscription");
    expect(html).not.toContain("/api/billing/portal");
  });

  for (const [billing, message] of [
    ["cancelled", "Your plan will cancel at the end of the current billing period."],
    ["resumed", "Your plan has been resumed and will renew normally."],
    ["nosub", "No active web subscription was found for this account."],
    ["error", "Billing could not be updated. Try again shortly."],
  ] as const) {
    test(`renders ${billing} banner`, async () => {
      const html = await renderBillingPage({ billing });

      expect(html).toContain(message);
    });
  }
});

describe("cmux NEXT Cloud on Plan & billing", () => {
  beforeEach(() => {
    resetFixtures();
    delete process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY;
    delete process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY;
    delete process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY;
  });

  async function billingBody() {
    return await (await dashboardBillingGET(new Request("https://cmux.test/api/dashboard/billing"))).json();
  }

  test("the procedure reports the NEXT plan, its source, and which plans checkout can sell", async () => {
    expect((await billingBody()).next).toEqual({
      planId: null,
      source: null,
      checkoutAvailable: { next_plus: false, next_pro: false, next_max: false },
    });
    proUser.clientReadOnlyMetadata = { cmuxVmPlan: "next_max", cmuxPlan: "pro" };
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    expect((await billingBody()).next).toEqual({
      planId: "next_max",
      source: "grant",
      checkoutAvailable: { next_plus: false, next_pro: true, next_max: false },
    });
    proUser.clientReadOnlyMetadata = { cmuxPlan: "pro", cmuxNextPlan: "next_pro" };
    const body = await billingBody();
    expect(body.next).toMatchObject({ planId: "next_pro", source: "subscription" });
    // The configured Price id itself never reaches the wire.
    expect(JSON.stringify(body)).not.toContain("price_configured_pro");
  });

  test("with no Price configured every plan shows its terms and Coming soon", async () => {
    const html = await renderBillingPage();

    expect(html).toContain('data-testid="next-cloud-plans"');
    expect(html).toContain("Current cmux NEXT plan: None");
    expect(html).toContain("cmux NEXT Plus");
    expect(html).toContain("cmux NEXT Pro");
    expect(html).toContain("cmux NEXT Max");
    expect(html).toMatch(/data-next-plan="next_plus"[\s\S]*?\$20[\s\S]*?30,000 machine minutes included each month[\s\S]*?Up to 8 machines running at once[\s\S]*?Up to 32 machines kept, running or paused[\s\S]*?Up to 32 saved snapshots[\s\S]*?4 vCPU and 16 GiB RAM[\s\S]*?64 GiB per machine[\s\S]*?data-next-plan="next_pro"/);
    expect(html).toMatch(/data-next-plan="next_pro"[\s\S]*?\$50[\s\S]*?75,000 machine minutes included each month[\s\S]*?Up to 32 machines running at once[\s\S]*?Up to 100 machines kept, running or paused[\s\S]*?Up to 100 saved snapshots[\s\S]*?8 vCPU and 32 GiB RAM[\s\S]*?128 GiB per machine/);
    expect(html).toMatch(/data-next-plan="next_max"[\s\S]*?\$200[\s\S]*?300,000 machine minutes included each month[\s\S]*?Up to 64 machines running at once[\s\S]*?Up to 300 machines kept[\s\S]*?Up to 300 saved snapshots[\s\S]*?32 vCPU and 64 GiB RAM[\s\S]*?256 GiB per machine/);
    expect(html.match(/<button[^>]*disabled[^>]*>Coming soon<\/button>/g)).toHaveLength(3);
    expect(html).toContain("A machine minute is one vCPU for one minute while a machine is awake");
    // People see machine minutes, not the dollar figure behind them.
    expect(html).not.toContain("$51.50");
    expect(html).not.toContain("$51.5");
    expect(html).not.toContain("$128.75");
    expect(html).not.toContain("$515");
    expect(html).not.toContain("plan=next_");
    // The classic picker is unchanged.
    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
  });

  test("with Prices configured a team with no plan can subscribe to either plan", async () => {
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
    const html = await renderBillingPage();

    expect(html).toContain(
      'href="/api/billing/checkout?plan=next_pro&amp;cmux_external_browser=1&amp;cmux_source=dashboard_billing&amp;returnTo=%2Fdashboard%2Fbilling"',
    );
    expect(html).toContain(
      'href="/api/billing/checkout?plan=next_max&amp;cmux_external_browser=1&amp;cmux_source=dashboard_billing&amp;returnTo=%2Fdashboard%2Fbilling"',
    );
    expect(html).toContain("Subscribe to cmux NEXT Pro");
    expect(html).toContain("Subscribe to cmux NEXT Max");
    // NEXT Plus has no Price configured here: it alone is not for sale.
    expect(html.match(/<button[^>]*disabled[^>]*>Coming soon<\/button>/g)).toHaveLength(1);
    expect(html).not.toContain("plan=next_plus");
  });

  test("with its Price configured NEXT Plus can be subscribed to, and a subscriber upgrades from it", async () => {
    process.env.STRIPE_PRICE_NEXT_PLUS_MONTHLY = "price_configured_plus";
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    const html = await renderBillingPage();
    expect(html).toContain(
      'href="/api/billing/checkout?plan=next_plus&amp;cmux_external_browser=1&amp;cmux_source=dashboard_billing&amp;returnTo=%2Fdashboard%2Fbilling"',
    );
    expect(html).toContain("Subscribe to cmux NEXT Plus");

    proUser.clientReadOnlyMetadata = { cmuxPlan: "next_plus", cmuxNextPlan: "next_plus" };
    subscriptionRows = [
      stripeSubscriptionRow({
        cancelAtPeriodEnd: false,
        plan: "next_plus",
        lookupKey: "cmux-next-plus-monthly-20",
        unitAmount: 2000,
      }),
    ];
    const grandfathered = await renderBillingPage();
    expect(grandfathered).toContain("Current cmux NEXT plan: cmux NEXT Plus");
    expect(grandfathered).toMatch(/data-next-plan="next_plus"[^>]*aria-current="true"[\s\S]*?\$20[\s\S]*?data-next-plan="next_pro"/);
    expect(grandfathered).not.toMatch(/data-next-plan="next_plus"[^>]*aria-current="true"[\s\S]*?\$10[\s\S]*?data-next-plan="next_pro"/);
    expect(grandfathered).toContain("Upgrade to cmux NEXT Pro");
    expect(grandfathered).not.toContain("plan=next_plus");

    // Without a readable Stripe price (e.g. App Store), omit the current card's price rather than showing the $10 new-sale offer.
    subscriptionRows = [];
    const unknownPrice = await renderBillingPage();
    expect(unknownPrice).toMatch(/data-next-plan="next_plus"[^>]*aria-current="true"/);
    expect(unknownPrice).not.toMatch(/data-next-plan="next_plus"[^>]*aria-current="true"[\s\S]*?\$10[\s\S]*?data-next-plan="next_pro"/);
  });

  test("a NEXT Pro subscriber sees it current and can upgrade to Max, while classic stays Free", async () => {
    process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
    proUser.clientReadOnlyMetadata = { cmuxPlan: "next_pro", cmuxNextPlan: "next_pro" };
    const html = await renderBillingPage();

    expect(html).toContain("Current cmux NEXT plan: cmux NEXT Pro");
    expect(html).toMatch(/data-next-plan="next_pro"[^>]*aria-current="true"/);
    expect(html).toContain("Upgrade to cmux NEXT Max");
    expect(html).toContain("plan=next_max");
    expect(html).not.toContain("plan=next_pro");
    expect(html).toMatch(/data-plan="free"[^>]*aria-current="true"/);
  });

  test("a NEXT Max grant has nothing to buy and says it was granted", async () => {
    process.env.STRIPE_PRICE_NEXT_PRO_MONTHLY = "price_configured_pro";
    process.env.STRIPE_PRICE_NEXT_MAX_MONTHLY = "price_configured_max";
    proUser.clientReadOnlyMetadata = { cmuxVmPlan: "next_max" };
    const html = await renderBillingPage();

    expect(html).toContain("Current cmux NEXT plan: cmux NEXT Max (granted by cmux)");
    expect(html).toMatch(/data-next-plan="next_max"[^>]*aria-current="true"/);
    expect(html).not.toContain("plan=next_");
  });

  test("renders the plan_unavailable banner a NEXT checkout returns with", async () => {
    const html = await renderBillingPage({ billing: "plan_unavailable" });
    expect(html).toContain("That plan is not available yet.");
  });
});

function appleMaxRow() {
  return {
    originalTransactionId: "otx-apple", planId: "max", status: "active", environment: "Production",
    bundleId: "com.cmux.app", expiresAt: new Date(Date.now() + 30 * 24 * 60 * 60 * 1000), gracePeriodExpiresAt: null,
    autoRenewEnabled: true,
  };
}

function selectableResult(table: unknown) {
  const rows = () => {
    if (table === stripeSubscriptions) return subscriptionResults.length ? subscriptionResults.shift()! : subscriptionRows;
    if (table === stripeCustomers) return customerRows;
    if (table === appleSubscriptions) return appleRows;
    return [];
  };
  return {
    then: (resolve: (value: Array<Record<string, unknown>>) => unknown, reject?: (error: unknown) => unknown) => Promise.resolve(rows()).then(resolve, reject),
    orderBy: () => selectableResult(table),
    limit: async () => rows(),
  };
}


function TeamPanelFromQuery({ teamId }: { teamId: string }) {
  const { data } = useSuspenseQuery(teamBillingQuery(teamId));
  return <TeamBillingPanel view={data} />;
}

/**
 * The full path: the API route builds the response from the mocked Stack
 * user and DB, the screen renders it from a seeded query cache.
 */
async function renderBillingPage(searchParams: Record<string, string> = {}) {
  const search = new URLSearchParams(searchParams).toString();
  const response = await dashboardBillingGET(
    new Request(`https://cmux.test/api/dashboard/billing${search ? `?${search}` : ""}`),
  );
  expect(response.status).toBe(200);
  const queryClient = createScreenQueryClient();
  queryClient.setQueryData(dashboardBillingQuery(searchParams.team).queryKey, await response.json());
  queryClient.setQueryData(sessionQuery.queryKey, {
    user: {
      id: proUser.id,
      displayName: proUser.displayName,
      primaryEmail: proUser.primaryEmail,
      primaryEmailVerified: true,
      profileImageUrl: null,
      selectedTeamId: proUser.selectedTeam?.id ?? null,
    },
    flags: { vaultEnabled: false },
  });
  return renderDashboardScreen({
    url: `/dashboard/billing${search ? `?${search}` : ""}`,
    queryClient,
    render: () => <BillingScreen search={searchParams} />,
  });
}

function stripeSubscriptionRow({
  cancelAtPeriodEnd,
  status = "active",
  plan = "pro",
  scope = "user",
  seats = null,
  lookupKey = "cmux-pro-monthly-50",
  unitAmount = 5000,
  currency = "usd",
  billingInterval,
  recurringInterval = "month",
}: {
  cancelAtPeriodEnd: boolean;
  status?: string;
  plan?: string;
  scope?: string;
  seats?: number | null;
  lookupKey?: string;
  unitAmount?: number | null;
  currency?: string;
  billingInterval?: "month" | "year";
  recurringInterval?: "month" | "year";
}) {
  return {
    id: "sub_123",
    status,
    priceId: "price_123",
    plan,
    scope,
    seats,
    currentPeriodEnd: new Date("2026-12-01T00:00:00Z"),
    cancelAtPeriodEnd,
    raw: {
      metadata: billingInterval ? { billingInterval } : {},
      items: {
        data: [
          {
            price: {
              lookup_key: lookupKey,
              unit_amount: unitAmount,
              currency,
              recurring: { interval: recurringInterval },
            },
          },
        ],
      },
    },
  };
}

function mockImplementation(
  fn: unknown,
  implementation: (...args: never[]) => unknown,
) {
  (fn as { mockImplementation(next: typeof implementation): void }).mockImplementation(
    implementation,
  );
}
