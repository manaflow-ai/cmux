// First-time Cloud GitHub setup onboarding model and persistence helpers.
// Shown the first time a user uses Cloud when no cmux GitHub App is connected,
// `cloud.githubAuthMode` is `"unset"`, and `cloud.useMyGitHubLogin` is not yet explicitly enabled.
// Users choose explicitly between:
//   - `"app"`:   Install cmux GitHub App (Recommended) — scoped to selected repos, short-lived tokens
//                never touch the Cloud VM, works even when the Mac is asleep.
//   - `"local"`: Use my Mac's GitHub login — explicitly opts into a repo-scoped proxy through the
//                Mac's `gh` login (token stays on the Mac, works while cmux is open).
//   - `"none"`:  Skip for now — public repos only; can connect GitHub anytime in Settings.
import type { GitHubStatus } from "./githubRepos";

export const GITHUB_AUTH_MODE_SETTING = "cloud.githubAuthMode";
export const USE_MY_GITHUB_LOGIN_SETTING = "cloud.useMyGitHubLogin";
export const GITHUB_SET_AUTH_MODE_METHOD = "cloud.github.setAuthMode";

export type CloudGitHubAuthMode = "unset" | "app" | "local" | "none";
export type GitHubCloudSetupChoice = "app" | "local" | "none";

export type LocalGitHubAccount = {
  user: string;
  host?: string;
};

export type GitHubCloudSetupState = {
  /** Persisted `cloud.githubAuthMode` setting (`undefined` when not reported by an older host). */
  githubAuthMode?: CloudGitHubAuthMode;
  /** Whether `cloud.useMyGitHubLogin` is explicitly enabled. */
  useMyGitHubLogin: boolean;
  /** Whether the cmux GitHub App is already connected. */
  appConnected: boolean;
  /** Detected local `gh` account on this Mac, if any (e.g. `{ user: "alice", host: "github.com" }`). */
  localAccount?: LocalGitHubAccount;
};

export type GitHubCloudSetupPatch = {
  githubAuthMode: GitHubCloudSetupChoice;
  useMyGitHubLogin?: boolean;
  triggerAppConnect: boolean;
};

export function readCloudGitHubAuthMode(value: unknown): CloudGitHubAuthMode | undefined {
  return value === "unset" || value === "app" || value === "local" || value === "none" ? value : undefined;
}

function stripLeadingAt(value: string): string {
  const trimmed = value.trim();
  return trimmed.charCodeAt(0) === 64 ? trimmed.slice(1) : trimmed;
}

export function readLocalGitHubAccount(value: unknown): LocalGitHubAccount | undefined {
  if (typeof value === "string") {
    const user = stripLeadingAt(value);
    return user ? { user } : undefined;
  }
  if (!value || typeof value !== "object") return undefined;
  const raw = value as { user?: unknown; host?: unknown };
  const user = typeof raw.user === "string" ? stripLeadingAt(raw.user) : "";
  if (!user) return undefined;
  const host = typeof raw.host === "string" ? raw.host.trim() : "";
  return host ? { user, host } : { user };
}

/**
 * Show the first-time Cloud GitHub setup onboarding choice only when:
 * - no cmux GitHub App is connected yet,
 * - `cloud.githubAuthMode` is explicitly `"unset"`, and
 * - `cloud.useMyGitHubLogin` has not already been explicitly enabled.
 */
export function shouldShowGitHubCloudSetup(state: GitHubCloudSetupState): boolean {
  return !state.appConnected && state.githubAuthMode === "unset" && !state.useMyGitHubLogin;
}

export function githubCloudSetupStateFromStatus(
  status: Pick<GitHubStatus, "state" | "ownLogin" | "githubAuthMode" | "useMyGitHubLogin" | "localAccount"> | undefined,
): GitHubCloudSetupState {
  const appConnected = status?.state === "ready" && status.ownLogin !== true;
  const out: GitHubCloudSetupState = {
    useMyGitHubLogin: status?.useMyGitHubLogin === true,
    appConnected,
  };
  if (status?.githubAuthMode) out.githubAuthMode = status.githubAuthMode;
  if (status?.localAccount) out.localAccount = status.localAccount;
  return out;
}

export function gitHubCloudSetupPatch(choice: GitHubCloudSetupChoice): GitHubCloudSetupPatch {
  switch (choice) {
    case "app":
      return { githubAuthMode: "app", triggerAppConnect: true };
    case "local":
      return { githubAuthMode: "local", useMyGitHubLogin: true, triggerAppConnect: false };
    case "none":
      return { githubAuthMode: "none", useMyGitHubLogin: false, triggerAppConnect: false };
  }
}

export function applyGitHubCloudSetupChoice(
  state: GitHubCloudSetupState,
  choice: GitHubCloudSetupChoice,
): GitHubCloudSetupState {
  const patch = gitHubCloudSetupPatch(choice);
  const next: GitHubCloudSetupState = { ...state, githubAuthMode: patch.githubAuthMode };
  if (patch.useMyGitHubLogin !== undefined) next.useMyGitHubLogin = patch.useMyGitHubLogin;
  return next;
}

function isUnsupportedHostError(error: unknown): boolean {
  if (!error || typeof error !== "object") return false;
  const err = error as { code?: unknown; details?: { protocol?: unknown } };
  return (
    err.code === -32601 ||
    err.code === "native.invalid_request" ||
    err.code === "native.not_connected" ||
    err.code === "cmux.protocol.unknown_op" ||
    err.code === "unsupported" ||
    err.details?.protocol === "cmux.protocol.unknown_op"
  );
}

type HostCall = (method: string, params: Record<string, unknown>) => Promise<unknown>;

/**
 * Persists the user's onboarding choice (`cloud.githubAuthMode` and, when opting into local login
 * or skipping, `cloud.useMyGitHubLogin`) through the native host. Gracefully tolerates older hosts
 * that do not yet expose `cloud.github.setAuthMode`.
 */
export async function persistGitHubCloudSetupChoice(call: HostCall, choice: GitHubCloudSetupChoice): Promise<void> {
  const patch = gitHubCloudSetupPatch(choice);
  try {
    const params: Record<string, unknown> = { mode: patch.githubAuthMode };
    if (patch.useMyGitHubLogin !== undefined) params.use_my_github_login = patch.useMyGitHubLogin;
    await call(GITHUB_SET_AUTH_MODE_METHOD, params);
  } catch (error: unknown) {
    if (!isUnsupportedHostError(error)) throw error;
  }
}
