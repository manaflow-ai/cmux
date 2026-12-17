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
import { loginFor as terminalLoginFor } from "./localAccountSignIn";
import { boundFamilyRoutes } from "./signIn";
import type { HarnessChoice } from "./modelPickerModel";
import {
  addAccountEntry,
  canAddAnotherAccount,
  isEmailLike,
  removeAccountEntry,
  resolveBuiltinAccountDisplay,
  resolveRouteAccountDisplay,
  signOutAccountEntry,
  switchActiveAccount,
  type MultiAccountStoreState,
  type PickerAccountEntry,
} from "./modelPickerAccountsState";
import { mergePickerAccounts } from "./chatAccounts";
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
  for (const id of ["opencode-v2", "factory-droid", "qwen-code", "goose", "cline", "auggie", "junie", "kilocode"]) {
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
});

describe("Model Picker multi-account & crossed-streams matrix", () => {
  const PROVIDERS = [
    { id: "antigravity", family: "antigravity", supportsAddAccount: true },
    { id: "claude", family: "claude", supportsAddAccount: true },
    { id: "codex", family: "codex", supportsAddAccount: true },
    { id: "gemini", family: "gemini", supportsAddAccount: false },
    { id: "cursor", family: "cursor", supportsAddAccount: false },
    { id: "opencode", family: "opencode", supportsAddAccount: false },
    { id: "copilot", family: "copilot", supportsAddAccount: false },
    { id: "github-copilot", family: "github-copilot", supportsAddAccount: false },
    { id: "openrouter", family: "openrouter", supportsAddAccount: false },
  ] as const;

  const ACCOUNT_COUNTS = [0, 1, 2, 3, 4] as const;
  const CONDITION_MODES = ["healthy", "expired", "offline"] as const;

  function makeState(
    provider: (typeof PROVIDERS)[number],
    count: number,
    mode: (typeof CONDITION_MODES)[number],
  ): MultiAccountStoreState {
    const accounts: PickerAccountEntry[] = Array.from({ length: count }, (_, idx) => ({
      id: idx === 0 ? `${provider.id}-login` : `${provider.id}-${idx + 1}`,
      provider: provider.id,
      email: `acct${idx + 1}@${provider.id}.example.com`,
      kind: idx === 0 ? "builtin" : "direct-subscription",
      signedIn: true,
      expired: mode === "expired" && idx === 0,
      offline: mode === "offline" && idx === 0,
    }));
    return {
      provider: provider.id,
      accounts,
      activeId: accounts[0]?.id,
      supportsAddAccount: provider.supportsAddAccount,
    };
  }

  test("covers every provider x account count x condition x lifecycle operation without clobbering or crossing streams", () => {
    let cases = 0;

    for (const provider of PROVIDERS) {
      for (const count of ACCOUNT_COUNTS) {
        for (const mode of CONDITION_MODES) {
          const initial = makeState(provider, count, mode);

          // 1. Add-account CTA visibility matches provider support across every count (0..4)
          expect(canAddAnotherAccount(initial)).toBe(provider.supportsAddAccount);
          cases++;

          // 2. Adding a distinct account never clobbers prior accounts
          const addedEntry: PickerAccountEntry = {
            id: `${provider.id}-added`,
            provider: provider.id,
            email: `fresh-${count}@${provider.id}.example.com`,
            kind: "direct-subscription",
            signedIn: true,
          };
          const afterAdd = addAccountEntry(initial, addedEntry);
          if (provider.supportsAddAccount) {
            expect(afterAdd.added).toBe(true);
            expect(afterAdd.state.accounts).toHaveLength(count + 1);
            for (const prev of initial.accounts) {
              expect(afterAdd.state.accounts.find((a) => a.id === prev.id)?.email).toBe(prev.email);
            }
          } else {
            expect(afterAdd.added).toBe(false);
            expect(afterAdd.reason).toBe("unsupported");
            expect(afterAdd.state.accounts).toHaveLength(count);
          }
          cases++;

          // 3. Duplicate email (case-insensitive) is rejected without mutating existing rows
          if (provider.supportsAddAccount && afterAdd.state.accounts.length > 0) {
            const first = afterAdd.state.accounts[0]!;
            const dup = addAccountEntry(afterAdd.state, {
              ...addedEntry,
              id: `${provider.id}-dup`,
              email: first.email!.toUpperCase(),
            });
            expect(dup.added).toBe(false);
            expect(dup.reason).toBe("duplicate_email");
            expect(dup.state.accounts).toHaveLength(afterAdd.state.accounts.length);
          }
          cases++;

          // 4. Switching active account preserves every account's own identity & credentials
          for (const target of afterAdd.state.accounts) {
            const switched = switchActiveAccount(afterAdd.state, target.id);
            expect(switched.activeId).toBe(target.id);
            expect(switched.accounts.map((a) => a.email)).toEqual(afterAdd.state.accounts.map((a) => a.email));
            cases++;
          }

          // 5. Removing non-active account keeps active account intact
          if (afterAdd.state.accounts.length >= 2) {
            const nonActive = afterAdd.state.accounts.find((a) => a.id !== afterAdd.state.activeId)!;
            const removed = removeAccountEntry(afterAdd.state, nonActive.id);
            expect(removed.activeId).toBe(afterAdd.state.activeId);
            expect(removed.accounts.some((a) => a.id === nonActive.id)).toBe(false);
            cases++;
          }

          // 6. Removing active account falls back cleanly to a remaining signed-in account (or undefined)
          if (afterAdd.state.activeId) {
            const removedActive = removeAccountEntry(afterAdd.state, afterAdd.state.activeId);
            expect(removedActive.accounts).toHaveLength(afterAdd.state.accounts.length - 1);
            if (removedActive.accounts.length > 0) {
              expect(removedActive.accounts.some((a) => a.id === removedActive.activeId)).toBe(true);
            } else {
              expect(removedActive.activeId).toBeUndefined();
            }
            cases++;
          }

          // 7. Signing out an account clears only that account's signedIn state
          if (afterAdd.state.accounts.length > 0) {
            const target = afterAdd.state.accounts[0]!;
            const signedOut = signOutAccountEntry(afterAdd.state, target.id);
            expect(signedOut.accounts.find((a) => a.id === target.id)?.signedIn).toBe(false);
            for (const other of afterAdd.state.accounts.slice(1)) {
              expect(signedOut.accounts.find((a) => a.id === other.id)?.signedIn).toBe(true);
            }
            cases++;
          }

          // 8. Picker account grouping keeps distinct emails as distinct rows (zero silent merge)
          if (count >= 1) {
            const builtinEmail = initial.accounts[0]!.email!;
            const routeAccounts = initial.accounts.slice(1).map((a) => ({
              id: a.id,
              name: `${provider.id} ${a.id}`,
              kind: "direct-subscription",
              email: a.email,
            }));
            const groups = mergePickerAccounts({
              list: {
                family: provider.family,
                active: routeAccounts[0]?.id,
                scope: "chat",
                accounts: routeAccounts,
                builtins: { [provider.family]: { signedIn: true, email: builtinEmail } },
              },
              scope: provider.family,
              accountEmails: {},
              builtinEmail,
              builtinSignedIn: true,
              includeBuiltin: true,
            });
            expect(groups).toHaveLength(count);
            const emails = groups.map((g) => g.email?.toLowerCase());
            expect(new Set(emails).size).toBe(count);
            cases++;
          }
        }
      }
    }

    // 9. Exhaustive crossed-streams display invariant matrix (never two distinct emails in one row)
    const EMAILS = [undefined, "alpha@example.com", "beta@example.com", "ALPHA@example.com"] as const;
    const SIGN_INS = [
      undefined,
      "alpha@example.com",
      "beta@example.com",
      "gamma@example.com (Google account)",
      "Pro plan",
    ] as const;
    const CUSTOM_LABELS = [undefined, "Personal", "Work", "beta@example.com", "alpha@example.com"] as const;
    const KINDS = [undefined, "API key", "Setup token"] as const;

    for (const email of EMAILS) {
      for (const signIn of SIGN_INS) {
        for (const customLabel of CUSTOM_LABELS) {
          const builtin = resolveBuiltinAccountDisplay({
            customLabel,
            email,
            signIn,
            fallbackName: "CLI login",
          });
          // Never render two different emails as title + subtitle in one row
          if (isEmailLike(builtin.name) && builtin.detail) {
            expect(isEmailLike(builtin.detail)).toBe(false);
            expect(builtin.detail.toLowerCase()).not.toContain("@");
          }
          // Never repeat the exact same identity in title & subtitle
          if (builtin.detail) {
            expect(builtin.name.trim().toLowerCase()).not.toBe(builtin.detail.trim().toLowerCase());
          }
          // Non-email nickname keeps live email as subtitle
          if (customLabel === "Personal" && email) {
            expect(builtin.name).toBe("Personal");
            expect(builtin.detail).toBe(email);
          }
          cases++;
        }
      }
    }

    for (const email of EMAILS) {
      for (const customLabel of CUSTOM_LABELS) {
        for (const kindLabel of KINDS) {
          const route = resolveRouteAccountDisplay({
            defaultLabel: email ?? "Antigravity 2",
            customLabel,
            email,
            kindLabel,
          });
          if (isEmailLike(route.name) && route.detail) {
            expect(isEmailLike(route.detail)).toBe(false);
          }
          if (route.detail) {
            expect(route.name.trim().toLowerCase()).not.toBe(route.detail.trim().toLowerCase());
          }
          cases++;
        }
      }
    }

    expect(cases).toBeGreaterThanOrEqual(1000);
  });
});

describe("signed-in account route never hides models behind Log In", () => {
  test("enabled signed-in added account suppresses stale built-in signedOut, harnessAuth, and signInRefusal", () => {
    const families = [
      { id: "antigravity", login: "agy acp --login" },
      { id: "claude", login: "claude auth login" },
      { id: "codex", login: "codex login" },
    ] as const;

    for (const { id, login } of families) {
      const activeFamilyRoutes = boundFamilyRoutes({
        routes: [
          { id: `${id}-2`, enabled: true, signedIn: true, families: [id] },
          { id: `${id}-expired`, enabled: true, signedIn: false, families: [id] },
        ],
        bindings: { families: {} },
      });
      expect(activeFamilyRoutes.has(id)).toBe(true);

      const baseEntry = {
        id,
        ids: [id],
        acpmuxHarness: id,
        family: id,
        login,
        top: [],
        models: [],
      };
      const entry = {
        ...baseEntry,
        signInRefusal: true as const,
        unavailable: "Authentication required. Please log in.",
      };

      // Even when the built-in home is signed out AND an earlier probe returned signInRefusal,
      // an enabled signed-in account route must keep models visible (resolveEntryLogin === undefined).
      expect(
        resolveEntryLogin(
          entry,
          {
            signedOut: { [id]: login },
            harnessAuth: { [id]: "signedOut" },
            activeFamilyRoutes,
            catalog: [],
          },
          () => true,
        ),
      ).toBeUndefined();

      // A fixed working chat on its own harness must also never be hidden by built-in signedOut.
      expect(
        resolveEntryLogin(
          baseEntry,
          {
            signedOut: { [id]: login },
            harnessAuth: { [id]: "signedOut" },
            harness: id,
            harnessFixed: true,
            catalog: [],
          },
          () => true,
        ),
      ).toBeUndefined();
    }

    // Conversely, an enabled route explicitly marked signedIn: false never covers its family even if bound.
    const unsignedRoutes = boundFamilyRoutes({
      routes: [{ id: "antigravity-2", enabled: true, signedIn: false, families: ["antigravity"] }],
      bindings: { families: { antigravity: "antigravity-2" } },
    });
    expect(unsignedRoutes.has("antigravity")).toBe(false);
  });
});
