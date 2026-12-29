// Cloud GitHub setup's keys, their sync and the local `gh` login (CloudGitHubRows.tsx draws the rows), in a plain
// module so the component file exports only components and keeps Fast Refresh.
import { parseAccountRow } from "../../shared/signIn/accountSignIn";
import { useSettingsSelector } from "../context";
import type { SettingsStore } from "../store";

export const CLOUD_GITHUB_AUTH_MODE_KEY = "cloud.githubAuthMode";

export const CLOUD_USE_MY_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";

export type SyncAuthModeContext = {
  loginValue: unknown;
  loginWritable: boolean;
  localBlocked: boolean;
};

export type SyncLoginContext = {
  modeValue: unknown;
  modeWritable: boolean;
  hasConnectedApp: boolean;
};

/**
 * Persists a new `cloud.githubAuthMode` and keeps `cloud.useMyGitHubLogin` in sync when writable.
 * Respects org/MDM policy locks: choosing `"local"` is a no-op if `cloud.useMyGitHubLogin` is
 * managed-off.
 */
export function syncCloudGitHubAuthMode(
  store: Pick<SettingsStore, "set">,
  next: string,
  ctx: SyncAuthModeContext,
): void {
  if (next === "local") {
    if (ctx.localBlocked) return;
    void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, "local");
    if (ctx.loginValue !== true && ctx.loginWritable) {
      void store.set(CLOUD_USE_MY_GITHUB_LOGIN_KEY, true);
    }
    return;
  }
  void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, next);
  if ((next === "app" || next === "none") && ctx.loginValue === true && ctx.loginWritable) {
    void store.set(CLOUD_USE_MY_GITHUB_LOGIN_KEY, false);
  }
}

/**
 * Persists `cloud.useMyGitHubLogin` and keeps `cloud.githubAuthMode` aligned when writable:
 * - Turning ON from `"unset"`, `"none"`, or `"app"` (with no App installed) switches mode to `"local"`.
 * - Turning ON while `"app"` is connected keeps mode `"app"` (App primary + Mac `gh` fallback).
 * - Turning OFF from `"local"` switches mode to `"app"` (if connected) or `"none"`.
 */
export function syncCloudUseMyGitHubLogin(
  store: Pick<SettingsStore, "set">,
  next: boolean,
  ctx: SyncLoginContext,
): void {
  void store.set(CLOUD_USE_MY_GITHUB_LOGIN_KEY, next);
  if (!ctx.modeWritable) return;
  if (next) {
    const mode = typeof ctx.modeValue === "string" ? ctx.modeValue : "unset";
    if (mode === "unset" || mode === "none" || (mode === "app" && !ctx.hasConnectedApp)) {
      void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, "local");
    }
    return;
  }
  if (ctx.modeValue === "local") {
    void store.set(CLOUD_GITHUB_AUTH_MODE_KEY, ctx.hasConnectedApp ? "app" : "none");
  }
}

/** Active local `gh` account name (e.g. `austinywang`), or null when not signed in locally. */
export function useLocalGitHubAccountName(): string | null {
  const signInAccounts = useSettingsSelector((state) => state.accounts?.signInAccounts);
  if (!signInAccounts || signInAccounts.length === 0) return null;
  let fallback: string | null = null;
  for (let i = 0; i < signInAccounts.length; i += 1) {
    const row = parseAccountRow(signInAccounts[i]);
    if (!row || row.family !== "github" || !row.signedIn) continue;
    if (row.default) return row.name;
    if (fallback === null) fallback = row.name;
  }
  return fallback;
}
