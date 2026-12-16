// l10n-allow-file: test fixtures.
// Exhaustive millisecond Provider x State x Transition regression matrix for the model picker,
// sign-in, post-install health, and connect error paths. Exercises real production pure functions
// directly (zero JSDOM, zero Playwright, zero network, zero subprocesses, zero fixed waits).
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { parseSignInFinish, parseSignInStart, signInFailure } from "../../pages/shared/signIn/accountSignIn";
import { BUNDLED_MODEL_CATALOG } from "./bundledModelCatalog";
import { awaitsProbe } from "./catalog";
import { connectFlowStep } from "./claudeConnect";
import { isDefaultChoice } from "./defaultChoice";
import { type HarnessHealth } from "./harnessHealthNoticeModel";
import { harnessRows, INSTALL_COMMANDS, setupHarnesses } from "./harnesses/harnessRows";
import { getHarnessSetup, resetHarnessSetupForTests, startHarnessSetup } from "./harnessSetup";
import { harnessStatus } from "./harnessStatus";
import { hostIsReconnecting, hostSelfRetrying } from "./hostRetry";
import { accountIdFor } from "./addAccountDialogModel";
import { mergePickerAccounts, readChatAccounts, signInName, type ChatAccount } from "./chatAccounts";
import { loginFor as terminalLoginFor, signsInInPlace } from "./localAccountSignIn";
import {
  isEmailLike,
  MULTI_ACCOUNT_FAMILIES,
  resolveAccountsPanelActions,
  resolveAddAccountFamily,
  resolveAddAccountWays,
  resolveBuiltinAccountDisplay,
  resolveRouteAccountDisplay,
  shortAccountBrandFor,
  supportsMultiAccount,
} from "./modelPickerAccountsState";
import type { HarnessChoice } from "./modelPickerModel";
import {
  classifyPickerUnavailable,
  hasSignedInEvidence,
  isAlternateLaunchTab,
  isConnectProviderEntry,
  isSignInRefusalText,
  isTransportConnectError,
  mergeScopedTargetAuth,
  type PickerEntryAuthContext,
  type PickerLoginCatalogEntry,
  resolveEntryLogin,
  resolveNotListedSetupStep,
  resolvePostHealthSetupStep,
  resolveQuickTabAuth,
} from "./modelPickerState";
import type { QuickFamily } from "./quickModelMenuModel";
import type { SessionAuth } from "./sessionAuth";

type ProviderSpec = {
  id: string;
  name: string;
  family: string;
  isGateway?: boolean;
  isAcpRegistry?: boolean;
  hasInstallCommand: boolean;
};

/**
 * Dynamically discovers every registered provider from the production bundled catalog,
 * INSTALL_COMMANDS, setupHarnesses, plus representative ACP Registry agents not in terminalLogins.
 */
function discoverRegisteredProviders(): ProviderSpec[] {
  const byId = new Map<string, ProviderSpec>();
  for (const h of BUNDLED_MODEL_CATALOG.harnesses) {
    byId.set(h.id, {
      id: h.id,
      name: h.name,
      family: h.families[0] ?? h.id,
      isGateway: h.id === "vercel-ai-gateway",
      hasInstallCommand: Object.hasOwn(INSTALL_COMMANDS, h.id),
    });
  }
  for (const id of [...Object.keys(INSTALL_COMMANDS), ...setupHarnesses]) {
    if (!byId.has(id)) {
      byId.set(id, {
        id,
        name: id,
        family: id,
        hasInstallCommand: Object.hasOwn(INSTALL_COMMANDS, id),
      });
    }
  }
  for (const id of [
    "antigravity",
    "copilot",
    "kimi-code",
    "openrouter",
    "opencode-v2",
    "factory-droid",
    "qwen-code",
    "goose",
    "cline",
    "auggie",
    "junie",
    "kilocode",
  ]) {
    if (!byId.has(id)) {
      byId.set(id, {
        id,
        name: id,
        family: id,
        isAcpRegistry: id !== "opencode-v2",
        hasInstallCommand: Object.hasOwn(INSTALL_COMMANDS, id),
      });
    }
  }
  return [...byId.values()];
}

const PROVIDERS = discoverRegisteredProviders();
const SIGN_IN_PROVIDERS = PROVIDERS.filter((provider) => !provider.isGateway);

const FULL_CATALOG: PickerLoginCatalogEntry[] = PROVIDERS.map((provider) => ({
  id: provider.id,
  family: provider.family,
}));

const listsNoModels = (entry: HarnessChoice) => entry.models.every((model) => isDefaultChoice(model));

function makeChoice(provider: ProviderSpec, overrides: Partial<HarnessChoice> = {}): HarnessChoice {
  return {
    id: provider.id,
    ids: [provider.id],
    acpmuxHarness: provider.id,
    name: provider.name,
    family: provider.family,
    pickable: true,
    models: [],
    ...overrides,
  };
}

function makeQuickFamily(
  provider: ProviderSpec,
  catalog: readonly PickerLoginCatalogEntry[],
  overrides: Partial<QuickFamily> = {},
): QuickFamily {
  const loginCommand = terminalLoginFor([], catalog, provider.id);
  return {
    id: provider.id,
    name: provider.name,
    accountFamily: provider.family,
    models: [],
    more: [],
    ...(loginCommand ? { loginCommand } : {}),
    ...overrides,
  };
}

const UNREACHABLE_ERRORS: readonly { label: string; message: string; error: Record<string, unknown> }[] = [
  {
    label: "ECONNREFUSED",
    message: "connect ECONNREFUSED 127.0.0.1:4190",
    error: { code: "ECONNREFUSED", message: "connect ECONNREFUSED 127.0.0.1:4190" },
  },
  {
    label: "native.not_connected",
    message: "Couldn't connect to the agent.",
    error: { code: "native.not_connected", message: "Couldn't connect to the agent." },
  },
  {
    label: "native.timed_out",
    message: "Request timed out waiting for daemon",
    error: { code: "native.timed_out", message: "Request timed out waiting for daemon" },
  },
  {
    label: "peer.unreachable",
    message: "peer_unreachable: host offline",
    error: { data: { errorKind: "peer.unreachable" }, message: "peer_unreachable: host offline" },
  },
  {
    label: "rpc transport closed",
    message: "RPC transport closed unexpectedly",
    error: { message: "RPC transport closed unexpectedly" },
  },
  {
    label: "HTTP 503 with auth noise",
    message: "HTTP 503 Service Unavailable: OAuth token has expired",
    error: { message: "HTTP 503 Service Unavailable: OAuth token has expired" },
  },
  {
    label: "ECONNREFUSED with auth noise",
    message: "ECONNREFUSED: authentication required",
    error: { code: "ECONNREFUSED", message: "ECONNREFUSED: authentication required" },
  },
];

const BILLING_ERRORS: readonly string[] = [
  "HTTP 402 Payment Required",
  "insufficient credits on workspace",
  "insufficient_quota: billing limit reached",
  "Your credit balance is too low to run this model",
  "Quota exceeded for current plan limit",
];

const AUTH_SIGN_IN_ERRORS: readonly { message: string; expected: "signIn" | "expired" }[] = [
  { message: "Not logged in", expected: "signIn" },
  { message: "Authentication required", expected: "signIn" },
  { message: "log in to Muse before opening a session", expected: "signIn" },
  { message: "Please run /login to continue", expected: "signIn" },
  { message: "HTTP 401 Unauthorized: invalid api key", expected: "signIn" },
  { message: "Failed to authenticate. API Error: 401 authentication_error", expected: "signIn" },
  { message: "cmux: sign in required (agent.sign_in_required)", expected: "signIn" },
  { message: "OAuth token has expired", expected: "expired" },
  { message: "Failed to authenticate: OAuth session expired", expected: "expired" },
  { message: "API key expired", expected: "expired" },
];

const CLI_MISSING_ERRORS: readonly string[] = [
  "spawn claude ENOENT",
  "command not found: muse",
  "CLI not installed on this machine",
  "cli_missing: binary not found",
];

describe("model picker signup / connect millisecond regression matrix", () => {
  test("post-install harness.health routes through callNative and paneSnapshot registers handler", () => {
    const paneSnapshotSrc = readFileSync(resolve(import.meta.dir, "pane/paneSnapshot.ts"), "utf8");
    const composerPickersSrc = readFileSync(resolve(import.meta.dir, "ComposerPickers.tsx"), "utf8");
    expect(paneSnapshotSrc).toContain('"harness.health":');
    expect(composerPickersSrc).toContain("native: callNative");
    expect(composerPickersSrc).not.toContain("native: postNative");
  });

  test("executes exhaustive pure-function Provider x State x Transition matrix in milliseconds", () => {
    const startedAt = performance.now();
    const failures: string[] = [];
    let cases = 0;
    const assert = (ok: boolean, label: string) => {
      if (!ok) failures.push(label);
    };

    assert(PROVIDERS.length >= 24, `expected >= 24 dynamically discovered providers, got ${PROVIDERS.length}`);

    // -------------------------------------------------------------------------
    // 1. Not installed -> install -> post-install harness.health (all providers)
    // -------------------------------------------------------------------------
    for (const id of setupHarnesses) {
      assert(Boolean(INSTALL_COMMANDS[id]), `INSTALL_COMMANDS missing setupHarness "${id}"`);
      cases++;
    }

    for (const provider of SIGN_IN_PROVIDERS) {
      const fallbackLogin = terminalLoginFor([], FULL_CATALOG, provider.id);
      assert(Boolean(fallbackLogin), `provider "${provider.id}" must resolve a login command`);

      // 1a. Post-install health: ready
      const readyHealth: HarnessHealth = { id: provider.id, verdict: "ready", auth: "signedIn", version: "1.0.0" };
      const readyStep = resolvePostHealthSetupStep({
        id: provider.id,
        checked: readyHealth,
        hadInstall: true,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(readyStep.kind === "ready", `${provider.id} ready health -> expected ready, got ${readyStep.kind}`);
      cases++;

      // 1b. Post-install health: installed-signed-out WITH explicit login command
      const signedOutWithLogin: HarnessHealth = {
        id: provider.id,
        verdict: "installed-signed-out",
        auth: "signedOut",
        login: `${provider.id} custom-login`,
      };
      const explicitStep = resolvePostHealthSetupStep({
        id: provider.id,
        checked: signedOutWithLogin,
        hadInstall: true,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(
        explicitStep.kind === "signIn" && explicitStep.login === `${provider.id} custom-login`,
        `${provider.id} signedOut with login -> expected explicit login`,
      );
      cases++;

      // 1c. Post-install health: installed-signed-out WITHOUT login field (must use catalog/ACP fallback, never fail!)
      const signedOutNoLogin: HarnessHealth = {
        id: provider.id,
        verdict: "installed-signed-out",
        auth: "signedOut",
      };
      const fallbackStep = resolvePostHealthSetupStep({
        id: provider.id,
        checked: signedOutNoLogin,
        hadInstall: true,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(
        fallbackStep.kind === "signIn" && fallbackStep.login === fallbackLogin,
        `${provider.id} signedOut without login -> expected fallback "${fallbackLogin}"`,
      );
      cases++;

      // 1d. Post-install health: expired credential -> signIn
      const expiredStep = resolvePostHealthSetupStep({
        id: provider.id,
        checked: { id: provider.id, verdict: "ready", auth: "expired" },
        hadInstall: true,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(
        expiredStep.kind === "signIn" && expiredStep.login === fallbackLogin,
        `${provider.id} expired health -> expected signIn`,
      );
      cases++;

      // 1e. Post-install health: binary still missing -> stillCannotRun
      const missingStep = resolvePostHealthSetupStep({
        id: provider.id,
        checked: { id: provider.id, verdict: "missing" },
        hadInstall: true,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(
        missingStep.kind === "failed" && missingStep.reasonKey === "harnesses.stillCannotRun",
        `${provider.id} missing after install -> expected stillCannotRun`,
      );
      cases++;

      // 1f. Post-install health: empty answer with no verdict/path/version -> stillCannotRun
      const emptyStep = resolvePostHealthSetupStep({
        id: provider.id,
        checked: undefined,
        hadInstall: true,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(
        emptyStep.kind === "failed" && emptyStep.reasonKey === "harnesses.stillCannotRun",
        `${provider.id} empty after install -> expected stillCannotRun`,
      );
      cases++;

      // 1g. Not-listed settle transitions
      const waitStep = resolveNotListedSetupStep({
        id: provider.id,
        checked: readyHealth,
        looks: 1,
        maxLooks: 9,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      const exhaustedStep = resolveNotListedSetupStep({
        id: provider.id,
        checked: readyHealth,
        looks: 9,
        maxLooks: 9,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      const lateSignOutStep = resolveNotListedSetupStep({
        id: provider.id,
        checked: signedOutNoLogin,
        looks: 1,
        maxLooks: 9,
        ...(fallbackLogin ? { fallbackLogin } : {}),
      });
      assert(waitStep.kind === "wait", `${provider.id} notListed ready < max -> wait`);
      assert(
        exhaustedStep.kind === "failed" && exhaustedStep.reasonKey === "harnesses.stillCannotRun",
        `${provider.id} notListed ready >= max -> stillCannotRun`,
      );
      assert(
        lateSignOutStep.kind === "signIn" && lateSignOutStep.login === fallbackLogin,
        `${provider.id} notListed signedOut -> signIn`,
      );
      cases += 3;
    }

    // Harnesses page row state mapping for every bundled provider
    const bundledPickerCatalog = {
      provisional: false,
      harnesses: BUNDLED_MODEL_CATALOG.harnesses.map((h) => ({
        id: h.id,
        name: h.name,
        family: h.families[0] ?? h.id,
        brand: h.brand,
        acpmuxHarness: h.id,
        installed: true,
        pickable: true,
        models: [],
      })),
    };
    const healthMissing = Object.fromEntries(
      BUNDLED_MODEL_CATALOG.harnesses.map((h) => [h.id, { id: h.id, verdict: "missing" as const }]),
    );
    const healthSignedOut = Object.fromEntries(
      BUNDLED_MODEL_CATALOG.harnesses.map((h) => [
        h.id,
        { id: h.id, verdict: "installed-signed-out" as const, auth: "signedOut" as const },
      ]),
    );
    const healthReady = Object.fromEntries(
      BUNDLED_MODEL_CATALOG.harnesses.map((h) => [
        h.id,
        { id: h.id, verdict: "ready" as const, auth: "signedIn" as const },
      ]),
    );
    for (const row of harnessRows(bundledPickerCatalog, [], healthMissing)) {
      assert(row.status === "notInstalled", `harnessRows missing ${row.harness} -> notInstalled`);
      cases++;
    }
    for (const row of harnessRows(bundledPickerCatalog, [], healthSignedOut)) {
      assert(row.status === "signIn", `harnessRows signedOut ${row.harness} -> signIn`);
      cases++;
    }
    for (const row of harnessRows(bundledPickerCatalog, [], healthReady)) {
      assert(row.status === "ready", `harnessRows ready ${row.harness} -> ready`);
      cases++;
    }

    // -------------------------------------------------------------------------
    // 2. Installed + signed out + 0 models (all providers x sign-out signals)
    // -------------------------------------------------------------------------
    const signOutAuthStates: readonly ("signedOut" | "expired" | "unknown")[] = ["signedOut", "expired", "unknown"];
    for (const provider of SIGN_IN_PROVIDERS) {
      for (const authState of signOutAuthStates) {
        const entry = makeChoice(provider, {
          models: [{ id: "default", name: "Default" }],
          ...(authState === "unknown" ? { checking: true as const } : {}),
        });
        const ctx: PickerEntryAuthContext = {
          harnessAuth: { [provider.id]: authState },
          catalog: FULL_CATALOG,
        };
        const login = resolveEntryLogin(entry, ctx, listsNoModels);
        assert(Boolean(login), `${provider.id} (${authState}) with 0 models must offer login`);

        const status = harnessStatus({
          ...(entry.checking ? { checking: true } : {}),
          missing: false,
          signInNote: "Signed out",
          unavailable: false,
          launchSetup: false,
        });
        assert(status === "signIn", `${provider.id} (${authState}) harnessStatus must be signIn`);

        const qf = makeQuickFamily(provider, FULL_CATALOG, {
          note: "Signed out",
          logIn: () => {},
        });
        assert(!isAlternateLaunchTab(qf, "claude", false), `${provider.id} rail tab must keep picker open`);

        const tabAuth = resolveQuickTabAuth({
          owner: qf,
          shown: qf,
          ownerHealthAuth: authState,
          shownHealthAuth: authState,
          ownerTargetAuth: undefined,
          shownTargetAuth: undefined,
          ownerHasActiveRoute: false,
          shownHasActiveRoute: false,
          planAccount: undefined,
          rawActiveAccount: undefined,
          signIn: undefined,
          hasOtherRoutes: false,
          authAppliesToOwner: false,
          sessionAuth: undefined,
        });
        assert(tabAuth.notConnected, `${provider.id} (${authState}) must not show false CLI login`);
        assert(tabAuth.shownAwaitsSignIn, `${provider.id} (${authState}) must prompt to sign in`);
        assert(Boolean(tabAuth.shownLogInCommand), `${provider.id} (${authState}) must preserve login command`);

        const unprovenQf = makeQuickFamily(provider, FULL_CATALOG);
        const unprovenAuth = resolveQuickTabAuth({
          owner: unprovenQf,
          shown: unprovenQf,
          ownerHealthAuth: authState,
          shownHealthAuth: authState,
          ownerTargetAuth: undefined,
          shownTargetAuth: undefined,
          ownerHasActiveRoute: false,
          shownHasActiveRoute: false,
          planAccount: undefined,
          rawActiveAccount: undefined,
          signIn: undefined,
          hasOtherRoutes: false,
          authAppliesToOwner: false,
          sessionAuth: undefined,
        });
        assert(unprovenAuth.notConnected, `${provider.id} (${authState}) unproven must be notConnected`);
        if (authState === "signedOut" || authState === "expired") {
          assert(unprovenAuth.shownNeedsLogIn, `${provider.id} (${authState}) unproven needs Log In`);
          assert(unprovenAuth.shownAwaitsSignIn, `${provider.id} (${authState}) unproven awaits sign-in`);
          assert(Boolean(unprovenAuth.shownLogInCommand), `${provider.id} (${authState}) unproven login cmd`);
        }
        cases += 2;
      }

      const signedInEntry = makeChoice(provider, { models: [], checking: true });
      const signedInCtx: PickerEntryAuthContext = {
        harnessAuth: { [provider.id]: "signedIn" },
        catalog: FULL_CATALOG,
      };
      assert(hasSignedInEvidence(signedInEntry, signedInCtx), `${provider.id} signedIn evidence must be true`);
      if (provider.id !== "github-copilot") {
        assert(
          resolveEntryLogin(signedInEntry, signedInCtx, listsNoModels) === undefined,
          `${provider.id} signedIn must not ask to log in`,
        );
      }
      cases++;
    }

    // Special providers: Chief picks its own model; gateways use Connect.
    const chiefChoice = makeChoice(
      { id: "chief", name: "Chief", family: "chief", hasInstallCommand: false },
      { models: [] },
    );
    assert(
      resolveEntryLogin(chiefChoice, { harnessAuth: { chief: "unknown" }, catalog: FULL_CATALOG }, listsNoModels) ===
        undefined,
      "chief must never ask to sign in for 0 models",
    );
    assert(
      isConnectProviderEntry(
        makeChoice(
          { id: "vercel-ai-gateway", name: "Vercel AI Gateway", family: "vercel-ai-gateway", hasInstallCommand: false },
          { notInstalled: true },
        ),
        {},
      ),
      "vercel-ai-gateway notInstalled -> connectProvider",
    );
    assert(
      isConnectProviderEntry(
        makeChoice(
          { id: "openrouter", name: "OpenRouter", family: "openrouter", hasInstallCommand: true },
          { notInstalled: false },
        ),
        { harnessAuth: { openrouter: "signedOut" } },
      ),
      "openrouter signedOut -> connectProvider",
    );
    cases += 3;

    // -------------------------------------------------------------------------
    // 3. Sign-in / OAuth in progress -> sign-in completes -> models arrive async
    // -------------------------------------------------------------------------
    const claudeApprove = parseSignInStart({
      account: "work",
      loginId: "login-1",
      url: "https://claude.ai/oauth/authorize",
      autoUrl: "https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A4321%2Fcallback",
      callbackPort: 4321,
      needsCode: true,
      expiresAtMs: Date.now() + 60_000,
      added: true,
    });
    assert(claudeApprove?.way.kind === "approve", "claude approve signInStart");
    const codexDevice = parseSignInStart({
      account: "chatgpt",
      loginId: "login-2",
      url: "https://auth.openai.com/codex/device",
      userCode: "ABCD-1234",
      needsCode: false,
      expiresAtMs: Date.now() + 60_000,
      added: true,
    });
    assert(codexDevice?.way.kind === "code" && codexDevice.way.code === "ABCD-1234", "codex device signInStart");
    const finished = parseSignInFinish({ signedIn: true, account: "work" });
    assert(finished?.signedIn === true && finished.account === "work", "parseSignInFinish");

    let flow = { openBrand: "claude" as string | undefined, saved: false, ran: false };
    flow = connectFlowStep(flow, { phase: "signing_in", error: null, needed: true, brands: ["claude"] });
    assert(flow.ran && !flow.saved && flow.openBrand === "claude", "connectFlow signing_in");
    flow = connectFlowStep(flow, { phase: null, error: null, needed: true, brands: ["claude"] });
    assert(flow.ran && flow.saved && flow.openBrand === "claude", "connectFlow saved");
    flow = connectFlowStep(flow, { phase: null, error: null, needed: false, brands: ["claude"] });
    assert(!flow.ran && !flow.saved && flow.openBrand === undefined, "connectFlow reset");
    cases += 6;

    for (const provider of SIGN_IN_PROVIDERS) {
      const beforeModelsRow = {
        id: provider.id,
        name: provider.name,
        family: provider.family,
        models: [{ id: "default", name: "Default" }],
        pickable: true,
      };
      assert(awaitsProbe(beforeModelsRow), `${provider.id} before models arrive -> awaitsProbe true`);

      const afterModelsRow = {
        ...beforeModelsRow,
        models: [{ id: `${provider.id}/latest`, name: `${provider.name} Latest` }],
      };
      assert(!awaitsProbe(afterModelsRow), `${provider.id} after models arrive -> awaitsProbe false`);

      const loadedChoice = makeChoice(provider, { models: afterModelsRow.models });
      assert(!listsNoModels(loadedChoice), `${provider.id} loaded -> listsNoModels false`);
      assert(
        resolveEntryLogin(
          loadedChoice,
          { harnessAuth: { [provider.id]: "signedIn" }, catalog: FULL_CATALOG },
          listsNoModels,
        ) === undefined,
        `${provider.id} loaded signedIn -> no login prompt`,
      );

      const loadedQf = makeQuickFamily(provider, FULL_CATALOG, {
        models: [{ id: `${provider.id}/latest`, name: `${provider.name} Latest`, family: provider.id }],
      });
      const loadedTabAuth = resolveQuickTabAuth({
        owner: loadedQf,
        shown: loadedQf,
        ownerHealthAuth: "signedIn",
        shownHealthAuth: "signedIn",
        ownerTargetAuth: "ready",
        shownTargetAuth: { state: "ready", source: "authCheck", evidenceAt: 1, harness: provider.id },
        ownerHasActiveRoute: false,
        shownHasActiveRoute: false,
        planAccount: undefined,
        rawActiveAccount: undefined,
        signIn: undefined,
        hasOtherRoutes: false,
        authAppliesToOwner: false,
        sessionAuth: undefined,
      });
      assert(!loadedTabAuth.notConnected, `${provider.id} loaded -> connected`);
      assert(!loadedTabAuth.shownAwaitsSignIn, `${provider.id} loaded -> not awaiting sign-in`);
      cases += 2;
    }

    assert(
      !awaitsProbe({ id: "chief", name: "Chief", family: "chief", models: [], pickable: true }),
      "chief never awaitsProbe",
    );
    cases++;

    // -------------------------------------------------------------------------
    // 4. Daemon / bridge / network unreachable ("Couldn't connect")
    // -------------------------------------------------------------------------
    for (const failure of UNREACHABLE_ERRORS) {
      assert(classifyPickerUnavailable(failure.message) === "unreachable", `${failure.label} -> unreachable`);
      assert(!isSignInRefusalText(failure.message), `${failure.label} -> not signInRefusal`);
      assert(isTransportConnectError(failure.error), `${failure.label} -> isTransportConnectError`);
      cases++;
    }
    assert(!isTransportConnectError({ code: -32601, message: "Method not found" }), "-32601 not transport error");
    assert(
      !isTransportConnectError({ code: "transport.method_refused", message: "Refused" }),
      "method_refused not transport error",
    );
    assert(hostIsReconnecting({ code: "native.not_connected" }), "native.not_connected reconnecting");
    assert(hostIsReconnecting({ code: "native.timed_out" }), "native.timed_out reconnecting");
    assert(hostSelfRetrying({ code: "native.not_connected" }, false), "native.not_connected self-retrying");
    cases += 5;

    for (const provider of SIGN_IN_PROVIDERS) {
      for (const failure of UNREACHABLE_ERRORS) {
        const entry = makeChoice(provider, { unavailable: failure.message });
        assert(
          resolveEntryLogin(entry, { catalog: FULL_CATALOG }, listsNoModels) === undefined,
          `${provider.id} must not misclassify ${failure.label} as signed-out`,
        );
        assert(
          harnessStatus({ missing: false, unavailable: true, launchSetup: false }) === "unavailable",
          `${provider.id} unreachable -> unavailable status`,
        );
        for (const hadInstall of [false, true]) {
          const step = resolvePostHealthSetupStep({
            id: provider.id,
            checked: undefined,
            healthError: failure.error,
            hadInstall,
          });
          assert(
            step.kind === "failed" && step.reasonKey === "error.connectFailed",
            `${provider.id} (${failure.label}, hadInstall=${hadInstall}) -> error.connectFailed`,
          );
        }
        cases += 2;
      }
    }

    // -------------------------------------------------------------------------
    // 5. Billing / 402 vs Expired / 401 vs CLI-missing classification
    // -------------------------------------------------------------------------
    for (const provider of SIGN_IN_PROVIDERS) {
      for (const billingMsg of BILLING_ERRORS) {
        assert(classifyPickerUnavailable(billingMsg) === "billing", `billing classify "${billingMsg}"`);
        assert(
          resolveEntryLogin(
            makeChoice(provider, { unavailable: billingMsg }),
            { catalog: FULL_CATALOG },
            listsNoModels,
          ) === undefined,
          `${provider.id} billing error must never ask to sign in`,
        );
        cases++;
      }
      for (const cliMsg of CLI_MISSING_ERRORS) {
        assert(classifyPickerUnavailable(cliMsg) === "cliMissing", `cliMissing classify "${cliMsg}"`);
        assert(
          resolveEntryLogin(makeChoice(provider, { unavailable: cliMsg }), { catalog: FULL_CATALOG }, listsNoModels) ===
            undefined,
          `${provider.id} cliMissing error must never ask to sign in`,
        );
        cases++;
      }
      for (const authCase of AUTH_SIGN_IN_ERRORS) {
        assert(
          classifyPickerUnavailable(authCase.message) === authCase.expected,
          `auth classify "${authCase.message}" -> ${authCase.expected}`,
        );
        assert(
          Boolean(
            resolveEntryLogin(
              makeChoice(provider, { unavailable: authCase.message }),
              { catalog: FULL_CATALOG },
              listsNoModels,
            ),
          ),
          `${provider.id} auth error "${authCase.message}" must offer login`,
        );
        cases++;
      }
    }

    assert(signInFailure({ reason: "cli_missing" }) === "not_installed", "signInFailure cli_missing");
    assert(signInFailure({ reason: "expired" }) === "expired", "signInFailure expired");
    assert(signInFailure({ reason: "access_denied" }) === "cancelled", "signInFailure access_denied");
    assert(signInFailure({ reason: "shared_machine" }) === "shared_machine", "signInFailure shared_machine");
    assert(signInFailure({ reason: "already_signed_in" }) === "already_added", "signInFailure already_signed_in");
    assert(signInFailure({ code: "ECONNREFUSED" }) === "other", "signInFailure ECONNREFUSED");
    cases += 6;

    // -------------------------------------------------------------------------
    // 6. Rapid provider switching & stale out-of-order async responses
    // -------------------------------------------------------------------------
    assert(isAlternateLaunchTab({ id: "claude-work", accountFamily: "claude" }, "claude", false), "claude-work launch");
    assert(isAlternateLaunchTab({ id: "codex-acp", accountFamily: "codex" }, "claude", false), "codex-acp launch");
    for (const hyphenated of ["factory-droid", "qwen-code", "muse-code", "github-copilot", "github-copilot-cli"]) {
      assert(
        !isAlternateLaunchTab({ id: hyphenated, accountFamily: hyphenated }, "claude", false),
        `${hyphenated} tab`,
      );
      cases++;
    }
    cases += 2;

    let authMap: Record<string, SessionAuth> = {};
    for (let i = 0; i < SIGN_IN_PROVIDERS.length; i++) {
      const current = SIGN_IN_PROVIDERS[i]!;
      const other = SIGN_IN_PROVIDERS[(i + 1) % SIGN_IN_PROVIDERS.length]!;
      const own = mergeScopedTargetAuth(authMap, current.id, {
        state: "ready",
        source: "authCheck",
        evidenceAt: 100 + i,
        harness: current.id,
      });
      assert(own.accepted && own.changed, `${current.id} own targetAuth accepted`);
      authMap = own.next;

      const stale = mergeScopedTargetAuth(authMap, current.id, {
        state: "signedOut",
        source: "authCheck",
        evidenceAt: 50,
        harness: other.id,
        login: { kind: "terminal", command: `${other.id} login` },
      });
      assert(!stale.accepted && !stale.changed, `stale ${other.id} reply on ${current.id} rejected`);
      assert(stale.next[current.id]?.state === "ready", `${current.id} state preserved`);
      cases += 2;
    }

    const elapsedMs = performance.now() - startedAt;
    console.info(`[model-picker-regression-matrix] ${cases} cases passed in ${elapsedMs.toFixed(2)} ms`);
    expect(failures).toEqual([]);
    expect(cases).toBeGreaterThanOrEqual(1500);
    expect(elapsedMs).toBeLessThan(100);
  });

  test("concurrent harnessSetup runs isolate stale responses across rapid provider switches (zero waits)", async () => {
    resetHarnessSetupForTests();
    try {
      let resolveA!: (value: unknown) => void;
      let resolveB!: (value: unknown) => void;
      const nativeCalls: { method: string; id: string }[] = [];

      const native = (method: string, params?: Record<string, unknown>) => {
        const id = String(params?.id ?? "");
        nativeCalls.push({ method, id });
        return new Promise((resolve) => {
          if (id === "muse-code") resolveA = resolve;
          else resolveB = resolve;
        });
      };

      const flushMicrotasks = async () => {
        for (let i = 0; i < 8; i++) await Promise.resolve();
      };
      const openedLogins: string[] = [];
      const pendingLogin = (cmd: string) => {
        openedLogins.push(cmd);
        return new Promise<boolean>(() => {});
      };

      startHarnessSetup(
        { harness: "muse-code", name: "Muse Code", model: "muse-1" },
        { native, logIn: pendingLogin, fallbackLogin: "muse login" },
      );
      startHarnessSetup(
        { harness: "qwen-code", name: "Qwen Code", model: "qwen-1" },
        { native, logIn: pendingLogin, fallbackLogin: "cmux harness login qwen-code" },
      );

      let rejectA2!: () => void;
      const nativeA2 = (method: string, params?: Record<string, unknown>) => {
        nativeCalls.push({ method, id: `${String(params?.id ?? "")}#2` });
        return new Promise((_resolve, reject) => {
          rejectA2 = () => reject({ code: "ECONNREFUSED", message: "connect ECONNREFUSED 127.0.0.1:4190" });
        });
      };
      startHarnessSetup(
        { harness: "muse-code", name: "Muse Code", model: "muse-2" },
        { native: nativeA2, logIn: pendingLogin, fallbackLogin: "muse login" },
      );

      resolveB({ health: { id: "qwen-code", verdict: "installed-signed-out", auth: "signedOut" } });
      await flushMicrotasks();
      expect(getHarnessSetup("qwen-code")?.phase.kind).toBe("signingIn");
      expect(openedLogins).toEqual(["cmux harness login qwen-code"]);

      resolveA({ health: { id: "muse-code", verdict: "ready", auth: "signedIn" } });
      await flushMicrotasks();
      expect(getHarnessSetup("muse-code")?.phase.kind).toBe("checking");

      rejectA2();
      await flushMicrotasks();
      expect(getHarnessSetup("muse-code")?.phase).toEqual({ kind: "failed", reasonKey: "error.connectFailed" });
      expect(getHarnessSetup("qwen-code")?.phase.kind).toBe("signingIn");
    } finally {
      resetHarnessSetupForTests();
    }
  });

  test("executes exhaustive pure-function Provider x AccountCount x Lifecycle multi-account matrix in milliseconds", () => {
    const startedAt = performance.now();
    let cases = 0;
    const failures: string[] = [];
    const assert = (cond: boolean, detail: string) => {
      cases += 1;
      if (!cond && failures.length < 25) failures.push(detail);
    };

    // Sanity: Antigravity, Claude, and Codex are all first-class multi-account in-place families.
    for (const family of MULTI_ACCOUNT_FAMILIES) {
      assert(supportsMultiAccount(family), `supportsMultiAccount(${family}) must be true`);
      assert(signsInInPlace(family), `signsInInPlace(${family}) must be true`);
    }
    assert(supportsMultiAccount("antigravity"), "antigravity must support multi-account");
    assert(signsInInPlace("antigravity"), "antigravity must support in-place multi-account sign-in");

    const ACCOUNT_COUNTS = [0, 1, 2, 3, 4] as const;

    for (const provider of SIGN_IN_PROVIDERS) {
      const fam = provider.family;
      const brand = shortAccountBrandFor(fam, provider.name);

      // 1. resolveAddAccountFamily must never drop an installed provider even if accountFamily is omitted.
      assert(
        resolveAddAccountFamily({
          showAccountsForOwner: true,
          listFamily: undefined,
          ownerAccountFamily: fam,
          ownerId: provider.id,
        }) === fam,
        `${provider.id}: explicit accountFamily resolves`,
      );
      assert(
        resolveAddAccountFamily({
          showAccountsForOwner: false,
          listFamily: undefined,
          ownerAccountFamily: undefined,
          ownerId: provider.id,
        }) === provider.id,
        `${provider.id}: missing accountFamily falls back to owner.id`,
      );

      // 2. resolveAddAccountWays: multi-account families always offer "new" (isolated account home) + "key".
      const ways = resolveAddAccountWays({ family: fam, hasLogIn: true });
      assert(ways.includes("key"), `${provider.id}: API key way always available`);
      if (supportsMultiAccount(fam)) {
        assert(
          ways[0] === "new",
          `${provider.id}: multi-account family leads with isolated "new" way (got ${ways.join(",")})`,
        );
        assert(ways.includes("cli"), `${provider.id}: multi-account family offers CLI login way`);
      } else {
        assert(ways[0] === "login", `${provider.id}: one-login CLI leads with "login" way`);
      }

      // 3. Matrix over account counts {0, 1, 2, 3, 4}
      for (const count of ACCOUNT_COUNTS) {
        const builtinEmail = count >= 1 ? `acct1@${fam}.example.com` : undefined;
        const routes: ChatAccount[] = [];
        for (let i = 2; i <= count; i++) {
          routes.push({
            id: `${fam}-${i}`,
            name: `${brand} ${i}`,
            kind: "direct-subscription",
            email: `acct${i}@${fam}.example.com`,
            signedIn: true,
            enabled: true,
          });
        }
        // Family-mode reply (listFamily: no reply.family, active comes from bindings.families[fam])
        const rawFamilyReply = {
          builtins:
            count >= 1
              ? { [fam]: { email: builtinEmail, signedIn: true, enabled: true } }
              : { [fam]: { signedIn: false, enabled: true } },
          routes: routes.map((r) => ({ ...r, families: [fam], serves: true })),
          bindings:
            count >= 2
              ? { families: { [fam]: `${fam}-2` }, chats: {}, workspaces: {} }
              : { families: {}, chats: {}, workspaces: {} },
        };
        const parsed = readChatAccounts(rawFamilyReply, fam);
        // Session-mode reply (list(sessionId): reply.family + reply.active.routeId)
        const parsedSession = readChatAccounts(
          {
            family: fam,
            builtins: rawFamilyReply.builtins,
            routes: rawFamilyReply.routes,
            active: count >= 2 ? { routeId: `${fam}-2`, scope: "chat" } : null,
          },
          fam,
        );
        assert(
          parsedSession.active === parsed.active,
          `${provider.id} count=${count}: session-mode active (${parsedSession.active}) matches family-mode (${parsed.active})`,
        );

        // 3a. Render account list + active check badge
        const groups = mergePickerAccounts({
          list: parsed,
          scope: fam,
          accountEmails: {},
          builtinEmail,
          builtinSignedIn: count >= 1,
          includeBuiltin: count >= 1,
        });
        assert(
          groups.length === count,
          `${provider.id} count=${count}: expected ${count} merged rows, got ${groups.length}`,
        );
        const activeGroups = groups.filter((g) => g.anyActive);
        if (count === 0) {
          assert(activeGroups.length === 0, `${provider.id} count=0: zero active rows`);
        } else {
          assert(activeGroups.length === 1, `${provider.id} count=${count}: exactly 1 active row`);
          const expectedActiveEmail = count >= 2 ? `acct2@${fam}.example.com` : `acct1@${fam}.example.com`;
          assert(
            activeGroups[0]!.email === expectedActiveEmail,
            `${provider.id} count=${count}: active row email=${activeGroups[0]!.email} expected ${expectedActiveEmail}`,
          );
        }

        // 3b. Add account CTA visible & clickable for every count {0, 1, 2, 3, 4}
        const actions = resolveAccountsPanelActions({
          hasAddAccount: true,
          addFamily: fam,
          notConnected: count === 0,
          signedOut: count === 0,
          hasAccountLogIn: true,
          canSignIn: false,
          hasAuthLogin: false,
          hasOwnerAuthNote: false,
          accountsLoading: false,
          othersCount: Math.max(0, count - 1),
          harnessRowsCount: 0,
          shortAccountBrand: brand,
          harnessName: provider.name,
          addAccountLabel: "Add account",
          useApiKeyLabel: "Use an API key",
          addAccountToLabel: `Add account to ${provider.name}`,
        });
        assert(actions.canAdd, `${provider.id} count=${count}: canAdd must be true`);
        if (count === 0) {
          assert(
            actions.emptyAccountsSwap || actions.showAddRow,
            `${provider.id} count=0: empty state or footer must offer Add account CTA`,
          );
        } else {
          assert(actions.showAddRow, `${provider.id} count=${count}: showAddRow must be true`);
          assert(!actions.emptyAccountsSwap, `${provider.id} count=${count}: non-empty must not swap to empty state`);
          assert(
            actions.addRowLabel.includes(brand) || actions.addRowLabel === "Add account",
            `${provider.id} count=${count}: addRowLabel mentions brand or Add account (got ${actions.addRowLabel})`,
          );
        }

        // 3c. Adding next account allocates a non-colliding ID without clobbering existing accounts.
        const existingIds = parsed.ids ?? [];
        const nextId = accountIdFor("", `${brand} ${Math.max(2, count + 1)}`, existingIds);
        assert(!existingIds.includes(nextId), `${provider.id} count=${count}: nextId ${nextId} must not collide`);

        // 3d. Switching active account across every listed account moves the single active badge cleanly.
        if (count >= 2) {
          for (const targetRoute of [undefined, ...routes.map((r) => r.id)]) {
            const switched = mergePickerAccounts({
              list: { ...parsed, ...(targetRoute ? { active: targetRoute } : { active: undefined }) },
              scope: fam,
              accountEmails: {},
              builtinEmail,
              builtinSignedIn: true,
              includeBuiltin: true,
            });
            const activeAfter = switched.filter((g) => g.anyActive);
            assert(activeAfter.length === 1, `${provider.id} switch->${targetRoute ?? "builtin"}: exactly 1 active`);
            const wantRouteId = targetRoute ?? null;
            assert(
              activeAfter[0]!.primary.routeId === wantRouteId,
              `${provider.id} switch->${targetRoute ?? "builtin"}: active routeId mismatch`,
            );
          }
        }

        // 3e. Removing non-active account keeps active account intact; removing active falls back cleanly.
        if (count >= 3) {
          const withoutNonActive = routes.filter((r) => r.id !== `${fam}-3`);
          const afterRemoveNonActive = mergePickerAccounts({
            list: { ...parsed, accounts: withoutNonActive, active: `${fam}-2` },
            scope: fam,
            accountEmails: {},
            builtinEmail,
            builtinSignedIn: true,
            includeBuiltin: true,
          });
          assert(afterRemoveNonActive.length === count - 1, `${provider.id}: removing non-active leaves ${count - 1}`);
          assert(
            afterRemoveNonActive.find((g) => g.anyActive)?.primary.routeId === `${fam}-2`,
            `${provider.id}: active stays ${fam}-2 after removing non-active`,
          );

          const withoutActive = routes.filter((r) => r.id !== `${fam}-2`);
          const afterRemoveActive = mergePickerAccounts({
            list: { ...parsed, accounts: withoutActive, active: undefined },
            scope: fam,
            accountEmails: {},
            builtinEmail,
            builtinSignedIn: true,
            includeBuiltin: true,
          });
          assert(afterRemoveActive.length === count - 1, `${provider.id}: removing active leaves ${count - 1}`);
          assert(
            afterRemoveActive.find((g) => g.anyActive)?.primary.routeId === null,
            `${provider.id}: removing active falls back to builtin`,
          );
        }
      }

      // 4. Duplicate email handling: builtin + subscription route with same email collapse to 1 row;
      //    API key with same email stays separate; distinct emails NEVER collapse.
      const dupList = readChatAccounts(
        {
          family: fam,
          builtins: { [fam]: { email: `same@${fam}.example.com`, signedIn: true, enabled: true } },
          routes: [
            {
              id: `${fam}-sub`,
              name: `${brand} Sub`,
              kind: "direct-subscription",
              families: [fam],
              serves: true,
              email: `SAME@${fam}.example.com`,
              signedIn: true,
              enabled: true,
            },
            {
              id: `${fam}-key`,
              name: `${brand} Key`,
              kind: "direct-api-key",
              families: [fam],
              serves: true,
              email: `same@${fam}.example.com`,
              signedIn: true,
              enabled: true,
            },
            {
              id: `${fam}-other`,
              name: `${brand} Other`,
              kind: "direct-subscription",
              families: [fam],
              serves: true,
              email: `other@${fam}.example.com`,
              signedIn: true,
              enabled: true,
            },
          ],
          bindings: { families: {}, chats: {}, workspaces: {} },
        },
        fam,
      );
      const dupGroups = mergePickerAccounts({
        list: dupList,
        scope: fam,
        accountEmails: {},
        builtinEmail: `same@${fam}.example.com`,
        builtinSignedIn: true,
        includeBuiltin: true,
      });
      assert(
        dupGroups.length === 3,
        `${provider.id}: dup email collapses sub+builtin (1) + api-key (1) + distinct email (1) = 3, got ${dupGroups.length}`,
      );

      // 5. Crossed-streams regression: live email A + stale session signIn email B (or stale custom email B)
      //    must NEVER display two different emails in one row or repeat the same email as subtitle.
      const emailA = `alpha@${fam}.example.com`;
      const emailB = `beta@${fam}.example.com`;
      const googleSignIn = signInName(`${emailB} (Google account)`);
      assert(googleSignIn === emailB && isEmailLike(googleSignIn), `${provider.id}: signInName extracts Google email`);

      const crossed = resolveBuiltinAccountDisplay({
        custom: undefined,
        email: emailA,
        signIn: googleSignIn,
        fallbackName: provider.name,
      });
      assert(crossed.name === emailA, `${provider.id}: crossed-streams title is live email A`);
      assert(
        crossed.detail === undefined,
        `${provider.id}: crossed-streams detail must be undefined, never ${crossed.detail}`,
      );

      const staleCustomEmail = resolveBuiltinAccountDisplay({
        custom: emailB,
        email: emailA,
        signIn: googleSignIn,
        fallbackName: provider.name,
      });
      assert(
        staleCustomEmail.name === emailA && staleCustomEmail.detail === undefined,
        `${provider.id}: stale email custom label never crosses streams`,
      );

      const friendlyCustom = resolveBuiltinAccountDisplay({
        custom: "Work Account",
        email: emailA,
        signIn: googleSignIn,
        fallbackName: provider.name,
      });
      assert(
        friendlyCustom.name === "Work Account" && friendlyCustom.detail === emailA,
        `${provider.id}: friendly custom label shows live email A as detail`,
      );

      const routeCrossed = resolveRouteAccountDisplay({
        custom: emailB,
        routeId: `${fam}-2`,
        routeName: `${brand} 2`,
        email: emailA,
        kind: "direct-subscription",
        kindLabel: "Subscription",
      });
      assert(
        routeCrossed.name !== emailB &&
          routeCrossed.detail !== emailB &&
          !(isEmailLike(routeCrossed.name) && isEmailLike(routeCrossed.detail)),
        `${provider.id}: route row never crosses two emails (got name=${routeCrossed.name}, detail=${routeCrossed.detail})`,
      );

      // 6. Expired / re-auth state: ownerAuthNote still exposes Add account row when canAdd is true.
      const expiredActions = resolveAccountsPanelActions({
        hasAddAccount: true,
        addFamily: fam,
        notConnected: true,
        signedOut: true,
        hasAccountLogIn: true,
        canSignIn: false,
        hasAuthLogin: true,
        hasOwnerAuthNote: true,
        accountsLoading: false,
        othersCount: 0,
        harnessRowsCount: 0,
        shortAccountBrand: brand,
        harnessName: provider.name,
        addAccountLabel: "Add account",
        useApiKeyLabel: "Use an API key",
        addAccountToLabel: `Add account to ${provider.name}`,
      });
      assert(
        expiredActions.showAddRow && !expiredActions.emptyAccountsSwap,
        `${provider.id}: expired state keeps auth banner + Add account row`,
      );

      // 7. Offline / couldn't-connect state: unread reply marks unread: true and does not hide Add account.
      const unreadList = readChatAccounts({ error: "ECONNREFUSED" }, fam);
      assert(
        unreadList.unread === true && unreadList.accounts.length === 0,
        `${provider.id}: offline reply marked unread`,
      );
      const loadingActions = resolveAccountsPanelActions({
        hasAddAccount: true,
        addFamily: fam,
        notConnected: false,
        signedOut: false,
        hasAccountLogIn: true,
        canSignIn: false,
        hasAuthLogin: false,
        hasOwnerAuthNote: false,
        accountsLoading: true,
        othersCount: 0,
        harnessRowsCount: 0,
        shortAccountBrand: brand,
        harnessName: provider.name,
        addAccountLabel: "Add account",
        useApiKeyLabel: "Use an API key",
        addAccountToLabel: `Add account to ${provider.name}`,
      });
      assert(
        loadingActions.showAddRow && !loadingActions.emptyAccountsSwap,
        `${provider.id}: loading/offline keeps Add account visible`,
      );

      // 8. Signed-out state: all accounts signed out leaves 0 active rows and Add account CTA.
      const signedOutGroups = mergePickerAccounts({
        list: { accounts: [], family: fam, builtins: { [fam]: { signedIn: false, enabled: true } } },
        scope: fam,
        accountEmails: {},
        builtinEmail: undefined,
        builtinSignedIn: false,
        includeBuiltin: false,
      });
      assert(signedOutGroups.length === 0, `${provider.id}: signed-out state renders 0 account rows`);
    }

    const elapsedMs = performance.now() - startedAt;
    console.info(
      `[model-picker-multi-account-matrix] ${cases} cases across ${SIGN_IN_PROVIDERS.length} providers passed in ${elapsedMs.toFixed(2)} ms`,
    );
    expect(failures).toEqual([]);
    expect(cases).toBeGreaterThanOrEqual(2000);
    expect(elapsedMs).toBeLessThan(250);
  });
});
