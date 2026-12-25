// Pure state, error-classification, and transition functions for the model picker, sign-in, and
// in-place harness setup flows. Kept free of React/DOM so both the production components and the
// millisecond Provider x State x Transition regression matrix exercise the exact same code paths.
import { picksOwnModel } from "./agents";
import { confirmedLogin, type HarnessHealth, needsLogin } from "./harnessHealthNoticeModel";
import { loginFor as terminalLoginFor } from "./localAccountSignIn";
import { agentBrand } from "../shared/agentBrands.generated";
import { agentKey } from "../shared/agentKey";

export function readableLaunchId(id: string): string | undefined {
  return id.length <= 32 && /^[a-z][a-z0-9_-]*$/i.test(id) ? id : undefined;
}

export function launchSuffix(id: string): string | undefined {
  const base = agentKey(id);
  if (!agentBrand(id) || !base || !id.toLowerCase().startsWith(base)) return undefined;
  const suffix = id.slice(base.length).replace(/^[-_\s]+/, "");
  return readableLaunchId(suffix);
}
import type { HarnessChoice } from "./modelPickerModel";
import type { QuickFamily } from "./quickModelMenuModel";
import { authBlocksSend, canSessionLogin, readSessionAuth, type SessionAuth, UNKNOWN_AUTH } from "./sessionAuth";
import type { HarnessAuthState } from "./signIn";

/** Distinct failure classes for a harness probe or connect refusal. */
export type PickerFailureClass = "signIn" | "expired" | "billing" | "unreachable" | "cliMissing" | "other";

export type SetupFailureKey = "harnesses.commandFailed" | "harnesses.stillCannotRun" | "error.connectFailed";

const UNREACHABLE_RE =
  /\b(?:econnrefused|connection refused|etimedout|timed out|timeout|enotfound|econnreset|couldn['’]?t connect|could not connect|unable to connect|socket hang up|peer[_ ]unreachable|peer[_ ]disconnected|daemon unavailable|native\.not_connected|native\.timed_out|(?:http\s*)?(?:502|503|504)|bad gateway|service unavailable|gateway timeout|network error|unreachable|offline)\b|\b(?:transport|rpc)\b.*\b(?:closed|lost|error|failed|disconnected|timeout)\b/i;

const BILLING_RE =
  /\b(?:(?:http\s*)?402|payment required|insufficient[_ ]credits?|insufficient[_ ]quota|credit balance|out of credits|billing|quota exceeded|spending limit|plan limit)\b/i;

const CLI_MISSING_RE =
  /\b(?:enoent|cli_missing|not_installed|not installed|command not found|no such file or directory|binary not found|executable not found)\b/i;

const EXPIRED_RE =
  /\b(?:tokens?|credentials?|api keys?|logins?|sign-ins?|(?:oauth|auth|authentication|login|sign-in)\s+sessions?)(?:\s+(?:has|have|is|are|was|were))?\s+expired\b|\bexpired\s+(?:(?:oauth|access|refresh|auth|authentication|session)\s+)?(?:tokens?|credentials?|api keys?|logins?|sign-ins?)\b|\bexpired\s+(?:oauth|auth|authentication|login|sign-in)\s+sessions?\b/i;

const SIGN_IN_RE =
  /agent\.sign_in_required|\b(?:authentication required|not logged in|not signed in|sign[ -]?in required|login required|please run \/login|invalid api key|authentication_failed|authentication_error|failed to authenticate|(?:http\s*)?401(?:\s+unauthorized)?)\b|\blog in to .+\bbefore\b/i;

/**
 * Classifies a harness probe or connection error message into a distinct recovery class.
 * Transport/unreachable outages take precedence over auth text (e.g. "HTTP 503: OAuth token has
 * expired" stays unreachable, matching Rust `claude_auth::explains`), and billing/402 or CLI-missing
 * errors are never misclassified as sign-in refusals.
 */
export function classifyPickerUnavailable(message: string | undefined): PickerFailureClass {
  const text = message?.trim();
  if (!text) return "other";
  if (UNREACHABLE_RE.test(text)) return "unreachable";
  if (BILLING_RE.test(text)) return "billing";
  if (CLI_MISSING_RE.test(text)) return "cliMissing";
  if (EXPIRED_RE.test(text)) return "expired";
  if (SIGN_IN_RE.test(text)) return "signIn";
  return "other";
}

/** Whether `message` is an authentication/expired-credential refusal that calls for Log In. */
export function isSignInRefusalText(message: string | undefined): boolean {
  const cls = classifyPickerUnavailable(message);
  return cls === "signIn" || cls === "expired";
}

/** Whether a rejected native/RPC call failed because the bridge/daemon could not be reached. */
export function isTransportConnectError(error: unknown): boolean {
  if (!error) return false;
  const fields = error as {
    code?: unknown;
    reason?: unknown;
    message?: unknown;
    details?: { reconnecting?: unknown };
    data?: { reason?: unknown; errorKind?: unknown };
  };
  // Method-missing on an older host is a capability gap, not a lost connection.
  if (fields.code === -32601 || fields.code === "transport.method_refused") return false;
  if (fields.details?.reconnecting === true) return true;
  if (
    fields.code === "native.not_connected" ||
    fields.code === "native.timed_out" ||
    fields.code === "ECONNREFUSED" ||
    fields.code === "ETIMEDOUT" ||
    fields.code === "ECONNRESET"
  ) {
    return true;
  }
  const kind = fields.data?.errorKind ?? fields.data?.reason ?? fields.reason;
  if (kind === "peer.unreachable" || kind === "peer_unreachable" || kind === "peer_disconnected") {
    return true;
  }
  const message =
    error instanceof Error ? error.message : typeof fields.message === "string" ? fields.message : undefined;
  return classifyPickerUnavailable(message) === "unreachable";
}

export type PickerLoginCatalogEntry = {
  id: string;
  family?: string;
  kind?: string;
  notInstalled?: boolean;
  endpoint?: boolean;
  auth?: { login?: string };
};

export type PickerEntryAuthContext = {
  /** Cloud readiness state for the entry, if Cloud is selected; undefined locally. */
  cloudState?: string;
  /** Signed-out map from SignInContext (`harnessId -> loginCommand`). */
  signedOut?: Readonly<Record<string, string>>;
  /** Per-harness auth states from `_acpmux/harness/health`. */
  harnessAuth?: Readonly<Record<string, HarnessAuthState>>;
  /** Families with an enabled default route bound. */
  activeFamilyRoutes?: ReadonlySet<string>;
  /** Current chat harness id, if any. */
  harness?: string;
  /** Whether the picker is locked to the chat harness. */
  harnessFixed?: boolean;
  /** Current chat session auth verdict. */
  sessionAuth?: SessionAuth;
  /** Full acpmux catalog for ACP/terminal login command resolution. */
  catalog: readonly PickerLoginCatalogEntry[];
};

/**
 * Whether `entry` is a provider configured in Models (e.g. Vercel AI Gateway or a signed-out
 * OpenRouter) rather than a locally-installed CLI binary.
 */
export function isConnectProviderEntry(
  entry: Pick<HarnessChoice, "id" | "folder" | "notInstalled" | "unavailable" | "signInRefusal">,
  ctx: Pick<PickerEntryAuthContext, "cloudState" | "signedOut" | "harnessAuth">,
): boolean {
  return (
    ctx.cloudState === undefined &&
    !entry.folder &&
    ((entry.id === "vercel-ai-gateway" && entry.notInstalled === true) ||
      (entry.id === "openrouter" &&
        !entry.notInstalled &&
        (Boolean(entry.unavailable?.includes("Connect OpenRouter in Models")) ||
          entry.signInRefusal === true ||
          (ctx.signedOut !== undefined && Object.hasOwn(ctx.signedOut, "openrouter")) ||
          ctx.harnessAuth?.openrouter === "signedOut" ||
          ctx.harnessAuth?.openrouter === "expired")))
  );
}

/**
 * Whether `entry` has positive or unrefuted sign-in evidence here: acpmux health has no row for it
 * (nothing checked its sign-in), or says signedIn, or the chat runs it on a verified sign-in.
 */
export function hasSignedInEvidence(
  entry: Pick<HarnessChoice, "id" | "ids" | "acpmuxHarness" | "family">,
  ctx: Pick<PickerEntryAuthContext, "harnessAuth" | "harness" | "sessionAuth">,
): boolean {
  const id = entry.acpmuxHarness ?? entry.id;
  const keys = [id, ...entry.ids, ...(entry.family ? [entry.family] : [])];
  const health = keys.map((key) => ctx.harnessAuth?.[key]).filter((state) => state !== undefined);
  if (health.length === 0 || health.includes("signedIn")) return true;
  return (
    !!ctx.harness &&
    entry.ids.includes(ctx.harness) &&
    (ctx.sessionAuth?.state === "ready" || Boolean(ctx.sessionAuth?.routeId))
  );
}

/**
 * Resolves the local login command for `entry` when the picker should ask the user to sign in,
 * or `undefined` when the entry is ready, not installed, Cloud-managed, or failed for a non-auth
 * reason (billing/quota, daemon/network unreachable, CLI missing).
 */
export function resolveEntryLogin(
  entry: Pick<
    HarnessChoice,
    | "id"
    | "ids"
    | "acpmuxHarness"
    | "family"
    | "notInstalled"
    | "accountName"
    | "login"
    | "top"
    | "models"
    | "unavailable"
    | "signInRefusal"
  >,
  ctx: PickerEntryAuthContext,
  listsNoModelsFn: (entry: HarnessChoice) => boolean,
): string | undefined {
  if (ctx.cloudState !== undefined || entry.notInstalled || entry.accountName) return undefined;
  const id = entry.acpmuxHarness ?? entry.id;
  const fallback = () => entry.login ?? terminalLoginFor([], ctx.catalog, id) ?? "";
  const coveredByRoute = Boolean(
    ctx.activeFamilyRoutes?.has(id) || (entry.family && ctx.activeFamilyRoutes?.has(entry.family)),
  );
  const fixedOwn = Boolean(ctx.harnessFixed && entry.ids.includes(ctx.harness ?? ""));
  if (!coveredByRoute && !fixedOwn && ctx.signedOut) {
    for (const candidate of [id, ...entry.ids]) {
      if (Object.hasOwn(ctx.signedOut, candidate)) {
        return ctx.signedOut[candidate] || fallback();
      }
    }
  }
  if (!coveredByRoute && !fixedOwn && ctx.harnessAuth) {
    const health = [id, ...entry.ids]
      .map((candidate) => ctx.harnessAuth?.[candidate])
      .find((state) => state === "signedOut" || state === "expired");
    if (health) return fallback();
  }
  // OpenCode can start without a Copilot account. Its unrelated free models are not evidence of a
  // connected Copilot provider.
  if (id === "github-copilot" && entry.top?.length === 0 && !entry.models.length && !entry.unavailable) {
    return fallback();
  }
  if (fixedOwn) return undefined;
  if (!coveredByRoute && entry.signInRefusal) return fallback();
  if (
    !coveredByRoute &&
    !entry.unavailable &&
    !picksOwnModel(entry.family) &&
    !hasSignedInEvidence(entry, ctx) &&
    listsNoModelsFn(entry as HarnessChoice)
  ) {
    const login = fallback();
    if (login) return login;
  }
  if (coveredByRoute || !entry.unavailable) return undefined;
  if (!isSignInRefusalText(entry.unavailable)) return undefined;
  return fallback();
}

/**
 * Only a launch setup of another harness family (`claude-work`, `codex-acp`) closes the picker on
 * click; an agent of its own family whose id merely contains a hyphen (`factory-droid`, `qwen-code`,
 * `muse-code`) keeps the picker open to show its sign-in or models.
 */
export function isAlternateLaunchTab(
  family: Pick<QuickFamily, "id" | "accountFamily" | "logInLabel">,
  running: string | undefined,
  hasModels: boolean,
): boolean {
  return Boolean(
    launchSuffix(family.id) &&
    family.accountFamily !== family.id &&
    family.id !== running &&
    !hasModels &&
    !family.logInLabel,
  );
}

export type QuickTabAuthInput = {
  owner: QuickFamily | undefined;
  shown: QuickFamily | undefined;
  ownerHealthAuth: HarnessAuthState | undefined;
  shownHealthAuth: HarnessAuthState | undefined;
  ownerTargetAuth: SessionAuth["state"] | undefined;
  shownTargetAuth: SessionAuth | undefined;
  ownerHasActiveRoute: boolean;
  shownHasActiveRoute: boolean;
  planAccount: string | undefined;
  rawActiveAccount: unknown;
  signIn: string | undefined;
  hasOtherRoutes: boolean;
  authAppliesToOwner: boolean;
  sessionAuth: SessionAuth | undefined;
  /** Whether a Log In command can be launched (signInCtx.logIn present). Defaults to true. */
  canRunLogIn?: boolean;
  /** Whether a session-scoped auth.onLogin handler is present. Defaults to true. */
  canRunSessionLogin?: boolean;
};

export type QuickTabAuthResult = {
  signedOut: boolean;
  healthDisconnected: boolean;
  authBlockedOwner: boolean;
  ownerEmptyUnproven: boolean;
  notConnected: boolean;
  /** The terminal login of the owner tab's harness (ACP Registry's or acpmux's), for the footer's
   * Log in while it is not connected. */
  ownerLogInCommand: string | undefined;
  shownAuthBlocked: boolean;
  shownNeedsLogIn: boolean;
  shownLogInCommand: string | undefined;
  shownAwaitsSignIn: boolean;
};

/**
 * Resolves footer connection status (`notConnected`, `ownerEmptyUnproven`) and active-tab sign-in
 * prompt state (`shownAuthBlocked`, `shownNeedsLogIn`, `shownLogInCommand`, `shownAwaitsSignIn`)
 * for QuickModelColumns, preserving ACP Registry login commands via `QuickFamily.loginCommand`.
 */
export function resolveQuickTabAuth(input: QuickTabAuthInput): QuickTabAuthResult {
  const {
    owner,
    shown,
    ownerHealthAuth,
    shownHealthAuth,
    ownerTargetAuth,
    shownTargetAuth,
    ownerHasActiveRoute,
    shownHasActiveRoute,
    planAccount,
    rawActiveAccount,
    signIn,
    hasOtherRoutes,
    authAppliesToOwner,
    sessionAuth,
    canRunLogIn = true,
    canRunSessionLogin = true,
  } = input;

  const signedOut =
    (!ownerHasActiveRoute && !rawActiveAccount && !!owner?.note && !!owner.logIn && !owner.logInKeepsOpen) ||
    (authAppliesToOwner && !!sessionAuth && canSessionLogin(sessionAuth));

  const healthDisconnected =
    ownerHealthAuth === "signedOut" ||
    ownerHealthAuth === "expired" ||
    ownerTargetAuth === "signedOut" ||
    ownerTargetAuth === "expired" ||
    ownerTargetAuth === "routeAuthNeeded";

  const authBlockedOwner = authAppliesToOwner && !!sessionAuth && authBlocksSend(sessionAuth);

  const ownerLoginCmd = owner ? (owner.loginCommand ?? terminalLoginFor([], [], owner.id)) : undefined;
  const ownerEmptyUnproven =
    !!owner &&
    !owner.starred &&
    !owner.notInstalled &&
    !owner.setUp &&
    !owner.note &&
    owner.models.length === 0 &&
    !owner.more?.length &&
    // An empty list alone proves no sign-out: a harness whose probe has not run yet lists nothing
    // too (a Chief daemon probed Antigravity on no read, and its tab read "No Antigravity account"
    // while `agy` was signed in, 2026-12-16). Only a health check that ran and found no sign-in
    // (signed out, expired or unknown) reads as not connected.
    ownerHealthAuth !== undefined &&
    ownerHealthAuth !== "signedIn" &&
    !planAccount &&
    !rawActiveAccount &&
    !ownerHasActiveRoute &&
    !signIn &&
    !hasOtherRoutes &&
    ownerLoginCmd !== undefined;

  const notConnected =
    signedOut ||
    authBlockedOwner ||
    !!owner?.notInstalled ||
    !!owner?.setUp ||
    !!owner?.locked ||
    ownerEmptyUnproven ||
    (healthDisconnected && !planAccount && !rawActiveAccount && !ownerHasActiveRoute && !signIn && !hasOtherRoutes);

  const shownAuthBlocked =
    !!shown &&
    !shown.notInstalled &&
    !shown.setUp &&
    !shown.locked &&
    !shown.cloudSoon &&
    !shown.starred &&
    !shown.accountName &&
    !shownHasActiveRoute &&
    !(shown.id === owner?.id && (rawActiveAccount || signIn)) &&
    (authBlocksSend(shownTargetAuth) ||
      shownHealthAuth === "signedOut" ||
      shownHealthAuth === "expired" ||
      (shown.id === owner?.id && authBlockedOwner));

  const shownNeedsLogIn = shownAuthBlocked && (!shown?.logIn || !!shown.logInKeepsOpen);

  const shownLogInCommand =
    shownTargetAuth?.login?.command ??
    (shown?.id === owner?.id && authAppliesToOwner ? sessionAuth?.login?.command : undefined) ??
    shown?.loginCommand ??
    (shown ? terminalLoginFor([], [], shown.id) : undefined);

  const hasShownLogIn = shownNeedsLogIn
    ? (shown?.id === owner?.id &&
        authAppliesToOwner &&
        canRunSessionLogin &&
        !!sessionAuth &&
        canSessionLogin(sessionAuth)) ||
      (canRunLogIn && Boolean(shownLogInCommand))
    : Boolean(shown?.logIn);

  const hasShownNote = shownNeedsLogIn || Boolean(shown?.note);

  const shownAwaitsSignIn =
    !!shown &&
    !shown.notInstalled &&
    !shown.setUp &&
    !shown.locked &&
    !shown.cloudSoon &&
    !shown.starred &&
    hasShownNote &&
    hasShownLogIn &&
    (shownNeedsLogIn || !shown.logInKeepsOpen);

  return {
    signedOut,
    healthDisconnected,
    authBlockedOwner,
    ownerEmptyUnproven,
    notConnected,
    ownerLogInCommand: ownerLoginCmd,
    shownAuthBlocked,
    shownNeedsLogIn,
    shownLogInCommand,
    shownAwaitsSignIn,
  };
}

/**
 * Merges a single async `readSessionAuth({ target: { harness: requestedId } })` reply into the
 * picker's target auth map while rejecting misrouted or stale replies whose `harness` does not
 * match `requestedId`.
 */
export function mergeScopedTargetAuth(
  prev: Readonly<Record<string, SessionAuth>>,
  requestedId: string,
  rawReply: unknown,
): { next: Record<string, SessionAuth>; changed: boolean; accepted: boolean } {
  const verdict = readSessionAuth(rawReply);
  if (verdict.harness !== undefined && verdict.harness !== requestedId) {
    return { next: prev as Record<string, SessionAuth>, changed: false, accepted: false };
  }
  const existing = prev[requestedId];
  if (
    existing?.state === verdict.state &&
    existing?.login?.command === verdict.login?.command &&
    existing?.source === verdict.source
  ) {
    return { next: prev as Record<string, SessionAuth>, changed: false, accepted: true };
  }
  return {
    next: { ...prev, [requestedId]: verdict },
    changed: true,
    accepted: true,
  };
}

/** Pure transition decision after `harness.health` runs inside `harnessSetup.ts`. */
export type PostHealthSetupStep =
  | { kind: "ready" }
  | { kind: "signIn"; login: string }
  | { kind: "failed"; reason?: string; reasonKey?: SetupFailureKey };

export function resolvePostHealthSetupStep({
  id,
  checked,
  healthError,
  hadInstall,
  setupLogin,
  fallbackLogin,
}: {
  id: string;
  checked: HarnessHealth | undefined;
  healthError?: unknown;
  hadInstall: boolean;
  setupLogin?: string;
  fallbackLogin?: string;
}): PostHealthSetupStep {
  // When a signed-out pick already carries an explicit `setupLogin` (and ran no install),
  // a missing/unconnected `harness.health` probe falls through to sign-in instead of blocking it.
  if (!checked && isTransportConnectError(healthError) && (hadInstall || !setupLogin)) {
    return { kind: "failed", reasonKey: "error.connectFailed" };
  }
  if (
    checked?.verdict === "missing" ||
    (hadInstall &&
      !checked?.verdict &&
      !checked?.path &&
      !checked?.version &&
      !confirmedLogin(checked, id) &&
      !needsLogin(checked?.auth))
  ) {
    return { kind: "failed", reasonKey: "harnesses.stillCannotRun" };
  }
  const signedOut =
    checked?.verdict === "installed-signed-out" ||
    needsLogin(checked?.auth) ||
    (!!setupLogin && !confirmedLogin(checked, id));
  if (!signedOut) return { kind: "ready" };
  const login = checked?.login?.trim() || setupLogin || fallbackLogin || terminalLoginFor([], [], id);
  if (!login) return { kind: "failed", reasonKey: "harnesses.stillCannotRun" };
  return { kind: "signIn", login };
}

/** Pure transition decision when a ready harness has not yet appeared in acpmux's list. */
export type NotListedSetupStep =
  | { kind: "wait" }
  | { kind: "signIn"; login: string }
  | { kind: "failed"; reasonKey: "harnesses.stillCannotRun" };

export function resolveNotListedSetupStep({
  id,
  checked,
  looks,
  maxLooks,
  slotLogin,
  fallbackLogin,
}: {
  id: string;
  checked: HarnessHealth | undefined;
  looks: number;
  maxLooks: number;
  slotLogin?: string;
  fallbackLogin?: string;
}): NotListedSetupStep {
  if (checked?.verdict === "ready" && !needsLogin(checked.auth) && looks < maxLooks) {
    return { kind: "wait" };
  }
  const owed = checked?.verdict === "installed-signed-out" || needsLogin(checked?.auth);
  const command = owed
    ? checked?.login?.trim() || slotLogin || fallbackLogin || terminalLoginFor([], [], id)
    : undefined;
  if (command) return { kind: "signIn", login: command };
  return { kind: "failed", reasonKey: "harnesses.stillCannotRun" };
}

export { UNKNOWN_AUTH };
