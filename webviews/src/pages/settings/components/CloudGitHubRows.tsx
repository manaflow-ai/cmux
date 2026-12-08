// Reduced GitHub setup controls for Settings > Cloud:
// - `cloud.githubApp` (Option 1: install/configure cmux GitHub App — works even when Mac is offline)
// - `cloud.useMyGitHubLogin` (Option 2: proxy this Mac's `gh` login while cmux is open; synced with
//   `cloud.githubAuthMode` behind the scenes)
// - `cloud.githubAuthMode` editor stays wired in Editor.tsx for Settings search & deep links.
import { Button } from "../../../ui/Button";
import { DeviceSignInCard } from "../../shared/signIn/DeviceSignInCard";
import { parseAccountRow } from "../../shared/signIn/accountSignIn";
import { useRowState, useSettingsSelector, useStore } from "../context";
import { Select } from "../editors/Select";
import { Switch } from "../editors/ToggleEditor";
import type { EditorProps } from "../editors/types";
import type { SettingsStore } from "../store";
import { locale, text } from "../strings";
import { terminalSignIn, useSettingsSignIn } from "./useSettingsSignIn";

export const CLOUD_GITHUB_AUTH_MODE_KEY = "cloud.githubAuthMode";
export const CLOUD_USE_MY_GITHUB_LOGIN_KEY = "cloud.useMyGitHubLogin";
export const CLOUD_GITHUB_APP_ROW_KEY = "cloud.githubApp";

const ENGLISH_MODE_LABELS: Readonly<Record<string, string>> = {
  unset: "Not set",
  app: "GitHub App",
  local: "Proxy local GitHub login",
  none: "Off",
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
  const isEnglish = locale() === "en";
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
        const label = (isEnglish ? ENGLISH_MODE_LABELS[choice.value] : undefined) ?? text(choice.title);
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
            Sign in with GitHub CLI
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

function ExternalArrow() {
  return (
    <svg className="accounts-ext-arrow" viewBox="0 0 12 12" width="12" height="12" fill="none" aria-hidden="true">
      <path
        d="M3.5 8.5 8.5 3.5M4.5 3.5h4v4"
        stroke="currentColor"
        strokeWidth="1.4"
        strokeLinecap="round"
        strokeLinejoin="round"
      />
    </svg>
  );
}

/**
 * Reduced GitHub App row inside Settings > Cloud > GitHub.
 * Aligns flush with sibling settings rows (no extra icon box or pill clutter).
 */
export function CloudGitHubAppRow() {
  const store = useStore();
  const connected = useSettingsSelector((state) => state.connected);
  const github = useSettingsSelector((state) => state.accounts?.github);

  if (github && github.connections.length > 0) {
    return (
      <>
        {github.connections.map((connection, index) => (
          <div
            className="row"
            key={connection.id}
            data-row-key={index === 0 ? CLOUD_GITHUB_APP_ROW_KEY : undefined}
            data-cloud-github-app=""
            data-cloud-github-connection={connection.id}
            tabIndex={-1}
          >
            <div className="row-main">
              <div className="row-label">
                <div className="row-title">GitHub App</div>
                <div className="row-help">{`${connection.account} · Works while your Mac is offline.`}</div>
              </div>
              <div className="row-control accounts-buttons">
                {github.reconfigure && connection.canReconfigure && (
                  <Button
                    type="button"
                    className="button"
                    data-cloud-github-action="reconfigure"
                    disabled={github.busy}
                    onClick={() => void store.runAccounts({ action: "githubReconfigure", account: connection.id })}
                  >
                    {github.reconfigure}
                  </Button>
                )}
              </div>
            </div>
          </div>
        ))}
      </>
    );
  }

  if (github?.signIn) {
    return (
      <div className="row" data-row-key={CLOUD_GITHUB_APP_ROW_KEY} data-cloud-github-app="" tabIndex={-1}>
        <div className="row-main">
          <div className="row-label">
            <div className="row-title">GitHub App</div>
            <div className="row-help">{github.detail}</div>
          </div>
          <div className="row-control accounts-buttons">
            <Button
              type="button"
              className="button accounts-primary-btn"
              data-cloud-github-action="sign-in"
              disabled={github.busy}
              onClick={() => void store.runAccounts({ action: "signIn" })}
            >
              {github.signIn}
            </Button>
          </div>
        </div>
      </div>
    );
  }

  const connectLabel = github?.connect ?? "Install";
  const detail = "Repo-scoped access that works while your Mac is offline.";
  const canConnect = github ? github.canConnect && !github.busy : connected;

  return (
    <div className="row" data-row-key={CLOUD_GITHUB_APP_ROW_KEY} data-cloud-github-app="" tabIndex={-1}>
      <div className="row-main">
        <div className="row-label">
          <div className="row-title">GitHub App</div>
          <div className="row-help">{detail}</div>
        </div>
        <div className="row-control accounts-buttons">
          <Button
            type="button"
            variant="ghost"
            className="button accounts-connect-btn"
            data-cloud-github-action="connect"
            disabled={!canConnect}
            onClick={() => void store.runAccounts({ action: "githubConnect" })}
          >
            {connectLabel}
            <ExternalArrow />
          </Button>
        </div>
      </div>
    </div>
  );
}
