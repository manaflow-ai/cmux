import { beforeEach, describe, expect, mock, test } from "bun:test";
import { procedureResponse } from "./helpers/dashboard-procedure";

const authorizationFailure = new Error("Stack authorization deadline exceeded");
let stackConfigured = true;
let authorizationAvailable = true;
let signedIn = true;
let authJsonAvailable = true;
let cutoverReady = true;
let hostedControlConfigured = true;
let hostedExchangeCalls = 0;
let selectedTeamId: string | null = "team-1";
let memberTeams: { id: string; personalCloud?: true }[] = [];
let personalCloudPlan = false;
/** What is on the personal Cloud account (`team-cloud`), or the reads that fail or hang. */
type Contents = { key?: string | null; native?: true; claude?: true; shared?: true; machine?: "running" | "destroyed"; fail?: "key" | "native" | "machine"; hang?: true };
let contents: Contents = {};
let authorizationCalls = 0;
let machineMetricsKind: "ready" | "unavailable" = "ready";
let authorizedTeams: Array<{
  teamId: string;
  teamName: string;
  use: boolean;
  manageAccounts: boolean;
  manageApiKeys?: boolean;
  personal?: boolean;
}> = [];
const metricsTeamIds: string[] = [];
const machineMetricsCalls: Array<[string, string]> = [];
const verifyOptions: unknown[] = [];

mock.module("next/server", () => ({
  connection: async () => undefined,
  after: (task: () => unknown) => {
    void task;
  },
}));

mock.module("next/cache", () => ({
  cacheLife: () => undefined,
  unstable_cache: <T extends (...args: never[]) => unknown>(fn: T) => fn,
}));

mock.module("../app/lib/stack", () => ({
  isStackConfigured: () => stackConfigured,
  getStackServerApp: () => ({
    getAuthJson: async () => {
      if (!authJsonAvailable) throw new Error("Stack refresh unavailable");
      return { accessToken: "test-access-token" };
    },
  }),
}));

class TestSubrouterAuthorizationUnavailableError extends Error {}

// The route's JSON helper imports the rest of the auth module, so only the
// dashboard authorization entrypoints are replaced.
const realAuth = { ...await import("../services/vms/auth") };
mock.module("../services/vms/auth", () => ({
  ...realAuth,
  withSubrouterAuthorizationDeadline: async (
    operation: (signal: AbortSignal) => Promise<unknown>,
  ) => {
    if (!authorizationAvailable) throw authorizationFailure;
    return await operation(new AbortController().signal);
  },
  verifySubrouterRequest: async (_request: Request, _signal: AbortSignal, options: unknown) => {
    authorizationCalls += 1;
    verifyOptions.push(options);
    return signedIn ? { id: "user-1", selectedTeamId, teams: memberTeams } : null;
  },
  SubrouterAuthorizationUnavailableError: TestSubrouterAuthorizationUnavailableError,
  isSubrouterAuthorizationError: (error: unknown) =>
    error === authorizationFailure || error instanceof TestSubrouterAuthorizationUnavailableError,
}));

mock.module("../services/coderouter/permissions", () => ({
  authorizedCoderouterTeams: async () =>
    authorizedTeams.map((team) => ({
      manageApiKeys: false,
      personal: false,
      ...team,
    })),
}));

const realHostedClient = await import("../services/subrouter/hostedClient");
mock.module("../services/subrouter/hostedClient", () => ({
  ...realHostedClient,
  createHostedSubrouterClient: () => ({
    tenantControlConfigured: hostedControlConfigured,
    exchangeTeam: async (_accessToken: string, team: { teamId: string }) => {
      hostedExchangeCalls += 1;
      return { tenantId: team.teamId, tenantKey: `srt_${team.teamId}` };
    },
    listAccounts: async (key: string) => key === "srt_team-cloud" && !contents.shared ? [] : [{
      id: "shared-1",
      kind: "codex",
      label: "shared codex",
      createdAt: "2026-08-20T00:00:00.000Z",
      health: { ok: true },
      // The hosted response can carry more than the dashboard shows.
      credential: "srt-secret-credential",
    }],
  }),
}));

mock.module("../services/billing/personalCloudPlan", () => ({ personalCloudHasPlan: async () => personalCloudPlan }));

mock.module("../services/subrouter/cutover", () => ({
  hostedSubrouterCutoverReadyForTeam: async () => cutoverReady,
}));

mock.module("../services/coderouter/teamMetrics", () => ({
  loadCoderouterTeamMetrics: async (teamId: string) => {
    metricsTeamIds.push(teamId);
    return {
      kind: "ready",
      periodDays: 30,
      generatedAt: "2026-08-08T12:00:00.000Z",
      rateCardVersion: "2026-08-08",
      totals: {
        inputTokens: 1_000,
        cachedInputTokens: 200,
        outputTokens: 300,
        totalTokens: 1_300,
        apiEquivalentUsd: 4.25,
        pricedTokens: 1_300,
        unpricedTokens: 0,
      },
      daily: [{ day: "2026-08-08", totalTokens: 1_300, apiEquivalentUsd: 4.25 }],
    };
  },
}));

mock.module("../db/client", () => ({ cloudDb: () => ({}) }));

mock.module("../services/coderouter/vmMetrics", () => ({
  loadCoderouterTeamMachineMetrics: async (teamId: string, surface: string) => {
    machineMetricsCalls.push([teamId, surface]);
    if (machineMetricsKind === "unavailable") return { kind: "unavailable" };
    const totals = (totalTokens: number, apiEquivalentUsd: number) => ({
      inputTokens: totalTokens,
      cachedInputTokens: 0,
      outputTokens: 0,
      totalTokens,
      apiEquivalentUsd,
      pricedTokens: totalTokens,
      unpricedTokens: 0,
    });
    return {
      kind: "ready",
      periodDays: 30,
      generatedAt: "2026-08-08T12:00:00.000Z",
      rateCardVersion: "2026-08-08",
      machines: [
        { vmId: "0f4b1c2e-1111-4222-8333-444455556666", totals: totals(1_000, 2.5) },
        { vmId: "not-owned-by-this-team", totals: totals(2, 0.01) },
      ],
    };
  },
}));

mock.module("../services/coderouter/teamMachines", () => ({
  listTeamMachines: async (teamId: string) => {
    const cloud = teamId === "team-cloud";
    if (cloud && contents.fail === "machine") throw new Error("database unavailable");
    if (cloud && !contents.machine) return [];
    return [{
      vmId: "0f4b1c2e-1111-4222-8333-444455556666",
      providerVmId: null,
      displayName: "builder-01",
      destroyed: cloud && contents.machine === "destroyed",
      createdAt: "2026-08-01T00:00:00.000Z",
    }];
  },
  findTeamMachine: async () => null,
  normalizeVmId: (value: string) => value,
}));

const nativeAccount = {
  id: "native-1", provider: "codex", providerAccountId: "acct-1", label: "codex", state: "active", visibility: "private",
  createdBy: "user-1", credentialExpiresAt: null, lastFailureCode: null, cooldownUntil: null, activeSessions: 0,
};
const claudeAccount = {
  id: "claude-1", kind: "anthropic_api_key", label: "claude", identifier: "sk-…1", region: null, modelIds: {}, state: "active",
  cooldownUntil: null, lastFailureCode: null, lastUsedAt: null, createdAt: "2026-08-01T00:00:00.000Z", updatedAt: "2026-08-01T00:00:00.000Z",
};

mock.module("../services/coderouter/claudeUpstream", () => ({
  listClaudeAccounts: async (teamId: string) => teamId === "team-cloud" && contents.claude ? [claudeAccount] : [],
}));

mock.module("../services/coderouter/repository", () => ({
  listAccounts: async (teamId: string) => {
    if (teamId === "team-cloud" && contents.fail === "native") throw new Error("database unavailable");
    return teamId === "team-cloud" && contents.native ? [nativeAccount] : [];
  },
  listApiKeys: async () => {
    if (contents.fail === "key") throw new Error("database unavailable");
    if (contents.hang) await new Promise(() => undefined);
    return contents.key === undefined ? [] : [{ revokedAt: contents.key }];
  },
}));

const { overview } = await import("../orpc/server/dashboard/coderouter-overview");
const GET = (request: Request) =>
  procedureResponse(overview, { team: new URL(request.url).searchParams.get("team") }, request);

async function get(team?: string) {
  const url = new URL("https://cmux.test/api/dashboard/coderouter");
  if (team) url.searchParams.set("team", team);
  const response = await GET(new Request(url, { headers: { cookie: "stack-refresh=1" } }));
  const text = await response.text();
  return { response, text, body: JSON.parse(text) as Record<string, unknown> };
}

const twoTeams = () => [
  { teamId: "team-1", teamName: "Team One", use: true, manageAccounts: true },
  { teamId: "team-2", teamName: "Team Two", use: true, manageAccounts: true },
];

describe("dashboard.coderouter.overview", () => {
  beforeEach(() => {
    stackConfigured = true;
    authorizationAvailable = true;
    signedIn = true;
    authJsonAvailable = true;
    cutoverReady = true;
    hostedControlConfigured = true;
    hostedExchangeCalls = 0;
    selectedTeamId = "team-1";
    memberTeams = [];
    personalCloudPlan = false;
    contents = {};
    authorizationCalls = 0;
    machineMetricsKind = "ready";
    metricsTeamIds.length = 0;
    machineMetricsCalls.length = 0;
    verifyOptions.length = 0;
    authorizedTeams = [{ teamId: "team-1", teamName: "Team One", use: true, manageAccounts: true, manageApiKeys: true }];
  });

  test("returns the selected team's overview without tokens or tenant keys", async () => {
    const { response, text, body } = await get("team-1");

    expect(response.status).toBe(200);
    expect(verifyOptions).toEqual([{ allowCookie: true, listAllTeams: true }]);
    expect(body.selectedTeam).toEqual({
      id: "team-1",
      name: "Team One",
      use: true,
      manageAccounts: true,
      manageApiKeys: true,
      personal: false,
    });
    expect(body.viewerUserId).toBe("user-1");
    expect(body.claude).toEqual({ kind: "ok", accounts: [] });
    expect(body.native).toEqual({ kind: "ok", accounts: [] });
    expect(body.shared).toEqual({
      kind: "ok",
      accounts: [{
        id: "shared-1",
        kind: "codex",
        label: "shared codex",
        createdAt: "2026-08-20T00:00:00.000Z",
        health: { ok: true },
      }],
    });
    expect(metricsTeamIds).toEqual(["team-1"]);
    expect((body.metrics as { kind: string }).kind).toBe("ready");
    expect(text).not.toContain("test-access-token");
    expect(text).not.toContain("srt_");
    expect(text).not.toContain("srt-secret-credential");
  });

  test("answers 401 when the request is signed out", async () => {
    signedIn = false;
    const { response, body } = await get();
    expect(response.status).toBe(401);
    expect(body).toEqual({ error: { code: "unauthorized" } });
  });

  test("answers 503 when Stack authorization is unavailable", async () => {
    authorizationAvailable = false;
    const { response, body } = await get();
    expect(response.status).toBe(503);
    expect(body).toEqual({ error: { code: "authorization_unavailable" } });
  });

  test("answers 503 when the bounded Stack session refresh fails", async () => {
    authJsonAvailable = false;
    const { response } = await get();
    expect(response.status).toBe(503);
    expect(hostedExchangeCalls).toBe(0);
  });

  test("answers 409 no_teams when no team grants coderouter access", async () => {
    authorizedTeams = [{ teamId: "team-1", teamName: "Team One", use: false, manageAccounts: false }];
    const { response, body } = await get();
    expect(response.status).toBe(409);
    expect(body).toEqual({ error: { code: "no_teams" } });
    expect(metricsTeamIds).toEqual([]);
  });

  test("answers 404 when Stack is not configured", async () => {
    stackConfigured = false;
    const { response } = await get();
    expect(response.status).toBe(404);
    expect(authorizationCalls).toBe(0);
  });

  test("keeps a legacy-mapped team off hosted accounts until migration finishes", async () => {
    cutoverReady = false;
    const { body } = await get();
    expect(hostedExchangeCalls).toBe(0);
    expect(body.shared).toEqual({ kind: "migrationPending" });
    expect((body.claude as { kind: string }).kind).toBe("ok");
  });

  test("reports hosted tenant control that is not configured", async () => {
    hostedControlConfigured = false;
    const { body } = await get();
    expect(body.shared).toEqual({ kind: "notConfigured" });
    expect(hostedExchangeCalls).toBe(0);
  });

  test("offers the viewer's other account-managing teams as transfer destinations", async () => {
    authorizedTeams = [
      ...twoTeams(),
      { teamId: "team-3", teamName: "Team Three", use: true, manageAccounts: false },
    ];
    const { body } = await get("team-1");
    expect(body.transferTeams).toEqual([{ id: "team-2", name: "Team Two" }]);
  });

  test("lists only machines the team owns", async () => {
    const { body } = await get("team-1");
    expect(machineMetricsCalls).toEqual([["team-1", "dashboard"]]);
    const usage = body.machineUsage as { kind: string; machines: Array<{ vmId: string; displayName: string | null }> };
    expect(usage.kind).toBe("ready");
    expect(usage.machines.map((machine) => [machine.vmId, machine.displayName])).toEqual([
      ["0f4b1c2e-1111-4222-8333-444455556666", "builder-01"],
    ]);
  });

  test("reports machine usage as unavailable when per-machine metrics fail", async () => {
    machineMetricsKind = "unavailable";
    const { body } = await get("team-1");
    expect(body.machineUsage).toEqual({ kind: "unavailable", periodDays: 30 });
  });

  test("uses the Stack-selected team when the URL has no team scope", async () => {
    authorizedTeams = twoTeams();
    selectedTeamId = "team-2";
    await get();
    expect(metricsTeamIds).toEqual(["team-2"]);
  });

  test("shows the person's own account when their personal Cloud account is the selected team", async () => {
    authorizedTeams = [
      { teamId: "team-cloud", teamName: "Personal", use: true, manageAccounts: true },
      { teamId: "user-1", teamName: "User One", use: true, manageAccounts: true, personal: true },
    ];
    memberTeams = [{ id: "team-cloud", personalCloud: true }];
    selectedTeamId = "team-cloud";
    for (const requested of [undefined, "team-cloud"]) {
      const { response, body } = await get(requested);
      expect(response.status).toBe(200);
      expect((body.selectedTeam as { id: string }).id).toBe("user-1");
      expect(body.transferTeams).toEqual([]);
    }
    personalCloudPlan = true;
    expect(((await get()).body.selectedTeam as { id: string }).id).toBe("team-cloud");
  });

  test("lists a personal Cloud account as Cloud, exactly while a key or an account is on it or it had a machine", async () => {
    authorizedTeams = [
      { teamId: "team-cloud", teamName: "Personal", use: true, manageAccounts: true, manageApiKeys: true },
      { teamId: "user-1", teamName: "User One", use: true, manageAccounts: true, personal: true },
    ];
    memberTeams = [{ id: "team-cloud", personalCloud: true }];
    selectedTeamId = "team-cloud";
    const tabs = [{ id: "user-1", name: "User One" }, { id: "team-cloud", name: "Cloud" }];
    const cases: [Contents, boolean][] = [
      [{}, false],
      [{ key: "2026-08-01T00:00:00.000Z" }, false], // revoked
      [{ key: null }, true],
      [{ native: true }, true],
      [{ claude: true }, true],
      [{ shared: true }, true],
      [{ machine: "running" }, true],
      [{ machine: "destroyed" }, true],
      // Unread is shown, not hidden.
      [{ fail: "key" }, true],
      [{ fail: "native" }, true],
      [{ fail: "machine" }, true],
      [{ hang: true }, true],
    ];
    for (const [on, listed] of cases) {
      contents = on;
      const own = (await get()).body;
      expect([on, (own.selectedTeam as { id: string }).id, own.accountTabs]).toEqual([on, "user-1", listed ? tabs : []]);
      const link = (await get("team-cloud")).body;
      expect([on, link.selectedTeam]).toMatchObject([on, listed ? tabs[1]! : tabs[0]!]);
      // What is on it can be moved to the person's own account.
      if (listed) expect(link.transferTeams).toEqual([{ id: "user-1", name: "User One" }]);
    }
  }, 20_000);

  test("ignores a requested team the viewer cannot open", async () => {
    authorizedTeams = twoTeams();
    selectedTeamId = "team-2";
    const { body } = await get("team-9");
    expect((body.selectedTeam as { id: string }).id).toBe("team-2");
  });

  test("normalizes a null or stale Stack selection to the personal team", async () => {
    authorizedTeams = [
      { teamId: "team-1", teamName: "Team One", use: true, manageAccounts: true },
      { teamId: "user-1", teamName: "Personal", use: true, manageAccounts: true, personal: true },
    ];
    selectedTeamId = null;
    await get();
    selectedTeamId = "stale-team";
    await get();
    expect(metricsTeamIds).toEqual(["user-1", "user-1"]);
  });

  test("rechecks live team grants on every request", async () => {
    await get("team-1");
    authorizedTeams = [];
    const { response } = await get("team-1");
    expect(authorizationCalls).toBe(2);
    expect(response.status).toBe(409);
    expect(metricsTeamIds).toEqual(["team-1"]);
  });
});
