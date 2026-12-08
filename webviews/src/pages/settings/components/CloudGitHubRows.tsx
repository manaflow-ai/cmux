// Cloud GitHub setup helpers and editors:
// - `cloud.useMyGitHubLogin`: proxy this Mac's `gh` login while cmux is open; synced with
//   `cloud.githubAuthMode` behind the scenes and rendered inside Settings > Cloud's GitHub card.
// - `cloud.githubAuthMode`: editor stays wired in Editor.tsx for Settings search & deep links.
import { Button } from "../../../ui/Button";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { parseAccountRow } from "../../shared/signIn/accountSignIn";
import { useRowState, useSettingsSelector, useStore } from "../context";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import type { EditorProps } from "../editors/types";
import type { SettingsStore } from "../store";
import { t, text } from "../strings";
import { terminalSignIn, useSettingsSignIn } from "./useSettingsSignIn";

export const CLOUD_GITHUB_AUTH_MODE_KEY = "cloud.githubAuthMode";
export const CLOUD_USE_MY_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";

/** The choices' words in the page's own catalog; "GitHub App" is a name and stays the schema's. */
const MODE_LABEL_KEYS: Readonly<Record<string, string>> = {
  unset: "settingsPage.githubCloud.notSet",
  local: "settingsPage.cloud.github.proxyLocalLogin",
  none: "settingsPage.githubCloud.off",
};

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

/** Synced choice editor for `cloud.githubAuthMode` (reachable via Settings search & deep links). */
export function CloudGitHubAuthModeEditor({ row, value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const localBlocked = loginState.managed !== null && loginState.value !== true;
  const loginWritable = loginState.connected && loginState.readable && loginState.managed === null;
  const selected = typeof value === "string" && value.length > 0 ? value : "unset";
  const choices = row.choices ?? [];

  return (
    <Select
      value={selected}
      disabled={disabled}
      labelId={labelId}
      onChange={(next) =>
        syncCloudGitHubAuthMode(store, next, {
          loginValue: loginState.value,
          loginWritable,
          localBlocked,
        })
      }
    >
      {choices.map((choice) => {
        const key = MODE_LABEL_KEYS[choice.value];
        const label = key ? t(key) : text(choice.title);
        return (
          <option key={choice.value} value={choice.value} disabled={choice.value === "local" && localBlocked}>
            {label}
          </option>
        );
      })}
    </Select>
  );
}

/** Synced toggle editor for `cloud.useMyGitHubLogin`. */
export function CloudGitHubLoginEditor({ value, disabled, labelId }: EditorProps) {
  const store = useStore();
  const modeState = useRowState(CLOUD_GITHUB_AUTH_MODE_KEY);
  const hasConnectedApp = useSettingsSelector((state) => (state.accounts?.github?.connections.length ?? 0) > 0);
  const modeWritable = modeState.connected && modeState.readable && modeState.managed === null;

  return (
    <Switch
      checked={value === true}
      disabled={disabled}
      labelId={labelId}
      onToggle={(next) =>
        syncCloudUseMyGitHubLogin(store, next, {
          modeValue: modeState.value,
          modeWritable,
          hasConnectedApp,
        })
      }
    />
  );
}

/** Active local `gh` account name (e.g. `austinywang`), or null when not signed in locally. */
export function useLocalGitHubAccountName(): string | null {
  const signInAccounts = useSettingsSelector((state) => state.accounts?.signInAccounts);
  const githubCliRows = (signInAccounts ?? [])
    .flatMap((raw) => parseAccountRow(raw) ?? [])
    .filter((row) => row.family === "github" && row.signedIn);
  const active = githubCliRows.find((row) => row.default) ?? githubCliRows[0];
  return active?.name ?? null;
}

/**
 * Full-width inline `gh` sign-in action under `cloud.useMyGitHubLogin` only when no local `gh`
 * login is signed in yet.
 */
export function CloudGitHubLoginRowBody() {
  const store = useStore();
  const accounts = useSettingsSelector((state) => state.accounts);
  const loginState = useRowState(CLOUD_USE_MY_GITHUB_LOGIN_KEY);
  const signIn = useSettingsSignIn(() => void store.refreshAccounts());
  const localAccount = useLocalGitHubAccountName();
  const running = signIn.running?.family === "github" ? signIn.running : null;
  const managedOff = loginState.managed !== null && loginState.value !== true;
  const canOfferCliSignIn =
    !managedOff && Boolean(accounts?.github || Array.isArray(accounts?.signInAccounts)) && !localAccount;

  if (!canOfferCliSignIn && !running) return null;

  const startCliSignIn = () => {
    if (!signIn.inPlace) {
      void store.runHarnesses(terminalSignIn("github", null));
      return;
    }
    signIn.begin("github", null, () => void store.runHarnesses(terminalSignIn("github", null)));
  };

  return (
    <div className="accounts-body" data-cloud-github-cli-setup="">
      {canOfferCliSignIn && !running && (
        <div className="accounts-buttons">
          <Button
            type="button"
            variant="ghost"
            className="button accounts-connect-btn"
            data-cloud-github-action="cli-sign-in"
            onClick={startCliSignIn}
          >
            {t("settingsPage.cloudGitHub.cliSignIn")}
          </Button>
        </div>
      )}
      {running && (
        <div data-cloud-github-cli-signin="">
          <DeviceSignInCard family="github" view={running.view} look="inline" {...signIn.card} />
        </div>
      )}
    </div>
  );
}
